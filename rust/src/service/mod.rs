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
mod lifecycle;
mod rpc;
mod streams;

pub use events::CoreEvent;
use events::{json_bytes, EventOwner, EventQueue, QueuedEvent, WakeupCallback};
#[cfg(test)]
use lifecycle::StartupCompletion;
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
}

#[cfg(test)]
mod tests;
