pub mod audio;
pub mod models;
pub mod stt;

use std::path::{Path, PathBuf};
use std::process::{Output, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;
use tokio::process::{Child, Command};
use tokio::runtime::Handle;
use tokio::sync::watch;
use tokio::task::JoinHandle;

use crate::config::{voice_root_dir, ClientSettings};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::service::{CoreEvent, EventOwner, EventQueue};

use self::audio::{
    list_input_devices, spawn_capture, validate_recorded_audio, CaptureHandle, CaptureOutcome,
    VoiceInputDevice, VOICE_SAMPLE_RATE,
};
use self::models::{
    delete_local_model, discover_sherpa_binary, find_model_spec, install_local_voice,
    is_model_installed, list_model_statuses, model_dir, resolve_model_files, VoiceModelStatus,
    DEFAULT_VOICE_MODEL_ID, SHERPA_RUNTIME_VERSION,
};
use self::stt::{transcribe_local_with_sherpa, transcribe_openai_compatible};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceState {
    /// "idle" | "starting" | "recording" | "transcribing" | "installing" | "cancelling"
    pub phase: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_key: Option<String>,
    pub level: f32,
    pub elapsed_ms: u64,
    pub progress: f32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub generation: u64,
}

impl Default for VoiceState {
    fn default() -> Self {
        Self {
            phase: "idle".to_string(),
            target_key: None,
            level: 0.0,
            elapsed_ms: 0,
            progress: 0.0,
            status_message: None,
            error: None,
            generation: 0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceStatus {
    pub runtime_installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runtime_path: Option<String>,
    pub runtime_version: String,
    pub active_model_id: String,
    pub active_model_installed: bool,
    pub models: Vec<VoiceModelStatus>,
    pub devices: Vec<VoiceInputDevice>,
    pub state: VoiceState,
}

struct FailedRecording {
    target_key: String,
    samples: Vec<i16>,
    elapsed_ms: u64,
}

#[derive(Default)]
struct Inner {
    state: VoiceState,
    generation: u64,
    active_capture: Option<CaptureHandle>,
    cancel_task: Option<watch::Sender<bool>>,
    active_task_gen: Option<u64>,
    active_task: Option<JoinHandle<()>>,
    last_failed_recording: Option<FailedRecording>,
    #[cfg(test)]
    test_transcripts: Vec<(String, String)>,
}

pub struct VoiceController {
    inner: Arc<Mutex<Inner>>,
}

impl Default for VoiceController {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
type StatusProbe = fn(&ClientSettings, &Path) -> (Option<PathBuf>, Vec<VoiceInputDevice>);

#[cfg(test)]
thread_local! {
    pub(crate) static TEST_STATUS_PROBE: std::cell::Cell<Option<StatusProbe>> =
        const { std::cell::Cell::new(None) };
}

fn probe_status_environment(
    settings: &ClientSettings,
    root: &Path,
) -> (Option<PathBuf>, Vec<VoiceInputDevice>) {
    (
        discover_sherpa_binary(settings.voice_runtime_path.as_deref(), root),
        list_input_devices(),
    )
}

pub(super) enum CommandOutcome {
    Exited(Output),
    Cancelled,
    TimedOut,
    SpawnFailed(std::io::Error),
    WaitFailed(std::io::Error),
}

async fn kill_and_reap(
    child: &mut Child,
    stdout_task: JoinHandle<Vec<u8>>,
    stderr_task: JoinHandle<Vec<u8>>,
) {
    let _ = child.kill().await;
    let _ = child.wait().await;
    stdout_task.abort();
    stderr_task.abort();
    let _ = stdout_task.await;
    let _ = stderr_task.await;
}

const MAX_COMMAND_OUTPUT_BYTES: usize = 4 * 1024 * 1024;

async fn read_pipe_bounded<R: tokio::io::AsyncRead + Unpin>(
    reader: &mut R,
    limit: usize,
) -> Vec<u8> {
    let mut buf = Vec::new();
    if reader.take(limit as u64).read_to_end(&mut buf).await.is_err() || buf.len() < limit {
        return buf;
    }
    let mut discard = [0_u8; 8192];
    while matches!(reader.read(&mut discard).await, Ok(n) if n > 0) {}
    buf
}

pub(super) async fn run_command_cancellable(
    mut cmd: Command,
    timeout: Option<Duration>,
    cancel_rx: &mut watch::Receiver<bool>,
) -> CommandOutcome {
    if *cancel_rx.borrow() {
        return CommandOutcome::Cancelled;
    }
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let mut child = match cmd.spawn() {
        Ok(child) => child,
        Err(err) => return CommandOutcome::SpawnFailed(err),
    };

    let mut stdout_pipe = child.stdout.take();
    let mut stderr_pipe = child.stderr.take();
    let stdout_task = tokio::spawn(async move {
        match stdout_pipe {
            Some(ref mut out) => read_pipe_bounded(out, MAX_COMMAND_OUTPUT_BYTES).await,
            None => Vec::new(),
        }
    });
    let stderr_task = tokio::spawn(async move {
        match stderr_pipe {
            Some(ref mut err) => read_pipe_bounded(err, MAX_COMMAND_OUTPUT_BYTES).await,
            None => Vec::new(),
        }
    });

    let status = if let Some(limit) = timeout {
        tokio::select! {
            biased;
            _ = cancel_rx.changed() => {
                kill_and_reap(&mut child, stdout_task, stderr_task).await;
                return CommandOutcome::Cancelled;
            }
            res = tokio::time::timeout(limit, child.wait()) => match res {
                Ok(Ok(status)) => status,
                Ok(Err(err)) => {
                    kill_and_reap(&mut child, stdout_task, stderr_task).await;
                    return CommandOutcome::WaitFailed(err);
                }
                Err(_) => {
                    kill_and_reap(&mut child, stdout_task, stderr_task).await;
                    return CommandOutcome::TimedOut;
                }
            }
        }
    } else {
        tokio::select! {
            biased;
            _ = cancel_rx.changed() => {
                kill_and_reap(&mut child, stdout_task, stderr_task).await;
                return CommandOutcome::Cancelled;
            }
            res = child.wait() => match res {
                Ok(status) => status,
                Err(err) => {
                    kill_and_reap(&mut child, stdout_task, stderr_task).await;
                    return CommandOutcome::WaitFailed(err);
                }
            }
        }
    };

    let stdout = stdout_task.await.unwrap_or_default();
    let stderr = stderr_task.await.unwrap_or_default();
    CommandOutcome::Exited(Output {
        status,
        stdout,
        stderr,
    })
}

pub(super) fn apply_no_window_tokio(cmd: &mut Command) {
    #[cfg(target_os = "windows")]
    {
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = cmd;
    }
}

const MAX_MTIME_DEPTH: usize = 4;

pub(super) fn newest_entry_mtime(dir: &Path) -> Option<SystemTime> {
    let meta = std::fs::symlink_metadata(dir).ok()?;
    if meta.file_type().is_symlink() {
        return None;
    }
    let mut newest = meta.modified().ok();
    collect_newest_mtime(dir, MAX_MTIME_DEPTH, &mut newest);
    newest
}

fn collect_newest_mtime(dir: &Path, depth: usize, newest: &mut Option<SystemTime>) {
    if depth == 0 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if let Ok(mtime) = meta.modified() {
            *newest = Some(match *newest {
                Some(prev) => prev.max(mtime),
                None => mtime,
            });
        }
        if meta.is_dir() {
            collect_newest_mtime(&path, depth - 1, newest);
        }
    }
}

pub(super) fn is_dir_older_than(dir: &Path, max_age: Duration) -> bool {
    if max_age.is_zero() {
        return true;
    }
    let Some(mtime) = newest_entry_mtime(dir) else {
        return false;
    };
    SystemTime::now()
        .duration_since(mtime)
        .is_ok_and(|age| age >= max_age)
}

impl VoiceController {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(Mutex::new(Inner::default())),
        }
    }

    pub fn current_state(&self) -> VoiceState {
        lock_or_recover(&self.inner).state.clone()
    }

    pub fn has_failed_recording(&self) -> bool {
        lock_or_recover(&self.inner).last_failed_recording.is_some()
    }

    pub fn status(&self, settings: &ClientSettings, data_dir: Option<&Path>) -> VoiceStatus {
        let root = voice_root_dir(data_dir);
        let probe = probe_status_environment;
        #[cfg(test)]
        let probe = TEST_STATUS_PROBE.get().unwrap_or(probe);
        let (runtime, devices) = probe(settings, &root);
        let active_model_id = effective_model_id(&settings.voice_model_id);
        let active_model_installed = is_model_installed(&root, &active_model_id);
        let models = list_model_statuses(&root);
        let state = self.current_state();

        VoiceStatus {
            runtime_installed: runtime.is_some(),
            runtime_path: runtime.map(|p| p.to_string_lossy().into_owned()),
            runtime_version: SHERPA_RUNTIME_VERSION.to_string(),
            active_model_id,
            active_model_installed,
            models,
            devices,
            state,
        }
    }

    pub(crate) fn start_recording(
        &self,
        rt: &Handle,
        events: Arc<Mutex<EventQueue>>,
        target_key: String,
        settings: ClientSettings,
        data_dir: Option<PathBuf>,
    ) -> CoreResult<VoiceState> {
        let normalized_target = if target_key.trim().is_empty() {
            "main".to_string()
        } else {
            target_key.trim().to_string()
        };

        // Pre-validate STT configuration before grabbing the microphone so the user gets an immediate error.
        let root = voice_root_dir(data_dir.as_deref());
        validate_engine_ready(&settings, &root)?;

        let generation = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase != "idle" {
                return Err(CoreError::InvalidInput(format!(
                    "Voice input is currently busy ({}).",
                    inner.state.phase
                )));
            }
            inner.generation = inner.generation.wrapping_add(1);
            let generation = inner.generation;
            inner.state = VoiceState {
                phase: "starting".to_string(),
                target_key: Some(normalized_target.clone()),
                generation,
                ..VoiceState::default()
            };
            generation
        };

        let inner_for_progress = Arc::clone(&self.inner);
        let events_for_progress = Arc::clone(&events);
        let capture = match spawn_capture(
            settings.voice_input_device.clone(),
            move |level, elapsed_ms| {
                let next_state = {
                    let mut inner = lock_or_recover(&inner_for_progress);
                    if inner.generation != generation || inner.state.phase != "recording" {
                        return;
                    }
                    inner.state.level = level;
                    inner.state.elapsed_ms = elapsed_ms;
                    inner.state.clone()
                };
                emit_state(&events_for_progress, next_state);
            },
        ) {
            Ok(capture) => capture,
            Err(err) => {
                set_idle_if_gen(&self.inner, generation, None);
                return Err(err);
            }
        };

        let next_state = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.generation != generation || inner.state.phase != "starting" {
                drop(inner);
                capture.cancel_and_join();
                return Err(CoreError::InvalidInput(
                    "Voice input start was cancelled.".to_string(),
                ));
            }
            inner.active_capture = Some(capture);
            inner.state = VoiceState {
                phase: "recording".to_string(),
                target_key: Some(normalized_target.clone()),
                level: 0.0,
                elapsed_ms: 0,
                progress: 0.0,
                status_message: None,
                error: None,
                generation,
            };
            inner.state.clone()
        };

        emit_state(&events, next_state.clone());

        // Watch for automatic stop at max duration or unexpected device disconnect.
        let inner_watch = Arc::clone(&self.inner);
        let events_watch = Arc::clone(&events);
        let rt_watch = rt.clone();
        rt.spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(150)).await;
                let maybe_outcome = {
                    let mut inner = lock_or_recover(&inner_watch);
                    if inner.generation != generation || inner.state.phase != "recording" {
                        return;
                    }
                    let finished = inner
                        .active_capture
                        .as_ref()
                        .is_some_and(CaptureHandle::is_finished);
                    if !finished {
                        None
                    } else {
                        inner
                            .active_capture
                            .as_mut()
                            .and_then(CaptureHandle::take_result)
                            .inspect(|_| {
                                inner.active_capture = None;
                            })
                    }
                };

                if let Some(outcome_res) = maybe_outcome {
                    match outcome_res {
                        Ok(outcome) if outcome.hit_max_duration && !outcome.samples.is_empty() => {
                            launch_transcription(
                                &rt_watch,
                                inner_watch,
                                events_watch,
                                generation,
                                normalized_target,
                                outcome.samples,
                                settings,
                                root,
                            );
                        }
                        Ok(_) => {
                            let state = set_idle_if_gen(
                                &inner_watch,
                                generation,
                                Some("Microphone disconnected during recording.".to_string()),
                            );
                            if let Some(state) = state {
                                emit_state(&events_watch, state);
                            }
                        }
                        Err(err) => {
                            let state =
                                set_idle_if_gen(&inner_watch, generation, Some(err.to_string()));
                            if let Some(state) = state {
                                emit_state(&events_watch, state);
                            }
                        }
                    }
                    return;
                }
            }
        });

        Ok(next_state)
    }

    pub(crate) fn stop_and_transcribe(
        &self,
        rt: &Handle,
        events: Arc<Mutex<EventQueue>>,
        settings: ClientSettings,
        data_dir: Option<PathBuf>,
    ) -> CoreResult<VoiceState> {
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let root = voice_root_dir(data_dir.as_deref());
        let next_state = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase != "recording" {
                return Ok(inner.state.clone());
            }
            let Some(capture) = inner.active_capture.take() else {
                inner.state = VoiceState {
                    generation: inner.generation,
                    ..VoiceState::default()
                };
                return Ok(inner.state.clone());
            };
            capture.request_stop();
            let target_key = inner
                .state
                .target_key
                .clone()
                .unwrap_or_else(|| "main".to_string());
            let elapsed_ms = inner.state.elapsed_ms;
            inner.generation = inner.generation.wrapping_add(1);
            let generation = inner.generation;
            inner.cancel_task = Some(cancel_tx);
            inner.active_task_gen = Some(generation);
            inner.state = VoiceState {
                phase: "transcribing".to_string(),
                target_key: Some(target_key.clone()),
                level: 0.0,
                elapsed_ms,
                progress: 0.0,
                status_message: Some("Transcribing speech…".to_string()),
                error: None,
                generation,
            };
            let state_snapshot = inner.state.clone();
            let inner_arc = Arc::clone(&self.inner);
            let events_task = Arc::clone(&events);
            let handle = rt.spawn(async move {
                let guard = TaskExitGuard {
                    inner: Arc::clone(&inner_arc),
                    events: Arc::clone(&events_task),
                    task_gen: generation,
                    finished: false,
                };
                if let Some(state) = current_state_if_gen(&inner_arc, generation, "transcribing") {
                    emit_state(&events_task, state);
                }
                let finish_res = tokio::task::spawn_blocking(capture_finish(capture)).await;
                let samples = match finish_res {
                    Ok(Ok(CaptureOutcome { samples, .. })) => samples,
                    Ok(Err(err)) => {
                        guard.finish(Some(err.to_string()));
                        return;
                    }
                    Err(err) => {
                        guard.finish(Some(format!("Audio capture task failed: {err}")));
                        return;
                    }
                };

                if *cancel_rx.borrow() || !is_current_gen(&inner_arc, generation) {
                    guard.finish(None);
                    return;
                }

                let error = run_transcription_task(
                    inner_arc,
                    events_task,
                    generation,
                    target_key,
                    elapsed_ms,
                    samples,
                    settings,
                    root,
                    cancel_rx,
                )
                .await;
                guard.finish(error);
            });
            inner.active_task = Some(handle);
            state_snapshot
        };

        Ok(next_state)
    }

    #[allow(dead_code)]
    pub(crate) fn retry_last_transcription(
        &self,
        rt: &Handle,
        events: Arc<Mutex<EventQueue>>,
        settings: ClientSettings,
        data_dir: Option<PathBuf>,
    ) -> CoreResult<VoiceState> {
        let root = voice_root_dir(data_dir.as_deref());
        validate_engine_ready(&settings, &root)?;

        let (cancel_tx, cancel_rx) = watch::channel(false);
        let next_state = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase != "idle" {
                return Err(CoreError::InvalidInput(format!(
                    "Voice input is currently busy ({}).",
                    inner.state.phase
                )));
            }
            let Some(failed) = inner.last_failed_recording.take() else {
                return Err(CoreError::InvalidInput(
                    "No failed recording available to retry.".to_string(),
                ));
            };
            inner.generation = inner.generation.wrapping_add(1);
            let generation = inner.generation;
            inner.cancel_task = Some(cancel_tx);
            inner.active_task_gen = Some(generation);
            inner.state = VoiceState {
                phase: "transcribing".to_string(),
                target_key: Some(failed.target_key.clone()),
                level: 0.0,
                elapsed_ms: failed.elapsed_ms,
                progress: 0.0,
                status_message: Some("Transcribing speech…".to_string()),
                error: None,
                generation,
            };
            let state_snapshot = inner.state.clone();
            let inner_arc = Arc::clone(&self.inner);
            let events_task = Arc::clone(&events);
            let handle = rt.spawn(async move {
                let guard = TaskExitGuard {
                    inner: Arc::clone(&inner_arc),
                    events: Arc::clone(&events_task),
                    task_gen: generation,
                    finished: false,
                };
                if let Some(state) = current_state_if_gen(&inner_arc, generation, "transcribing") {
                    emit_state(&events_task, state);
                }
                let error = run_transcription_task(
                    inner_arc,
                    events_task,
                    generation,
                    failed.target_key,
                    failed.elapsed_ms,
                    failed.samples,
                    settings,
                    root,
                    cancel_rx,
                )
                .await;
                guard.finish(error);
            });
            inner.active_task = Some(handle);
            state_snapshot
        };

        Ok(next_state)
    }

    pub(crate) fn cancel(&self, events: &Mutex<EventQueue>) -> VoiceState {
        let (capture, cancel_tx, state) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            let capture = inner.active_capture.take();
            let cancel_tx = inner.cancel_task.take();
            inner.last_failed_recording = None;
            if inner.active_task_gen.is_some() {
                inner.state = VoiceState {
                    phase: "cancelling".to_string(),
                    status_message: Some("Cancelling…".to_string()),
                    generation: inner.generation,
                    ..VoiceState::default()
                };
            } else {
                inner.state = VoiceState {
                    generation: inner.generation,
                    ..VoiceState::default()
                };
            }
            (capture, cancel_tx, inner.state.clone())
        };
        if let Some(tx) = cancel_tx {
            let _ = tx.send(true);
        }
        if let Some(capture) = capture {
            capture.request_cancel();
            std::thread::spawn(move || {
                capture.cancel_and_join();
            });
        }
        emit_state(events, state.clone());
        state
    }

    pub(crate) fn install_local(
        &self,
        rt: &Handle,
        events: Arc<Mutex<EventQueue>>,
        model_id: Option<String>,
        settings: ClientSettings,
        data_dir: Option<PathBuf>,
    ) -> CoreResult<VoiceState> {
        let resolved_model = effective_model_id(
            model_id
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(&settings.voice_model_id),
        );
        if find_model_spec(&resolved_model).is_none() {
            return Err(CoreError::InvalidInput(format!(
                "Unknown voice model: {resolved_model}"
            )));
        }

        let root = voice_root_dir(data_dir.as_deref());
        let runtime_override = settings.voice_runtime_path.clone();

        self.install_local_with(rt, events, move |cancel_rx, on_progress| async move {
            install_local_voice(
                &root,
                &resolved_model,
                runtime_override.as_deref(),
                cancel_rx,
                &on_progress,
            )
            .await
        })
    }

    fn install_local_with<F, Fut>(
        &self,
        rt: &Handle,
        events: Arc<Mutex<EventQueue>>,
        runner: F,
    ) -> CoreResult<VoiceState>
    where
        F: FnOnce(watch::Receiver<bool>, Box<dyn Fn(f32, String) + Send + Sync>) -> Fut
            + Send
            + 'static,
        Fut: std::future::Future<Output = CoreResult<()>> + Send + 'static,
    {
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let next_state = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase != "idle" {
                return Err(CoreError::InvalidInput(format!(
                    "Voice input is currently busy ({}).",
                    inner.state.phase
                )));
            }
            inner.generation = inner.generation.wrapping_add(1);
            let generation = inner.generation;
            inner.cancel_task = Some(cancel_tx);
            inner.active_task_gen = Some(generation);
            inner.state = VoiceState {
                phase: "installing".to_string(),
                target_key: None,
                level: 0.0,
                elapsed_ms: 0,
                progress: 0.0,
                status_message: Some("Preparing download…".to_string()),
                error: None,
                generation,
            };
            let state_snapshot = inner.state.clone();
            let inner_arc = Arc::clone(&self.inner);
            let events_task = Arc::clone(&events);
            let handle = rt.spawn(async move {
                let guard = TaskExitGuard {
                    inner: Arc::clone(&inner_arc),
                    events: Arc::clone(&events_task),
                    task_gen: generation,
                    finished: false,
                };
                if let Some(state) = current_state_if_gen(&inner_arc, generation, "installing") {
                    emit_state(&events_task, state);
                }
                let inner_prog = Arc::clone(&inner_arc);
                let events_prog = Arc::clone(&events_task);
                let on_progress: Box<dyn Fn(f32, String) + Send + Sync> =
                    Box::new(move |progress, message| {
                        let state = {
                            let mut inner = lock_or_recover(&inner_prog);
                            if inner.generation != generation || inner.state.phase != "installing" {
                                return;
                            }
                            inner.state.progress = progress;
                            inner.state.status_message = Some(message);
                            inner.state.clone()
                        };
                        emit_state(&events_prog, state);
                    });
                let result = runner(cancel_rx, on_progress).await;

                let error = match result {
                    Ok(()) => None,
                    Err(CoreError::InvalidInput(ref msg)) if msg == "Cancelled" => None,
                    Err(err) => Some(err.to_string()),
                };
                guard.finish(error);
            });
            inner.active_task = Some(handle);
            state_snapshot
        };

        Ok(next_state)
    }

    pub fn delete_model(&self, model_id: &str, data_dir: Option<&Path>) -> CoreResult<bool> {
        {
            let inner = lock_or_recover(&self.inner);
            if inner.state.phase != "idle" {
                return Err(CoreError::InvalidInput(
                    "Cannot delete a model while voice input is active.".to_string(),
                ));
            }
        }
        delete_local_model(model_id, &voice_root_dir(data_dir))
    }

    pub fn shutdown(&self) {
        let (capture, cancel_tx, active_task) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            inner.active_task_gen = None;
            let active_task = inner.active_task.take();
            inner.last_failed_recording = None;
            inner.state = VoiceState {
                generation: inner.generation,
                ..VoiceState::default()
            };
            (
                inner.active_capture.take(),
                inner.cancel_task.take(),
                active_task,
            )
        };
        if let Some(tx) = cancel_tx {
            let _ = tx.send(true);
        }
        if let Some(task) = active_task {
            task.abort();
        }
        if let Some(capture) = capture {
            capture.cancel_and_join();
        }
    }
}

struct TaskExitGuard {
    inner: Arc<Mutex<Inner>>,
    events: Arc<Mutex<EventQueue>>,
    task_gen: u64,
    finished: bool,
}

impl TaskExitGuard {
    fn finish(mut self, error: Option<String>) {
        self.finished = true;
        if let Some(state) = finish_task_slot(&self.inner, self.task_gen, error) {
            emit_state(&self.events, state);
        }
    }
}

impl Drop for TaskExitGuard {
    fn drop(&mut self) {
        if !self.finished {
            if let Some(state) = finish_task_slot(&self.inner, self.task_gen, None) {
                emit_state(&self.events, state);
            }
        }
    }
}

fn finish_task_slot(
    inner: &Mutex<Inner>,
    task_gen: u64,
    error: Option<String>,
) -> Option<VoiceState> {
    let mut guard = lock_or_recover(inner);
    if guard.active_task_gen != Some(task_gen) {
        return None;
    }
    guard.active_task_gen = None;
    guard.active_task = None;
    guard.cancel_task = None;
    guard.active_capture = None;
    let shown_error = if guard.generation == task_gen {
        error
    } else {
        None
    };
    guard.state = VoiceState {
        error: shown_error,
        generation: guard.generation,
        ..VoiceState::default()
    };
    Some(guard.state.clone())
}

fn current_state_if_gen(inner: &Mutex<Inner>, generation: u64, phase: &str) -> Option<VoiceState> {
    let guard = lock_or_recover(inner);
    if guard.generation == generation && guard.state.phase == phase {
        Some(guard.state.clone())
    } else {
        None
    }
}

fn capture_finish(capture: CaptureHandle) -> impl FnOnce() -> CoreResult<CaptureOutcome> {
    move || capture.finish()
}

fn effective_model_id(raw: &str) -> String {
    let trimmed = raw.trim();
    if !trimmed.is_empty() && find_model_spec(trimmed).is_some() {
        trimmed.to_string()
    } else {
        DEFAULT_VOICE_MODEL_ID.to_string()
    }
}

fn validate_engine_ready(settings: &ClientSettings, voice_root: &Path) -> CoreResult<()> {
    if settings.voice_engine == "openai_compatible" {
        stt::validate_api_url(&settings.voice_api_url)?;
        return Ok(());
    }
    let runtime = discover_sherpa_binary(settings.voice_runtime_path.as_deref(), voice_root);
    if runtime.is_none() {
        return Err(CoreError::InvalidInput(
            "Local speech engine is not installed yet. Click Install to download it.".to_string(),
        ));
    }
    let model_id = effective_model_id(&settings.voice_model_id);
    if !is_model_installed(voice_root, &model_id) {
        return Err(CoreError::InvalidInput(format!(
            "Voice model '{model_id}' is not installed yet. Click Install to download it."
        )));
    }
    Ok(())
}

fn is_current_gen(inner: &Mutex<Inner>, generation: u64) -> bool {
    lock_or_recover(inner).generation == generation
}

fn set_idle_if_gen(
    inner: &Mutex<Inner>,
    generation: u64,
    error: Option<String>,
) -> Option<VoiceState> {
    let mut guard = lock_or_recover(inner);
    if guard.generation != generation {
        return None;
    }
    guard.cancel_task = None;
    guard.active_capture = None;
    guard.state = VoiceState {
        error,
        generation: guard.generation,
        ..VoiceState::default()
    };
    Some(guard.state.clone())
}

fn save_failed_recording(
    inner: &Mutex<Inner>,
    generation: u64,
    target_key: String,
    samples: Vec<i16>,
    elapsed_ms: u64,
) {
    let mut guard = lock_or_recover(inner);
    if guard.generation == generation {
        guard.last_failed_recording = Some(FailedRecording {
            target_key,
            samples,
            elapsed_ms,
        });
    }
}

fn clear_failed_recording(inner: &Mutex<Inner>, generation: u64) {
    let mut guard = lock_or_recover(inner);
    if guard.generation == generation {
        guard.last_failed_recording = None;
    }
}

#[allow(clippy::too_many_arguments)]
fn launch_transcription(
    rt: &Handle,
    inner: Arc<Mutex<Inner>>,
    events: Arc<Mutex<EventQueue>>,
    old_generation: u64,
    target_key: String,
    samples: Vec<i16>,
    settings: ClientSettings,
    root: PathBuf,
) {
    let (cancel_tx, cancel_rx) = watch::channel(false);
    let mut guard = lock_or_recover(&inner);
    if guard.generation != old_generation {
        return;
    }
    let elapsed_ms = guard.state.elapsed_ms;
    guard.generation = guard.generation.wrapping_add(1);
    let generation = guard.generation;
    guard.cancel_task = Some(cancel_tx);
    guard.active_task_gen = Some(generation);
    guard.state = VoiceState {
        phase: "transcribing".to_string(),
        target_key: Some(target_key.clone()),
        level: 0.0,
        elapsed_ms,
        progress: 0.0,
        status_message: Some("Transcribing speech…".to_string()),
        error: None,
        generation,
    };
    let inner_task = Arc::clone(&inner);
    let events_task = Arc::clone(&events);
    let handle = rt.spawn(async move {
        let task_guard = TaskExitGuard {
            inner: Arc::clone(&inner_task),
            events: Arc::clone(&events_task),
            task_gen: generation,
            finished: false,
        };
        if let Some(state) = current_state_if_gen(&inner_task, generation, "transcribing") {
            emit_state(&events_task, state);
        }
        let error = run_transcription_task(
            inner_task,
            events_task,
            generation,
            target_key,
            elapsed_ms,
            samples,
            settings,
            root,
            cancel_rx,
        )
        .await;
        task_guard.finish(error);
    });
    guard.active_task = Some(handle);
}

#[allow(clippy::too_many_arguments)]
async fn run_transcription_task(
    inner: Arc<Mutex<Inner>>,
    events: Arc<Mutex<EventQueue>>,
    generation: u64,
    target_key: String,
    elapsed_ms: u64,
    samples: Vec<i16>,
    settings: ClientSettings,
    root: PathBuf,
    cancel_rx: watch::Receiver<bool>,
) -> Option<String> {
    if let Err(msg) = validate_recorded_audio(&samples, VOICE_SAMPLE_RATE) {
        clear_failed_recording(&inner, generation);
        return Some(msg);
    }

    let result = if settings.voice_engine == "openai_compatible" {
        transcribe_openai_compatible(
            &settings.voice_api_url,
            &settings.voice_api_model,
            &settings.voice_language,
            &settings.voice_api_key,
            &samples,
            cancel_rx,
        )
        .await
    } else {
        let model_id = effective_model_id(&settings.voice_model_id);
        let Some(spec) = find_model_spec(&model_id) else {
            save_failed_recording(&inner, generation, target_key, samples, elapsed_ms);
            return Some("Selected voice model is invalid.".into());
        };
        let Some(binary) = discover_sherpa_binary(settings.voice_runtime_path.as_deref(), &root)
        else {
            save_failed_recording(&inner, generation, target_key, samples, elapsed_ms);
            return Some("Local speech engine is not installed.".to_string());
        };
        let Some(files) = resolve_model_files(&model_dir(&root, spec.id), spec.kind) else {
            save_failed_recording(&inner, generation, target_key, samples, elapsed_ms);
            return Some("Selected voice model files are missing.".to_string());
        };
        transcribe_local_with_sherpa(
            &binary,
            &files,
            &samples,
            &settings.voice_language,
            cancel_rx,
        )
        .await
    };

    if !is_current_gen(&inner, generation) {
        return None;
    }

    match result {
        Ok(text) => {
            let trimmed = text.trim().to_string();
            if trimmed.is_empty() {
                save_failed_recording(&inner, generation, target_key, samples, elapsed_ms);
                Some("No speech recognized. Try speaking closer to the microphone.".to_string())
            } else {
                clear_failed_recording(&inner, generation);
                #[cfg(test)]
                lock_or_recover(&inner)
                    .test_transcripts
                    .push((target_key.clone(), trimmed.clone()));
                emit_event(
                    &events,
                    CoreEvent::VoiceTranscript {
                        target_key,
                        text: trimmed,
                        generation,
                    },
                );
                None
            }
        }
        Err(CoreError::InvalidInput(ref msg)) if msg == "Transcription cancelled" => {
            clear_failed_recording(&inner, generation);
            None
        }
        Err(err) => {
            save_failed_recording(&inner, generation, target_key, samples, elapsed_ms);
            Some(err.to_string())
        }
    }
}

fn emit_state(events: &Mutex<EventQueue>, state: VoiceState) {
    emit_event(events, CoreEvent::VoiceState { state });
}

fn emit_event(events: &Mutex<EventQueue>, event: CoreEvent) {
    let wakeup = lock_or_recover(events).push_owned(EventOwner::Global, event);
    EventQueue::notify_wakeup(events, wakeup);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_engine_ready_checks_local_and_api_settings() {
        let dir = tempfile::tempdir().unwrap();
        let mut settings = ClientSettings {
            voice_engine: "local".to_string(),
            ..ClientSettings::default()
        };
        assert!(validate_engine_ready(&settings, dir.path()).is_err());

        // Set up dummy runtime binary and ready marker + required model files.
        let bin = dir.path().join(models::sherpa_exe_name());
        std::fs::write(&bin, b"bin").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = std::fs::metadata(&bin).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&bin, perms).unwrap();
        }
        settings.voice_runtime_path = Some(bin.to_string_lossy().into_owned());
        settings.voice_model_id = "whisper-tiny".to_string();
        assert!(validate_engine_ready(&settings, dir.path()).is_err());

        let mdir = model_dir(dir.path(), "whisper-tiny");
        std::fs::create_dir_all(&mdir).unwrap();
        std::fs::write(mdir.join("tiny-encoder.int8.onnx"), b"e").unwrap();
        std::fs::write(mdir.join("tiny-decoder.int8.onnx"), b"d").unwrap();
        std::fs::write(mdir.join("tiny-tokens.txt"), b"t").unwrap();
        std::fs::write(mdir.join(".ready"), b"ok\n").unwrap();
        assert!(validate_engine_ready(&settings, dir.path()).is_ok());

        settings.voice_engine = "openai_compatible".to_string();
        settings.voice_api_url = "http://example.com/v1/audio/transcriptions".to_string();
        assert!(validate_engine_ready(&settings, dir.path()).is_err());
        settings.voice_api_url = "https://api.groq.com/openai/v1/audio/transcriptions".to_string();
        assert!(validate_engine_ready(&settings, dir.path()).is_ok());
    }

    #[test]
    fn cancel_is_idempotent_and_delete_model_rejects_active_phase() {
        let controller = VoiceController::new();
        let events = Mutex::new(EventQueue::default());
        let s1 = controller.cancel(&events);
        let s2 = controller.cancel(&events);
        assert_eq!(s1.phase, "idle");
        assert_eq!(s2.phase, "idle");

        {
            let mut inner = lock_or_recover(&controller.inner);
            inner.state.phase = "recording".to_string();
            inner.state.target_key = Some("main".to_string());
        }
        let dir = tempfile::tempdir().unwrap();
        assert!(controller
            .delete_model("whisper-tiny", Some(dir.path()))
            .is_err());

        let after_cancel = controller.cancel(&events);
        assert_eq!(after_cancel.phase, "idle");
        assert!(!controller
            .delete_model("whisper-tiny", Some(dir.path()))
            .unwrap());
    }

    #[tokio::test]
    async fn cancel_keeps_cancelling_phase_until_task_exits() {
        let controller = VoiceController::new();
        let events = Arc::new(Mutex::new(EventQueue::default()));
        let dir = tempfile::tempdir().unwrap();
        let started = Arc::new(tokio::sync::Notify::new());
        let started_wait = Arc::clone(&started);
        let (release_tx, release_rx) = tokio::sync::oneshot::channel::<()>();

        let initial = controller
            .install_local_with(
                &Handle::current(),
                Arc::clone(&events),
                move |mut cancel_rx, _on_progress| async move {
                    started.notify_one();
                    let _ = cancel_rx.changed().await;
                    let _ = release_rx.await;
                    Err(CoreError::InvalidInput("Cancelled".to_string()))
                },
            )
            .unwrap();
        assert_eq!(initial.phase, "installing");

        tokio::time::timeout(Duration::from_secs(10), started_wait.notified())
            .await
            .expect("install task did not start");

        let cancelling = controller.cancel(&events);
        assert_eq!(cancelling.phase, "cancelling");
        assert_eq!(controller.current_state().phase, "cancelling");

        // Second install, delete, and repeated cancel must respect cancelling phase.
        let second = controller.install_local(
            &Handle::current(),
            Arc::clone(&events),
            Some("whisper-tiny".to_string()),
            ClientSettings::default(),
            Some(dir.path().to_path_buf()),
        );
        assert!(second.is_err());
        assert!(controller
            .delete_model("whisper-tiny", Some(dir.path()))
            .is_err());
        assert_eq!(controller.cancel(&events).phase, "cancelling");

        release_tx.send(()).unwrap();

        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while controller.current_state().phase != "idle" {
            assert!(
                tokio::time::Instant::now() < deadline,
                "voice controller stayed in {}",
                controller.current_state().phase
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(!controller
            .delete_model("whisper-tiny", Some(dir.path()))
            .unwrap());
    }

    #[tokio::test]
    async fn shutdown_aborts_active_task() {
        struct DropSignal(Option<tokio::sync::oneshot::Sender<()>>);
        impl Drop for DropSignal {
            fn drop(&mut self) {
                if let Some(tx) = self.0.take() {
                    let _ = tx.send(());
                }
            }
        }

        let controller = VoiceController::new();
        let events = Arc::new(Mutex::new(EventQueue::default()));
        let started = Arc::new(tokio::sync::Notify::new());
        let started_wait = Arc::clone(&started);
        let (dropped_tx, dropped_rx) = tokio::sync::oneshot::channel::<()>();

        let initial = controller
            .install_local_with(
                &Handle::current(),
                Arc::clone(&events),
                move |_cancel_rx, _on_progress| async move {
                    let _guard = DropSignal(Some(dropped_tx));
                    started.notify_one();
                    // Deliberately ignore cancel_rx to prove shutdown aborts the task.
                    std::future::pending::<()>().await;
                    Ok(())
                },
            )
            .unwrap();
        assert_eq!(initial.phase, "installing");

        tokio::time::timeout(Duration::from_secs(10), started_wait.notified())
            .await
            .expect("install task did not start");

        controller.shutdown();
        tokio::time::timeout(Duration::from_secs(5), dropped_rx)
            .await
            .expect("shutdown did not abort active_task")
            .unwrap();
        assert_eq!(controller.current_state().phase, "idle");
    }

    #[tokio::test]
    async fn last_failed_recording_is_kept_for_retry() {
        let controller = VoiceController::new();
        let events = Arc::new(Mutex::new(EventQueue::default()));
        let dir = tempfile::tempdir().unwrap();
        let voice_root = voice_root_dir(Some(dir.path()));
        let samples: Vec<i16> = (0..16_000)
            .map(|i| if i % 2 == 0 { 2_000 } else { -2_000 })
            .collect();
        let settings = ClientSettings {
            voice_engine: "local".to_string(),
            voice_model_id: "whisper-tiny".to_string(),
            ..ClientSettings::default()
        };

        {
            let mut inner = lock_or_recover(&controller.inner);
            inner.generation = 1;
            inner.state.phase = "recording".to_string();
            inner.state.elapsed_ms = 1_000;
        }
        launch_transcription(
            &Handle::current(),
            Arc::clone(&controller.inner),
            Arc::clone(&events),
            1,
            "main".to_string(),
            samples,
            settings.clone(),
            voice_root.clone(),
        );

        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while controller.current_state().phase != "idle" {
            assert!(
                tokio::time::Instant::now() < deadline,
                "transcription task did not finish"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(controller.current_state().error.is_some());
        assert!(controller.has_failed_recording());

        // Retrying before engine is ready must fail without dropping the saved buffer.
        assert!(controller
            .retry_last_transcription(
                &Handle::current(),
                Arc::clone(&events),
                settings.clone(),
                Some(dir.path().to_path_buf()),
            )
            .is_err());
        assert!(controller.has_failed_recording());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let bin = dir.path().join(models::sherpa_exe_name());
            let mode_file = dir.path().join("sherpa.mode");
            let script = format!(
                "#!/bin/sh\n\
                 mode=$(cat \"{mode_file}\")\n\
                 if [ \"$mode\" = \"fail\" ]; then\n\
                   echo \"boom\" >&2\n\
                   exit 1\n\
                 elif [ \"$mode\" = \"empty\" ]; then\n\
                   echo '{{\"text\":\"   \"}}'\n\
                 else\n\
                   echo '{{\"text\":\"hello retry\"}}'\n\
                 fi\n",
                mode_file = mode_file.display()
            );
            std::fs::write(&bin, script).unwrap();
            let mut perms = std::fs::metadata(&bin).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&bin, perms).unwrap();

            let mdir = model_dir(&voice_root, "whisper-tiny");
            std::fs::create_dir_all(&mdir).unwrap();
            std::fs::write(mdir.join("tiny-encoder.int8.onnx"), b"e").unwrap();
            std::fs::write(mdir.join("tiny-decoder.int8.onnx"), b"d").unwrap();
            std::fs::write(mdir.join("tiny-tokens.txt"), b"t").unwrap();
            std::fs::write(mdir.join(".ready"), b"ok\n").unwrap();

            let ready_settings = ClientSettings {
                voice_runtime_path: Some(bin.to_string_lossy().into_owned()),
                ..settings.clone()
            };

            // Retry failure keeps the buffer.
            std::fs::write(&mode_file, "fail").unwrap();
            controller
                .retry_last_transcription(
                    &Handle::current(),
                    Arc::clone(&events),
                    ready_settings.clone(),
                    Some(dir.path().to_path_buf()),
                )
                .unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            while controller.current_state().phase != "idle" {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert!(controller.current_state().error.is_some());
            assert!(controller.has_failed_recording());

            // Empty transcript ("No speech recognized") keeps the buffer.
            std::fs::write(&mode_file, "empty").unwrap();
            controller
                .retry_last_transcription(
                    &Handle::current(),
                    Arc::clone(&events),
                    ready_settings.clone(),
                    Some(dir.path().to_path_buf()),
                )
                .unwrap();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            while controller.current_state().phase != "idle" {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert!(controller
                .current_state()
                .error
                .as_deref()
                .is_some_and(|e| e.contains("No speech recognized")));
            assert!(controller.has_failed_recording());

            // Successful retry emits transcript and clears the saved buffer.
            std::fs::write(&mode_file, "ok").unwrap();
            let retried = controller
                .retry_last_transcription(
                    &Handle::current(),
                    Arc::clone(&events),
                    ready_settings,
                    Some(dir.path().to_path_buf()),
                )
                .unwrap();
            assert_eq!(retried.phase, "transcribing");

            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            while controller.current_state().phase != "idle" {
                assert!(
                    tokio::time::Instant::now() < deadline,
                    "retry transcription task did not finish"
                );
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert!(controller.current_state().error.is_none());
            assert!(!controller.has_failed_recording());

            let transcripts = lock_or_recover(&controller.inner).test_transcripts.clone();
            assert_eq!(
                transcripts,
                vec![("main".to_string(), "hello retry".to_string())]
            );
        }

        // cancel() clears any saved failed recording buffer.
        {
            let mut inner = lock_or_recover(&controller.inner);
            inner.generation = inner.generation.wrapping_add(1);
            let gen = inner.generation;
            inner.state.phase = "recording".to_string();
            inner.state.elapsed_ms = 500;
            drop(inner);
            let samples: Vec<i16> = (0..16_000)
                .map(|i| if i % 2 == 0 { 2_000 } else { -2_000 })
                .collect();
            launch_transcription(
                &Handle::current(),
                Arc::clone(&controller.inner),
                Arc::clone(&events),
                gen,
                "main".to_string(),
                samples,
                settings,
                dir.path().join("missing-voice-root"),
            );
        }
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while controller.current_state().phase != "idle" {
            assert!(tokio::time::Instant::now() < deadline);
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(controller.has_failed_recording());
        assert_eq!(controller.cancel(&events).phase, "idle");
        assert!(!controller.has_failed_recording());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn transcript_carries_recording_generation() {
        use std::os::unix::fs::PermissionsExt;

        let controller = VoiceController::new();
        let events = Arc::new(Mutex::new(EventQueue::default()));
        let dir = tempfile::tempdir().unwrap();
        let voice_root = voice_root_dir(Some(dir.path()));
        let settings = ClientSettings {
            voice_engine: "local".to_string(),
            voice_model_id: "whisper-tiny".to_string(),
            ..ClientSettings::default()
        };

        let bin = dir.path().join(models::sherpa_exe_name());
        std::fs::write(&bin, "#!/bin/sh\necho '{\"text\":\"hello gen\"}'\n").unwrap();
        let mut perms = std::fs::metadata(&bin).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&bin, perms).unwrap();

        let mdir = model_dir(&voice_root, "whisper-tiny");
        std::fs::create_dir_all(&mdir).unwrap();
        std::fs::write(mdir.join("tiny-encoder.int8.onnx"), b"e").unwrap();
        std::fs::write(mdir.join("tiny-decoder.int8.onnx"), b"d").unwrap();
        std::fs::write(mdir.join("tiny-tokens.txt"), b"t").unwrap();
        std::fs::write(mdir.join(".ready"), b"ok\n").unwrap();

        let ready_settings = ClientSettings {
            voice_runtime_path: Some(bin.to_string_lossy().into_owned()),
            ..settings
        };
        let samples: Vec<i16> = (0..16_000)
            .map(|i| if i % 2 == 0 { 2_000 } else { -2_000 })
            .collect();

        let mut transcript_gens = Vec::new();
        for expected_min_gen in [1_u64, 2_u64] {
            let prev_gen = {
                let mut inner = lock_or_recover(&controller.inner);
                inner.generation = inner.generation.wrapping_add(1);
                let g = inner.generation;
                inner.state.phase = "recording".to_string();
                inner.state.elapsed_ms = 500;
                g
            };
            assert!(prev_gen >= expected_min_gen);

            launch_transcription(
                &Handle::current(),
                Arc::clone(&controller.inner),
                Arc::clone(&events),
                prev_gen,
                "main".to_string(),
                samples.clone(),
                ready_settings.clone(),
                voice_root.clone(),
            );

            let transcribing_state = controller.current_state();
            assert_eq!(transcribing_state.phase, "transcribing");
            assert!(transcribing_state.generation > prev_gen);

            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            while controller.current_state().phase != "idle" {
                assert!(tokio::time::Instant::now() < deadline);
                tokio::time::sleep(Duration::from_millis(10)).await;
            }

            let batch = lock_or_recover(&events).drain_batch();
            let mut found = None;
            let mut transcript_idx = None;
            let mut idle_idx = None;
            for (idx, event) in batch.into_iter().enumerate() {
                match event {
                    CoreEvent::VoiceTranscript {
                        target_key,
                        text,
                        generation,
                    } => {
                        assert_eq!(target_key, "main");
                        assert_eq!(text, "hello gen");
                        found = Some(generation);
                        transcript_idx = Some(idx);
                    }
                    CoreEvent::VoiceState { state } => {
                        assert!(state.generation >= transcribing_state.generation);
                        if state.phase == "idle" {
                            idle_idx = Some(idx);
                        }
                    }
                    _ => {}
                }
            }
            let tgen = found.expect("expected VoiceTranscript event");
            let t_idx = transcript_idx.expect("expected transcript index");
            let i_idx = idle_idx.expect("expected idle VoiceState event");
            assert!(
                t_idx < i_idx,
                "VoiceTranscript (idx {t_idx}) must precede VoiceState(idle) (idx {i_idx})"
            );
            assert_eq!(tgen, transcribing_state.generation);
            assert_eq!(controller.current_state().generation, tgen);
            transcript_gens.push(tgen);
        }

        assert!(transcript_gens[1] > transcript_gens[0]);
    }

    #[tokio::test]
    async fn read_pipe_bounded_caps_and_drains_reader() {
        let short = b"hello".to_vec();
        let mut short_cursor = std::io::Cursor::new(short.clone());
        assert_eq!(read_pipe_bounded(&mut short_cursor, 16).await, short);

        let large = vec![b'x'; 20_000];
        let mut large_cursor = std::io::Cursor::new(large.clone());
        let got = read_pipe_bounded(&mut large_cursor, 128).await;
        assert_eq!(got.len(), 128);
        assert_eq!(large_cursor.position(), large.len() as u64);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn run_command_cancellable_caps_stdout_without_deadlock() {
        let bytes = MAX_COMMAND_OUTPUT_BYTES + 128 * 1024;
        let mut cmd = Command::new("sh");
        cmd.arg("-c").arg(format!("head -c {bytes} /dev/zero"));
        let (_tx, mut rx) = watch::channel(false);
        let outcome = run_command_cancellable(cmd, Some(Duration::from_secs(10)), &mut rx).await;
        match outcome {
            CommandOutcome::Exited(out) => {
                assert!(out.status.success(), "expected exit 0, got {}", out.status);
                assert_eq!(out.stdout.len(), MAX_COMMAND_OUTPUT_BYTES);
                assert!(out.stderr.is_empty());
            }
            CommandOutcome::Cancelled => panic!("unexpected cancel"),
            CommandOutcome::TimedOut => panic!("unexpected timeout"),
            CommandOutcome::SpawnFailed(e) | CommandOutcome::WaitFailed(e) => {
                panic!("unexpected io error: {e}")
            }
        }
    }
}
