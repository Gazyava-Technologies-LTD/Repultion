mod events;
mod lifecycle;
mod rpc;
mod streams;
mod workers;

use std::time::Duration;

use super::events::{json_bytes, EventOwner, EventQueue, QueuedEvent};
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
use serde_json::{json, Value};
use std::collections::VecDeque;
#[cfg(unix)]
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::{watch, OwnedSemaphorePermit, Semaphore};

const TEST_OWNER: EventOwner = EventOwner::Primary { generation: 0 };

impl EventQueue {
    fn push(&mut self, event: CoreEvent) -> Option<CoreEvent> {
        if let CoreEvent::StreamMessage { payload, .. } = &event {
            let bytes = json_bytes(payload);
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
        payload,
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
    until_within(Duration::from_secs(2), observe)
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
                .save_settings_with(None, updated_for_writer, |d, before, after| {
                    entered_tx.send(()).unwrap();
                    release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                    crate::config::save_settings(d, before, after)
                })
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
