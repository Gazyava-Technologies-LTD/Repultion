use super::events::{EventNotice, EventOwner, EventQueue, QueuedEvent};
use super::rpc::RpcRegistry;
use super::{
    AgyService, CoreEvent, PendingStart, ProcessLease, ResolvedStartOptions, ServerState,
    StartServerOptions,
};
use crate::config::{
    acquire_profile_lease, apply_prevent_sleep, discover_language_server_binary_in,
    profile_gemini_dir, resolve_data_dir, DEFAULT_APP_DATA_DIR_NAME,
};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::server::{
    append_log, process_exited_error_from_lines, redact_server_secrets,
    spawn_language_server_cancellable, RunningServer, ServerEvent, ServerStatus,
};
use std::collections::HashMap;
use std::future::poll_fn;
use std::future::Future;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::task::Poll;
use std::time::Duration;
use tokio::runtime::Handle;
use tokio::sync::{oneshot, watch, Mutex as AsyncMutex};
use tokio::task::JoinHandle;

const PROFILE_BUSY_ERROR: &str = "Account is open in another Repultion window";
const TERMINATING_WAIT_TIMEOUT: Duration = Duration::from_secs(15);
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(5);

fn is_glog_level(line: &str, prefix: u8) -> bool {
    let bytes = line.as_bytes();
    bytes.len() >= 6
        && bytes[0] == prefix
        && bytes[1..5].iter().all(u8::is_ascii_digit)
        && bytes[5] == b' '
}

fn pool_log_level(line: &str) -> Option<&'static str> {
    let trimmed = line.trim_start();
    if is_glog_level(trimmed, b'I') {
        return None;
    }
    if is_glog_level(trimmed, b'E') || is_glog_level(trimmed, b'F') {
        return Some("ERROR");
    }
    if is_glog_level(trimmed, b'W') {
        return Some("WARN");
    }
    let upper = trimmed.to_ascii_uppercase();
    if upper.contains("FATAL")
        || upper.contains("PANIC:")
        || upper.contains("ERROR:")
        || upper.contains("[ERROR]")
        || upper.contains("LEVEL=ERROR")
        || upper.starts_with("ERROR ")
    {
        return Some("ERROR");
    }
    if upper.contains("WARNING:")
        || upper.contains("WARN:")
        || upper.contains("[WARN]")
        || upper.contains("[WARNING]")
        || upper.contains("LEVEL=WARN")
        || upper.starts_with("WARN ")
        || upper.starts_with("WARNING ")
    {
        return Some("WARN");
    }
    None
}

pub(super) struct StartupCompletion {
    pub(super) server: Arc<Mutex<ServerState>>,
    pub(super) events: Arc<Mutex<EventQueue>>,
    pub(super) generation: u64,
    pub(super) _done: watch::Sender<bool>,
}

impl StartupCompletion {
    fn fail(&self, message: impl Into<String>) {
        let update = {
            let mut current = lock_or_recover(&self.server);
            if current.generation != self.generation || current.status.state != "starting" {
                return;
            }
            current.starting = None;
            current.start_options = None;
            let status = ServerStatus {
                state: "error".to_owned(),
                binary_path: current.status.binary_path.clone(),
                last_error: Some(message.into()),
                ..ServerStatus::default()
            };
            current.set_status(&self.events, status)
        };
        update.finish(&self.events);
    }
}

impl Drop for StartupCompletion {
    fn drop(&mut self) {
        let message = if std::thread::panicking() {
            "language server startup task panicked"
        } else {
            "language server startup task ended before reporting its status"
        };
        self.fail(message);
    }
}

impl ServerState {
    pub(super) fn owner(&self) -> EventOwner {
        match &self.pool_profile {
            Some(profile_id) => EventOwner::Pool {
                profile_id: profile_id.clone(),
                generation: self.generation,
            },
            None => EventOwner::Primary {
                generation: self.generation,
            },
        }
    }

    pub(super) fn advance_generation(
        &mut self,
        events: &Mutex<EventQueue>,
        rpcs: &Mutex<RpcRegistry>,
        generation: u64,
    ) -> EventNotice {
        let owner = self.owner();
        lock_or_recover(rpcs).cancel_owner(&owner);
        self.generation = generation;
        let aborted = self.take_aborted_streams();
        let mut queue = lock_or_recover(events);
        queue.discard_owner_events(&owner);
        let new_owner = self.owner();
        let mut wakeup = EventNotice::none();
        for (stream_id, subscription) in aborted {
            let mut item = QueuedEvent::new(
                new_owner.clone(),
                CoreEvent::StreamClosed {
                    stream_id,
                    error: Some("server stopped".to_owned()),
                },
            );
            item.stream_generation = Some(subscription.generation);
            item._slot = Some(subscription.close_slot);
            let (_, next_wakeup) = queue.insert(item);
            wakeup = wakeup.merge(next_wakeup);
        }
        wakeup
    }

    pub(super) fn has_process(&self) -> bool {
        self.running.is_some()
            || self.starting.is_some()
            || self.terminating.iter().any(is_terminating_active)
    }

    fn prune_terminating(&mut self) {
        self.terminating.retain(is_terminating_active);
    }
}

struct StatusUpdate {
    wakeup: EventNotice,
    level: &'static str,
    tag: &'static str,
    message: String,
}

impl StatusUpdate {
    fn finish(self, events: &Mutex<EventQueue>) {
        crate::diag_log::log_line(self.level, self.tag, &self.message);
        EventQueue::notify_wakeup(events, self.wakeup);
    }
}

impl ServerState {
    fn set_status(
        &mut self,
        events: &Mutex<EventQueue>,
        next: ServerStatus,
    ) -> StatusUpdate {
        let level = if next.state == "error" {
            "ERROR"
        } else {
            "INFO"
        };
        let tag = if self.pool_profile.is_some() {
            "POOL"
        } else {
            "SERVER"
        };
        let profile = self.pool_profile.as_deref().map(|id| {
            if id.trim().is_empty() || id == "default" {
                "default"
            } else {
                "[REDACTED]"
            }
        });
        let message = format!(
            "profile={profile:?} state={} port={} pid={:?} err={:?}",
            next.state, next.port, next.pid, next.last_error
        );
        self.status = next.clone();
        let wakeup = lock_or_recover(events).push_owned(self.owner(), self.status_event(next));
        StatusUpdate {
            wakeup,
            level,
            tag,
            message,
        }
    }

    pub(super) fn status_event(&self, status: ServerStatus) -> CoreEvent {
        match &self.pool_profile {
            Some(profile_id) => CoreEvent::PoolWorkerStatus {
                profile_id: profile_id.clone(),
                status,
            },
            None => CoreEvent::ServerStatus { status },
        }
    }

    fn terminate_previous(&mut self, runtime: &Handle) -> Vec<watch::Receiver<bool>> {
        drop(self.stop_monitor.take());
        self.prune_terminating();
        if let Some(starting) = self.starting.take() {
            let _ = starting.cancel.send(true);
            if is_terminating_active(&starting.done) {
                self.terminating.push(starting.done);
            }
        }
        if let Some(mut running) = self.running.take() {
            let lease = self.process_lease.take();
            let (done, receiver) = watch::channel(false);
            runtime.spawn(async move {
                running.terminate().await;
                drop(running);
                drop(lease);
                let _ = done.send(true);
            });
            self.terminating.push(receiver);
        }
        self.terminating.clone()
    }
}

fn is_terminating_active(done: &watch::Receiver<bool>) -> bool {
    !*done.borrow() && done.has_changed().is_ok()
}

impl AgyService {
    fn resolve_profile_isolation(
        &self,
        profile_id: Option<&str>,
        isolated: bool,
    ) -> (Option<PathBuf>, bool) {
        if !isolated {
            return (None, false);
        }
        let pid = profile_id
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "default");
        let Some(profile_id) = pid else {
            return (None, false);
        };
        let base_override = lock_or_recover(&self.data_dir).clone();
        let dir = profile_gemini_dir(base_override.as_deref(), profile_id).join("home");
        (Some(dir), true)
    }

    pub fn start_server(&self, opts: StartServerOptions) -> CoreResult<ServerStatus> {
        let start = self.queue_server_start(opts);
        self.rt
            .block_on(start)
            .map_err(|err| CoreError::Transport(err.to_string()))?
    }

    pub fn stop_server(&self) -> CoreResult<ServerStatus> {
        self.voice_mode.stop(&self.events);
        let (status, terminating) = {
            let _lifecycle = lock_or_recover(&self.lifecycle);
            self.stop_state(&self.server)
        };
        if !terminating.is_empty() {
            self.rt.block_on(async {
                for mut done in terminating {
                    let _ = done.wait_for(|done| *done).await;
                }
            });
        }
        Ok(status)
    }

    pub fn stop_server_async(&self) -> ServerStatus {
        self.voice_mode.stop(&self.events);
        let _lifecycle = lock_or_recover(&self.lifecycle);
        self.stop_state(&self.server).0
    }

    pub(super) fn new_generation(&self) -> u64 {
        self.next_generation.fetch_add(1, Ordering::Relaxed)
    }

    pub(super) fn stop_state(
        &self,
        server: &Mutex<ServerState>,
    ) -> (ServerStatus, Vec<watch::Receiver<bool>>) {
        let status = ServerStatus::default();
        let mut server = lock_or_recover(server);
        if server.pool_profile.is_some()
            && server.status.state == "stopped"
            && server.starting.is_none()
            && server.running.is_none()
        {
            server.prune_terminating();
            return (status, server.terminating.clone());
        }
        server.start_options = None;
        let close_wakeup =
            server.advance_generation(&self.events, &self.rpcs, self.new_generation());
        let update = server.set_status(&self.events, status.clone());
        let terminating = server.terminate_previous(self.rt.handle());
        drop(server);
        crate::diag_log::log_line(update.level, update.tag, &update.message);
        EventQueue::notify_wakeup(&self.events, update.wakeup.merge(close_wakeup));
        (status, terminating)
    }

    pub fn start_server_async(&self, opts: StartServerOptions) {
        drop(self.queue_server_start(opts));
    }

    pub(super) fn queue_server_start(
        &self,
        opts: StartServerOptions,
    ) -> JoinHandle<CoreResult<ServerStatus>> {
        let profile_id = opts
            .profile_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("default")
            .to_owned();
        let mut lifecycle = lock_or_recover(&self.lifecycle);
        if let Err(error) = lock_or_recover(&self.rpcs).ensure_open() {
            return self.rt.spawn(async { Err(error) });
        }
        if let Some(worker) = lock_or_recover(&self.pool).get(&profile_id) {
            self.stop_state(worker);
        }
        *lock_or_recover(&self.active_profile_id) = profile_id.clone();
        let profile_lock = Self::profile_lock(&mut lifecycle, &profile_id);
        self.queue_start(Arc::clone(&self.server), profile_lock, &profile_id, opts)
            .1
    }

    pub(super) fn profile_lock(
        lifecycle: &mut HashMap<String, Weak<AsyncMutex<()>>>,
        profile_id: &str,
    ) -> Arc<AsyncMutex<()>> {
        lifecycle.retain(|_, lock| lock.strong_count() > 0);
        if let Some(lock) = lifecycle.get(profile_id).and_then(Weak::upgrade) {
            return lock;
        }
        let lock = Arc::new(AsyncMutex::new(()));
        lifecycle.insert(profile_id.to_owned(), Arc::downgrade(&lock));
        lock
    }

    pub(super) fn resolve_start_options(
        &self,
        opts: &StartServerOptions,
        profile_id: &str,
        is_primary: bool,
    ) -> (CoreResult<PathBuf>, Option<ResolvedStartOptions>) {
        let settings = self.get_settings();
        let binary = if let Some(path) = opts
            .binary_path
            .as_deref()
            .map(str::trim)
            .filter(|path| !path.is_empty())
        {
            let binary = PathBuf::from(path);
            binary
                .is_file()
                .then_some(binary)
                .ok_or_else(|| CoreError::BinaryNotFound(path.to_string()))
        } else {
            discover_language_server_binary_in(
                settings.language_server_path.as_deref(),
                settings.managed_backends_dir.as_deref(),
            )
            .ok_or_else(|| {
                CoreError::BinaryNotFound(settings.language_server_path.unwrap_or_else(|| {
                    "Antigravity language_server binary not found in default locations".to_string()
                }))
            })
        };
        let resolved = binary.as_ref().ok().map(|path| ResolvedStartOptions {
            binary_path: path.clone(),
            app_data_dir: opts
                .app_data_dir
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(DEFAULT_APP_DATA_DIR_NAME)
                .to_owned(),
            isolated: opts.isolated || (!is_primary && profile_id != "default"),
            disable_sidecars: opts.disable_sidecars,
        });
        (binary, resolved)
    }

    pub(super) fn queue_start(
        &self,
        server: Arc<Mutex<ServerState>>,
        profile_lock: Arc<AsyncMutex<()>>,
        profile_id: &str,
        opts: StartServerOptions,
    ) -> (ServerStatus, JoinHandle<CoreResult<ServerStatus>>) {
        let is_primary = lock_or_recover(&server).pool_profile.is_none();
        let (binary, resolved_opts) = self.resolve_start_options(&opts, profile_id, is_primary);
        self.queue_start_resolved(server, profile_lock, profile_id, opts, binary, resolved_opts)
    }

    pub(super) fn queue_start_resolved(
        &self,
        server: Arc<Mutex<ServerState>>,
        profile_lock: Arc<AsyncMutex<()>>,
        profile_id: &str,
        opts: StartServerOptions,
        binary: CoreResult<PathBuf>,
        resolved_opts: Option<ResolvedStartOptions>,
    ) -> (ServerStatus, JoinHandle<CoreResult<ServerStatus>>) {
        let settings = self.get_settings();
        let initial_status = match &binary {
            Ok(path) => ServerStatus {
                state: "starting".to_string(),
                binary_path: Some(path.to_string_lossy().to_string()),
                ..ServerStatus::default()
            },
            Err(err) => ServerStatus {
                state: "error".to_string(),
                last_error: Some(err.to_string()),
                ..ServerStatus::default()
            },
        };

        let (cancel, mut cancelled) = watch::channel(false);
        let (start_done, done) = watch::channel(false);
        let generation = self.new_generation();
        let (terminating, is_primary, close_wakeup, update) = {
            let mut current = lock_or_recover(&server);
            let close_wakeup = current.advance_generation(&self.events, &self.rpcs, generation);
            let update = current.set_status(&self.events, initial_status.clone());
            let terminating = current.terminate_previous(self.rt.handle());
            if binary.is_ok() {
                current.starting = Some(PendingStart { cancel, done });
                current.start_options = resolved_opts;
            } else {
                current.start_options = None;
            }
            (terminating, current.pool_profile.is_none(), close_wakeup, update)
        };
        crate::diag_log::log_line(update.level, update.tag, &update.message);
        EventQueue::notify_wakeup(&self.events, update.wakeup.merge(close_wakeup));
        let logs = Arc::clone(&self.logs);
        let events = Arc::clone(&self.events);
        let rpcs = Arc::clone(&self.rpcs);
        let next_generation = Arc::clone(&self.next_generation);
        let data_dir = lock_or_recover(&self.data_dir).clone();
        let resolved_data_dir = resolve_data_dir(data_dir.as_deref());
        let lease_data_dir = resolved_data_dir.clone();
        let lease_profile_id = profile_id.to_owned();
        let pool_log_profile = (!is_primary).then(|| profile_id.to_owned());
        let isolate = opts.isolated || (!is_primary && profile_id != "default");
        let (gemini_dir, force_file_storage) =
            self.resolve_profile_isolation(Some(profile_id), isolate);

        let startup = StartupCompletion {
            server: Arc::clone(&server),
            events: Arc::clone(&events),
            generation,
            _done: start_done,
        };
        let task = self.rt.spawn(async move {
            // Keep the pending start visible to Stop until process and pipe cleanup finishes.
            let startup = startup;
            if !terminating.is_empty() {
                let deadline = tokio::time::Instant::now() + TERMINATING_WAIT_TIMEOUT;
                for mut done in terminating {
                    let wait_result = tokio::select! {
                        biased;
                        _ = cancelled.wait_for(|cancelled| *cancelled) => {
                            return Err(CoreError::StartSuperseded);
                        }
                        result = tokio::time::timeout_at(
                            deadline,
                            done.wait_for(|done| *done),
                        ) => result,
                    };
                    if wait_result.is_err() {
                        let message = format!(
                            "timed out waiting for previous language server to terminate after {}s",
                            TERMINATING_WAIT_TIMEOUT.as_secs()
                        );
                        let tag = pool_log_profile
                            .as_deref()
                            .map(|id| format!("POOL[{id}]"))
                            .unwrap_or_else(|| "SERVER".to_string());
                        crate::diag_log::log_line("ERROR", &tag, &message);
                        startup.fail(message.clone());
                        return Err(CoreError::Transport(message));
                    }
                }
            }
            let binary_path = binary?;
            let in_process_lease = match tokio::select! {
                biased;
                _ = cancelled.wait_for(|cancelled| *cancelled) => return Err(CoreError::StartSuperseded),
                result = tokio::time::timeout(TERMINATING_WAIT_TIMEOUT, profile_lock.lock_owned()) => result,
            } {
                Ok(lease) => lease,
                Err(_) => {
                    let message = format!(
                        "timed out waiting for in-process profile lease after {}s",
                        TERMINATING_WAIT_TIMEOUT.as_secs()
                    );
                    let tag = pool_log_profile
                        .as_deref()
                        .map(|id| format!("POOL[{id}]"))
                        .unwrap_or_else(|| "SERVER".to_string());
                    crate::diag_log::log_line("ERROR", &tag, &message);
                    startup.fail(message.clone());
                    return Err(CoreError::Transport(message));
                }
            };
            {
                let current = lock_or_recover(&server);
                if current.generation != generation {
                    return Err(CoreError::StartSuperseded);
                }
            }
            let file_lease = match tokio::task::spawn_blocking(move || {
                acquire_profile_lease(&lease_data_dir, &lease_profile_id)
            })
            .await
            {
                Ok(Ok(Some(file))) => file,
                Ok(Ok(None)) => {
                    startup.fail(PROFILE_BUSY_ERROR);
                    return Err(CoreError::Transport(PROFILE_BUSY_ERROR.to_string()));
                }
                Ok(Err(err)) => {
                    startup.fail(err.to_string());
                    return Err(CoreError::Io(err));
                }
                Err(err) => {
                    let message = format!("failed to acquire profile lease: {err}");
                    startup.fail(message.clone());
                    return Err(CoreError::Transport(message));
                }
            };
            let lease = ProcessLease {
                file: file_lease,
                _in_process: in_process_lease,
            };
            {
                let current = lock_or_recover(&server);
                if current.generation != generation {
                    drop(lease);
                    return Err(CoreError::StartSuperseded);
                }
                if is_primary {
                    lock_or_recover(&logs).clear();
                }
            }

            let callback_events = Arc::clone(&events);
            let callback_server = Arc::downgrade(&server);
            let on_event = Arc::new(move |event| {
                let Some(server) = callback_server.upgrade() else { return };
                let current = lock_or_recover(&server);
                if current.generation != generation {
                    return;
                }
                let event = match event {
                    ServerEvent::OpenExternalUrl(url) if is_primary => CoreEvent::OpenExternalUrl { url },
                    ServerEvent::LogLine(line) => {
                        if is_primary {
                            append_log(&logs, &line);
                            CoreEvent::LogLine { line }
                        } else {
                            let profile = current.pool_profile.clone();
                            drop(current);
                            if let (Some(profile_id), Some(level)) =
                                (profile, pool_log_level(&line))
                            {
                                crate::diag_log::log_line(
                                    level,
                                    &format!("POOL[{profile_id}]"),
                                    &line,
                                );
                            }
                            return;
                        }
                    }
                    _ => return,
                };
                let wakeup = lock_or_recover(&callback_events).push_owned(current.owner(), event);
                drop(current);
                EventQueue::notify_wakeup(&callback_events, wakeup);
            });
            let spawned = spawn_language_server_cancellable(
                binary_path.clone(),
                opts.app_data_dir,
                gemini_dir,
                force_file_storage,
                opts.disable_sidecars,
                settings.kill_on_exit_job,
                settings.alpha_channel_override,
                Some(resolved_data_dir),
                on_event,
                async {
                    let _ = cancelled.wait_for(|cancelled| *cancelled).await;
                },
            )
            .await;

            let mut running = match spawned {
                Ok(running) => running,
                Err(err) => {
                    if !matches!(err, CoreError::StartSuperseded) {
                        if let Some(ref profile_id) = pool_log_profile {
                            crate::diag_log::log_line(
                                "ERROR",
                                &format!("POOL[{profile_id}]"),
                                &format!("startup failed: {err}"),
                            );
                        }
                    }
                    drop(lease);
                    startup.fail(err.to_string());
                    return Err(err);
                }
            };
            {
                let mut current = lock_or_recover(&server);
                // Pool entries with a pending start or process cannot be pruned.
                if current.generation == generation {
                    let status = ServerStatus {
                        state: "running".to_string(),
                        port: running.port,
                        pid: running.pid,
                        binary_path: Some(running.binary_path.to_string_lossy().to_string()),
                        base_url: Some(running.client.base_url().to_string()),
                        last_error: None,
                    };
                    current.starting = None;
                    current.running = Some(running);
                    current.process_lease = Some(lease);
                    let update = current.set_status(&events, status.clone());
                    drop(current);
                    update.finish(&events);
                    tokio::spawn(Self::monitor_server(
                        Arc::clone(&server),
                        Arc::clone(&events),
                        rpcs,
                        next_generation,
                        generation,
                    ));
                    return Ok(status);
                }
            }
            running.terminate().await;
            drop(running);
            drop(lease);
            Err(CoreError::StartSuperseded)
        });
        (initial_status, task)
    }

    pub(super) async fn monitor_server(
        server: Arc<Mutex<ServerState>>,
        events: Arc<Mutex<EventQueue>>,
        rpcs: Arc<Mutex<RpcRegistry>>,
        next_generation: Arc<AtomicU64>,
        generation: u64,
    ) {
        let (stop, mut stopped) = oneshot::channel();
        {
            let mut current = lock_or_recover(&server);
            if current.generation != generation || current.running.is_none() {
                return;
            }
            current.stop_monitor = Some(stop);
        }
        let exit = poll_fn(|cx| {
            let mut current = lock_or_recover(&server);
            if current.generation != generation {
                return Poll::Ready(None);
            }
            let Some(running) = current.running.as_mut() else {
                return Poll::Ready(None);
            };
            // Tokio stores the wait registration on Child. The state lock only spans one poll.
            let wait = std::pin::pin!(running.child.wait());
            wait.poll(cx).map(Some)
        });
        let (exit_result, readers) = tokio::select! {
            biased;
            _ = &mut stopped => return,
            exit = exit => match exit {
                None => return,
                Some(exit) => {
                    let readers = {
                        let mut current = lock_or_recover(&server);
                        if current.generation != generation {
                            return;
                        }
                        current.running.as_mut().map(RunningServer::take_readers)
                    };
                    (exit, readers)
                }
            },
        };
        if let Some(mut readers) = readers {
            tokio::select! {
                biased;
                _ = &mut stopped => return,
                () = readers.drain() => {}
            }
        }
        let (pool_log, error) = {
            let current = lock_or_recover(&server);
            if current.generation != generation {
                return;
            }
            let tail_lines = match current.running.as_ref() {
                Some(running) => lock_or_recover(&running.stderr_tail)
                    .iter()
                    .map(|line| redact_server_secrets(line, &running.csrf_token))
                    .collect::<Vec<_>>(),
                None => Vec::new(),
            };
            let (error, log_header) = match exit_result {
                Ok(exit) => {
                    let exit_str = exit.to_string();
                    let header = format!("language server exited unexpectedly: {exit_str}");
                    (process_exited_error_from_lines(exit_str, &tail_lines), header)
                }
                Err(err) => {
                    let header = err.to_string();
                    (CoreError::Io(err), header)
                }
            };
            let pool_log = current.pool_profile.clone().map(|profile_id| {
                let tail_body = if tail_lines.is_empty() {
                    "<empty>".to_string()
                } else {
                    tail_lines.join("\n")
                };
                (profile_id, format!("{log_header}\n{tail_body}"))
            });
            (pool_log, error)
        };
        if let Some((profile_id, message)) = pool_log {
            crate::diag_log::log_line("ERROR", &format!("POOL[{profile_id}]"), &message);
        }
        let (close_wakeup, update) = {
            let mut current = lock_or_recover(&server);
            if current.generation != generation {
                return;
            }
            let status = ServerStatus {
                state: "error".to_string(),
                binary_path: current.status.binary_path.clone(),
                last_error: Some(error.to_string()),
                ..ServerStatus::default()
            };
            current.start_options = None;
            let close_wakeup = current.advance_generation(
                &events,
                &rpcs,
                next_generation.fetch_add(1, Ordering::Relaxed),
            );
            current.terminate_previous(&Handle::current());
            let update = current.set_status(&events, status);
            (close_wakeup, update)
        };
        crate::diag_log::log_line(update.level, update.tag, &update.message);
        EventQueue::notify_wakeup(&events, update.wakeup.merge(close_wakeup));
    }

    pub fn shutdown(&self) {
        self.set_event_wakeup(None);
        self.voice.shutdown();
        self.voice_mode.shutdown();
        self.ssh_remotes.disconnect_all();
        crate::diag_log::log_line("INFO", "CORE", "shutdown requested");
        crate::diag_log::stop_watchdog();
        apply_prevent_sleep(false);
        let waiters = {
            let _lifecycle = lock_or_recover(&self.lifecycle);
            lock_or_recover(&self.rpcs).shut_down();
            let mut waiters = self.stop_pool();
            waiters.extend(self.stop_state(&self.server).1);
            waiters
        };
        let timed_out = self
            .rt
            .block_on(async {
                tokio::time::timeout(SHUTDOWN_TIMEOUT, async {
                    for mut done in waiters {
                        let _ = done.wait_for(|done| *done).await;
                    }
                })
                .await
            })
            .is_err();
        if timed_out {
            crate::diag_log::log_line(
                "WARN",
                "CORE",
                &format!(
                    "shutdown timed out waiting for processes to stop after {}s",
                    SHUTDOWN_TIMEOUT.as_secs()
                ),
            );
        }
        crate::diag_log::flush();
    }
}
