use std::collections::{HashMap, VecDeque};
use std::future::{poll_fn, Future};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::task::Poll;

use futures_util::future::{AbortHandle as RpcAbortHandle, Abortable};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::runtime::{Handle, Runtime};
use tokio::sync::{
    oneshot, watch, Mutex as AsyncMutex, Notify, OwnedMutexGuard, OwnedSemaphorePermit, Semaphore,
};
use tokio::task::{AbortHandle, JoinHandle};

use crate::config::{
    apply_prevent_sleep, discover_language_server_binary_in, load_settings, profile_gemini_dir,
    save_settings, ClientSettings,
};
#[cfg(test)]
use crate::connect::ConnectClient;
use crate::connect::MAX_CONNECT_FRAME_BYTES;
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::server::{
    append_log, bounded_log_line, spawn_language_server_cancellable, RunningServer, ServerEvent,
    ServerStatus, MAX_LOG_BYTES,
};
mod events;
mod rpc;

pub use events::CoreEvent;
use events::{json_bytes, EventOwner, EventQueue, QueuedEvent, WakeupCallback};
use rpc::{RpcDestination, RpcRegistry};

const MAX_EVENT_QUEUE: usize = 1024;
const MAX_BATCH_EVENTS_BYTES: usize = 4 * 1024 * 1024;
const MAX_RPC_BYTES: usize = 32 * 1024 * 1024;
const RPC_RESULT_RESERVE: usize = 256;
const MAX_POOL_WORKERS: usize = 16;
const MAX_ACTIVE_STREAMS: usize = 32;
const MAX_OPEN_URLS: usize = 32;
const MAX_STREAM_EVENTS: usize =
    MAX_EVENT_QUEUE - MAX_PENDING_RPCS - MAX_ACTIVE_STREAMS - MAX_OPEN_URLS - MAX_POOL_WORKERS - 2;
const MAX_PENDING_RPCS: usize = 96;
const MAX_STREAM_EVENTS_PER_ID: usize = MAX_EVENT_QUEUE / 2;
// Let each subscription queue at least one full frame while reserving space for others.
const MAX_STREAM_BYTES_PER_ID: usize = MAX_CONNECT_FRAME_BYTES;
const MAX_STREAM_BYTES: usize = MAX_STREAM_BYTES_PER_ID * 2;

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct InitOptions {
    pub data_dir: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct StartServerOptions {
    pub binary_path: Option<String>,
    pub app_data_dir: Option<String>,
    pub profile_id: Option<String>,
    #[serde(default)]
    pub isolated: bool,
    #[serde(default)]
    pub disable_sidecars: bool,
}
#[derive(Default)]
struct ServerState {
    pool_profile: Option<String>,
    generation: u64,
    next_subscription: u64,
    subscriptions: HashMap<String, Subscription>,
    status: ServerStatus,
    starting: Option<PendingStart>,
    running: Option<RunningServer>,
    stop_monitor: Option<oneshot::Sender<()>>,
    process_lease: Option<OwnedMutexGuard<()>>,
    terminating: Option<watch::Receiver<bool>>,
}

struct Subscription {
    generation: u64,
    task: AbortHandle,
    close_slot: OwnedSemaphorePermit,
}

struct PendingStart {
    cancel: watch::Sender<bool>,
    done: watch::Receiver<bool>,
}
struct StartupCompletion {
    server: Arc<Mutex<ServerState>>,
    events: Arc<Mutex<EventQueue>>,
    generation: u64,
    _done: watch::Sender<bool>,
}

impl StartupCompletion {
    fn fail(&self, message: impl Into<String>) {
        let wakeup = {
            let mut current = lock_or_recover(&self.server);
            if current.generation != self.generation || current.status.state != "starting" {
                return;
            }
            current.starting = None;
            let status = ServerStatus {
                state: "error".to_owned(),
                binary_path: current.status.binary_path.clone(),
                last_error: Some(message.into()),
                ..ServerStatus::default()
            };
            current.set_status(&self.events, status)
        };
        EventQueue::notify_wakeup(&self.events, wakeup);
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
    fn owner(&self) -> EventOwner {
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

    fn advance_generation(
        &mut self,
        events: &Mutex<EventQueue>,
        rpcs: &Mutex<RpcRegistry>,
        generation: u64,
    ) {
        let owner = self.owner();
        lock_or_recover(rpcs).cancel_owner(&owner);
        self.generation = generation;
        self.abort_streams();
        lock_or_recover(events).discard_owner_events(&owner);
    }

    fn has_process(&self) -> bool {
        self.running.is_some()
            || self.starting.is_some()
            || self
                .terminating
                .as_ref()
                .is_some_and(|done| !*done.borrow() && done.has_changed().is_ok())
    }

    fn abort_streams(&mut self) {
        for (_, subscription) in self.subscriptions.drain() {
            subscription.task.abort();
        }
    }

    fn is_current_stream(&self, stream_id: &str, generation: u64) -> bool {
        self.subscriptions
            .get(stream_id)
            .is_some_and(|stream| stream.generation == generation)
    }

    fn stop_stream(&mut self, stream_id: &str, events: &Mutex<EventQueue>) {
        if let Some(subscription) = self.subscriptions.remove(stream_id) {
            subscription.task.abort();
        }
        lock_or_recover(events).discard_stream_events(Some(&self.owner()), Some(stream_id));
    }

    fn finish_stream(
        &mut self,
        stream_id: String,
        generation: u64,
        error: Option<String>,
        events: &Mutex<EventQueue>,
    ) -> Option<WakeupCallback> {
        if self.is_current_stream(&stream_id, generation) {
            if let Some(subscription) = self.subscriptions.remove(&stream_id) {
                let error = error.map(|error| {
                    if error.capacity() > MAX_LOG_BYTES {
                        bounded_log_line(&error).to_owned()
                    } else {
                        error
                    }
                });
                let mut item =
                    QueuedEvent::new(self.owner(), CoreEvent::StreamClosed { stream_id, error });
                item.stream_generation = Some(generation);
                item._slot = Some(subscription.close_slot);
                return lock_or_recover(events).insert(item).1;
            }
        }
        None
    }

    fn set_status(
        &mut self,
        events: &Mutex<EventQueue>,
        next: ServerStatus,
    ) -> Option<WakeupCallback> {
        crate::diag_log::log_line(
            if next.state == "error" {
                "ERROR"
            } else {
                "INFO"
            },
            if self.pool_profile.is_some() {
                "POOL"
            } else {
                "SERVER"
            },
            &format!(
                "profile={:?} state={} port={} pid={:?} err={:?}",
                self.pool_profile, next.state, next.port, next.pid, next.last_error
            ),
        );
        self.status = next.clone();
        lock_or_recover(events).push_owned(self.owner(), self.status_event(next))
    }

    fn status_event(&self, status: ServerStatus) -> CoreEvent {
        match &self.pool_profile {
            Some(profile_id) => CoreEvent::PoolWorkerStatus {
                profile_id: profile_id.clone(),
                status,
            },
            None => CoreEvent::ServerStatus { status },
        }
    }

    fn terminate_previous(&mut self, runtime: &Handle) -> Option<watch::Receiver<bool>> {
        drop(self.stop_monitor.take());
        if let Some(starting) = self.starting.take() {
            let _ = starting.cancel.send(true);
            self.terminating = Some(starting.done);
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
            self.terminating = Some(receiver);
        }
        self.terminating.clone()
    }
}
pub struct AgyService {
    rt: Runtime,
    data_dir: Mutex<Option<PathBuf>>,
    settings: Mutex<ClientSettings>,
    active_profile_id: Mutex<String>,
    server: Arc<Mutex<ServerState>>,
    pool: Mutex<HashMap<String, Arc<Mutex<ServerState>>>>,
    lifecycle: Mutex<HashMap<String, Weak<AsyncMutex<()>>>>,
    next_generation: Arc<AtomicU64>,
    logs: Arc<Mutex<VecDeque<String>>>,
    events: Arc<Mutex<EventQueue>>,
    has_pending: Arc<AtomicBool>,
    wakeup_cb: WakeupCallback,
    rpc_slots: Arc<Semaphore>,
    rpc_bytes: Arc<Semaphore>,
    rpcs: Arc<Mutex<RpcRegistry>>,
    stream_slots: Arc<Semaphore>,
}
impl AgyService {
    pub fn new() -> CoreResult<Self> {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(4)
            .thread_name("agy-core")
            .build()
            .map_err(|e| CoreError::Transport(format!("tokio runtime: {e}")))?;

        let settings = load_settings(None).unwrap_or_default();
        let active_profile_id = if settings.active_account_id.trim().is_empty() {
            "default".to_string()
        } else {
            settings.active_account_id.clone()
        };
        let events = EventQueue::default();
        Ok(Self {
            rt,
            data_dir: Mutex::new(None),
            settings: Mutex::new(settings),
            active_profile_id: Mutex::new(active_profile_id),
            server: Arc::new(Mutex::new(ServerState::default())),
            pool: Mutex::new(HashMap::new()),
            lifecycle: Mutex::new(HashMap::new()),
            next_generation: Arc::new(AtomicU64::new(1)),
            logs: Arc::new(Mutex::new(VecDeque::with_capacity(600))),
            has_pending: Arc::clone(&events.has_pending),
            wakeup_cb: Arc::clone(&events.wakeup_cb),
            events: Arc::new(Mutex::new(events)),
            rpc_slots: Arc::new(Semaphore::new(MAX_PENDING_RPCS)),
            rpc_bytes: Arc::new(Semaphore::new(MAX_RPC_BYTES)),
            rpcs: Arc::new(Mutex::new(RpcRegistry::default())),
            stream_slots: Arc::new(Semaphore::new(MAX_ACTIVE_STREAMS)),
        })
    }

    async fn push_stream_event_into(
        server: &Mutex<ServerState>,
        generation: u64,
        events: &Mutex<EventQueue>,
        stream_id: &str,
        payload: Value,
        stream_bytes: usize,
    ) -> CoreResult<()> {
        let capacity = Arc::clone(&lock_or_recover(events).stream_capacity);
        let event = CoreEvent::StreamMessage {
            stream_id: stream_id.to_string(),
            payload,
        };
        let owner = lock_or_recover(server).owner();
        let mut item = QueuedEvent::new(owner, event);
        item.stream_generation = Some(generation);
        item.stream_bytes = stream_bytes;
        item.event_bytes = item.event_bytes.max(stream_bytes);
        loop {
            // Register before checking capacity so a concurrent drain cannot be missed.
            let available = capacity.notified();
            let (pending, wakeup) = {
                let active = lock_or_recover(server);
                if !active.is_current_stream(stream_id, generation) {
                    return Err(CoreError::StartSuperseded);
                }
                lock_or_recover(events).push_stream(item)
            };
            let Some(pending) = pending else {
                EventQueue::notify_wakeup(events, wakeup);
                return Ok(());
            };
            item = pending;
            available.await;
        }
    }

    pub fn init(&self, opts: InitOptions) -> CoreResult<ClientSettings> {
        let dir = opts
            .data_dir
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
        let loaded = load_settings(dir.as_deref())?;
        let log_path = crate::diag_log::init_log_path(dir.as_deref());
        crate::diag_log::log_line(
            "INFO",
            "CORE",
            &format!(
                "init pid={} log={} active_account={} planner_mode={}",
                std::process::id(),
                log_path.display(),
                loaded.active_account_id,
                loaded.planner_mode
            ),
        );
        let mut data_dir = lock_or_recover(&self.data_dir);
        let mut settings = lock_or_recover(&self.settings);
        apply_prevent_sleep(loaded.prevent_sleep);
        *data_dir = dir;
        *settings = loaded.clone();
        Ok(loaded)
    }

    pub fn get_settings(&self) -> ClientSettings {
        lock_or_recover(&self.settings).clone()
    }

    pub fn read_settings(&self) -> CoreResult<ClientSettings> {
        let dir = lock_or_recover(&self.data_dir);
        let mut current = lock_or_recover(&self.settings);
        let loaded = load_settings(dir.as_deref())?;
        if current.prevent_sleep != loaded.prevent_sleep {
            apply_prevent_sleep(loaded.prevent_sleep);
        }
        *current = loaded.clone();
        Ok(loaded)
    }

    pub fn save_settings(
        &self,
        before: Option<ClientSettings>,
        next: ClientSettings,
    ) -> CoreResult<ClientSettings> {
        let dir = lock_or_recover(&self.data_dir);
        let mut current = lock_or_recover(&self.settings);
        let merged = save_settings(dir.as_deref(), before.as_ref().unwrap_or(&current), &next)?;
        apply_prevent_sleep(merged.prevent_sleep);
        *current = merged.clone();
        Ok(merged)
    }

    pub fn get_status(&self) -> ServerStatus {
        lock_or_recover(&self.server).status.clone()
    }

    pub fn get_logs(&self) -> Vec<String> {
        lock_or_recover(&self.logs).iter().cloned().collect()
    }

    pub fn discover_binary(&self) -> Option<String> {
        let settings = self.get_settings();
        discover_language_server_binary_in(
            settings.language_server_path.as_deref(),
            settings.managed_backends_dir.as_deref(),
        )
        .map(|p| p.to_string_lossy().to_string())
    }

    pub fn get_alpha_gate_status(&self) -> crate::alpha_patch::AlphaGateStatus {
        let settings = self.get_settings();
        let data_dir = lock_or_recover(&self.data_dir).clone();
        let binary = discover_language_server_binary_in(
            settings.language_server_path.as_deref(),
            settings.managed_backends_dir.as_deref(),
        );
        crate::alpha_patch::inspect_alpha_gate_status(binary.as_deref(), data_dir.as_deref())
    }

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
        let (status, terminating) = {
            let _lifecycle = lock_or_recover(&self.lifecycle);
            self.stop_state(&self.server)
        };
        if let Some(mut done) = terminating {
            let _ = self.rt.block_on(done.wait_for(|done| *done));
        }
        Ok(status)
    }

    pub fn stop_server_async(&self) -> ServerStatus {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        self.stop_state(&self.server).0
    }

    fn new_generation(&self) -> u64 {
        self.next_generation.fetch_add(1, Ordering::Relaxed)
    }

    fn stop_state(
        &self,
        server: &Mutex<ServerState>,
    ) -> (ServerStatus, Option<watch::Receiver<bool>>) {
        let status = ServerStatus::default();
        let mut server = lock_or_recover(server);
        if server.pool_profile.is_some()
            && server.status.state == "stopped"
            && server.starting.is_none()
            && server.running.is_none()
        {
            return (status, server.terminating.clone());
        }
        server.advance_generation(&self.events, &self.rpcs, self.new_generation());
        let wakeup = server.set_status(&self.events, status.clone());
        let terminating = server.terminate_previous(self.rt.handle());
        drop(server);
        EventQueue::notify_wakeup(&self.events, wakeup);
        (status, terminating)
    }

    pub fn start_server_async(&self, opts: StartServerOptions) {
        drop(self.queue_server_start(opts));
    }

    fn queue_server_start(&self, opts: StartServerOptions) -> JoinHandle<CoreResult<ServerStatus>> {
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

    fn profile_lock(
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

    fn queue_start(
        &self,
        server: Arc<Mutex<ServerState>>,
        profile_lock: Arc<AsyncMutex<()>>,
        profile_id: &str,
        opts: StartServerOptions,
    ) -> (ServerStatus, JoinHandle<CoreResult<ServerStatus>>) {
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
        let (terminating, is_primary, wakeup) = {
            let mut current = lock_or_recover(&server);
            current.advance_generation(&self.events, &self.rpcs, generation);
            let wakeup = current.set_status(&self.events, initial_status.clone());
            let terminating = current.terminate_previous(self.rt.handle());
            if binary.is_ok() {
                current.starting = Some(PendingStart { cancel, done });
            }
            (terminating, current.pool_profile.is_none(), wakeup)
        };
        EventQueue::notify_wakeup(&self.events, wakeup);
        let logs = Arc::clone(&self.logs);
        let events = Arc::clone(&self.events);
        let rpcs = Arc::clone(&self.rpcs);
        let next_generation = Arc::clone(&self.next_generation);
        let data_dir = lock_or_recover(&self.data_dir).clone();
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
            if let Some(mut done) = terminating {
                let _ = done.wait_for(|done| *done).await;
            }
            let binary_path = binary?;
            let lease = tokio::select! {
                biased;
                _ = cancelled.wait_for(|cancelled| *cancelled) => return Err(CoreError::StartSuperseded),
                lease = profile_lock.lock_owned() => lease,
            };
            {
                let current = lock_or_recover(&server);
                if current.generation != generation {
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
                    ServerEvent::StatusChanged(status) => current.status_event(status),
                    ServerEvent::OpenExternalUrl(url) if is_primary => CoreEvent::OpenExternalUrl { url },
                    ServerEvent::LogLine(line) if is_primary => {
                        append_log(&logs, &line);
                        CoreEvent::LogLine { line }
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
                data_dir,
                on_event,
                async {
                    let _ = cancelled.wait_for(|cancelled| *cancelled).await;
                },
            )
            .await;

            let mut running = match spawned {
                Ok(running) => running,
                Err(err) => {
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
                    let wakeup = current.set_status(&events, status.clone());
                    drop(current);
                    EventQueue::notify_wakeup(&events, wakeup);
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

    async fn monitor_server(
        server: Arc<Mutex<ServerState>>,
        events: Arc<Mutex<EventQueue>>,
        rpcs: Arc<Mutex<RpcRegistry>>,
        next_generation: Arc<AtomicU64>,
        generation: u64,
    ) {
        let (stop, stopped) = oneshot::channel();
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
        let error = tokio::select! {
            biased;
            _ = stopped => return,
            exit = exit => match exit {
                None => return,
                Some(Ok(exit)) => CoreError::ProcessExited(exit.to_string()),
                Some(Err(err)) => CoreError::Io(err),
            },
        };
        let wakeup = {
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
            current.advance_generation(
                &events,
                &rpcs,
                next_generation.fetch_add(1, Ordering::Relaxed),
            );
            current.terminate_previous(&Handle::current());
            current.set_status(&events, status)
        };
        EventQueue::notify_wakeup(&events, wakeup);
    }

    pub fn start_stream(
        &self,
        stream_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        crate::connect::check_rpc_body_size(body_json.len(), "stream")?;
        let _lifecycle = lock_or_recover(&self.lifecycle);
        self.start_stream_on(
            Arc::clone(&self.server),
            stream_id,
            service,
            method,
            body_json,
        )
    }

    fn start_stream_on(
        &self,
        server: Arc<Mutex<ServerState>>,
        stream_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        lock_or_recover(&self.rpcs).ensure_open()?;
        let mut current = lock_or_recover(&server);
        let client = current
            .running
            .as_ref()
            .map(|running| running.client.clone())
            .ok_or(CoreError::NotRunning)?;
        let body: Value = if body_json.trim().is_empty() {
            json!({})
        } else {
            serde_json::from_str(&body_json)?
        };

        // Invalidate queued messages and completion even if the old task already returned.
        current.stop_stream(&stream_id, &self.events);
        // Keep the reservation until the stream ends and its closure has been polled.
        let close_slot = Arc::clone(&self.stream_slots)
            .try_acquire_owned()
            .map_err(|_| {
                CoreError::Transport(
                    "too many active streams or undelivered stream closures".to_string(),
                )
            })?;
        current.next_subscription += 1;
        let generation = current.next_subscription;

        let events = Arc::clone(&self.events);
        let server = Arc::clone(&server);
        let id_clone = stream_id.clone();

        let handle = self.rt.spawn(async move {
            let events_for_msg = Arc::clone(&events);
            let server_for_msg = Arc::clone(&server);
            let id_for_msg = id_clone.clone();
            let res = client
                .call_server_stream_with_backpressure(
                    &service,
                    &method,
                    &body,
                    move |payload, stream_bytes| {
                        let events = Arc::clone(&events_for_msg);
                        let server = Arc::clone(&server_for_msg);
                        let stream_id = id_for_msg.clone();
                        async move {
                            Self::push_stream_event_into(
                                &server,
                                generation,
                                &events,
                                &stream_id,
                                payload,
                                stream_bytes,
                            )
                            .await
                        }
                    },
                )
                .await;

            let wakeup = lock_or_recover(&server).finish_stream(
                id_clone,
                generation,
                res.err().map(|e| e.to_string()),
                &events,
            );
            EventQueue::notify_wakeup(&events, wakeup);
        });

        current.subscriptions.insert(
            stream_id,
            Subscription {
                generation,
                task: handle.abort_handle(),
                close_slot,
            },
        );
        Ok(())
    }

    pub fn stop_stream(&self, stream_id: &str) {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        lock_or_recover(&self.server).stop_stream(stream_id, &self.events);
        let workers: Vec<Arc<Mutex<ServerState>>> =
            lock_or_recover(&self.pool).values().cloned().collect();
        for worker in workers {
            lock_or_recover(&worker).stop_stream(stream_id, &self.events);
        }
    }

    pub fn stop_all_streams(&self) {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let mut current = lock_or_recover(&self.server);
        current.abort_streams();
        let workers: Vec<Arc<Mutex<ServerState>>> =
            lock_or_recover(&self.pool).values().cloned().collect();
        for worker in workers {
            lock_or_recover(&worker).abort_streams();
        }
        lock_or_recover(&self.events).discard_stream_events(None, None);
    }

    fn resolve_server_for_profile(&self, profile_id: &str) -> Option<Arc<Mutex<ServerState>>> {
        let trimmed = profile_id.trim();
        if trimmed.is_empty() {
            return Some(Arc::clone(&self.server));
        }
        let active = *lock_or_recover(&self.active_profile_id) == trimmed;
        if active
            && matches!(
                lock_or_recover(&self.server).status.state.as_str(),
                "running" | "starting"
            )
        {
            return Some(Arc::clone(&self.server));
        }
        if let Some(worker) = lock_or_recover(&self.pool).get(trimmed) {
            if lock_or_recover(worker).status.state != "stopped" {
                return Some(Arc::clone(worker));
            }
        }
        active.then(|| Arc::clone(&self.server))
    }

    pub fn pool_statuses(&self) -> HashMap<String, ServerStatus> {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let mut out = HashMap::new();
        let active_id = lock_or_recover(&self.active_profile_id).clone();
        if !active_id.is_empty() {
            out.insert(active_id, self.get_status());
        }
        for (profile, worker) in lock_or_recover(&self.pool).iter() {
            let status = &lock_or_recover(worker).status;
            if status.state != "stopped" {
                out.insert(profile.clone(), status.clone());
            }
        }
        out
    }

    pub fn pool_start_worker_async(&self, opts: StartServerOptions) -> CoreResult<ServerStatus> {
        let profile_id = opts
            .profile_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| CoreError::InvalidInput("profileId is required".to_string()))?
            .to_owned();
        let mut lifecycle = lock_or_recover(&self.lifecycle);
        lock_or_recover(&self.rpcs).ensure_open()?;

        if *lock_or_recover(&self.active_profile_id) == profile_id {
            let primary = lock_or_recover(&self.server);
            if matches!(primary.status.state.as_str(), "running" | "starting") {
                let status = primary.status.clone();
                let wakeup = lock_or_recover(&self.events).push_owned(
                    primary.owner(),
                    CoreEvent::PoolWorkerStatus {
                        profile_id,
                        status: status.clone(),
                    },
                );
                drop(primary);
                EventQueue::notify_wakeup(&self.events, wakeup);
                return Ok(status);
            }
        }

        let worker = {
            let mut pool = lock_or_recover(&self.pool);
            if !pool.contains_key(&profile_id) && pool.len() >= MAX_POOL_WORKERS {
                pool.retain(|_, worker| {
                    let worker = lock_or_recover(worker);
                    if worker.has_process() {
                        return true;
                    }
                    lock_or_recover(&self.events).discard_owner_events(&worker.owner());
                    false
                });
                if pool.len() >= MAX_POOL_WORKERS {
                    return Err(CoreError::Transport(
                        "too many active pool workers".to_string(),
                    ));
                }
            }
            Arc::clone(pool.entry(profile_id.clone()).or_insert_with(|| {
                Arc::new(Mutex::new(ServerState {
                    pool_profile: Some(profile_id.clone()),
                    ..ServerState::default()
                }))
            }))
        };
        {
            let current = lock_or_recover(&worker);
            if matches!(current.status.state.as_str(), "running" | "starting") {
                let status = current.status.clone();
                let wakeup = lock_or_recover(&self.events)
                    .push_owned(current.owner(), current.status_event(status.clone()));
                drop(current);
                EventQueue::notify_wakeup(&self.events, wakeup);
                return Ok(status);
            }
        }
        let profile_lock = Self::profile_lock(&mut lifecycle, &profile_id);
        Ok(self.queue_start(worker, profile_lock, &profile_id, opts).0)
    }

    pub fn pool_stop_worker(&self, profile_id: &str) -> ServerStatus {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let pool = lock_or_recover(&self.pool);
        if let Some(worker) = pool.get(profile_id.trim()) {
            self.stop_state(worker).0
        } else {
            ServerStatus::default()
        }
    }

    pub fn pool_stop_all(&self) -> Vec<watch::Receiver<bool>> {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        self.stop_pool()
    }

    fn stop_pool(&self) -> Vec<watch::Receiver<bool>> {
        lock_or_recover(&self.pool)
            .values()
            .filter_map(|worker| self.stop_state(worker).1)
            .collect()
    }

    pub fn pool_rpc_async(
        &self,
        request_id: String,
        profile_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let target = self.resolve_server_for_profile(&profile_id);
        self.queue_rpc(
            target.as_deref(),
            RpcDestination::Event(request_id),
            service,
            method,
            body_json,
        )
    }

    pub fn pool_start_stream(
        &self,
        stream_id: String,
        profile_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        crate::connect::check_rpc_body_size(body_json.len(), "stream")?;
        let _lifecycle = lock_or_recover(&self.lifecycle);
        let target = self
            .resolve_server_for_profile(&profile_id)
            .ok_or(CoreError::NotRunning)?;
        self.start_stream_on(target, stream_id, service, method, body_json)
    }

    /// Non-blocking snapshot used by the native UI-freeze watchdog.
    /// Uses `try_lock` everywhere so a mutex deadlock is reported instead of hanging the watchdog.
    pub fn diagnostic_snapshot(&self) -> String {
        let mut out = String::new();
        match self.server.try_lock() {
            Ok(s) => {
                out.push_str(&format!(
                    "server: state={} port={} pid={:?} gen={} streams={} starting={} running={}\n",
                    s.status.state,
                    s.status.port,
                    s.status.pid,
                    s.generation,
                    s.subscriptions.len(),
                    s.starting.is_some(),
                    s.running.is_some(),
                ));
            }
            Err(_) => out.push_str("server: MUTEX_LOCKED\n"),
        }
        match self.pool.try_lock() {
            Ok(pool) => {
                out.push_str(&format!("pool_workers: {}\n", pool.len()));
            }
            Err(_) => out.push_str("pool_workers: MUTEX_LOCKED\n"),
        }
        match self.events.try_lock() {
            Ok(q) => {
                out.push_str(&format!(
                    "events: total={} logs={} stream_msgs={} stream_bytes={} rpc_permits_free={}/{}\n",
                    q.events.len(),
                    q.log_count,
                    q.streams.count,
                    q.streams.bytes,
                    self.rpc_slots.available_permits(),
                    MAX_PENDING_RPCS,
                ));
            }
            Err(_) => out.push_str("events: MUTEX_LOCKED\n"),
        }
        match self.logs.try_lock() {
            Ok(buf) => {
                let tail: Vec<&String> = buf.iter().rev().take(15).collect();
                if !tail.is_empty() {
                    out.push_str("last_ls_logs:\n");
                    for line in tail.into_iter().rev() {
                        out.push_str("  ");
                        out.push_str(line);
                        out.push('\n');
                    }
                }
            }
            Err(_) => out.push_str("logs: MUTEX_LOCKED\n"),
        }
        out
    }

    pub fn shutdown(&self) {
        self.set_event_wakeup(None);
        crate::diag_log::log_line("INFO", "CORE", "shutdown requested");
        crate::diag_log::stop_watchdog();
        apply_prevent_sleep(false);
        let waiters = {
            let _lifecycle = lock_or_recover(&self.lifecycle);
            {
                let mut rpcs = lock_or_recover(&self.rpcs);
                rpcs.shutting_down = true;
                for rpc in rpcs.pending.values() {
                    rpc.abort.abort();
                }
            }
            let mut waiters = self.stop_pool();
            waiters.extend(self.stop_state(&self.server).1);
            waiters
        };
        self.rt.block_on(async {
            for mut done in waiters {
                let _ = done.wait_for(|done| *done).await;
            }
        });
    }
}

#[cfg(test)]
mod tests;
