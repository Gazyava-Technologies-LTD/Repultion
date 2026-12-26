mod events;
mod lifecycle;
mod rpc;
mod streams;
mod workers;

use std::time::Duration;

use super::events::{event_json_bytes, EventOwner, EventQueue, QueuedEvent};
use super::lifecycle::StartupCompletion;
use super::rpc::{RpcDestination, RpcRegistry};
use super::{
    AgyService, CoreEvent, ServerState, StartServerOptions, Subscription, MAX_ACTIVE_STREAMS,
    MAX_BATCH_EVENTS_BYTES, MAX_EVENT_QUEUE, MAX_OPEN_URLS, MAX_PENDING_RPCS, MAX_POOL_WORKERS,
    MAX_RPC_BYTES, MAX_STREAM_BYTES_PER_ID, MAX_STREAM_EVENTS_PER_ID, RPC_RESULT_RESERVE,
};
use crate::connect::ConnectClient;
use crate::error::CoreError;
use crate::lock_or_recover;
use crate::server::{append_log, RunningServer, ServerStatus};
use serde_json::value::RawValue;
use serde_json::{json, Value};
use std::collections::VecDeque;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::{watch, OwnedSemaphorePermit, Semaphore};

const TEST_OWNER: EventOwner = EventOwner::Primary { generation: 0 };
const TEST_TIMEOUT: Duration = Duration::from_secs(10);

fn raw_value(value: Value) -> Box<RawValue> {
    RawValue::from_string(serde_json::to_string(&value).unwrap()).unwrap()
}

fn raw_eq(raw: &RawValue, expected: &Value) -> bool {
    serde_json::from_str::<Value>(raw.get()).ok().as_ref() == Some(expected)
}

impl EventQueue {
    fn push(&mut self, event: CoreEvent) -> Option<CoreEvent> {
        if let CoreEvent::StreamMessage { payload, .. } = &event {
            let bytes = payload.get().len();
            self.push_sized(event, bytes)
        } else if matches!(event, CoreEvent::StreamClosed { .. }) {
            let mut item = QueuedEvent::new(TEST_OWNER, event);
            item.stream_generation = Some(1);
            self.insert(item);
            None
        } else {
            self.push_owned(TEST_OWNER, event);
            None
        }
    }

    fn push_sized(&mut self, event: CoreEvent, stream_bytes: usize) -> Option<CoreEvent> {
        let mut item = QueuedEvent::new(TEST_OWNER, event);
        item.stream_bytes = stream_bytes;
        item.stream_generation = Some(1);
        item.event_bytes = item.event_bytes.max(stream_bytes);
        self.push_stream(item).0.map(|item| item.event)
    }
}

fn test_service() -> (tempfile::TempDir, AgyService) {
    let dir = tempfile::tempdir().unwrap();
    let service = AgyService::new_with_data_dir(dir.path().to_path_buf());
    (dir, service)
}

fn test_close_slot() -> OwnedSemaphorePermit {
    Arc::new(Semaphore::new(1)).try_acquire_owned().unwrap()
}

fn stream_message(stream_id: &str, payload: Value) -> CoreEvent {
    CoreEvent::StreamMessage {
        stream_id: stream_id.to_string(),
        payload: raw_value(payload),
    }
}

fn register_test_stream(server: &Mutex<ServerState>, stream_id: &str, generation: u64) {
    let task = tokio::spawn(std::future::pending::<()>()).abort_handle();
    lock_or_recover(server).subscriptions.insert(
        stream_id.to_string(),
        Subscription {
            generation,
            task,
            close_slot: test_close_slot(),
        },
    );
}

#[cfg(unix)]
fn stalled_backend(dir: &tempfile::TempDir, name: &str) -> (PathBuf, StartServerOptions) {
    // Never open the executable for writing: concurrent forks could
    // inherit that descriptor briefly and cause ETXTBSY on exec.
    let path = dir.path().join(name);
    let fixture =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/stalled-server.sh");
    std::os::unix::fs::symlink(fixture, &path).unwrap();
    let options = StartServerOptions {
        binary_path: Some(path.to_string_lossy().into_owned()),
        ..StartServerOptions::default()
    };
    (path, options)
}

fn until_within<T>(timeout: Duration, mut observe: impl FnMut() -> Option<T>) -> T {
    let deadline = std::time::Instant::now() + timeout;
    loop {
        if let Some(value) = observe() {
            return value;
        }
        assert!(std::time::Instant::now() < deadline, "condition not met");
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn until<T>(observe: impl FnMut() -> Option<T>) -> T {
    until_within(TEST_TIMEOUT, observe)
}

#[cfg(unix)]
fn child_pid(service: &AgyService, path: &std::path::Path) -> u32 {
    until(|| {
        let status = service.get_status();
        assert_ne!(status.state, "error", "{status:?}");
        std::fs::read_to_string(path.with_extension("pid"))
            .ok()?
            .trim()
            .parse()
            .ok()
    })
}

#[cfg(unix)]
fn assert_child_gone(pid: u32) {
    until_within(Duration::from_secs(6), || {
        let running = std::process::Command::new("kill")
            .args(["-0", &pid.to_string()])
            .stderr(std::process::Stdio::null())
            .status()
            .unwrap()
            .success();
        (!running).then_some(())
    });
}

#[cfg(any(unix, windows))]
fn test_server(service: &AgyService, port: u16) -> RunningServer {
    #[cfg(unix)]
    let mut command = {
        let mut command = tokio::process::Command::new("sleep");
        command.arg("30");
        command
    };
    #[cfg(windows)]
    let mut command = {
        let mut command = tokio::process::Command::new("powershell.exe");
        command.args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "Start-Sleep -Seconds 30",
        ]);
        command
    };
    command.stdout(std::process::Stdio::null());
    let mut running = service
        .rt
        .block_on(async { RunningServer::spawn_test(command) });
    running.client = ConnectClient::new_with_scheme(port, false, "test-token".to_owned()).unwrap();
    running
}

#[test]
fn save_does_not_hold_service_mutex_during_fsync() {
    let (dir, service) = test_service();
    let initial = service.get_settings();
    let updated = crate::config::ClientSettings {
        theme_mode: "dark".to_string(),
        ..initial.clone()
    };

    let (entered_tx, entered_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();

    let service_ref = &service;
    let updated_for_writer = updated.clone();
    std::thread::scope(|scope| {
        let writer = scope.spawn(move || {
            service_ref
                .save_settings_with(
                    None,
                    updated_for_writer,
                    |d, before, after| {
                        entered_tx.send(()).unwrap();
                        release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                        crate::config::save_settings(d, before, after)
                    },
                    crate::config::apply_prevent_sleep,
                )
                .unwrap()
        });

        entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();

        let data_dir_unlocked = service.data_dir.try_lock().is_ok();
        let settings_unlocked = service.settings.try_lock().is_ok();

        let read_result = if settings_unlocked {
            Some(service.get_settings().theme_mode)
        } else {
            None
        };

        release_tx.send(()).unwrap();
        let saved = writer.join().unwrap();

        assert!(data_dir_unlocked, "data_dir mutex was held during fsync");
        assert!(settings_unlocked, "settings mutex was held during fsync");
        assert_eq!(read_result.as_deref(), Some("system"));
        assert_eq!(saved.theme_mode, "dark");
    });

    assert_eq!(service.get_settings().theme_mode, "dark");
    assert_eq!(
        crate::config::load_settings(Some(dir.path()))
            .unwrap()
            .theme_mode,
        "dark"
    );
}

#[test]
fn save_does_not_clobber_concurrent_read_or_init_settings() {
    for mode in ["read_settings", "same_dir_init"] {
        let (dir, service) = test_service();
        let settings_path = crate::config::settings_file_path(Some(dir.path()));
        let stale_save = crate::config::ClientSettings {
            theme_mode: "dark".to_string(),
            prevent_sleep: true,
            ..service.get_settings()
        };

        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let applied_sleep: Arc<Mutex<Vec<bool>>> = Arc::new(Mutex::new(Vec::new()));
        let applied_for_writer = Arc::clone(&applied_sleep);
        let service_ref = &service;
        let stale_for_writer = stale_save.clone();

        std::thread::scope(|scope| {
            let writer = scope.spawn(move || {
                service_ref
                    .save_settings_with(
                        None,
                        stale_for_writer.clone(),
                        |d, before, after| {
                            entered_tx.send(()).unwrap();
                            release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                            crate::config::save_settings(d, before, after)
                        },
                        move |enabled| {
                            lock_or_recover(&applied_for_writer).push(enabled);
                        },
                    )
                    .unwrap()
            });

            entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();

            std::fs::write(
                &settings_path,
                r#"{"themeMode":"light","preventSleep":false}"#,
            )
            .unwrap();
            match mode {
                "read_settings" => {
                    let loaded = service.read_settings().unwrap();
                    assert_eq!(loaded.theme_mode, "light");
                    assert!(!loaded.prevent_sleep);
                }
                "same_dir_init" => {
                    let loaded = service
                        .init(super::InitOptions {
                            data_dir: Some(dir.path().to_string_lossy().into_owned()),
                        })
                        .unwrap();
                    assert_eq!(loaded.theme_mode, "light");
                    assert!(!loaded.prevent_sleep);
                }
                _ => unreachable!(),
            }

            release_tx.send(()).unwrap();
            let _ = writer.join().unwrap();
        });

        let current = service.get_settings();
        assert_eq!(
            current.theme_mode, "light",
            "{mode}: stale save reverted theme_mode"
        );
        assert!(
            !current.prevent_sleep,
            "{mode}: stale save reverted prevent_sleep"
        );
        assert!(
            lock_or_recover(&applied_sleep).is_empty(),
            "{mode}: stale save invoked apply_prevent_sleep: {:?}",
            *lock_or_recover(&applied_sleep)
        );
    }

    // Verify normal (non-racing) save still applies state and calls prevent_sleep under lock.
    let (_dir, service) = test_service();
    let applied_sleep: Arc<Mutex<Vec<bool>>> = Arc::new(Mutex::new(Vec::new()));
    let applied_for_hook = Arc::clone(&applied_sleep);
    let service_ref = &service;
    let next = crate::config::ClientSettings {
        theme_mode: "dark".to_string(),
        prevent_sleep: true,
        ..service.get_settings()
    };
    let mut locks_held_during_hook = (false, false);
    service
        .save_settings_with(
            None,
            next,
            crate::config::save_settings,
            |enabled| {
                locks_held_during_hook = (
                    service_ref.data_dir.try_lock().is_err(),
                    service_ref.settings.try_lock().is_err(),
                );
                lock_or_recover(&applied_for_hook).push(enabled);
            },
        )
        .unwrap();
    assert_eq!(service.get_settings().theme_mode, "dark");
    assert!(service.get_settings().prevent_sleep);
    assert_eq!(*lock_or_recover(&applied_sleep), vec![true]);
    assert_eq!(
        locks_held_during_hook,
        (true, true),
        "apply_prevent_sleep must execute while data_dir and settings locks are held"
    );
}

#[test]
fn read_settings_old_does_not_prevent_concurrent_save_commit() {
    let (dir, service) = test_service();
    let settings_path = crate::config::settings_file_path(Some(dir.path()));
    std::fs::write(
        &settings_path,
        r#"{"themeMode":"light","preventSleep":false}"#,
    )
    .unwrap();
    let old = service.read_settings().unwrap();
    assert_eq!(old.theme_mode, "light");
    assert!(!old.prevent_sleep);

    // Simulate the R2-2-3 interleaving:
    // 1. read_settings starts and observes OLD epoch/write_seq (before save starts).
    // 2. save_settings starts, bumps settings_write_seq, persists NEW to disk.
    // 3. read_settings attempts to commit OLD (with its stale start_write_seq).
    // 4. save_settings commits NEW and calls apply_prevent_sleep(true).
    let dir_opt = Some(dir.path().to_path_buf());
    let start_epoch = service.settings_epoch.load(Ordering::Relaxed);
    let start_write_seq = service.settings_write_seq.load(Ordering::Relaxed);
    let loaded_old = crate::config::load_settings(dir_opt.as_deref()).unwrap();

    let (entered_tx, entered_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let applied_sleep: Arc<Mutex<Vec<bool>>> = Arc::new(Mutex::new(Vec::new()));
    let applied_for_writer = Arc::clone(&applied_sleep);
    let service_ref = &service;
    let new_settings = crate::config::ClientSettings {
        theme_mode: "dark".to_string(),
        prevent_sleep: true,
        ..old.clone()
    };

    let saved = std::thread::scope(|scope| {
        let writer = scope.spawn(move || {
            service_ref
                .save_settings_with(
                    None,
                    new_settings,
                    |d, before, after| {
                        let persisted = crate::config::save_settings(d, before, after)?;
                        entered_tx.send(()).unwrap();
                        release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                        Ok(persisted)
                    },
                    move |enabled| {
                        lock_or_recover(&applied_for_writer).push(enabled);
                    },
                )
                .unwrap()
        });

        entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();

        // Execute the exact commit guard of read_settings() with the pre-save snapshot.
        {
            let current_dir = lock_or_recover(&service_ref.data_dir);
            let mut current = lock_or_recover(&service_ref.settings);
            if *current_dir == dir_opt
                && service_ref.settings_epoch.load(Ordering::Relaxed) == start_epoch
                && service_ref.settings_write_seq.load(Ordering::Relaxed) == start_write_seq
            {
                *current = loaded_old.clone();
                service_ref.settings_epoch.fetch_add(1, Ordering::Relaxed);
            }
        }

        release_tx.send(()).unwrap();
        writer.join().unwrap()
    });

    assert_eq!(saved.theme_mode, "dark");
    assert!(saved.prevent_sleep);
    assert_eq!(service.get_settings().theme_mode, "dark");
    assert!(service.get_settings().prevent_sleep);
    assert_eq!(*lock_or_recover(&applied_sleep), vec![true]);
}
