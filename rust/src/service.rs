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

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum CoreEvent {
    ServerStatus {
        status: ServerStatus,
    },
    PoolWorkerStatus {
        profile_id: String,
        status: ServerStatus,
    },
    StreamMessage {
        stream_id: String,
        payload: Value,
    },
    StreamClosed {
        stream_id: String,
        error: Option<String>,
    },
    OpenExternalUrl {
        url: String,
    },
    LogLine {
        line: String,
    },
    RpcResult {
        request_id: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
}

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
struct StreamBacklog {
    count: usize,
    bytes: usize,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
enum EventOwner {
    Primary { generation: u64 },
    Pool { profile_id: String, generation: u64 },
    Global,
}

fn json_bytes(value: &impl Serialize) -> usize {
    #[derive(Default)]
    struct Counter(usize);

    impl std::io::Write for Counter {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0 = self.0.saturating_add(buf.len());
            Ok(buf.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    let mut counter = Counter::default();
    serde_json::to_writer(&mut counter, value).map_or(usize::MAX, |()| counter.0)
}

struct QueuedEvent {
    owner: EventOwner,
    event: CoreEvent,
    event_bytes: usize,
    stream_generation: Option<u64>,
    stream_bytes: usize,
    _slot: Option<OwnedSemaphorePermit>,
    _rpc_bytes: Option<OwnedSemaphorePermit>,
}

impl QueuedEvent {
    fn new(owner: EventOwner, event: CoreEvent) -> Self {
        Self {
            event_bytes: json_bytes(&event),
            owner,
            event,
            stream_generation: None,
            stream_bytes: 0,
            _slot: None,
            _rpc_bytes: None,
        }
    }
}

type WakeupCallback = Arc<RwLock<Option<extern "C" fn()>>>;

struct EventQueue {
    events: VecDeque<QueuedEvent>,
    log_count: usize,
    url_count: usize,
    streams: StreamBacklog,
    stream_backlogs: HashMap<(EventOwner, String), StreamBacklog>,
    stream_capacity: Arc<Notify>,
    has_pending: Arc<AtomicBool>,
    wakeup_cb: WakeupCallback,
    wakeup_armed: bool,
    wakeup_due: bool,
}

impl Default for EventQueue {
    fn default() -> Self {
        Self {
            events: VecDeque::new(),
            log_count: 0,
            url_count: 0,
            streams: StreamBacklog::default(),
            stream_backlogs: HashMap::new(),
            stream_capacity: Arc::new(Notify::new()),
            has_pending: Arc::new(AtomicBool::new(false)),
            wakeup_cb: Arc::new(RwLock::new(None)),
            wakeup_armed: true,
            wakeup_due: false,
        }
    }
}

impl EventQueue {
    fn push_owned(&mut self, owner: EventOwner, mut event: CoreEvent) -> Option<WakeupCallback> {
        match &mut event {
            CoreEvent::LogLine { line } if line.capacity() > MAX_LOG_BYTES => {
                *line = bounded_log_line(line).to_owned();
            }
            CoreEvent::OpenExternalUrl { .. } if self.url_count == MAX_OPEN_URLS => {
                if let Some(index) = self
                    .events
                    .iter()
                    .position(|item| matches!(item.event, CoreEvent::OpenExternalUrl { .. }))
                {
                    self.remove(index);
                }
            }
            _ => {}
        }
        let status_index = match &event {
            CoreEvent::ServerStatus { .. } => self.events.iter().position(|item| {
                item.owner == owner && matches!(item.event, CoreEvent::ServerStatus { .. })
            }),
            CoreEvent::PoolWorkerStatus { profile_id, .. } => self.events.iter().position(|item| {
                matches!(&item.event, CoreEvent::PoolWorkerStatus { profile_id: id, .. } if id == profile_id)
            }),
            _ => None,
        };
        let item = QueuedEvent::new(owner, event);
        if let Some(index) = status_index {
            self.events[index] = item;
            self.request_wakeup()
        } else {
            self.insert(item).1
        }
    }

    fn request_wakeup(&mut self) -> Option<WakeupCallback> {
        if self.events.is_empty() || !self.wakeup_armed {
            return None;
        }
        self.wakeup_armed = false;
        self.wakeup_due = true;
        Some(Arc::clone(&self.wakeup_cb))
    }

    fn notify_wakeup(events: &Mutex<Self>, wakeup: Option<WakeupCallback>) {
        let Some(wakeup) = wakeup else { return };
        let callback = wakeup.read().unwrap_or_else(|err| err.into_inner());
        if let Some(cb) = *callback {
            // Claim any pending wakeup once, even if a producer races with registration.
            let due = std::mem::take(&mut lock_or_recover(events).wakeup_due);
            if due {
                cb();
            }
        }
    }

    fn rearm_if_empty(&mut self) {
        if self.events.is_empty() {
            self.has_pending.store(false, Ordering::Release);
            self.wakeup_armed = true;
            self.wakeup_due = false;
        }
    }

    fn push_stream(&mut self, item: QueuedEvent) -> (Option<QueuedEvent>, Option<WakeupCallback>) {
        let CoreEvent::StreamMessage { stream_id, .. } = &item.event else {
            return (Some(item), None);
        };
        let bytes = item.stream_bytes;
        if self.streams.count >= MAX_STREAM_EVENTS
            || self.streams.bytes + bytes > MAX_STREAM_BYTES
            || bytes > MAX_STREAM_BYTES_PER_ID
        {
            return (Some(item), None);
        }
        let key = (item.owner.clone(), stream_id.clone());
        if self.stream_backlogs.get(&key).is_some_and(|backlog| {
            backlog.count >= MAX_STREAM_EVENTS_PER_ID
                || backlog.bytes + bytes > MAX_STREAM_BYTES_PER_ID
        }) {
            return (Some(item), None);
        }
        self.insert(item)
    }

    fn insert(&mut self, item: QueuedEvent) -> (Option<QueuedEvent>, Option<WakeupCallback>) {
        if self.events.len() == MAX_EVENT_QUEUE {
            // Stream messages leave room for statuses and for the reserved completion slots.
            if let Some(index) = self
                .events
                .iter()
                .position(|item| matches!(item.event, CoreEvent::LogLine { .. }))
            {
                self.remove(index);
            } else {
                return (Some(item), None);
            }
        }
        match &item.event {
            CoreEvent::LogLine { .. } => self.log_count += 1,
            CoreEvent::OpenExternalUrl { .. } => self.url_count += 1,
            CoreEvent::StreamMessage { stream_id, .. } => {
                let backlog = self
                    .stream_backlogs
                    .entry((item.owner.clone(), stream_id.clone()))
                    .or_default();
                backlog.count += 1;
                backlog.bytes += item.stream_bytes;
                self.streams.count += 1;
                self.streams.bytes += item.stream_bytes;
            }
            _ => {}
        }
        let was_empty = self.events.is_empty();
        self.events.push_back(item);
        if was_empty {
            self.has_pending.store(true, Ordering::Release);
        }
        (None, self.request_wakeup())
    }

    fn remove(&mut self, index: usize) -> Option<QueuedEvent> {
        let item = self.events.remove(index)?;
        match &item.event {
            CoreEvent::LogLine { .. } => self.log_count -= 1,
            CoreEvent::OpenExternalUrl { .. } => self.url_count -= 1,
            CoreEvent::StreamMessage { stream_id, .. } => {
                self.streams.count -= 1;
                self.streams.bytes -= item.stream_bytes;
                let key = (item.owner.clone(), stream_id.clone());
                if let Some(backlog) = self.stream_backlogs.get_mut(&key) {
                    backlog.count -= 1;
                    backlog.bytes -= item.stream_bytes;
                    if backlog.count == 0 {
                        self.stream_backlogs.remove(&key);
                    }
                }
            }
            _ => {}
        }
        Some(item)
    }

    fn discard_where(&mut self, should_discard: impl Fn(&QueuedEvent) -> bool) {
        for index in (0..self.events.len()).rev() {
            if should_discard(&self.events[index]) {
                self.remove(index);
            }
        }
        self.rearm_if_empty();
        self.stream_capacity.notify_waiters();
    }

    fn discard_stream_events(&mut self, owner: Option<&EventOwner>, stream_id: Option<&str>) {
        self.discard_where(|item| {
            item.stream_generation.is_some()
                && owner.is_none_or(|owner| owner == &item.owner)
                && match &item.event {
                    CoreEvent::StreamMessage { stream_id: id, .. }
                    | CoreEvent::StreamClosed { stream_id: id, .. } => {
                        stream_id.is_none_or(|stream_id| stream_id == id)
                    }
                    _ => false,
                }
        });
    }

    fn discard_owner_events(&mut self, owner: &EventOwner) {
        // Completed RPC results still resolve their callers after a server change.
        self.discard_where(|item| {
            &item.owner == owner && !matches!(item.event, CoreEvent::RpcResult { .. })
        });
    }

    fn drain_batch(&mut self) -> Vec<CoreEvent> {
        let mut bytes = 2;
        let mut batch = Vec::new();
        while batch.len() < 256 {
            let Some(item) = self.events.front() else {
                break;
            };
            bytes = item
                .event_bytes
                .saturating_add(bytes + usize::from(!batch.is_empty()));
            if !batch.is_empty() && bytes > MAX_BATCH_EVENTS_BYTES {
                break;
            }
            if let Some(item) = self.remove(0) {
                batch.push(item.event);
            }
            if bytes >= MAX_BATCH_EVENTS_BYTES {
                break;
            }
        }
        if !batch.is_empty() {
            self.stream_capacity.notify_waiters();
        }
        self.rearm_if_empty();
        if self.events.is_empty() && self.events.capacity() > 512 {
            self.events.shrink_to(256);
        }
        batch
    }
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

#[derive(Clone, Eq, Hash, PartialEq)]
enum RpcKey {
    Request(String),
    Unary(u64),
}

enum RpcDestination {
    Event(String),
    Unary(oneshot::Sender<CoreResult<Value>>),
}

struct PendingRpc {
    owner: EventOwner,
    abort: RpcAbortHandle,
    task: tokio::task::Id,
}

#[derive(Default)]
struct RpcRegistry {
    pending: HashMap<RpcKey, PendingRpc>,
    shutting_down: bool,
}

impl RpcRegistry {
    fn cancel_owner(&self, owner: &EventOwner) {
        for rpc in self.pending.values().filter(|rpc| &rpc.owner == owner) {
            rpc.abort.abort();
        }
    }

    fn ensure_open(&self) -> CoreResult<()> {
        if self.shutting_down {
            return Err(CoreError::Transport("service is shutting down".to_string()));
        }
        Ok(())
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

    pub fn rpc_unary(&self, service: &str, method: &str, body_json: &str) -> CoreResult<Value> {
        let (send, receive) = oneshot::channel();
        self.queue_rpc(
            Some(&self.server),
            RpcDestination::Unary(send),
            service.to_owned(),
            method.to_owned(),
            body_json.to_owned(),
        )?;
        self.rt
            .block_on(receive)
            .map_err(|error| CoreError::Transport(error.to_string()))?
    }

    pub fn rpc_async(
        &self,
        request_id: String,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        self.queue_rpc(
            Some(&self.server),
            RpcDestination::Event(request_id),
            service,
            method,
            body_json,
        )
    }

    pub fn cancel_rpc(&self, request_id: &str) -> bool {
        let mut rpcs = lock_or_recover(&self.rpcs);
        if let Some(rpc) = rpcs.pending.remove(&RpcKey::Request(request_id.to_owned())) {
            rpc.abort.abort();
            true
        } else {
            false
        }
    }

    fn reserve_rpc_bytes(
        budget: &Arc<Semaphore>,
        bytes: usize,
    ) -> CoreResult<OwnedSemaphorePermit> {
        let exhausted = || CoreError::Transport("global RPC byte budget exceeded".to_string());
        let bytes = u32::try_from(bytes).map_err(|_| exhausted())?;
        Arc::clone(budget)
            .try_acquire_many_owned(bytes)
            .map_err(|_| exhausted())
    }

    fn queue_rpc(
        &self,
        server: Option<&Mutex<ServerState>>,
        destination: RpcDestination,
        service: String,
        method: String,
        body_json: String,
    ) -> CoreResult<()> {
        crate::connect::check_rpc_body_size(body_json.len(), "request")?;
        let current = server.map(lock_or_recover);
        let mut rpcs = lock_or_recover(&self.rpcs);
        rpcs.ensure_open()?;
        let (key, result_reserve) = match &destination {
            RpcDestination::Event(id) => (
                RpcKey::Request(id.clone()),
                RPC_RESULT_RESERVE.saturating_add(json_bytes(id)),
            ),
            RpcDestination::Unary(_) => (RpcKey::Unary(self.new_generation()), RPC_RESULT_RESERVE),
        };
        if rpcs.pending.contains_key(&key) {
            return Err(CoreError::InvalidInput(
                "RPC requestId is already in flight".to_string(),
            ));
        }
        let slot = Arc::clone(&self.rpc_slots)
            .try_acquire_owned()
            .map_err(|_| {
                CoreError::Transport(
                    "too many pending RPCs; try again after polling events".to_string(),
                )
            })?;
        let mut bytes = Self::reserve_rpc_bytes(&self.rpc_bytes, result_reserve)?;
        let owner = current
            .as_ref()
            .map_or(EventOwner::Global, |state| state.owner());
        let client = current
            .as_ref()
            .and_then(|state| state.running.as_ref())
            .map(|running| running.client.clone());
        let Some(client) = client else {
            let wakeup = Self::finish_rpc(
                &self.events,
                &self.rpc_bytes,
                owner,
                destination,
                Err(CoreError::NotRunning),
                slot,
                bytes,
            );
            drop(rpcs);
            drop(current);
            EventQueue::notify_wakeup(&self.events, wakeup);
            return Ok(());
        };

        let request_bytes = Self::reserve_rpc_bytes(
            &self.rpc_bytes,
            body_json
                .len()
                .saturating_add(service.len())
                .saturating_add(method.len()),
        )?;
        let budget = Arc::clone(&self.rpc_bytes);
        let events = Arc::clone(&self.events);
        let registry = Arc::clone(&self.rpcs);
        let task_key = key.clone();
        let task_owner = owner.clone();
        let (abort, registration) = RpcAbortHandle::new_pair();
        let handle = self.rt.spawn(async move {
            let reply = Abortable::new(
                async {
                    let mut request_bytes = request_bytes;
                    let body: Value = if body_json.trim().is_empty() {
                        json!({})
                    } else {
                        serde_json::from_str::<Value>(&body_json).map_err(|error| {
                            CoreError::InvalidInput(format!("invalid json body: {error}"))
                        })?
                    };
                    let input_bytes = body_json.len();
                    drop(body_json);
                    let payload_bytes = json_bytes(&body);
                    crate::connect::check_rpc_body_size(payload_bytes, &method)?;
                    if payload_bytes > input_bytes {
                        request_bytes.merge(Self::reserve_rpc_bytes(
                            &budget,
                            payload_bytes - input_bytes,
                        )?);
                    }
                    let payload = serde_json::to_vec(&body)?;
                    drop(body);
                    client
                        .call_unary_json(&service, &method, payload, |len| {
                            bytes.merge(Self::reserve_rpc_bytes(&budget, len)?);
                            Ok(())
                        })
                        .await
                },
                registration,
            )
            .await;

            let mut rpcs = lock_or_recover(&registry);
            let Some(pending) = rpcs.pending.get(&task_key) else {
                return;
            };
            if pending.task != tokio::task::id() {
                return;
            }
            let result = if pending.abort.is_aborted() {
                Err(CoreError::Transport(
                    "RPC cancelled because the server stopped".to_string(),
                ))
            } else {
                reply.unwrap_or_else(|_| Err(CoreError::Transport("RPC cancelled".to_string())))
            };
            rpcs.pending.remove(&task_key);
            let wakeup = Self::finish_rpc(
                &events,
                &budget,
                task_owner,
                destination,
                result,
                slot,
                bytes,
            );
            drop(rpcs);
            EventQueue::notify_wakeup(&events, wakeup);
        });
        rpcs.pending.insert(
            key,
            PendingRpc {
                owner,
                abort,
                task: handle.id(),
            },
        );
        Ok(())
    }

    fn finish_rpc(
        events: &Mutex<EventQueue>,
        budget: &Arc<Semaphore>,
        owner: EventOwner,
        destination: RpcDestination,
        result: CoreResult<Value>,
        slot: OwnedSemaphorePermit,
        mut bytes: OwnedSemaphorePermit,
    ) -> Option<WakeupCallback> {
        let request_id = match destination {
            RpcDestination::Event(request_id) => request_id,
            RpcDestination::Unary(sender) => {
                let _ = sender.send(result);
                return None;
            }
        };
        let event = match result {
            Ok(data) => CoreEvent::RpcResult {
                request_id,
                ok: true,
                data: Some(data),
                error: None,
            },
            Err(error) => CoreEvent::RpcResult {
                request_id,
                ok: false,
                data: None,
                error: Some(error.to_string()),
            },
        };
        let mut item = QueuedEvent::new(owner, event);
        let extra = item.event_bytes.saturating_sub(bytes.num_permits());
        if extra != 0 {
            match Self::reserve_rpc_bytes(budget, extra) {
                Ok(extra) => bytes.merge(extra),
                Err(error) => {
                    if let CoreEvent::RpcResult {
                        ok,
                        data,
                        error: event_error,
                        ..
                    } = &mut item.event
                    {
                        *ok = false;
                        *data = None;
                        *event_error = Some(error.to_string());
                    }
                    item.event_bytes = json_bytes(&item.event);
                }
            }
        }
        let Some(reservation) = bytes.split(item.event_bytes) else {
            tracing::error!("RPC result exceeds its byte reservation");
            return None;
        };
        item._slot = Some(slot);
        item._rpc_bytes = Some(reservation);
        lock_or_recover(events).insert(item).1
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

    pub fn poll_events(&self) -> Vec<CoreEvent> {
        lock_or_recover(&self.events).drain_batch()
    }

    pub fn has_pending_events(&self) -> bool {
        self.has_pending.load(Ordering::Acquire)
    }

    pub fn set_event_wakeup(&self, cb: Option<extern "C" fn()>) {
        let wakeup = {
            let mut callback = self
                .wakeup_cb
                .write()
                .unwrap_or_else(|err| err.into_inner());
            *callback = cb;
            if cb.is_none() {
                return;
            }
            let mut queue = lock_or_recover(&self.events);
            // A new listener must see pending events even if the old one was already notified.
            queue.wakeup_armed = true;
            queue.request_wakeup()
        };
        EventQueue::notify_wakeup(&self.events, wakeup);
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
mod tests {
    use std::time::Duration;

    use super::*;

    #[test]
    fn pending_events_wake_once_per_burst_and_rearm_after_emptying() {
        static WAKEUPS: AtomicU64 = AtomicU64::new(0);
        extern "C" fn wakeup() {
            WAKEUPS.fetch_add(1, Ordering::Relaxed);
        }

        let service = AgyService::new().unwrap();
        let push_log = || {
            let wakeup = lock_or_recover(&service.events).push_owned(
                TEST_OWNER,
                CoreEvent::LogLine {
                    line: "test".into(),
                },
            );
            EventQueue::notify_wakeup(&service.events, wakeup);
        };

        assert!(!service.has_pending_events());
        service.set_event_wakeup(Some(wakeup));
        for _ in 0..257 {
            push_log();
        }
        assert!(service.has_pending_events());
        assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
        assert_eq!(service.poll_events().len(), 256);
        push_log();
        assert!(service.has_pending_events());
        assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
        assert_eq!(service.poll_events().len(), 2);
        assert!(!service.has_pending_events());

        push_log();
        assert_eq!(WAKEUPS.load(Ordering::Relaxed), 2);
        lock_or_recover(&service.events).discard_owner_events(&TEST_OWNER);
        assert!(!service.has_pending_events());
        push_log();
        assert_eq!(WAKEUPS.load(Ordering::Relaxed), 3);
    }

    #[test]
    fn registration_wakes_pending_events_and_unregistration_stops_callbacks() {
        static WAKEUPS: AtomicU64 = AtomicU64::new(0);
        extern "C" fn wakeup() {
            WAKEUPS.fetch_add(1, Ordering::Relaxed);
        }

        let service = AgyService::new().unwrap();
        service.stop_server_async();
        assert!(service.has_pending_events());
        service.set_event_wakeup(Some(wakeup));
        assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
        service.set_event_wakeup(None);
        service.poll_events();
        service.stop_server_async();
        assert!(service.has_pending_events());
        assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn wakeup_holds_the_callback_read_lock_without_holding_queue_or_server_locks() {
        use std::sync::mpsc::{channel, Receiver, Sender};

        static HANDSHAKE: Mutex<Option<(Sender<()>, Receiver<()>)>> = Mutex::new(None);
        extern "C" fn wakeup() {
            let handshake = lock_or_recover(&HANDSHAKE).take();
            if let Some((entered, resume)) = handshake {
                let _ = entered.send(());
                let _ = resume.recv_timeout(Duration::from_secs(5));
            }
        }

        let service = AgyService::new().unwrap();
        service.set_event_wakeup(Some(wakeup));
        let (entered, wait) = channel();
        let (resume, paused) = channel();
        *lock_or_recover(&HANDSHAKE) = Some((entered, paused));
        std::thread::scope(|scope| {
            let producer = scope.spawn(|| service.stop_server_async());
            wait.recv_timeout(Duration::from_secs(5)).unwrap();
            let callback_locked = matches!(
                service.wakeup_cb.try_write(),
                Err(std::sync::TryLockError::WouldBlock)
            );
            let queue_unlocked = service.events.try_lock().is_ok();
            let server_unlocked = service.server.try_lock().is_ok();
            resume.send(()).unwrap();
            producer.join().unwrap();
            assert!(callback_locked && queue_unlocked && server_unlocked);
        });
    }

    #[tokio::test]
    async fn startup_panic_and_task_abort_publish_error_for_the_current_owner() {
        for pool_profile in [None, Some("worker".to_owned())] {
            let server = Arc::new(Mutex::new(ServerState {
                generation: 1,
                pool_profile: pool_profile.clone(),
                status: ServerStatus {
                    state: "starting".to_owned(),
                    ..ServerStatus::default()
                },
                ..ServerState::default()
            }));
            let events = Arc::new(Mutex::new(EventQueue::default()));
            let (done, _) = watch::channel(false);
            let completion = StartupCompletion {
                server: Arc::clone(&server),
                events: Arc::clone(&events),
                generation: 1,
                _done: done,
            };
            let task = tokio::spawn(async move {
                let _completion = completion;
                if pool_profile.is_none() {
                    panic!("startup panic");
                }
                std::future::pending::<()>().await;
            });
            if lock_or_recover(&server).pool_profile.is_some() {
                task.abort();
            }
            assert!(task.await.is_err());
            let current = lock_or_recover(&server);
            assert_eq!(current.status.state, "error");
            assert!(current.status.last_error.is_some());
            assert!(current.starting.is_none());
            let events = lock_or_recover(&events).drain_batch();
            match (&current.pool_profile, events.as_slice()) {
                (None, [CoreEvent::ServerStatus { status }]) => assert_eq!(status.state, "error"),
                (Some(expected), [CoreEvent::PoolWorkerStatus { profile_id, status }]) => {
                    assert_eq!(profile_id, expected);
                    assert_eq!(status.state, "error");
                }
                _ => panic!("unexpected startup events: {events:?}"),
            }
        }
    }

    #[test]
    fn primary_and_pool_publish_async_spawn_failure() {
        let service = AgyService::new().unwrap();
        let dir = tempfile::tempdir().unwrap();
        *lock_or_recover(&service.data_dir) = Some(dir.path().to_path_buf());
        *lock_or_recover(&service.settings) = ClientSettings::default();
        let executable = dir.path().join(if cfg!(windows) {
            "invalid.exe"
        } else {
            "invalid"
        });
        std::fs::write(&executable, b"invalid executable").unwrap();
        let options = StartServerOptions {
            binary_path: Some(executable.display().to_string()),
            ..StartServerOptions::default()
        };
        service.start_server_async(options.clone());
        service
            .pool_start_worker_async(StartServerOptions {
                profile_id: Some("worker".to_owned()),
                ..options
            })
            .unwrap();

        service.rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    let primary = service.get_status();
                    let pool = service.pool_statuses();
                    if let Some(worker) = pool.get("worker") {
                        if primary.state == "error" && worker.state == "error" {
                            assert!(primary.last_error.is_some());
                            assert!(worker.last_error.is_some());
                            break;
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .unwrap();
        });
    }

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

    fn test_close_slot() -> OwnedSemaphorePermit {
        Arc::new(Semaphore::new(1)).try_acquire_owned().unwrap()
    }

    #[test]
    fn service_recovers_poisoned_server_mutex() {
        let service = AgyService::new().unwrap();
        let server = Arc::clone(&service.server);
        assert!(std::thread::spawn(move || {
            let mut server = lock_or_recover(&server);
            server.status.state = "starting".to_string();
            panic!("poison server state");
        })
        .join()
        .is_err());
        assert!(service.server.is_poisoned());
        assert_eq!(service.get_status().state, "starting");
        assert_eq!(service.stop_server_async(), ServerStatus::default());
        assert_eq!(service.get_status(), ServerStatus::default());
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

    #[test]
    fn oversized_log_lines_are_bounded_in_both_buffers() {
        let line = "日".repeat(100_000);
        let mut queue = EventQueue::default();
        let logs = Mutex::new(VecDeque::new());
        append_log(&logs, &line);
        queue.push(CoreEvent::LogLine { line });
        let CoreEvent::LogLine { line } = queue.drain_batch().pop().unwrap() else {
            panic!("expected a log");
        };
        assert!(line.capacity() <= 16 * 1024);
        assert!(line.starts_with('日'));
        assert_eq!(lock_or_recover(&logs)[0], line);
    }

    #[test]
    fn log_pressure_preserves_stream_update_url_and_close_in_order() {
        let mut queue = EventQueue::default();
        assert!(queue
            .push(stream_message("agent_state", json!({"updates": [1]})))
            .is_none());
        assert!(queue
            .push(CoreEvent::OpenExternalUrl {
                url: "https://example.test/authorize".to_string(),
            })
            .is_none());
        assert!(queue
            .push(CoreEvent::StreamClosed {
                stream_id: "agent_state".to_string(),
                error: None,
            })
            .is_none());
        for index in 0..MAX_EVENT_QUEUE * 2 {
            assert!(queue
                .push(CoreEvent::LogLine {
                    line: index.to_string(),
                })
                .is_none());
        }

        let first = queue.drain_batch();
        assert_eq!(first.len(), 256);
        let preserved: Vec<_> = first
            .iter()
            .filter_map(|event| match event {
                CoreEvent::StreamMessage { stream_id, payload }
                    if stream_id == "agent_state" && *payload == json!({"updates": [1]}) =>
                {
                    Some("update")
                }
                CoreEvent::OpenExternalUrl { url } if url == "https://example.test/authorize" => {
                    Some("url")
                }
                CoreEvent::StreamClosed { stream_id, .. } if stream_id == "agent_state" => {
                    Some("close")
                }
                _ => None,
            })
            .collect();
        assert_eq!(preserved, ["update", "url", "close"]);
        assert_eq!(queue.events.len() + first.len(), MAX_EVENT_QUEUE);
    }

    #[test]
    fn noisy_stream_has_a_bounded_backlog_and_preserves_other_streams() {
        let mut queue = EventQueue::default();
        assert!(queue
            .push(stream_message("agent_state", json!({"updates": [1]})))
            .is_none());
        for index in 0..MAX_EVENT_QUEUE * 2 {
            let result = queue.push(stream_message(
                "summaries_cloud",
                json!({"updates": [index]}),
            ));
            assert_eq!(result.is_none(), index < MAX_STREAM_EVENTS_PER_ID);
        }

        assert!(queue.events.len() <= MAX_EVENT_QUEUE / 2 + 1);
        assert!(matches!(
            queue.events.front().map(|item| &item.event),
            Some(CoreEvent::StreamMessage { stream_id, .. }) if stream_id == "agent_state"
        ));
    }

    #[test]
    fn stream_byte_budget_leaves_room_for_other_streams_and_resets_after_drain() {
        let mut queue = EventQueue::default();
        let message = |id| stream_message(id, json!({}));
        assert!(queue
            .push_sized(message("agent_state"), MAX_STREAM_BYTES_PER_ID)
            .is_none());
        assert!(queue.push_sized(message("agent_state"), 1).is_some());
        assert!(queue
            .push_sized(message("summaries_cloud"), MAX_STREAM_BYTES_PER_ID)
            .is_none());
        assert!(queue.push_sized(message("third_stream"), 1).is_some());

        assert_eq!(queue.drain_batch().len(), 1);
        assert!(queue.push_sized(message("summaries_cloud"), 1).is_some());
        assert_eq!(queue.drain_batch().len(), 1);
        assert!(queue.push_sized(message("agent_state"), 1).is_none());
        assert!(queue.push_sized(message("third_stream"), 1).is_none());
    }

    #[test]
    fn poll_events_splits_stream_bytes_at_four_mib_in_fifo_order() {
        let service = AgyService::new().unwrap();
        let half_batch = MAX_BATCH_EVENTS_BYTES / 2 - 2;
        {
            let mut queue = lock_or_recover(&service.events);
            for index in 0..3 {
                assert!(queue
                    .push_sized(stream_message("agent_state", json!(index)), half_batch)
                    .is_none());
            }
            assert!(queue
                .push(CoreEvent::StreamClosed {
                    stream_id: "agent_state".to_string(),
                    error: None,
                })
                .is_none());
        }

        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::StreamMessage { payload: first, .. }, CoreEvent::StreamMessage { payload: second, .. }]
                if *first == json!(0) && *second == json!(1)
        ));
        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::StreamMessage { payload, .. }, CoreEvent::StreamClosed { .. }]
                if *payload == json!(2)
        ));
        assert!(service.poll_events().is_empty());
    }

    #[test]
    fn drain_batch_delivers_an_oversized_stream_event_on_its_own() {
        let mut queue = EventQueue::default();
        assert!(queue
            .push_sized(
                stream_message("agent_state", json!("oversized")),
                4 * 1024 * 1024 + 1,
            )
            .is_none());
        assert!(queue
            .push(CoreEvent::StreamClosed {
                stream_id: "agent_state".to_string(),
                error: None,
            })
            .is_none());

        assert!(matches!(
            queue.drain_batch().as_slice(),
            [CoreEvent::StreamMessage { payload, .. }] if *payload == json!("oversized")
        ));
        assert!(matches!(
            queue.drain_batch().as_slice(),
            [CoreEvent::StreamClosed { .. }]
        ));
        assert!(queue.drain_batch().is_empty());
    }

    #[tokio::test]
    async fn full_stream_waits_for_drain_and_delivers_pending_update_in_order() {
        let server = Mutex::new(ServerState::default());
        let events = Mutex::new(EventQueue::default());
        register_test_stream(&server, "agent_state", 1);
        for index in 0..MAX_STREAM_EVENTS_PER_ID {
            assert!(lock_or_recover(&events)
                .push(stream_message("agent_state", json!(index)))
                .is_none());
        }

        let pending = AgyService::push_stream_event_into(
            &server,
            1,
            &events,
            "agent_state",
            json!(MAX_STREAM_EVENTS_PER_ID),
            3,
        );
        tokio::pin!(pending);
        assert!(futures_util::poll!(&mut pending).is_pending());

        let mut delivered = lock_or_recover(&events).drain_batch();
        tokio::time::timeout(Duration::from_secs(1), pending)
            .await
            .unwrap()
            .unwrap();
        while !lock_or_recover(&events).events.is_empty() {
            delivered.extend(lock_or_recover(&events).drain_batch());
        }
        assert_eq!(delivered.len(), MAX_STREAM_EVENTS_PER_ID + 1);
        for (index, event) in delivered.into_iter().enumerate() {
            assert!(matches!(
                event,
                CoreEvent::StreamMessage { stream_id, payload }
                    if stream_id == "agent_state" && payload == json!(index)
            ));
        }
    }

    #[tokio::test]
    async fn blocked_stream_does_not_enqueue_after_server_generation_changes() {
        let server = Mutex::new(ServerState::default());
        let events = Mutex::new(EventQueue::default());
        register_test_stream(&server, "agent_state", 1);
        assert!(lock_or_recover(&events)
            .push_sized(
                stream_message("agent_state", json!(1)),
                MAX_STREAM_BYTES_PER_ID,
            )
            .is_none());

        let pending =
            AgyService::push_stream_event_into(&server, 1, &events, "agent_state", json!(2), 1);
        tokio::pin!(pending);
        assert!(futures_util::poll!(&mut pending).is_pending());

        lock_or_recover(&server).advance_generation(
            &events,
            &Mutex::new(RpcRegistry::default()),
            1,
        );
        let resumed = tokio::time::timeout(Duration::from_secs(1), pending)
            .await
            .unwrap();
        assert!(matches!(resumed, Err(CoreError::StartSuperseded)));
        assert!(lock_or_recover(&events).drain_batch().is_empty());
    }

    #[tokio::test]
    async fn replacing_stream_discards_queued_message_and_close() {
        let server = Mutex::new(ServerState::default());
        let events = Mutex::new(EventQueue::default());
        register_test_stream(&server, "agent_state", 1);
        register_test_stream(&server, "summaries_cloud", 2);
        AgyService::push_stream_event_into(&server, 1, &events, "agent_state", json!(1), 1)
            .await
            .unwrap();
        AgyService::push_stream_event_into(&server, 2, &events, "summaries_cloud", json!(2), 1)
            .await
            .unwrap();

        {
            let mut active = lock_or_recover(&server);
            active.finish_stream(
                "agent_state".to_string(),
                1,
                Some("old close".to_string()),
                &events,
            );
            active.stop_stream("agent_state", &events);
        }
        register_test_stream(&server, "agent_state", 3);
        {
            let mut active = lock_or_recover(&server);
            active.finish_stream(
                "agent_state".to_string(),
                1,
                Some("late close".to_string()),
                &events,
            );
            assert!(active.is_current_stream("agent_state", 3));
        }
        assert!(AgyService::push_stream_event_into(
            &server,
            1,
            &events,
            "agent_state",
            json!(9),
            1
        )
        .await
        .is_err());
        AgyService::push_stream_event_into(&server, 3, &events, "agent_state", json!(3), 1)
            .await
            .unwrap();
        assert!(
            matches!(lock_or_recover(&events).drain_batch().as_slice(), [
            CoreEvent::StreamMessage { stream_id: other_id, payload: other },
            CoreEvent::StreamMessage { stream_id: new_id, payload: new },
        ] if other_id == "summaries_cloud" && *other == json!(2) && new_id == "agent_state" && *new == json!(3))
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

    fn until<T>(mut observe: impl FnMut() -> Option<T>) -> T {
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(value) = observe() {
                return value;
            }
            assert!(std::time::Instant::now() < deadline, "condition not met");
            std::thread::sleep(Duration::from_millis(10));
        }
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
        until(|| {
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
    #[test]
    fn lifecycle_async_stop_returns_before_reaping_the_backend() {
        let service = AgyService::new().unwrap();
        #[cfg(unix)]
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        let (path, _) = stalled_backend(&dir, "async-stop");

        #[cfg(unix)]
        let mut command = {
            let mut command = tokio::process::Command::new("sh");
            command
                .args(["-c", "trap '' TERM; exec \"$1\"", "sh"])
                .arg(&path);
            command
        };
        #[cfg(windows)]
        let mut command = {
            let mut command = tokio::process::Command::new("powershell.exe");
            command.args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "Write-Output ready; Start-Sleep -Seconds 60",
            ]);
            command
        };

        command.stdout(std::process::Stdio::piped());
        let mut running = service
            .rt
            .block_on(async { RunningServer::spawn_test(command) });
        #[cfg(unix)]
        let pid = child_pid(&service, &path);
        #[cfg(unix)]
        assert_eq!(running.pid, Some(pid));
        #[cfg(windows)]
        let process = {
            use std::os::windows::io::BorrowedHandle;
            use tokio::io::AsyncBufReadExt;

            let stdout = running.child.stdout.take().unwrap();
            let ready = service.rt.block_on(async {
                let mut lines = tokio::io::BufReader::new(stdout).lines();
                tokio::time::timeout(Duration::from_secs(10), lines.next_line())
                    .await
                    .unwrap()
                    .unwrap()
            });
            assert_eq!(ready.as_deref(), Some("ready"));
            let handle = running.child.raw_handle().unwrap();
            unsafe { BorrowedHandle::borrow_raw(handle) }
                .try_clone_to_owned()
                .unwrap()
        };
        assert!(running.child.try_wait().unwrap().is_none());
        {
            let mut server = lock_or_recover(&service.server);
            server.status.state = "running".to_string();
            server.running = Some(running);
        }

        let start = std::time::Instant::now();
        let status = service.stop_server_async();
        let elapsed = start.elapsed();
        assert!(
            elapsed < Duration::from_millis(50),
            "async stop took {elapsed:?}"
        );
        assert_eq!(status, ServerStatus::default());
        assert_eq!(service.get_status(), status);

        #[cfg(unix)]
        assert_child_gone(pid);
        #[cfg(windows)]
        {
            use std::os::windows::io::AsRawHandle;

            #[link(name = "kernel32")]
            extern "system" {
                fn WaitForSingleObject(
                    handle: std::os::windows::io::RawHandle,
                    timeout: u32,
                ) -> u32;
            }

            const WAIT_OBJECT_0: u32 = 0;
            let result = unsafe { WaitForSingleObject(process.as_raw_handle(), 10_000) };
            assert_eq!(result, WAIT_OBJECT_0, "backend process did not exit");
        }
    }

    #[cfg(unix)]
    #[test]
    fn lifecycle_stop_during_startup_reaps_the_backend() {
        let dir = tempfile::tempdir().unwrap();
        let service = AgyService::new().unwrap();
        let (path, options) = stalled_backend(&dir, "stopped");
        service.start_server_async(options);
        let pid = child_pid(&service, &path);
        assert_eq!(service.get_status().state, "starting");

        assert_eq!(service.stop_server().unwrap().state, "stopped");
        assert_child_gone(pid);
    }

    #[cfg(unix)]
    #[test]
    fn lifecycle_stop_discards_queued_and_late_auth_events() {
        let dir = tempfile::tempdir().unwrap();
        let service = AgyService::new().unwrap();
        let (path, options) = stalled_backend(&dir, "stopped");
        service.start_server_async(options);
        until(|| {
            let status = service.get_status();
            assert_ne!(status.state, "error", "{status:?}");
            service
                .get_logs()
                .iter()
                .any(|line| line.ends_with("/stopped/queued"))
                .then_some(())
        });
        service
            .rpc_async(
                "request".to_string(),
                String::new(),
                String::new(),
                String::new(),
            )
            .unwrap();

        service.stop_server().unwrap();
        std::fs::write(path.with_extension("emit"), "").unwrap();
        std::thread::sleep(Duration::from_millis(100));
        let events = service.poll_events();
        let stale_events: Vec<_> = events
            .iter()
            .filter(|event| {
                matches!(event,
                    CoreEvent::ServerStatus { status } if status.state != "stopped"
                ) || matches!(
                    event,
                    CoreEvent::OpenExternalUrl { .. } | CoreEvent::LogLine { .. }
                )
            })
            .collect();
        assert!(
            stale_events.is_empty(),
            "old events escaped: {stale_events:?}"
        );
        assert!(matches!(
            events.as_slice(),
            [CoreEvent::RpcResult { request_id, ok: false, .. }, CoreEvent::ServerStatus { status }]
                if request_id == "request" && status.state == "stopped"
        ));
        assert!(!service
            .get_logs()
            .iter()
            .any(|line| line.ends_with("/stopped/late")));
    }

    #[cfg(unix)]
    #[test]
    fn lifecycle_rapid_restart_reaps_superseded_backend() {
        let dir = tempfile::tempdir().unwrap();
        let service = AgyService::new().unwrap();
        let (old_path, old_options) = stalled_backend(&dir, "old");
        let (new_path, new_options) = stalled_backend(&dir, "new");
        service.start_server_async(old_options);
        let old_pid = child_pid(&service, &old_path);
        service.start_server_async(new_options);
        let new_pid = child_pid(&service, &new_path);

        assert_ne!(old_pid, new_pid);
        assert_child_gone(old_pid);
        let urls: Vec<_> = service
            .poll_events()
            .into_iter()
            .filter_map(|event| match event {
                CoreEvent::OpenExternalUrl { url } => Some(url),
                _ => None,
            })
            .collect();
        assert!(!urls.iter().any(|url| url.contains("/old/")), "{urls:?}");
        assert_eq!(
            service.get_status().binary_path.as_deref(),
            new_path.to_str()
        );
        service.stop_server().unwrap();
        assert_child_gone(new_pid);
    }

    #[test]
    fn log_burst_preserves_rpc_result_and_status() {
        let service = AgyService::new().unwrap();
        {
            let mut queue = lock_or_recover(&service.events);
            queue.push(CoreEvent::RpcResult {
                request_id: "req_1".to_string(),
                ok: true,
                data: Some(json!({"saved": true})),
                error: None,
            });
            queue.push(CoreEvent::ServerStatus {
                status: ServerStatus::default(),
            });
            for index in 0..MAX_EVENT_QUEUE + 10 {
                queue.push(CoreEvent::LogLine {
                    line: index.to_string(),
                });
            }
        }

        let mut batch = service.poll_events().into_iter();
        assert!(matches!(
            batch.next(),
            Some(CoreEvent::RpcResult { ok: true, .. })
        ));
        assert!(matches!(batch.next(), Some(CoreEvent::ServerStatus { .. })));
        assert!(matches!(batch.next(), Some(CoreEvent::LogLine { line }) if line == "12"));
        let mut logs = 1 + batch.count();
        loop {
            let batch = service.poll_events();
            if batch.is_empty() {
                break;
            }
            logs += batch.len();
        }
        assert_eq!(logs, MAX_EVENT_QUEUE - 2);
    }

    #[test]
    fn rpc_slots_remain_reserved_for_undelivered_results() {
        let service = AgyService::new().unwrap();
        let enqueue = |id: usize| {
            service.rpc_async(id.to_string(), String::new(), String::new(), String::new())
        };
        for id in 0..MAX_PENDING_RPCS {
            enqueue(id).unwrap();
        }
        let error = enqueue(MAX_PENDING_RPCS).unwrap_err();
        assert!(error.to_string().contains("too many pending RPCs"));
        assert_eq!(service.poll_events().len(), MAX_PENDING_RPCS);
        enqueue(MAX_PENDING_RPCS).unwrap();
        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::RpcResult { ok: false, .. }]
        ));
    }

    #[test]
    fn explicit_missing_backend_does_not_fall_back_to_discovered_binary() {
        let directory = tempfile::tempdir().unwrap();
        let available = directory.path().join("available");
        let missing = directory.path().join("missing");
        std::fs::write(&available, "").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&available, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let service = AgyService::new().unwrap();
        lock_or_recover(&service.settings).language_server_path =
            Some(available.to_string_lossy().into_owned());
        assert_eq!(service.discover_binary().as_deref(), available.to_str());
        let error = service
            .start_server(StartServerOptions {
                binary_path: Some(missing.to_string_lossy().into_owned()),
                ..StartServerOptions::default()
            })
            .unwrap_err();
        assert!(
            matches!(error, CoreError::BinaryNotFound(path) if path == missing.to_string_lossy())
        );
        assert_eq!(service.get_status().state, "error");
    }

    #[cfg(unix)]
    #[test]
    fn child_exit_clears_the_current_server_and_notifies_clients() {
        let service = AgyService::new().unwrap();
        service.rt.block_on(async {
            let mut command = tokio::process::Command::new("sh");
            command.args(["-c", "exit 7"]);
            let running = RunningServer::spawn_test(command);
            {
                let mut server = lock_or_recover(&service.server);
                server.generation = 1;
                server.status = ServerStatus {
                    state: "running".to_string(),
                    pid: running.pid,
                    port: running.port,
                    base_url: Some(running.client.base_url().to_string()),
                    ..ServerStatus::default()
                };
                server.running = Some(running);
            }
            AgyService::monitor_server(
                Arc::clone(&service.server),
                Arc::clone(&service.events),
                Arc::clone(&service.rpcs),
                Arc::clone(&service.next_generation),
                0,
            )
            .await;
            assert!(lock_or_recover(&service.server).running.is_some());
            tokio::time::timeout(
                Duration::from_secs(2),
                AgyService::monitor_server(
                    Arc::clone(&service.server),
                    Arc::clone(&service.events),
                    Arc::clone(&service.rpcs),
                    Arc::clone(&service.next_generation),
                    1,
                ),
            )
            .await
            .unwrap();
            let status = service.get_status();
            assert_eq!(status.state, "error");
            assert_eq!(status.pid, None);
            assert_eq!(status.port, 0);
            assert!(status.last_error.as_deref().unwrap().contains('7'));
            assert!(lock_or_recover(&service.server).running.is_none());
            assert!(matches!(
                service.poll_events().as_slice(),
                [CoreEvent::ServerStatus { status: event_status }] if event_status == &status
            ));
        });
    }

    #[test]
    fn serializes_core_event_fields_as_camel_case() {
        let ev = CoreEvent::RpcResult {
            request_id: "req_1".to_string(),
            ok: true,
            data: Some(json!({"hello": 1})),
            error: None,
        };
        let v = serde_json::to_value(&ev).unwrap();
        assert_eq!(v["type"], "rpcResult");
        assert_eq!(v["requestId"], "req_1");

        let sev = CoreEvent::StreamMessage {
            stream_id: "agent_state".to_string(),
            payload: json!({}),
        };
        let sv = serde_json::to_value(&sev).unwrap();
        assert_eq!(sv["type"], "streamMessage");
        assert_eq!(sv["streamId"], "agent_state");
    }

    #[test]
    fn start_stream_rejects_oversized_body_before_server_check() {
        let service = AgyService::new().unwrap();
        let huge_body = format!(r#"{{"blob":"{}"}}"#, "a".repeat(16 * 1024 * 1024));
        let error = service
            .start_stream(
                "s1".to_string(),
                "svc".to_string(),
                "StreamUpdates".to_string(),
                huge_body,
            )
            .unwrap_err();
        assert!(
            matches!(error, CoreError::InvalidInput(msg) if msg.contains("RPC request body too large"))
        );
    }

    #[cfg(unix)]
    #[test]
    fn monitor_server_aborts_active_streams_on_process_exit() {
        let service = AgyService::new().unwrap();
        service.rt.block_on(async {
            let mut command = tokio::process::Command::new("sh");
            command.args(["-c", "exit 3"]);
            let running = RunningServer::spawn_test(command);

            let mut item = QueuedEvent::new(
                EventOwner::Primary { generation: 1 },
                stream_message("agent_state", json!(0)),
            );
            item.stream_generation = Some(1);
            item.stream_bytes = MAX_STREAM_BYTES_PER_ID;
            assert!(lock_or_recover(&service.events)
                .push_stream(item)
                .0
                .is_none());

            let parked_events = Arc::clone(&service.events);
            let parked_server = Arc::clone(&service.server);
            let parked = {
                let mut server = lock_or_recover(&service.server);
                server.generation = 1;
                server.running = Some(running);
                let parked = tokio::spawn(async move {
                    AgyService::push_stream_event_into(
                        &parked_server,
                        1,
                        &parked_events,
                        "agent_state",
                        json!(999),
                        1,
                    )
                    .await
                });
                server.subscriptions.insert(
                    "agent_state".to_string(),
                    Subscription {
                        generation: 1,
                        task: parked.abort_handle(),
                        close_slot: test_close_slot(),
                    },
                );
                parked
            };
            tokio::task::yield_now().await;

            tokio::time::timeout(
                Duration::from_secs(2),
                AgyService::monitor_server(
                    Arc::clone(&service.server),
                    Arc::clone(&service.events),
                    Arc::clone(&service.rpcs),
                    Arc::clone(&service.next_generation),
                    1,
                ),
            )
            .await
            .unwrap();

            assert!(lock_or_recover(&service.server).subscriptions.is_empty());
            assert!(parked.await.unwrap_err().is_cancelled());

            assert!(matches!(
                service.poll_events().as_slice(),
                [CoreEvent::ServerStatus { status }] if status.state == "error"
            ));
            assert!(service.poll_events().is_empty());
        });
    }

    #[cfg(unix)]
    #[test]
    fn pool_restart_and_primary_promotion_reap_previous_process() {
        let dir = tempfile::tempdir().unwrap();
        let service = AgyService::new().unwrap();
        let (old_path, mut old) = stalled_backend(&dir, "worker-old");
        let (new_path, mut new) = stalled_backend(&dir, "worker-new");
        let (primary_path, mut primary) = stalled_backend(&dir, "primary");
        for options in [&mut old, &mut new, &mut primary] {
            options.profile_id = Some("default".to_owned());
        }
        let pid = |path: &std::path::Path| {
            until(|| {
                std::fs::read_to_string(path.with_extension("pid"))
                    .ok()?
                    .trim()
                    .parse::<i32>()
                    .ok()
            })
        };
        let assert_reaped = |old_pid: i32| {
            assert_eq!(unsafe { libc::kill(old_pid, 0) }, -1);
            assert_eq!(
                std::io::Error::last_os_error().raw_os_error(),
                Some(libc::ESRCH)
            );
        };

        service.pool_start_worker_async(old).unwrap();
        let old_pid = pid(&old_path);
        service.pool_stop_worker("default");
        service.pool_start_worker_async(new).unwrap();
        let new_pid = pid(&new_path);
        assert_ne!(old_pid, new_pid);
        assert_reaped(old_pid);

        service.start_server_async(primary.clone());
        assert_eq!(
            service.pool_start_worker_async(primary).unwrap().state,
            "starting"
        );
        let primary_pid = pid(&primary_path);
        assert_ne!(new_pid, primary_pid);
        assert_reaped(new_pid);
        service.stop_server().unwrap();
        assert_reaped(primary_pid);
    }

    #[test]
    fn starts_wait_for_the_same_profile_lease_during_stop_and_promotion() {
        let service = AgyService::new().unwrap();
        let bad_backend = tempfile::NamedTempFile::new().unwrap();
        let options = StartServerOptions {
            profile_id: Some("default".to_string()),
            binary_path: Some(bad_backend.path().to_string_lossy().into_owned()),
            ..StartServerOptions::default()
        };
        let profile_lock =
            AgyService::profile_lock(&mut lock_or_recover(&service.lifecycle), "default");
        let lease = Arc::clone(&profile_lock).try_lock_owned().unwrap();
        assert_eq!(
            service
                .pool_start_worker_async(options.clone())
                .unwrap()
                .state,
            "starting"
        );
        service.pool_stop_worker("default");
        assert_eq!(
            service
                .pool_start_worker_async(options.clone())
                .unwrap()
                .state,
            "starting"
        );

        service
            .rt
            .block_on(async { tokio::time::sleep(Duration::from_millis(75)).await });
        assert_eq!(service.pool_statuses()["default"].state, "starting");
        let waiting = service.queue_server_start(options);
        assert_eq!(service.get_status().state, "starting");
        assert!(service.rt.block_on(async {
            let mut waiting = std::pin::pin!(waiting);
            let held = tokio::time::timeout(Duration::from_millis(100), &mut waiting)
                .await
                .is_err();
            drop(lease);
            assert!(waiting.await.unwrap().is_err());
            held
        }));
        assert_eq!(service.get_status().state, "error");
    }

    #[test]
    fn pool_limit_keeps_pending_workers_and_prunes_inactive_entries() {
        let service = AgyService::new().unwrap();
        let bad_backend = tempfile::NamedTempFile::new().unwrap();
        let options = |id: &str| StartServerOptions {
            profile_id: Some(id.to_owned()),
            binary_path: Some(bad_backend.path().to_string_lossy().into_owned()),
            ..StartServerOptions::default()
        };
        let mut leases = Vec::new();
        for index in 0..MAX_POOL_WORKERS {
            let profile_id = format!("worker-{index}");
            let lock =
                AgyService::profile_lock(&mut lock_or_recover(&service.lifecycle), &profile_id);
            leases.push(lock.try_lock_owned().unwrap());
            assert_eq!(
                service
                    .pool_start_worker_async(options(&profile_id))
                    .unwrap()
                    .state,
                "starting"
            );
        }
        let extra = options("extra");
        assert!(service
            .pool_start_worker_async(extra.clone())
            .unwrap_err()
            .to_string()
            .contains("too many active pool workers"));
        for mut waiter in service.pool_stop_all() {
            service.rt.block_on(async {
                let _ = waiter.wait_for(|done| *done).await;
            });
        }
        drop(leases);

        let dir = tempfile::tempdir().unwrap();
        let invalid = StartServerOptions {
            binary_path: Some(dir.path().join("missing").to_string_lossy().into_owned()),
            ..extra
        };
        assert_eq!(
            service.pool_start_worker_async(invalid).unwrap().state,
            "error"
        );
        assert_eq!(lock_or_recover(&service.pool).len(), 1);
    }

    #[test]
    fn primary_restart_and_worker_stop_discard_only_their_own_events() {
        let service = AgyService::new().unwrap();
        let (a, b) = {
            let mut pool = lock_or_recover(&service.pool);
            let mut create = |id: &str| {
                let worker = Arc::new(Mutex::new(ServerState {
                    pool_profile: Some(id.to_owned()),
                    generation: service.new_generation(),
                    status: ServerStatus {
                        state: "running".to_string(),
                        ..ServerStatus::default()
                    },
                    ..ServerState::default()
                }));
                pool.insert(id.to_owned(), Arc::clone(&worker));
                worker
            };
            (create("A"), create("B"))
        };
        let owner_a = lock_or_recover(&a).owner();
        let owner_b = lock_or_recover(&b).owner();
        let primary_owner = lock_or_recover(&service.server).owner();
        {
            let mut queue = lock_or_recover(&service.events);
            for (owner, payload, wire_bytes) in [
                (owner_a.clone(), "A", MAX_STREAM_BYTES_PER_ID),
                (owner_b.clone(), "B", MAX_STREAM_BYTES_PER_ID - 10),
                (primary_owner.clone(), "primary", 10),
            ] {
                let mut item =
                    QueuedEvent::new(owner.clone(), stream_message("shared", json!(payload)));
                item.stream_generation = Some(1);
                item.stream_bytes = wire_bytes;
                assert!(queue.push_stream(item).0.is_none());
                let mut close = QueuedEvent::new(
                    owner.clone(),
                    CoreEvent::StreamClosed {
                        stream_id: "shared".to_owned(),
                        error: Some(payload.to_owned()),
                    },
                );
                close.stream_generation = Some(1);
                queue.insert(close);
                queue.push_owned(
                    owner,
                    CoreEvent::LogLine {
                        line: payload.to_owned(),
                    },
                );
            }
            for worker in [&a, &b] {
                let worker = lock_or_recover(worker);
                queue.push_owned(
                    worker.owner(),
                    worker.status_event(ServerStatus {
                        state: "running".to_string(),
                        ..ServerStatus::default()
                    }),
                );
            }
            queue.push_owned(
                EventOwner::Global,
                CoreEvent::LogLine {
                    line: "global".to_owned(),
                },
            );
            assert_eq!(queue.stream_backlogs.len(), 3);
        }

        let dir = tempfile::tempdir().unwrap();
        assert!(service
            .start_server(StartServerOptions {
                binary_path: Some(dir.path().join("missing").to_string_lossy().into_owned()),
                ..StartServerOptions::default()
            })
            .is_err());

        {
            let queue = lock_or_recover(&service.events);
            assert!(queue.events.iter().all(|item| item.owner != primary_owner));
            assert_eq!(queue.stream_backlogs.len(), 2);
            assert_eq!(queue.streams.count, 2);
            assert_eq!(queue.log_count, 3);
        }

        service.pool_stop_worker("A");
        {
            let queue = lock_or_recover(&service.events);
            assert!(queue.events.iter().all(|item| item.owner != owner_a));
            assert_eq!(queue.stream_backlogs.len(), 1);
            assert_eq!(queue.streams.bytes, MAX_STREAM_BYTES_PER_ID - 10);
            assert_eq!(queue.log_count, 2);
        }
        let events = service.poll_events();
        assert!(events.iter().any(|event| matches!(event, CoreEvent::StreamMessage { stream_id, payload } if stream_id == "shared" && payload == "B")));
        assert!(events.iter().any(|event| matches!(event, CoreEvent::StreamClosed { error: Some(error), .. } if error == "B")));
        assert!(events.iter().any(|event| matches!(event, CoreEvent::PoolWorkerStatus { profile_id, status } if profile_id == "B" && status.state == "running")));
        assert!(events
            .iter()
            .any(|event| matches!(event, CoreEvent::LogLine { line } if line == "global")));
        let queue = lock_or_recover(&service.events);
        assert!(queue.stream_backlogs.is_empty());
        assert_eq!(queue.streams.count, 0);
        assert_eq!(queue.streams.bytes, 0);
        assert_eq!(queue.log_count, 0);
    }

    #[test]
    fn batch_byte_limit_counts_rpc_payloads_and_releases_budget_in_fifo_order() {
        let service = AgyService::new().unwrap();
        let enqueue = |id: &str, data: Value| {
            AgyService::finish_rpc(
                &service.events,
                &service.rpc_bytes,
                TEST_OWNER,
                RpcDestination::Event(id.to_owned()),
                Ok(data),
                Arc::clone(&service.rpc_slots).try_acquire_owned().unwrap(),
                AgyService::reserve_rpc_bytes(&service.rpc_bytes, RPC_RESULT_RESERVE).unwrap(),
            );
        };
        for id in ["first", "second", "third"] {
            enqueue(id, json!("a".repeat(2 * 1024 * 1024)));
        }
        {
            let queue = lock_or_recover(&service.events);
            assert_eq!(
                MAX_RPC_BYTES - service.rpc_bytes.available_permits(),
                queue
                    .events
                    .iter()
                    .map(|item| item.event_bytes)
                    .sum::<usize>()
            );
        }
        for id in ["first", "second", "third"] {
            let batch = service.poll_events();
            assert!(
                matches!(batch.as_slice(), [CoreEvent::RpcResult { request_id, ok: true, .. }] if request_id == id)
            );
            assert!(serde_json::to_vec(&batch).unwrap().len() <= MAX_BATCH_EVENTS_BYTES);
        }
        assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);

        let _reserved =
            AgyService::reserve_rpc_bytes(&service.rpc_bytes, MAX_RPC_BYTES - 1024).unwrap();
        enqueue("oversized", json!("a".repeat(2048)));
        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::RpcResult { request_id, ok: false, error: Some(error), .. }]
                if request_id == "oversized" && error.contains("RPC byte budget")
        ));
    }

    #[test]
    fn statuses_coalesce_and_urls_keep_only_the_most_recent_entries() {
        let mut queue = EventQueue::default();
        for index in 0..MAX_OPEN_URLS * 3 {
            let status = ServerStatus {
                port: index as u16,
                ..ServerStatus::default()
            };
            queue.push_owned(
                TEST_OWNER,
                CoreEvent::ServerStatus {
                    status: status.clone(),
                },
            );
            queue.push_owned(
                EventOwner::Pool {
                    profile_id: "A".to_owned(),
                    generation: index as u64,
                },
                CoreEvent::PoolWorkerStatus {
                    profile_id: "A".to_owned(),
                    status,
                },
            );
            queue.push_owned(
                EventOwner::Global,
                CoreEvent::OpenExternalUrl {
                    url: format!("https://example.test/{index}"),
                },
            );
        }
        assert_eq!(queue.events.len(), MAX_OPEN_URLS + 2);
        assert_eq!(queue.url_count, MAX_OPEN_URLS);
        let batch = queue.drain_batch();
        let last_port = (MAX_OPEN_URLS * 3 - 1) as u16;
        assert!(matches!(&batch[..2], [
            CoreEvent::ServerStatus { status: primary },
            CoreEvent::PoolWorkerStatus { status: worker, .. },
        ] if primary.port == last_port && worker.port == last_port));
        for (index, event) in (MAX_OPEN_URLS * 2..).zip(&batch[2..]) {
            assert!(
                matches!(event, CoreEvent::OpenExternalUrl { url } if url == &format!("https://example.test/{index}"))
            );
        }
        assert_eq!(queue.url_count, 0);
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
        running.client =
            ConnectClient::new_with_scheme(port, false, "test-token".to_owned()).unwrap();
        running
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn active_stream_limit_is_shared_by_primary_and_pool() {
        let service = AgyService::new().unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        lock_or_recover(&service.server).running = Some(test_server(&service, port));
        lock_or_recover(&service.pool).insert(
            "A".to_owned(),
            Arc::new(Mutex::new(ServerState {
                pool_profile: Some("A".to_owned()),
                status: ServerStatus {
                    state: "running".to_owned(),
                    ..ServerStatus::default()
                },
                running: Some(test_server(&service, port)),
                ..ServerState::default()
            })),
        );
        let start = |id: usize| {
            if id.is_multiple_of(2) {
                service.start_stream(
                    id.to_string(),
                    "svc".to_owned(),
                    "Stream".to_owned(),
                    "{}".to_owned(),
                )
            } else {
                service.pool_start_stream(
                    id.to_string(),
                    "A".to_owned(),
                    "svc".to_owned(),
                    "Stream".to_owned(),
                    "{}".to_owned(),
                )
            }
        };
        for id in 0..MAX_ACTIVE_STREAMS {
            start(id).unwrap();
        }
        assert!(start(MAX_ACTIVE_STREAMS)
            .unwrap_err()
            .to_string()
            .contains("too many active streams"));
        start(0).unwrap();
        {
            let worker = lock_or_recover(&service.pool).get("A").cloned().unwrap();
            let mut worker = lock_or_recover(&worker);
            let stream = worker.subscriptions.get("1").unwrap();
            stream.task.abort();
            let generation = stream.generation;
            worker.finish_stream("1".to_owned(), generation, None, &service.events);
        }
        assert!(start(MAX_ACTIVE_STREAMS).is_err());
        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::StreamClosed { stream_id, error: None }] if stream_id == "1"
        ));
        start(MAX_ACTIVE_STREAMS).unwrap();
        service.stop_all_streams();
        assert_eq!(service.stream_slots.available_permits(), MAX_ACTIVE_STREAMS);
        service.shutdown();
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn rpc_rejects_response_chunks_when_the_global_budget_is_full() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let service = AgyService::new().unwrap();
        let listener = service
            .rt
            .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        lock_or_recover(&service.server).running = Some(test_server(&service, port));
        let reserved =
            AgyService::reserve_rpc_bytes(&service.rpc_bytes, MAX_RPC_BYTES - 1024).unwrap();
        service
            .rpc_async(
                "budget".to_owned(),
                "svc".to_owned(),
                "Unary".to_owned(),
                "{}".to_owned(),
            )
            .unwrap();
        service.rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), async {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buf = [0; 1024];
                assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
                let payload = json!("a".repeat(2048)).to_string();
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
                    payload.len()
                );
                socket.write_all(response.as_bytes()).await.unwrap();
            })
            .await
            .unwrap();
        });
        until(|| {
            lock_or_recover(&service.rpcs)
                .pending
                .is_empty()
                .then_some(())
        });
        assert!(matches!(
            service.poll_events().as_slice(),
            [CoreEvent::RpcResult { request_id, ok: false, error: Some(error), .. }]
                if request_id == "budget" && error.contains("global RPC byte budget exceeded")
        ));
        drop(reserved);
        assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);
        service.shutdown();
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn cancel_rpc_aborts_network_work_and_releases_slot_and_bytes() {
        use tokio::io::AsyncReadExt;

        let service = AgyService::new().unwrap();
        let listener = service
            .rt
            .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
            .unwrap();
        lock_or_recover(&service.server).running =
            Some(test_server(&service, listener.local_addr().unwrap().port()));
        let enqueue = |id: &str| {
            service.rpc_async(
                id.to_owned(),
                "svc".to_owned(),
                "Unary".to_owned(),
                "{}".to_owned(),
            )
        };
        enqueue("cancel").unwrap();
        let mut socket = service.rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(2), async {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut buf = [0; 1024];
                assert_ne!(socket.read(&mut buf).await.unwrap(), 0);
                socket
            })
            .await
            .unwrap()
        });
        assert_eq!(service.rpc_slots.available_permits(), MAX_PENDING_RPCS - 1);
        assert!(service.cancel_rpc("cancel"));
        assert!(!service.cancel_rpc("cancel"));
        service.rt.block_on(async {
            let mut remainder = Vec::new();
            tokio::time::timeout(Duration::from_secs(2), socket.read_to_end(&mut remainder))
                .await
                .unwrap()
                .unwrap();
        });
        until(|| (service.rpc_slots.available_permits() == MAX_PENDING_RPCS).then_some(()));
        assert_eq!(service.rpc_bytes.available_permits(), MAX_RPC_BYTES);
        assert!(service.poll_events().is_empty());

        enqueue("owner-stop").unwrap();
        service.stop_server_async();
        until(|| {
            lock_or_recover(&service.rpcs)
                .pending
                .is_empty()
                .then_some(())
        });
        assert!(service.poll_events().iter().any(|event| matches!(event,
            CoreEvent::RpcResult { request_id, ok: false, error: Some(error), .. }
                if request_id == "owner-stop" && error.contains("cancelled")
        )));
        service.shutdown();
        assert!(enqueue("late")
            .unwrap_err()
            .to_string()
            .contains("shutting down"));
    }

    #[test]
    fn pool_rpc_async_reports_not_running_for_offline_worker() {
        let service = AgyService::new().unwrap();
        service
            .pool_rpc_async(
                "req-pool-1".to_string(),
                "profile_offline".to_string(),
                "exa.language_server_pb.LanguageServerService".to_string(),
                "GetAuthStatus".to_string(),
                "{}".to_string(),
            )
            .unwrap();

        let events = service.poll_events();
        assert!(matches!(
            events.as_slice(),
            [CoreEvent::RpcResult { request_id, ok: false, error: Some(err), .. }]
                if request_id == "req-pool-1" && err.contains("not running")
        ));
    }

    #[test]
    fn pool_start_worker_missing_binary_emits_error_status_and_updates_statuses() {
        let service = AgyService::new().unwrap();
        let status = service
            .pool_start_worker_async(StartServerOptions {
                binary_path: Some("Z:\\nonexistent_repultion_ls.exe".to_string()),
                app_data_dir: Some("antigravity".to_string()),
                profile_id: Some("profile_alpha".to_string()),
                isolated: true,
                ..StartServerOptions::default()
            })
            .unwrap();
        assert_eq!(status.state, "error");
        let statuses = service.pool_statuses();
        assert_eq!(
            statuses.get("profile_alpha").map(|s| s.state.as_str()),
            Some("error")
        );
        let events = service.poll_events();
        assert!(events.iter().any(|ev| matches!(
            ev,
            CoreEvent::PoolWorkerStatus { profile_id, status }
                if profile_id == "profile_alpha" && status.state == "error"
        )));

        let stopped = service.pool_stop_worker("profile_alpha");
        assert_eq!(stopped.state, "stopped");
        assert!(!service.pool_statuses().contains_key("profile_alpha"));
    }

    #[test]
    fn pool_start_worker_requires_non_empty_profile_id() {
        let service = AgyService::new().unwrap();
        let err = service
            .pool_start_worker_async(StartServerOptions {
                profile_id: Some("   ".to_string()),
                ..StartServerOptions::default()
            })
            .unwrap_err();
        assert!(err.to_string().contains("profileId"));
    }

    #[test]
    fn start_server_options_parses_disable_sidecars_flag() {
        let default_opts: StartServerOptions =
            serde_json::from_str(r#"{"profileId":"p1"}"#).unwrap();
        assert!(!default_opts.disable_sidecars);

        let probe_opts: StartServerOptions =
            serde_json::from_str(r#"{"profileId":"p1","disableSidecars":true}"#).unwrap();
        assert!(probe_opts.disable_sidecars);
    }
}
