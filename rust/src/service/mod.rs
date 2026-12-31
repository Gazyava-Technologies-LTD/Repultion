use crate::config::{
    apply_prevent_sleep, discover_language_server_binary_in, load_settings,
    load_settings_recovering, resolve_data_dir, save_settings, ClientSettings,
};
use crate::connect::MAX_CONNECT_FRAME_BYTES;
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::server::{RunningServer, ServerStatus};
use events::WakeupCallback;
use rpc::RpcRegistry;
use serde::Deserialize;
use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use tokio::runtime::Runtime;
use tokio::sync::{
    oneshot, watch, Mutex as AsyncMutex, OwnedMutexGuard, OwnedSemaphorePermit, Semaphore,
};
use tokio::task::AbortHandle;

mod events;
mod lifecycle;
mod rpc;
mod streams;
mod workers;

pub use events::CoreEvent;
pub(crate) use events::{EventOwner, EventQueue};

const MAX_EVENT_QUEUE: usize = 1024;
const MAX_BATCH_EVENTS_BYTES: usize = 4 * 1024 * 1024;
const MAX_RPC_BYTES: usize = crate::connect::MAX_RPC_RESPONSE_BYTES * 2;
const RPC_RESULT_RESERVE: usize = 256;
const MAX_POOL_WORKERS: usize = 16;
// 16 pool workers plus a PoolWorkerStatus emitted with the active primary owner.
const POOL_STATUS_RESERVE: usize = MAX_POOL_WORKERS + 1;
const MAX_ACTIVE_STREAMS: usize = 32;
const MAX_OPEN_URLS: usize = 32;
// VoiceTranscript events are not coalesced; reserve space for unpolled bursts.
const VOICE_TRANSCRIPT_RESERVE: usize = 16;
const MAX_STREAM_EVENTS: usize = MAX_EVENT_QUEUE
    - MAX_PENDING_RPCS
    - MAX_ACTIVE_STREAMS
    - MAX_OPEN_URLS
    - POOL_STATUS_RESERVE
    - VOICE_TRANSCRIPT_RESERVE
    - 3; // ServerStatus + VoiceState + VoiceModeState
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

struct ProcessLease {
    // Unlock and drop the OS file lock before releasing the in-process mutex
    // so waiters in this process cannot observe our own lease file as busy,
    // including across concurrent fork()+exec() in sibling threads.
    file: std::fs::File,
    _in_process: OwnedMutexGuard<()>,
}

impl Drop for ProcessLease {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ResolvedStartOptions {
    binary_path: PathBuf,
    app_data_dir: String,
    isolated: bool,
    disable_sidecars: bool,
}

#[derive(Default)]
struct ServerState {
    pool_profile: Option<String>,
    generation: u64,
    next_subscription: u64,
    subscriptions: HashMap<String, Subscription>,
    status: ServerStatus,
    start_options: Option<ResolvedStartOptions>,
    starting: Option<PendingStart>,
    running: Option<RunningServer>,
    stop_monitor: Option<oneshot::Sender<()>>,
    process_lease: Option<ProcessLease>,
    terminating: Vec<watch::Receiver<bool>>,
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
    default_data_dir: Option<PathBuf>,
    data_dir: Mutex<Option<PathBuf>>,
    settings: Mutex<ClientSettings>,
    settings_write: Mutex<()>,
    settings_epoch: AtomicU64,
    settings_write_seq: AtomicU64,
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
    voice: crate::voice::VoiceController,
    voice_mode: crate::voice::VoiceModeController,
    ssh_remotes: Arc<crate::ssh_remote::SshRemoteManager>,
}

impl AgyService {
    pub fn new() -> CoreResult<Self> {
        Self::with_data_dir(None)
    }

    /// Uses an explicit data directory, including when init omits it.
    pub fn new_with_data_dir(dir: PathBuf) -> Self {
        Self::with_data_dir(Some(dir)).expect("create service runtime")
    }

    fn with_data_dir(data_dir: Option<PathBuf>) -> CoreResult<Self> {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(4)
            .thread_name("agy-core")
            .build()
            .map_err(|e| CoreError::Transport(format!("tokio runtime: {e}")))?;

        let settings = load_settings(data_dir.as_deref()).unwrap_or_default();
        let active_profile_id = if settings.active_account_id.trim().is_empty() {
            "default".to_string()
        } else {
            settings.active_account_id.clone()
        };
        let events = EventQueue::default();
        Ok(Self {
            rt,
            default_data_dir: data_dir.clone(),
            data_dir: Mutex::new(data_dir),
            settings: Mutex::new(settings),
            settings_write: Mutex::new(()),
            settings_epoch: AtomicU64::new(0),
            settings_write_seq: AtomicU64::new(0),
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
            voice: crate::voice::VoiceController::new(),
            voice_mode: crate::voice::VoiceModeController::new(),
            ssh_remotes: Arc::new(crate::ssh_remote::SshRemoteManager::new()),
        })
    }

    pub fn data_dir(&self) -> Option<PathBuf> {
        lock_or_recover(&self.data_dir).clone()
    }

    pub fn init(&self, opts: InitOptions) -> CoreResult<ClientSettings> {
        let dir = opts
            .data_dir
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .or_else(|| self.default_data_dir.clone());
        let (loaded, recovered_backup) = load_settings_recovering(dir.as_deref())?;
        let log_path = crate::diag_log::init_log_path(dir.as_deref());
        let active_account = if loaded.active_account_id.trim().is_empty()
            || loaded.active_account_id == "default"
        {
            "default"
        } else {
            "[REDACTED]"
        };
        crate::diag_log::log_line(
            "INFO",
            "CORE",
            &format!(
                "init pid={} log={} active_account={} planner_mode={}",
                std::process::id(),
                log_path.display(),
                active_account,
                loaded.planner_mode
            ),
        );
        {
            let mut data_dir = lock_or_recover(&self.data_dir);
            let mut settings = lock_or_recover(&self.settings);
            apply_prevent_sleep(loaded.prevent_sleep);
            self.ssh_remotes.configure_storage(dir.as_deref());
            *data_dir = dir;
            *settings = loaded.clone();
            self.settings_epoch.fetch_add(1, Ordering::Relaxed);
            self.settings_write_seq.fetch_add(1, Ordering::Relaxed);
        }
        if let Some(backup_path) = recovered_backup {
            let warning = format!(
                "Corrupt client_settings.json was moved to {}; loaded default settings.",
                backup_path.display()
            );
            crate::diag_log::log_line("WARN", "CORE", &warning);
            crate::server::append_log(&self.logs, &warning);
            let mut server = lock_or_recover(&self.server);
            if server.status.last_error.is_none() {
                server.status.last_error = Some(warning);
            }
        }
        let reopened = {
            let _lifecycle = lock_or_recover(&self.lifecycle);
            let mut rpcs = lock_or_recover(&self.rpcs);
            if rpcs.is_shutting_down() {
                rpcs.reopen();
                true
            } else {
                false
            }
        };
        if reopened {
            crate::diag_log::log_line("INFO", "CORE", "reopened RPC registry after shutdown");
        }
        Ok(loaded)
    }

    pub fn get_settings(&self) -> ClientSettings {
        lock_or_recover(&self.settings).clone()
    }

    pub fn read_settings(&self) -> CoreResult<ClientSettings> {
        self.read_settings_with(load_settings)
    }

    fn read_settings_with(
        &self,
        load: impl FnOnce(Option<&std::path::Path>) -> std::io::Result<ClientSettings>,
    ) -> CoreResult<ClientSettings> {
        let (dir, start_epoch, start_write_seq) = {
            let dir = lock_or_recover(&self.data_dir).clone();
            let epoch = self.settings_epoch.load(Ordering::Relaxed);
            let write_seq = self.settings_write_seq.load(Ordering::Relaxed);
            (dir, epoch, write_seq)
        };
        let loaded = load(dir.as_deref())?;
        {
            let current_dir = lock_or_recover(&self.data_dir);
            let mut current = lock_or_recover(&self.settings);
            if *current_dir == dir
                && self.settings_epoch.load(Ordering::Relaxed) == start_epoch
                && self.settings_write_seq.load(Ordering::Relaxed) == start_write_seq
                && *current != loaded
            {
                if current.prevent_sleep != loaded.prevent_sleep {
                    apply_prevent_sleep(loaded.prevent_sleep);
                }
                *current = loaded.clone();
                self.settings_epoch.fetch_add(1, Ordering::Relaxed);
            }
        }
        Ok(loaded)
    }

    pub fn save_settings(
        &self,
        before: Option<ClientSettings>,
        next: ClientSettings,
    ) -> CoreResult<ClientSettings> {
        self.save_settings_with(before, next, save_settings, apply_prevent_sleep)
    }

    fn save_settings_with(
        &self,
        before: Option<ClientSettings>,
        next: ClientSettings,
        persist: impl FnOnce(
            Option<&std::path::Path>,
            &ClientSettings,
            &ClientSettings,
        ) -> std::io::Result<ClientSettings>,
        on_prevent_sleep: impl FnOnce(bool),
    ) -> CoreResult<ClientSettings> {
        let _write = lock_or_recover(&self.settings_write);
        let (dir, base, start_epoch) = {
            let dir = lock_or_recover(&self.data_dir).clone();
            let current = lock_or_recover(&self.settings);
            let base = before.unwrap_or_else(|| current.clone());
            let epoch = self.settings_epoch.load(Ordering::Relaxed);
            // Mark a write in flight before releasing locks so an older read_settings
            // that started earlier cannot commit stale data and invalidate this save.
            self.settings_write_seq.fetch_add(1, Ordering::Relaxed);
            (dir, base, epoch)
        };
        let merged = persist(dir.as_deref(), &base, &next)?;
        {
            let current_dir = lock_or_recover(&self.data_dir);
            let mut current = lock_or_recover(&self.settings);
            if *current_dir == dir && self.settings_epoch.load(Ordering::Relaxed) == start_epoch {
                *current = merged.clone();
                self.settings_epoch.fetch_add(1, Ordering::Relaxed);
                on_prevent_sleep(merged.prevent_sleep);
            }
        }
        Ok(merged)
    }

    pub fn get_status(&self) -> ServerStatus {
        lock_or_recover(&self.server).status.clone()
    }

    pub fn get_logs(&self) -> Vec<String> {
        lock_or_recover(&self.logs).iter().cloned().collect()
    }

    #[cfg(test)]
    pub(crate) fn append_log_for_test(&self, line: &str) {
        crate::server::append_log(&self.logs, line);
    }

    pub fn discover_binary(&self) -> Option<String> {
        let settings = self.get_settings();
        discover_language_server_binary_in(
            settings.language_server_path.as_deref(),
            settings.managed_backends_dir.as_deref(),
        )
        .map(|p| p.to_string_lossy().to_string())
    }

    pub fn get_alpha_gate_status(&self) -> crate::region_fix::AlphaGateStatus {
        let settings = self.get_settings();
        let data_dir = lock_or_recover(&self.data_dir).clone();
        let resolved_data_dir = resolve_data_dir(data_dir.as_deref());
        let binary = discover_language_server_binary_in(
            settings.language_server_path.as_deref(),
            settings.managed_backends_dir.as_deref(),
        );
        crate::region_fix::inspect_alpha_gate_status(
            binary.as_deref(),
            Some(resolved_data_dir.as_path()),
        )
    }

    pub fn voice_status(&self) -> crate::voice::VoiceStatus {
        let settings = self.get_settings();
        let data_dir = lock_or_recover(&self.data_dir).clone();
        self.voice.status(&settings, data_dir.as_deref())
    }

    pub fn voice_start_recording(
        &self,
        target_key: String,
    ) -> CoreResult<crate::voice::VoiceState> {
        if self.voice_mode.current_state().phase != "idle" {
            self.voice_mode.stop(&self.events);
        }
        let settings = self.get_settings();
        let data_dir = lock_or_recover(&self.data_dir).clone();
        let client = lock_or_recover(&self.server)
            .running
            .as_ref()
            .map(|r| r.client.clone());
        self.voice.start_recording(
            self.rt.handle(),
            Arc::clone(&self.events),
            target_key,
            settings,
            data_dir,
            client,
        )
    }

    pub fn voice_stop_and_transcribe(&self) -> CoreResult<crate::voice::VoiceState> {
        let settings = self.get_settings();
        let data_dir = lock_or_recover(&self.data_dir).clone();
        self.voice.stop_and_transcribe(
            self.rt.handle(),
            Arc::clone(&self.events),
            settings,
            data_dir,
        )
    }

    pub fn voice_cancel(&self) -> crate::voice::VoiceState {
        self.voice.cancel(&self.events)
    }

    pub fn voice_install_local(
        &self,
        model_id: Option<String>,
    ) -> CoreResult<crate::voice::VoiceState> {
        let settings = self.get_settings();
        let data_dir = lock_or_recover(&self.data_dir).clone();
        self.voice.install_local(
            self.rt.handle(),
            Arc::clone(&self.events),
            model_id,
            settings,
            data_dir,
        )
    }

    pub fn voice_delete_model(&self, model_id: &str) -> CoreResult<bool> {
        let data_dir = lock_or_recover(&self.data_dir).clone();
        self.voice.delete_model(model_id, data_dir.as_deref())
    }

    pub fn voice_mode_status(&self) -> crate::voice::VoiceModeState {
        self.voice_mode.current_state()
    }

    pub fn voice_mode_start(
        &self,
        request: crate::voice::VoiceModeStartRequest,
    ) -> CoreResult<crate::voice::VoiceModeState> {
        if self.voice.current_state().phase != "idle" {
            self.voice.cancel(&self.events);
        }
        let settings = self.get_settings();
        let client = lock_or_recover(&self.server)
            .running
            .as_ref()
            .map(|r| r.client.clone());
        self.voice_mode.start(
            self.rt.handle(),
            Arc::clone(&self.events),
            request,
            settings,
            client,
        )
    }

    pub fn voice_mode_stop(&self) -> crate::voice::VoiceModeState {
        self.voice_mode.stop(&self.events)
    }

    pub fn voice_mode_set_muted(&self, muted: bool) -> crate::voice::VoiceModeState {
        self.voice_mode.set_muted(&self.events, muted)
    }

    pub fn voice_mode_set_speed(&self, speed: f64) -> CoreResult<crate::voice::VoiceModeState> {
        self.voice_mode.set_playback_speed(&self.events, speed)
    }

    pub fn play_notification_sound(
        &self,
        kind: &str,
        volume: f64,
    ) -> crate::sound::SoundPlaybackOutcome {
        let data_dir = resolve_data_dir(lock_or_recover(&self.data_dir).as_deref());
        let (base_url, running_bin) = {
            let s = lock_or_recover(&self.server);
            (
                s.status.base_url.clone(),
                s.status.binary_path.as_deref().map(PathBuf::from),
            )
        };
        let binary_path = running_bin
            .or_else(|| {
                lock_or_recover(&self.settings)
                    .language_server_path
                    .as_deref()
                    .map(PathBuf::from)
            })
            .or_else(|| self.discover_binary().map(PathBuf::from));
        crate::sound::play_notification_sound(
            kind.to_string(),
            volume,
            data_dir,
            base_url,
            binary_path,
            self.rt.handle().clone(),
        )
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
                        out.push_str(&crate::diag_log::redact_line(line));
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
