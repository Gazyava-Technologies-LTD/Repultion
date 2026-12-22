pub mod audio;
pub mod models;
pub mod stt;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::runtime::Handle;
use tokio::sync::watch;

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
    /// "idle" | "recording" | "transcribing" | "installing"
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
        let (capture, generation, target_key, next_state) = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase != "recording" {
                return Ok(inner.state.clone());
            }
            let Some(capture) = inner.active_capture.take() else {
                inner.state = VoiceState::default();
                return Ok(inner.state.clone());
            };
            capture.request_stop();
            let target_key = inner
                .state
                .target_key
                .clone()
                .unwrap_or_else(|| "main".to_string());
            inner.generation = inner.generation.wrapping_add(1);
            let generation = inner.generation;
            inner.state = VoiceState {
                phase: "transcribing".to_string(),
                target_key: Some(target_key.clone()),
                level: 0.0,
                elapsed_ms: inner.state.elapsed_ms,
                progress: 0.0,
                status_message: Some("Transcribing speech…".to_string()),
                error: None,
            };
            (capture, generation, target_key, inner.state.clone())
        };

        emit_state(&events, next_state.clone());

        let inner_arc = Arc::clone(&self.inner);
        let root = voice_root_dir(data_dir.as_deref());
        let (cancel_tx, cancel_rx) = watch::channel(false);
        {
            let mut inner = lock_or_recover(&self.inner);
            if inner.generation == generation {
                inner.cancel_task = Some(cancel_tx);
            }
        }

        rt.spawn(async move {
            let finish_res = tokio::task::spawn_blocking(capture_finish(capture)).await;
            let samples = match finish_res {
                Ok(Ok(CaptureOutcome { samples, .. })) => samples,
                Ok(Err(err)) => {
                    if let Some(s) = set_idle_if_gen(&inner_arc, generation, Some(err.to_string()))
                    {
                        emit_state(&events, s);
                    }
                    return;
                }
                Err(err) => {
                    if let Some(s) = set_idle_if_gen(
                        &inner_arc,
                        generation,
                        Some(format!("Audio capture task failed: {err}")),
                    ) {
                        emit_state(&events, s);
                    }
                    return;
                }
            };

            if *cancel_rx.borrow() || !is_current_gen(&inner_arc, generation) {
                return;
            }

            run_transcription_task(
                inner_arc, events, generation, target_key, samples, settings, root, cancel_rx,
            )
            .await;
        });

        Ok(next_state)
    }

    pub(crate) fn cancel(&self, events: &Mutex<EventQueue>) -> VoiceState {
        let (capture, cancel_tx, state) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            let capture = inner.active_capture.take();
            let cancel_tx = inner.cancel_task.take();
            inner.state = VoiceState::default();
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

        let (cancel_tx, cancel_rx) = watch::channel(false);
        let (generation, next_state) = {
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
            inner.state = VoiceState {
                phase: "installing".to_string(),
                target_key: None,
                level: 0.0,
                elapsed_ms: 0,
                progress: 0.0,
                status_message: Some("Preparing download…".to_string()),
                error: None,
            };
            (generation, inner.state.clone())
        };

        emit_state(&events, next_state.clone());

        let inner_arc = Arc::clone(&self.inner);
        let root = voice_root_dir(data_dir.as_deref());
        let runtime_override = settings.voice_runtime_path.clone();

        rt.spawn(async move {
            let inner_prog = Arc::clone(&inner_arc);
            let events_prog = Arc::clone(&events);
            let result = install_local_voice(
                &root,
                &resolved_model,
                runtime_override.as_deref(),
                cancel_rx,
                move |progress, message| {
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
                },
            )
            .await;

            let error = match result {
                Ok(()) => None,
                Err(err) => {
                    let msg = err.to_string();
                    if msg == "Cancelled" {
                        None
                    } else {
                        Some(msg)
                    }
                }
            };
            if let Some(state) = set_idle_if_gen(&inner_arc, generation, error) {
                emit_state(&events, state);
            }
        });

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
        let (capture, cancel_tx) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            inner.state = VoiceState::default();
            (inner.active_capture.take(), inner.cancel_task.take())
        };
        if let Some(tx) = cancel_tx {
            let _ = tx.send(true);
        }
        if let Some(capture) = capture {
            capture.cancel_and_join();
        }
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
        ..VoiceState::default()
    };
    Some(guard.state.clone())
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
    let (generation, state) = {
        let mut guard = lock_or_recover(&inner);
        if guard.generation != old_generation {
            return;
        }
        guard.generation = guard.generation.wrapping_add(1);
        let generation = guard.generation;
        guard.cancel_task = Some(cancel_tx);
        guard.state = VoiceState {
            phase: "transcribing".to_string(),
            target_key: Some(target_key.clone()),
            level: 0.0,
            elapsed_ms: guard.state.elapsed_ms,
            progress: 0.0,
            status_message: Some("Transcribing speech…".to_string()),
            error: None,
        };
        (generation, guard.state.clone())
    };
    emit_state(&events, state);
    rt.spawn(async move {
        run_transcription_task(
            inner, events, generation, target_key, samples, settings, root, cancel_rx,
        )
        .await;
    });
}

#[allow(clippy::too_many_arguments)]
async fn run_transcription_task(
    inner: Arc<Mutex<Inner>>,
    events: Arc<Mutex<EventQueue>>,
    generation: u64,
    target_key: String,
    samples: Vec<i16>,
    settings: ClientSettings,
    root: PathBuf,
    cancel_rx: watch::Receiver<bool>,
) {
    if let Err(msg) = validate_recorded_audio(&samples, VOICE_SAMPLE_RATE) {
        if let Some(state) = set_idle_if_gen(&inner, generation, Some(msg)) {
            emit_state(&events, state);
        }
        return;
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
            if let Some(state) = set_idle_if_gen(
                &inner,
                generation,
                Some("Selected voice model is invalid.".into()),
            ) {
                emit_state(&events, state);
            }
            return;
        };
        let Some(binary) = discover_sherpa_binary(settings.voice_runtime_path.as_deref(), &root)
        else {
            if let Some(state) = set_idle_if_gen(
                &inner,
                generation,
                Some("Local speech engine is not installed.".to_string()),
            ) {
                emit_state(&events, state);
            }
            return;
        };
        let Some(files) = resolve_model_files(&model_dir(&root, spec.id), spec.kind) else {
            if let Some(state) = set_idle_if_gen(
                &inner,
                generation,
                Some("Selected voice model files are missing.".to_string()),
            ) {
                emit_state(&events, state);
            }
            return;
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
        return;
    }

    match result {
        Ok(text) => {
            let trimmed = text.trim().to_string();
            if trimmed.is_empty() {
                if let Some(state) = set_idle_if_gen(
                    &inner,
                    generation,
                    Some(
                        "No speech recognized. Try speaking closer to the microphone.".to_string(),
                    ),
                ) {
                    emit_state(&events, state);
                }
            } else {
                emit_event(
                    &events,
                    CoreEvent::VoiceTranscript {
                        target_key,
                        text: trimmed,
                    },
                );
                if let Some(state) = set_idle_if_gen(&inner, generation, None) {
                    emit_state(&events, state);
                }
            }
        }
        Err(err) => {
            let msg = err.to_string();
            let err_opt = if msg == "Transcription cancelled" {
                None
            } else {
                Some(msg)
            };
            if let Some(state) = set_idle_if_gen(&inner, generation, err_opt) {
                emit_state(&events, state);
            }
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
}
