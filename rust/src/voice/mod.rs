pub mod audio;
pub mod live_mode;
pub mod playback;
pub mod stream;

pub use live_mode::{VoiceModeController, VoiceModeStartRequest, VoiceModeState};

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::runtime::Handle;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;

use crate::config::ClientSettings;
use crate::connect::ConnectClient;
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::service::{CoreEvent, EventOwner, EventQueue};

use self::audio::{
    list_input_devices, spawn_capture_with_chunks, CaptureHandle, PcmChunkCallback,
    VoiceInputDevice,
};
use self::stream::{pcm16_to_le_bytes, run_antigravity_streaming};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModelStatus {
    pub id: String,
    pub display_name: String,
    pub description: String,
    pub kind: String,
    pub size_bytes: u64,
    pub installed: bool,
    pub is_default: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceState {
    /// "idle" | "starting" | "recording" | "transcribing" | "cancelling"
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

#[derive(Default)]
struct Inner {
    state: VoiceState,
    generation: u64,
    active_capture: Option<CaptureHandle>,
    cancel_task: Option<watch::Sender<bool>>,
    active_task_gen: Option<u64>,
    active_task: Option<JoinHandle<()>>,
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
    _settings: &ClientSettings,
    _root: &Path,
) -> (Option<PathBuf>, Vec<VoiceInputDevice>) {
    (None, list_input_devices())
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

    pub fn status(&self, settings: &ClientSettings, data_dir: Option<&Path>) -> VoiceStatus {
        let root = crate::config::voice_root_dir(data_dir);
        let probe = probe_status_environment;
        #[cfg(test)]
        let probe = TEST_STATUS_PROBE.get().unwrap_or(probe);
        let (_runtime, devices) = probe(settings, &root);
        let state = self.current_state();

        VoiceStatus {
            runtime_installed: true,
            runtime_path: None,
            runtime_version: "antigravity-stream".to_string(),
            active_model_id: "antigravity-live".to_string(),
            active_model_installed: true,
            models: Vec::new(),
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
        _data_dir: Option<PathBuf>,
        client: Option<ConnectClient>,
    ) -> CoreResult<VoiceState> {
        let normalized_target = if target_key.trim().is_empty() {
            "main".to_string()
        } else {
            target_key.trim().to_string()
        };

        let Some(client) = client else {
            return Err(CoreError::InvalidInput(
                "Start language_server before using Antigravity Live voice input.".to_string(),
            ));
        };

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

        let (chunk_tx, chunk_rx) = mpsc::channel::<Vec<u8>>(128);
        let (cancel_tx, cancel_rx) = watch::channel(false);

        let on_chunk: PcmChunkCallback = Arc::new(move |samples: &[i16]| {
            if samples.is_empty() {
                return;
            }
            let _ = chunk_tx.try_send(pcm16_to_le_bytes(samples));
        });

        let inner_for_progress = Arc::clone(&self.inner);
        let events_for_progress = Arc::clone(&events);
        let capture = match spawn_capture_with_chunks(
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
            Some(on_chunk),
        ) {
            Ok(capture) => capture,
            Err(err) => {
                set_idle_if_gen(&self.inner, generation, None);
                return Err(err);
            }
        };

        let inner_stream = Arc::clone(&self.inner);
        let events_stream = Arc::clone(&events);
        let target_stream = normalized_target.clone();
        let language = settings.voice_language.clone();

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
            inner.cancel_task = Some(cancel_tx);
            inner.active_task_gen = Some(generation);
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
            let state_snapshot = inner.state.clone();

            let handle = rt.spawn(async move {
                let guard = TaskExitGuard {
                    inner: Arc::clone(&inner_stream),
                    events: Arc::clone(&events_stream),
                    task_gen: generation,
                    finished: false,
                };
                let cb_inner = Arc::clone(&inner_stream);
                let cb_events = Arc::clone(&events_stream);
                let cb_target = target_stream.clone();
                let res = run_antigravity_streaming(
                    client,
                    language,
                    chunk_rx,
                    cancel_rx,
                    move |text, is_final| {
                        if !is_current_gen(&cb_inner, generation) {
                            return;
                        }
                        emit_transcript(&cb_events, cb_target.clone(), text, is_final, generation);
                    },
                )
                .await;

                // Ensure microphone capture stops if the server stream ended early.
                let leftover_capture = {
                    let mut inner = lock_or_recover(&inner_stream);
                    if inner.generation == generation {
                        inner.active_capture.take()
                    } else {
                        None
                    }
                };
                if let Some(cap) = leftover_capture {
                    cap.request_cancel();
                    std::thread::spawn(move || cap.cancel_and_join());
                }

                let error = match res {
                    Ok(true) => None,
                    Ok(false) => Some("No speech detected.".to_string()),
                    Err(CoreError::InvalidInput(ref msg)) if msg == "Transcription cancelled" => {
                        None
                    }
                    Err(err) => Some(err.to_string()),
                };
                guard.finish(error);
            });
            inner.active_task = Some(handle);
            state_snapshot
        };

        emit_state(&events, next_state.clone());

        // Watch for automatic stop at max duration or unexpected device disconnect.
        let inner_watch = Arc::clone(&self.inner);
        let events_watch = Arc::clone(&events);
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
                        Ok(outcome) if outcome.hit_max_duration => {
                            let state = {
                                let mut inner = lock_or_recover(&inner_watch);
                                if inner.generation == generation
                                    && inner.state.phase == "recording"
                                {
                                    inner.state.phase = "transcribing".to_string();
                                    inner.state.level = 0.0;
                                    inner.state.status_message =
                                        Some("Finalizing speech…".to_string());
                                    Some(inner.state.clone())
                                } else {
                                    None
                                }
                            };
                            if let Some(state) = state {
                                emit_state(&events_watch, state);
                            }
                        }
                        Ok(_) => {
                            let cancel_tx = {
                                let mut inner = lock_or_recover(&inner_watch);
                                if inner.generation == generation {
                                    inner.cancel_task.take()
                                } else {
                                    None
                                }
                            };
                            if let Some(tx) = cancel_tx {
                                let _ = tx.send(true);
                            }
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
                            let cancel_tx = {
                                let mut inner = lock_or_recover(&inner_watch);
                                if inner.generation == generation {
                                    inner.cancel_task.take()
                                } else {
                                    None
                                }
                            };
                            if let Some(tx) = cancel_tx {
                                let _ = tx.send(true);
                            }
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
        _settings: ClientSettings,
        _data_dir: Option<PathBuf>,
    ) -> CoreResult<VoiceState> {
        let (capture, next_state) = {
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
            // Keep the same generation so final transcripts from the active streaming task match.
            inner.state = VoiceState {
                phase: "transcribing".to_string(),
                target_key: inner.state.target_key.clone(),
                level: 0.0,
                elapsed_ms: inner.state.elapsed_ms,
                progress: 0.0,
                status_message: Some("Finalizing speech…".to_string()),
                error: None,
                generation: inner.generation,
            };
            (capture, inner.state.clone())
        };

        emit_state(&events, next_state.clone());

        // Drain the final microphone tail and drop the chunk sender so `run_antigravity_streaming`
        // flushes remaining PCM and calls `EndAudioSession`.
        rt.spawn(async move {
            let _ = tokio::task::spawn_blocking(move || capture.finish()).await;
        });

        Ok(next_state)
    }

    pub(crate) fn cancel(&self, events: &Mutex<EventQueue>) -> VoiceState {
        let (capture, cancel_tx, state) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            let capture = inner.active_capture.take();
            let cancel_tx = inner.cancel_task.take();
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
        _rt: &Handle,
        _events: Arc<Mutex<EventQueue>>,
        _model_id: Option<String>,
        _settings: ClientSettings,
        _data_dir: Option<PathBuf>,
    ) -> CoreResult<VoiceState> {
        Err(CoreError::InvalidInput(
            "Local offline STT is disabled in this build (using Antigravity Live streaming)."
                .to_string(),
        ))
    }

    pub fn delete_model(&self, _model_id: &str, _data_dir: Option<&Path>) -> CoreResult<bool> {
        Err(CoreError::InvalidInput(
            "Local offline STT is disabled in this build.".to_string(),
        ))
    }

    pub fn shutdown(&self) {
        let (capture, cancel_tx, active_task) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            inner.active_task_gen = None;
            let active_task = inner.active_task.take();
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
    guard.active_task_gen = None;
    guard.state = VoiceState {
        error,
        generation: guard.generation,
        ..VoiceState::default()
    };
    Some(guard.state.clone())
}

fn emit_state(events: &Mutex<EventQueue>, state: VoiceState) {
    let notice = lock_or_recover(events).push_owned(EventOwner::Global, CoreEvent::VoiceState { state });
    EventQueue::notify_wakeup(events, notice);
}

fn emit_transcript(
    events: &Mutex<EventQueue>,
    target_key: String,
    text: String,
    is_final: bool,
    generation: u64,
) {
    let notice = lock_or_recover(events).push_owned(
        EventOwner::Global,
        CoreEvent::VoiceTranscript {
            target_key,
            text,
            is_final,
            generation,
        },
    );
    EventQueue::notify_wakeup(events, notice);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancel_is_idempotent_and_status_reports_streaming_ready() {
        let controller = VoiceController::new();
        let events = Arc::new(Mutex::new(EventQueue::default()));
        let state = controller.cancel(&events);
        assert_eq!(state.phase, "idle");

        TEST_STATUS_PROBE.set(Some(|_, _| (None, Vec::new())));
        let status = controller.status(&ClientSettings::default(), None);
        TEST_STATUS_PROBE.set(None);
        assert!(status.runtime_installed);
        assert!(status.active_model_installed);
        assert_eq!(status.runtime_version, "antigravity-stream");
        assert!(status.models.is_empty());
    }
}
