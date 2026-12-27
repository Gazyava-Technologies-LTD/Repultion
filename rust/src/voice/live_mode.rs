use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::runtime::Handle;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use url::Url;

use crate::config::ClientSettings;
use crate::connect::{ConnectClient, CSRF_HEADER};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;
use crate::service::{CoreEvent, EventOwner, EventQueue};

use super::audio::{
    spawn_capture_configured, CaptureConfig, CaptureHandle, PcmChunkCallback, VOICE_SAMPLE_RATE,
};
use super::playback::VoicePlaybackHandle;
use super::stream::pcm16_to_le_bytes;

const VOICE_WS_SUBPROTOCOL: &str = "jetski-voice-proto";
const WS_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_WS_FRAME_BYTES: usize = 16 * 1024 * 1024;
const SPEAKING_TAIL_DEBOUNCE: Duration = Duration::from_millis(260);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModeState {
    /// "idle" | "connecting" | "listening" | "speaking" | "retrying" | "stopping"
    pub phase: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cascade_id: Option<String>,
    pub muted: bool,
    pub mic_level: f32,
    pub agent_level: f32,
    pub elapsed_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user_transcript: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_transcript: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status_message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub playback_speed: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub voice_name: Option<String>,
    #[serde(default)]
    pub generation: u64,
}

impl Default for VoiceModeState {
    fn default() -> Self {
        Self {
            phase: "idle".to_string(),
            cascade_id: None,
            muted: false,
            mic_level: 0.0,
            agent_level: 0.0,
            elapsed_ms: 0,
            user_transcript: None,
            agent_transcript: None,
            status_message: None,
            error: None,
            playback_speed: 1.0,
            voice_name: None,
            generation: 0,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct VoiceModeStartRequest {
    pub cascade_id: String,
    #[serde(default)]
    pub voice_name: Option<String>,
    #[serde(default)]
    pub playback_speed: Option<f64>,
    #[serde(default)]
    pub plan_model: Option<i32>,
    #[serde(default)]
    pub language: Option<String>,
}

enum ControlCommand {
    SetSpeed(f64),
    Stop,
}

#[derive(Default)]
struct Inner {
    state: VoiceModeState,
    generation: u64,
    muted: Arc<AtomicBool>,
    cmd_tx: Option<mpsc::UnboundedSender<ControlCommand>>,
    active_task_gen: Option<u64>,
    active_task: Option<JoinHandle<()>>,
}

pub struct VoiceModeController {
    inner: Arc<Mutex<Inner>>,
}

impl Default for VoiceModeController {
    fn default() -> Self {
        Self::new()
    }
}

impl VoiceModeController {
    pub fn new() -> Self {
        Self {
            inner: Arc::new(Mutex::new(Inner::default())),
        }
    }

    pub fn current_state(&self) -> VoiceModeState {
        lock_or_recover(&self.inner).state.clone()
    }

    pub(crate) fn start(
        &self,
        rt: &Handle,
        events: Arc<Mutex<EventQueue>>,
        request: VoiceModeStartRequest,
        settings: ClientSettings,
        client: Option<ConnectClient>,
    ) -> CoreResult<VoiceModeState> {
        let cascade_id = request.cascade_id.trim().to_string();
        if cascade_id.is_empty() {
            return Err(CoreError::InvalidInput(
                "Voice mode requires an active conversation ID.".to_string(),
            ));
        }
        let Some(client) = client else {
            return Err(CoreError::InvalidInput(
                "Start language_server before starting Voice mode.".to_string(),
            ));
        };

        let playback_speed = request
            .playback_speed
            .filter(|v| v.is_finite() && *v >= 0.5 && *v <= 2.5)
            .unwrap_or_else(|| {
                if settings.voice_mode_speed.is_finite()
                    && settings.voice_mode_speed >= 0.5
                    && settings.voice_mode_speed <= 2.5
                {
                    settings.voice_mode_speed
                } else {
                    1.0
                }
            });

        let voice_name = request
            .voice_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| {
                let configured = settings.voice_mode_voice.trim();
                if configured.is_empty() {
                    None
                } else {
                    Some(configured.to_string())
                }
            });

        let language = request
            .language
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("auto"))
            .map(str::to_string)
            .or_else(|| {
                let configured = settings.voice_language.trim();
                if configured.is_empty() || configured.eq_ignore_ascii_case("auto") {
                    None
                } else {
                    Some(configured.to_string())
                }
            });

        let (cmd_tx, cmd_rx) = mpsc::unbounded_channel::<ControlCommand>();
        let muted_flag = Arc::new(AtomicBool::new(false));

        let (generation, initial_state) = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase != "idle" {
                return Err(CoreError::InvalidInput(format!(
                    "Voice mode is already active ({}).",
                    inner.state.phase
                )));
            }
            inner.generation = inner.generation.wrapping_add(1);
            let generation = inner.generation;
            inner.muted = Arc::clone(&muted_flag);
            inner.cmd_tx = Some(cmd_tx);
            inner.active_task_gen = Some(generation);
            inner.state = VoiceModeState {
                phase: "connecting".to_string(),
                cascade_id: Some(cascade_id.clone()),
                muted: false,
                mic_level: 0.0,
                agent_level: 0.0,
                elapsed_ms: 0,
                user_transcript: None,
                agent_transcript: None,
                status_message: Some("Connecting…".to_string()),
                error: None,
                playback_speed,
                voice_name: voice_name.clone(),
                generation,
            };
            (generation, inner.state.clone())
        };

        emit_voice_mode_state(&events, initial_state.clone());

        let inner_task = Arc::clone(&self.inner);
        let events_task = Arc::clone(&events);
        let input_device = settings.voice_input_device.clone();
        let plan_model = request.plan_model;

        let handle = rt.spawn(async move {
            let guard = SessionExitGuard {
                inner: Arc::clone(&inner_task),
                events: Arc::clone(&events_task),
                generation,
                finished: false,
            };
            let outcome = run_voice_mode_session(
                Arc::clone(&inner_task),
                Arc::clone(&events_task),
                generation,
                client,
                VoiceWsParams {
                    conversation_id: cascade_id,
                    voice_name,
                    playback_speed,
                    plan_model,
                    language,
                },
                input_device,
                muted_flag,
                cmd_rx,
            )
            .await;

            let error = match outcome {
                Ok(()) => None,
                Err(err) => Some(err.to_string()),
            };
            guard.finish(error);
        });

        {
            let mut inner = lock_or_recover(&self.inner);
            if inner.active_task_gen == Some(generation) {
                inner.active_task = Some(handle);
            }
        }

        Ok(initial_state)
    }

    pub(crate) fn stop(&self, events: &Mutex<EventQueue>) -> VoiceModeState {
        let (cmd_tx, next_state) = {
            let mut inner = lock_or_recover(&self.inner);
            if inner.state.phase == "idle" {
                return inner.state.clone();
            }
            let cmd_tx = inner.cmd_tx.take();
            inner.state.phase = "stopping".to_string();
            inner.state.mic_level = 0.0;
            inner.state.agent_level = 0.0;
            inner.state.status_message = Some("Ending voice session…".to_string());
            (cmd_tx, inner.state.clone())
        };
        if let Some(tx) = cmd_tx {
            let _ = tx.send(ControlCommand::Stop);
        }
        emit_voice_mode_state(events, next_state.clone());
        next_state
    }

    pub(crate) fn set_muted(&self, events: &Mutex<EventQueue>, muted: bool) -> VoiceModeState {
        let state = {
            let mut inner = lock_or_recover(&self.inner);
            inner.muted.store(muted, Ordering::Release);
            inner.state.muted = muted;
            if muted {
                inner.state.mic_level = 0.0;
            }
            inner.state.clone()
        };
        emit_voice_mode_state(events, state.clone());
        state
    }

    pub(crate) fn set_playback_speed(
        &self,
        events: &Mutex<EventQueue>,
        speed: f64,
    ) -> CoreResult<VoiceModeState> {
        if !speed.is_finite() || !(0.5..=2.5).contains(&speed) {
            return Err(CoreError::InvalidInput(
                "Voice mode playback speed must be between 0.5 and 2.5.".to_string(),
            ));
        }
        let (cmd_tx, state) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.state.playback_speed = speed;
            (inner.cmd_tx.clone(), inner.state.clone())
        };
        if let Some(tx) = cmd_tx {
            let _ = tx.send(ControlCommand::SetSpeed(speed));
        }
        emit_voice_mode_state(events, state.clone());
        Ok(state)
    }

    pub fn shutdown(&self) {
        let (cmd_tx, task) = {
            let mut inner = lock_or_recover(&self.inner);
            inner.generation = inner.generation.wrapping_add(1);
            inner.active_task_gen = None;
            inner.state = VoiceModeState {
                generation: inner.generation,
                ..VoiceModeState::default()
            };
            (inner.cmd_tx.take(), inner.active_task.take())
        };
        if let Some(tx) = cmd_tx {
            let _ = tx.send(ControlCommand::Stop);
        }
        if let Some(handle) = task {
            handle.abort();
        }
    }
}

struct SessionExitGuard {
    inner: Arc<Mutex<Inner>>,
    events: Arc<Mutex<EventQueue>>,
    generation: u64,
    finished: bool,
}

impl SessionExitGuard {
    fn finish(mut self, error: Option<String>) {
        self.finished = true;
        if let Some(state) = finish_session_slot(&self.inner, self.generation, error) {
            emit_voice_mode_state(&self.events, state);
        }
    }
}

impl Drop for SessionExitGuard {
    fn drop(&mut self) {
        if !self.finished {
            if let Some(state) = finish_session_slot(&self.inner, self.generation, None) {
                emit_voice_mode_state(&self.events, state);
            }
        }
    }
}

fn finish_session_slot(
    inner: &Mutex<Inner>,
    generation: u64,
    error: Option<String>,
) -> Option<VoiceModeState> {
    let mut guard = lock_or_recover(inner);
    if guard.active_task_gen != Some(generation) {
        return None;
    }
    guard.active_task_gen = None;
    guard.active_task = None;
    guard.cmd_tx = None;
    let shown_error = if guard.generation == generation {
        error
    } else {
        None
    };
    let speed = guard.state.playback_speed;
    let voice = guard.state.voice_name.clone();
    guard.state = VoiceModeState {
        error: shown_error,
        playback_speed: speed,
        voice_name: voice,
        generation: guard.generation,
        ..VoiceModeState::default()
    };
    Some(guard.state.clone())
}

fn emit_voice_mode_state(events: &Mutex<EventQueue>, state: VoiceModeState) {
    let notice = lock_or_recover(events)
        .push_owned(EventOwner::Global, CoreEvent::VoiceModeState { state });
    EventQueue::notify_wakeup(events, notice);
}

#[derive(Debug, Clone)]
struct VoiceWsParams {
    conversation_id: String,
    voice_name: Option<String>,
    playback_speed: f64,
    plan_model: Option<i32>,
    language: Option<String>,
}

#[allow(clippy::too_many_arguments)]
async fn run_voice_mode_session(
    inner: Arc<Mutex<Inner>>,
    events: Arc<Mutex<EventQueue>>,
    generation: u64,
    client: ConnectClient,
    params: VoiceWsParams,
    input_device: Option<String>,
    muted_flag: Arc<AtomicBool>,
    mut cmd_rx: mpsc::UnboundedReceiver<ControlCommand>,
) -> CoreResult<()> {
    let started_at = Instant::now();

    let playback = tokio::task::spawn_blocking(VoicePlaybackHandle::spawn)
        .await
        .map_err(|_| CoreError::Io(std::io::Error::other("voice playback init panicked")))??;

    let ws_stream = tokio::time::timeout(
        WS_CONNECT_TIMEOUT,
        ws::connect_voice_ws(client.base_url(), client.csrf_token(), &params),
    )
    .await
    .map_err(|_| CoreError::Transport("Timed out connecting to Voice mode.".to_string()))??;

    let (ws_reader, mut ws_writer) = ws_stream.split();
    // Run `read_frame()` inside a dedicated task so `tokio::select!` only polls
    // cancellation-safe `mpsc::Receiver::recv()` and never drops partial WS reads.
    let (frame_tx, mut frame_rx) = mpsc::channel::<CoreResult<ws::WsFrame>>(64);
    let reader_task = tokio::spawn(async move {
        let mut ws_reader = ws_reader;
        loop {
            let res = ws_reader.read_frame().await;
            let is_terminal = matches!(res, Err(_) | Ok(ws::WsFrame::Close(_, _)));
            if frame_tx.send(res).await.is_err() || is_terminal {
                break;
            }
        }
    });

    let (mic_tx, mut mic_rx) = mpsc::channel::<Vec<u8>>(128);
    let mic_level_shared = Arc::new(std::sync::atomic::AtomicU32::new(0));
    let mic_muted_for_cb = Arc::clone(&muted_flag);
    let mic_level_for_cb = Arc::clone(&mic_level_shared);

    let on_chunk: PcmChunkCallback = Arc::new(move |samples: &[i16]| {
        if samples.is_empty() || mic_muted_for_cb.load(Ordering::Acquire) {
            return;
        }
        let _ = mic_tx.try_send(pcm16_to_le_bytes(samples));
    });

    let mic_muted_for_progress = Arc::clone(&muted_flag);
    let capture: CaptureHandle = match spawn_capture_configured(
        input_device,
        move |level, _elapsed_ms| {
            let effective = if mic_muted_for_progress.load(Ordering::Acquire) {
                0.0
            } else {
                level
            };
            mic_level_for_cb.store(effective.to_bits(), Ordering::Release);
        },
        Some(on_chunk),
        CaptureConfig::LIVE_STREAM,
    ) {
        Ok(handle) => handle,
        Err(err) => {
            reader_task.abort();
            playback.stop();
            return Err(err);
        }
    };

    let mut mic_seq: i64 = 0;
    let mut server_phase = "connecting".to_string();
    let mut last_speaking_at: Option<Instant> = None;
    let mut last_agent_seq: Option<i32> = None;
    let mut last_user_seq: Option<i32> = None;
    let mut session_error: Option<CoreError> = None;
    let mut tick = tokio::time::interval(Duration::from_millis(90));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    // Move to listening if server doesn't emit STARTING first, or wait for SessionStatus;
    // keep status text clear right after WebSocket upgrade succeeds.
    update_state(&inner, &events, generation, |st| {
        st.status_message = Some("Starting voice session…".to_string());
    });

    loop {
        tokio::select! {
            biased;
            cmd = cmd_rx.recv() => {
                match cmd {
                    Some(ControlCommand::Stop) | None => {
                        let _ = ws_writer.send_close(1000, "client stopped").await;
                        break;
                    }
                    Some(ControlCommand::SetSpeed(speed)) => {
                        let payload = proto::encode_settings_update(None, Some(speed));
                        if let Err(err) = ws_writer.send_binary(&payload).await {
                            session_error = Some(err);
                            break;
                        }
                    }
                }
            }
            maybe_chunk = mic_rx.recv() => {
                let Some(pcm_bytes) = maybe_chunk else {
                    session_error = Some(CoreError::Io(std::io::Error::other(
                        "Microphone disconnected during Voice mode.",
                    )));
                    break;
                };
                if muted_flag.load(Ordering::Acquire) {
                    continue;
                }
                mic_seq += 1;
                let payload = proto::encode_mic_audio(&pcm_bytes, mic_seq);
                if let Err(err) = ws_writer.send_binary(&payload).await {
                    session_error = Some(err);
                    break;
                }
            }
            maybe_frame = frame_rx.recv() => {
                let Some(frame_res) = maybe_frame else {
                    break;
                };
                match frame_res {
                    Ok(ws::WsFrame::Binary(data)) => {
                        match proto::decode_server_messages(&data) {
                            Ok(messages) => {
                                let mut should_stop = false;
                                for msg in messages {
                                    match msg {
                                        proto::ServerMessage::VoiceAudio(pcm) => {
                                            if !pcm.is_empty() {
                                                playback.push_pcm(&pcm);
                                                last_speaking_at = Some(Instant::now());
                                                update_state(&inner, &events, generation, |st| {
                                                    if st.phase != "stopping" {
                                                        st.phase = "speaking".to_string();
                                                        st.status_message = None;
                                                    }
                                                });
                                            }
                                        }
                                        proto::ServerMessage::ClearAudio => {
                                            playback.clear();
                                            last_speaking_at = None;
                                            update_state(&inner, &events, generation, |st| {
                                                if st.phase == "speaking" {
                                                    st.phase = "listening".to_string();
                                                }
                                            });
                                        }
                                        proto::ServerMessage::SessionStatus {
                                            state,
                                            failure_reason,
                                            message,
                                            attempt,
                                            max_attempts,
                                            cascade_id,
                                        } => {
                                            match state {
                                                1 => {
                                                    server_phase = "connecting".to_string();
                                                    update_state(&inner, &events, generation, |st| {
                                                        st.phase = "connecting".to_string();
                                                        st.status_message = Some(if message.is_empty() {
                                                            "Connecting…".to_string()
                                                        } else {
                                                            message.clone()
                                                        });
                                                        if !cascade_id.is_empty() {
                                                            st.cascade_id = Some(cascade_id.clone());
                                                        }
                                                    });
                                                }
                                                2 => {
                                                    server_phase = "listening".to_string();
                                                    let active_speaking = playback.is_speaking();
                                                    update_state(&inner, &events, generation, |st| {
                                                        st.phase = if active_speaking {
                                                            "speaking".to_string()
                                                        } else {
                                                            "listening".to_string()
                                                        };
                                                        st.status_message = None;
                                                        if !cascade_id.is_empty() {
                                                            st.cascade_id = Some(cascade_id.clone());
                                                        }
                                                    });
                                                }
                                                3 => {
                                                    server_phase = "retrying".to_string();
                                                    let status = if !message.is_empty() {
                                                        message.clone()
                                                    } else if attempt > 0 && max_attempts > 0 {
                                                        format!("Reconnecting ({attempt}/{max_attempts})…")
                                                    } else {
                                                        "Reconnecting…".to_string()
                                                    };
                                                    update_state(&inner, &events, generation, |st| {
                                                        st.phase = "retrying".to_string();
                                                        st.status_message = Some(status.clone());
                                                    });
                                                }
                                                4 => {
                                                    server_phase = "stopping".to_string();
                                                    should_stop = true;
                                                }
                                                5 => {
                                                    let err_msg = format_failure_reason(
                                                        failure_reason,
                                                        &message,
                                                    );
                                                    session_error = Some(CoreError::Rpc {
                                                        code: "voice_failed".to_string(),
                                                        message: err_msg,
                                                    });
                                                    should_stop = true;
                                                }
                                                _ => {}
                                            }
                                        }
                                        proto::ServerMessage::VoiceTranscript { text, seq, .. } => {
                                            if !text.is_empty() {
                                                update_state(&inner, &events, generation, |st| {
                                                    let next = merge_transcript_piece(
                                                        st.agent_transcript.as_deref(),
                                                        last_agent_seq,
                                                        seq,
                                                        &text,
                                                    );
                                                    last_agent_seq = Some(seq);
                                                    st.agent_transcript = Some(next);
                                                });
                                            }
                                        }
                                        proto::ServerMessage::UserSpeech { text, seq, .. } => {
                                            let trimmed = text.trim();
                                            if !trimmed.is_empty() {
                                                update_state(&inner, &events, generation, |st| {
                                                    if last_user_seq != Some(seq) {
                                                        st.agent_transcript = None;
                                                        last_agent_seq = None;
                                                    }
                                                    last_user_seq = Some(seq);
                                                    st.user_transcript = Some(trimmed.to_string());
                                                });
                                            }
                                        }
                                        proto::ServerMessage::AgentVoiceConversation {
                                            conversation_id,
                                        } => {
                                            if !conversation_id.is_empty() {
                                                update_state(&inner, &events, generation, |st| {
                                                    st.cascade_id = Some(conversation_id.clone());
                                                });
                                            }
                                        }
                                        proto::ServerMessage::AudioTiming {
                                            playback_speed, ..
                                        } => {
                                            if playback_speed.is_finite() && playback_speed > 0.0 {
                                                update_state(&inner, &events, generation, |st| {
                                                    st.playback_speed = playback_speed;
                                                });
                                            }
                                        }
                                        proto::ServerMessage::AckMicSeq(_) => {}
                                    }
                                }
                                if should_stop {
                                    break;
                                }
                            }
                            Err(err) => {
                                crate::diag_log::log_line(
                                    "WARN",
                                    "VOICE_MODE",
                                    &format!("failed to decode VoiceServerMessage: {err}"),
                                );
                            }
                        }
                    }
                    Ok(ws::WsFrame::Ping(payload)) => {
                        let _ = ws_writer.send_pong(&payload).await;
                    }
                    Ok(ws::WsFrame::Pong) | Ok(ws::WsFrame::Text) => {}
                    Ok(ws::WsFrame::Close(code, reason)) => {
                        if code != 1000 && code != 1001 && !reason.is_empty() {
                            session_error = Some(CoreError::Transport(format!(
                                "Voice session closed ({code}): {reason}"
                            )));
                        }
                        break;
                    }
                    Err(err) => {
                        session_error = Some(err);
                        break;
                    }
                }
            }
            _ = tick.tick() => {
                if capture.is_finished() {
                    session_error = Some(CoreError::Io(std::io::Error::other(
                        "Microphone capture stopped unexpectedly.",
                    )));
                    break;
                }
                let elapsed_ms = started_at.elapsed().as_millis() as u64;
                let mic_level = if muted_flag.load(Ordering::Acquire) {
                    0.0
                } else {
                    f32::from_bits(mic_level_shared.load(Ordering::Acquire))
                };
                let agent_level = playback.output_level();
                let is_speaking = playback.is_speaking()
                    || last_speaking_at
                        .is_some_and(|t| t.elapsed() < SPEAKING_TAIL_DEBOUNCE);
                if playback.is_speaking() {
                    last_speaking_at = Some(Instant::now());
                }
                update_state(&inner, &events, generation, |st| {
                    st.elapsed_ms = elapsed_ms;
                    st.mic_level = mic_level;
                    st.agent_level = agent_level;
                    if st.phase == "speaking" && !is_speaking && server_phase == "listening" {
                        st.phase = "listening".to_string();
                    } else if st.phase == "listening" && is_speaking {
                        st.phase = "speaking".to_string();
                    }
                });
            }
        }
    }

    // Stop reader, capture, and playback cleanly off the async worker thread.
    reader_task.abort();
    capture.request_cancel();
    std::thread::spawn(move || capture.cancel_and_join());
    playback.stop();

    if let Some(err) = session_error {
        Err(err)
    } else {
        Ok(())
    }
}

fn update_state(
    inner: &Mutex<Inner>,
    events: &Mutex<EventQueue>,
    generation: u64,
    mutate: impl FnOnce(&mut VoiceModeState),
) {
    let maybe_next = {
        let mut guard = lock_or_recover(inner);
        if guard.generation != generation {
            return;
        }
        let prev = guard.state.clone();
        mutate(&mut guard.state);
        if guard.state != prev {
            Some(guard.state.clone())
        } else {
            None
        }
    };
    if let Some(next) = maybe_next {
        emit_voice_mode_state(events, next);
    }
}

fn normalize_for_prefix(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut prev_space = true;
    for ch in s.chars() {
        if ch.is_alphanumeric() {
            for lower in ch.to_lowercase() {
                out.push(lower);
            }
            prev_space = false;
        } else if !prev_space {
            out.push(' ');
            prev_space = true;
        }
    }
    out.trim_end().to_string()
}

fn merge_transcript_piece(
    existing: Option<&str>,
    last_seq: Option<i32>,
    seq: i32,
    incoming: &str,
) -> String {
    let trimmed = incoming.trim();
    if trimmed.is_empty() {
        return existing.unwrap_or_default().to_string();
    }
    if last_seq != Some(seq) {
        return trimmed.to_string();
    }
    let Some(prev) = existing.map(str::trim).filter(|s| !s.is_empty()) else {
        return trimmed.to_string();
    };
    if trimmed.starts_with(prev) {
        return trimmed.to_string();
    }
    let norm_prev = normalize_for_prefix(prev);
    let norm_in = normalize_for_prefix(trimmed);
    if !norm_prev.is_empty() && norm_in.starts_with(&norm_prev) {
        return trimmed.to_string();
    }
    if prev.ends_with(trimmed) || (!norm_in.is_empty() && norm_prev.ends_with(&norm_in)) {
        return prev.to_string();
    }
    // Incremental delta chunk within the same utterance sequence.
    if incoming.starts_with(' ') || prev.ends_with(' ') {
        format!("{prev}{incoming}").trim().to_string()
    } else {
        format!("{prev} {trimmed}")
    }
}

fn format_failure_reason(reason: i32, message: &str) -> String {
    let trimmed = message.trim();
    if !trimmed.is_empty() {
        return trimmed.to_string();
    }
    match reason {
        1 => "Voice service is currently unavailable.".to_string(),
        2 => "Voice mode is temporarily rate-limited. Try again shortly.".to_string(),
        3 => "Voice session setup timed out.".to_string(),
        4 => "Failed to connect to the Antigravity voice service.".to_string(),
        5 => "Voice mode access denied for this account.".to_string(),
        6 => "Voice session timed out.".to_string(),
        8 => "Voice audio stream stalled.".to_string(),
        9 => "This conversation is no longer available for Voice mode.".to_string(),
        _ => "Voice session failed.".to_string(),
    }
}

// ---------------------------------------------------------------------------
// Exact Protobuf wire codec for `exa.remote_agent_proxy_pb` Voice messages
// ---------------------------------------------------------------------------
mod proto {
    #[derive(Debug, PartialEq)]
    pub enum ServerMessage {
        VoiceAudio(Vec<u8>),
        SessionStatus {
            state: i32,
            failure_reason: i32,
            message: String,
            attempt: i32,
            max_attempts: i32,
            cascade_id: String,
        },
        VoiceTranscript {
            text: String,
            seq: i32,
            audio_ms: i32,
        },
        UserSpeech {
            text: String,
            seq: i32,
            interim: bool,
        },
        ClearAudio,
        AudioTiming {
            seq: i32,
            audio_ms: i32,
            playback_speed: f64,
        },
        AckMicSeq(i64),
        AgentVoiceConversation {
            conversation_id: String,
        },
    }

    fn push_varint(buf: &mut Vec<u8>, mut v: u64) {
        loop {
            let mut byte = (v & 0x7f) as u8;
            v >>= 7;
            if v != 0 {
                byte |= 0x80;
            }
            buf.push(byte);
            if v == 0 {
                break;
            }
        }
    }

    fn push_tag(buf: &mut Vec<u8>, field_num: u32, wire_type: u8) {
        push_varint(buf, ((field_num as u64) << 3) | u64::from(wire_type));
    }

    fn push_bytes_field(buf: &mut Vec<u8>, field_num: u32, bytes: &[u8]) {
        push_tag(buf, field_num, 2);
        push_varint(buf, bytes.len() as u64);
        buf.extend_from_slice(bytes);
    }

    /// Encodes `VoiceClientMessage { 2: mic_audio, 7: mic_seq }`.
    pub fn encode_mic_audio(pcm_bytes: &[u8], mic_seq: i64) -> Vec<u8> {
        let mut out = Vec::with_capacity(pcm_bytes.len() + 16);
        push_bytes_field(&mut out, 2, pcm_bytes);
        if mic_seq > 0 {
            push_tag(&mut out, 7, 0);
            push_varint(&mut out, mic_seq as u64);
        }
        out
    }

    /// Encodes `VoiceClientMessage { 3: SettingsUpdate { 1: plan_model, 2: playback_speed } }`.
    pub fn encode_settings_update(
        plan_model: Option<i32>,
        playback_speed: Option<f64>,
    ) -> Vec<u8> {
        let mut inner = Vec::with_capacity(16);
        if let Some(model) = plan_model.filter(|m| *m > 0) {
            push_tag(&mut inner, 1, 0);
            push_varint(&mut inner, model as u64);
        }
        if let Some(speed) = playback_speed.filter(|s| s.is_finite() && *s > 0.0) {
            push_tag(&mut inner, 2, 1); // wire type 1 = 64-bit double
            inner.extend_from_slice(&speed.to_le_bytes());
        }
        let mut out = Vec::with_capacity(inner.len() + 4);
        push_bytes_field(&mut out, 3, &inner);
        out
    }

    struct Reader<'a> {
        data: &'a [u8],
        pos: usize,
    }

    impl<'a> Reader<'a> {
        fn new(data: &'a [u8]) -> Self {
            Self { data, pos: 0 }
        }

        fn is_eof(&self) -> bool {
            self.pos >= self.data.len()
        }

        fn read_varint(&mut self) -> Result<u64, String> {
            let mut result = 0u64;
            let mut shift = 0u32;
            while self.pos < self.data.len() {
                let b = self.data[self.pos];
                self.pos += 1;
                result |= u64::from(b & 0x7f)
                    .checked_shl(shift)
                    .ok_or_else(|| "varint overflow".to_string())?;
                if (b & 0x80) == 0 {
                    return Ok(result);
                }
                shift += 7;
                if shift >= 64 {
                    return Err("varint too long".to_string());
                }
            }
            Err("unexpected EOF reading varint".to_string())
        }

        fn read_fixed64(&mut self) -> Result<[u8; 8], String> {
            if self.pos + 8 > self.data.len() {
                return Err("unexpected EOF reading fixed64".to_string());
            }
            let mut out = [0u8; 8];
            out.copy_from_slice(&self.data[self.pos..self.pos + 8]);
            self.pos += 8;
            Ok(out)
        }

        fn read_bytes(&mut self) -> Result<&'a [u8], String> {
            let len = self.read_varint()? as usize;
            if self.pos + len > self.data.len() {
                return Err("unexpected EOF reading length-delimited field".to_string());
            }
            let slice = &self.data[self.pos..self.pos + len];
            self.pos += len;
            Ok(slice)
        }

        fn skip_field(&mut self, wire_type: u8) -> Result<(), String> {
            match wire_type {
                0 => {
                    let _ = self.read_varint()?;
                    Ok(())
                }
                1 => {
                    if self.pos + 8 > self.data.len() {
                        return Err("unexpected EOF skipping 64-bit".to_string());
                    }
                    self.pos += 8;
                    Ok(())
                }
                2 => {
                    let _ = self.read_bytes()?;
                    Ok(())
                }
                5 => {
                    if self.pos + 4 > self.data.len() {
                        return Err("unexpected EOF skipping 32-bit".to_string());
                    }
                    self.pos += 4;
                    Ok(())
                }
                other => Err(format!("unsupported protobuf wire type {other}")),
            }
        }
    }

    pub fn decode_server_messages(data: &[u8]) -> Result<Vec<ServerMessage>, String> {
        let mut reader = Reader::new(data);
        let mut out = Vec::new();
        while !reader.is_eof() {
            let tag = reader.read_varint()?;
            let field_num = (tag >> 3) as u32;
            let wire_type = (tag & 0x07) as u8;
            match (field_num, wire_type) {
                (1, 2) => {
                    let bytes = reader.read_bytes()?;
                    out.push(ServerMessage::VoiceAudio(bytes.to_vec()));
                }
                (2, 2) => {
                    let bytes = reader.read_bytes()?;
                    out.push(decode_session_status(bytes)?);
                }
                (7, 2) => {
                    let bytes = reader.read_bytes()?;
                    out.push(decode_voice_transcript(bytes)?);
                }
                (8, 2) => {
                    let bytes = reader.read_bytes()?;
                    out.push(decode_user_speech(bytes)?);
                }
                (9, 2) => {
                    let _ = reader.read_bytes()?;
                    out.push(ServerMessage::ClearAudio);
                }
                (10, 2) => {
                    let bytes = reader.read_bytes()?;
                    out.push(decode_audio_timing(bytes)?);
                }
                (12, 0) => {
                    let v = reader.read_varint()? as i64;
                    out.push(ServerMessage::AckMicSeq(v));
                }
                (13, 2) => {
                    let bytes = reader.read_bytes()?;
                    out.push(decode_agent_voice_conversation(bytes)?);
                }
                _ => reader.skip_field(wire_type)?,
            }
        }
        Ok(out)
    }

    fn decode_session_status(data: &[u8]) -> Result<ServerMessage, String> {
        let mut r = Reader::new(data);
        let mut state = 0i32;
        let mut failure_reason = 0i32;
        let mut message = String::new();
        let mut attempt = 0i32;
        let mut max_attempts = 0i32;
        let mut cascade_id = String::new();
        while !r.is_eof() {
            let tag = r.read_varint()?;
            let field = (tag >> 3) as u32;
            let wt = (tag & 0x07) as u8;
            match (field, wt) {
                (1, 0) => state = r.read_varint()? as i32,
                (2, 0) => failure_reason = r.read_varint()? as i32,
                (3, 2) => message = String::from_utf8_lossy(r.read_bytes()?).into_owned(),
                (4, 0) => attempt = r.read_varint()? as i32,
                (5, 0) => max_attempts = r.read_varint()? as i32,
                (6, 2) => cascade_id = String::from_utf8_lossy(r.read_bytes()?).into_owned(),
                _ => r.skip_field(wt)?,
            }
        }
        Ok(ServerMessage::SessionStatus {
            state,
            failure_reason,
            message,
            attempt,
            max_attempts,
            cascade_id,
        })
    }

    fn decode_voice_transcript(data: &[u8]) -> Result<ServerMessage, String> {
        let mut r = Reader::new(data);
        let mut text = String::new();
        let mut seq = 0i32;
        let mut audio_ms = 0i32;
        while !r.is_eof() {
            let tag = r.read_varint()?;
            let field = (tag >> 3) as u32;
            let wt = (tag & 0x07) as u8;
            match (field, wt) {
                (1, 2) => text = String::from_utf8_lossy(r.read_bytes()?).into_owned(),
                (2, 0) => seq = r.read_varint()? as i32,
                (3, 0) => audio_ms = r.read_varint()? as i32,
                _ => r.skip_field(wt)?,
            }
        }
        Ok(ServerMessage::VoiceTranscript {
            text,
            seq,
            audio_ms,
        })
    }

    fn decode_user_speech(data: &[u8]) -> Result<ServerMessage, String> {
        let mut r = Reader::new(data);
        let mut text = String::new();
        let mut seq = 0i32;
        let mut interim = false;
        while !r.is_eof() {
            let tag = r.read_varint()?;
            let field = (tag >> 3) as u32;
            let wt = (tag & 0x07) as u8;
            match (field, wt) {
                (1, 2) => text = String::from_utf8_lossy(r.read_bytes()?).into_owned(),
                (2, 0) => seq = r.read_varint()? as i32,
                (3, 0) => interim = r.read_varint()? != 0,
                _ => r.skip_field(wt)?,
            }
        }
        Ok(ServerMessage::UserSpeech { text, seq, interim })
    }

    fn decode_audio_timing(data: &[u8]) -> Result<ServerMessage, String> {
        let mut r = Reader::new(data);
        let mut seq = 0i32;
        let mut audio_ms = 0i32;
        let mut playback_speed = 0.0f64;
        while !r.is_eof() {
            let tag = r.read_varint()?;
            let field = (tag >> 3) as u32;
            let wt = (tag & 0x07) as u8;
            match (field, wt) {
                (1, 0) => seq = r.read_varint()? as i32,
                (2, 0) => audio_ms = r.read_varint()? as i32,
                (3, 1) => playback_speed = f64::from_le_bytes(r.read_fixed64()?),
                _ => r.skip_field(wt)?,
            }
        }
        Ok(ServerMessage::AudioTiming {
            seq,
            audio_ms,
            playback_speed,
        })
    }

    fn decode_agent_voice_conversation(data: &[u8]) -> Result<ServerMessage, String> {
        let mut r = Reader::new(data);
        let mut conversation_id = String::new();
        while !r.is_eof() {
            let tag = r.read_varint()?;
            let field = (tag >> 3) as u32;
            let wt = (tag & 0x07) as u8;
            match (field, wt) {
                (1, 2) => conversation_id = String::from_utf8_lossy(r.read_bytes()?).into_owned(),
                _ => r.skip_field(wt)?,
            }
        }
        Ok(ServerMessage::AgentVoiceConversation { conversation_id })
    }
}

// ---------------------------------------------------------------------------
// Pure-Rust RFC 6455 loopback WebSocket client (ws:// and wss://)
// ---------------------------------------------------------------------------
mod ws {
    use super::*;
    use std::pin::Pin;
    use std::task::{Context, Poll};

    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::{DigitallySignedStruct, SignatureScheme};
    use rustls_pki_types::{CertificateDer, ServerName, UnixTime};
    use tokio::io::{ReadBuf, ReadHalf, WriteHalf};

    const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

    #[derive(Debug)]
    pub enum WsFrame {
        Text,
        Binary(Vec<u8>),
        Ping(Vec<u8>),
        Pong,
        Close(u16, String),
    }

    pub enum WsTransport {
        Plain(TcpStream),
        Tls(Box<tokio_rustls::client::TlsStream<TcpStream>>),
    }

    impl AsyncRead for WsTransport {
        fn poll_read(
            self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &mut ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            match self.get_mut() {
                Self::Plain(s) => Pin::new(s).poll_read(cx, buf),
                Self::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
            }
        }
    }

    impl AsyncWrite for WsTransport {
        fn poll_write(
            self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            match self.get_mut() {
                Self::Plain(s) => Pin::new(s).poll_write(cx, buf),
                Self::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
            }
        }

        fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            match self.get_mut() {
                Self::Plain(s) => Pin::new(s).poll_flush(cx),
                Self::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
            }
        }

        fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            match self.get_mut() {
                Self::Plain(s) => Pin::new(s).poll_shutdown(cx),
                Self::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
            }
        }
    }

    #[derive(Debug)]
    struct LoopbackSelfSignedVerifier;

    impl ServerCertVerifier for LoopbackSelfSignedVerifier {
        fn verify_server_cert(
            &self,
            _end_entity: &CertificateDer<'_>,
            _intermediates: &[CertificateDer<'_>],
            _server_name: &ServerName<'_>,
            _ocsp_response: &[u8],
            _now: UnixTime,
        ) -> Result<ServerCertVerified, rustls::Error> {
            Ok(ServerCertVerified::assertion())
        }

        fn verify_tls12_signature(
            &self,
            _message: &[u8],
            _cert: &CertificateDer<'_>,
            _dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            Ok(HandshakeSignatureValid::assertion())
        }

        fn verify_tls13_signature(
            &self,
            _message: &[u8],
            _cert: &CertificateDer<'_>,
            _dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            Ok(HandshakeSignatureValid::assertion())
        }

        #[allow(deprecated)]
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            rustls::crypto::ring::default_provider()
                .signature_verification_algorithms
                .supported_schemes()
        }
    }

    pub struct WsConnection {
        transport: WsTransport,
        leftover: Vec<u8>,
    }

    impl WsConnection {
        pub fn split(self) -> (WsReader, WsWriter) {
            let (read_half, write_half) = tokio::io::split(self.transport);
            (
                WsReader {
                    inner: read_half,
                    buf: self.leftover,
                    pos: 0,
                },
                WsWriter { inner: write_half },
            )
        }
    }

    pub struct WsReader {
        inner: ReadHalf<WsTransport>,
        buf: Vec<u8>,
        pos: usize,
    }

    impl WsReader {
        async fn read_exact_bytes(&mut self, len: usize) -> CoreResult<Vec<u8>> {
            let mut out = vec![0u8; len];
            let mut written = 0usize;
            if self.pos < self.buf.len() {
                let avail = self.buf.len() - self.pos;
                let take = avail.min(len);
                out[..take].copy_from_slice(&self.buf[self.pos..self.pos + take]);
                self.pos += take;
                written += take;
                if self.pos == self.buf.len() {
                    self.buf.clear();
                    self.pos = 0;
                }
            }
            if written < len {
                self.inner
                    .read_exact(&mut out[written..])
                    .await
                    .map_err(|e| CoreError::Transport(format!("voice ws read: {e}")))?;
            }
            Ok(out)
        }

        pub async fn read_frame(&mut self) -> CoreResult<WsFrame> {
            let mut fragmented_opcode: Option<u8> = None;
            let mut fragmented_data = Vec::new();

            loop {
                let hdr = self.read_exact_bytes(2).await?;
                let fin = (hdr[0] & 0x80) != 0;
                let opcode = hdr[0] & 0x0f;
                let masked = (hdr[1] & 0x80) != 0;
                let len7 = hdr[1] & 0x7f;

                let payload_len: usize = match len7 {
                    0..=125 => usize::from(len7),
                    126 => {
                        let ext = self.read_exact_bytes(2).await?;
                        usize::from(u16::from_be_bytes([ext[0], ext[1]]))
                    }
                    127 => {
                        let ext = self.read_exact_bytes(8).await?;
                        let len64 = u64::from_be_bytes([
                            ext[0], ext[1], ext[2], ext[3], ext[4], ext[5], ext[6], ext[7],
                        ]);
                        usize::try_from(len64).map_err(|_| {
                            CoreError::Transport("voice ws frame length overflow".to_string())
                        })?
                    }
                    _ => unreachable!(),
                };
                if payload_len > MAX_WS_FRAME_BYTES {
                    return Err(CoreError::Transport(format!(
                        "voice ws frame too large ({payload_len} bytes)"
                    )));
                }

                let mask = if masked {
                    let m = self.read_exact_bytes(4).await?;
                    Some([m[0], m[1], m[2], m[3]])
                } else {
                    None
                };

                let mut payload = if payload_len > 0 {
                    self.read_exact_bytes(payload_len).await?
                } else {
                    Vec::new()
                };
                if let Some(m) = mask {
                    for (i, b) in payload.iter_mut().enumerate() {
                        *b ^= m[i & 3];
                    }
                }

                match opcode {
                    0x8 => {
                        let (code, reason) = if payload.len() >= 2 {
                            let code = u16::from_be_bytes([payload[0], payload[1]]);
                            let reason = String::from_utf8_lossy(&payload[2..]).into_owned();
                            (code, reason)
                        } else {
                            (1000, String::new())
                        };
                        return Ok(WsFrame::Close(code, reason));
                    }
                    0x9 => return Ok(WsFrame::Ping(payload)),
                    0xA => return Ok(WsFrame::Pong),
                    0x1 | 0x2 => {
                        if fin {
                            return Ok(if opcode == 0x1 {
                                WsFrame::Text
                            } else {
                                WsFrame::Binary(payload)
                            });
                        }
                        fragmented_opcode = Some(opcode);
                        fragmented_data = payload;
                    }
                    0x0 => {
                        let Some(op) = fragmented_opcode else {
                            return Err(CoreError::Transport(
                                "unexpected WebSocket continuation frame".to_string(),
                            ));
                        };
                        if fragmented_data.len().saturating_add(payload.len()) > MAX_WS_FRAME_BYTES
                        {
                            return Err(CoreError::Transport(
                                "fragmented WebSocket message too large".to_string(),
                            ));
                        }
                        fragmented_data.extend_from_slice(&payload);
                        if fin {
                            let data = std::mem::take(&mut fragmented_data);
                            return Ok(if op == 0x1 {
                                WsFrame::Text
                            } else {
                                WsFrame::Binary(data)
                            });
                        }
                    }
                    other => {
                        return Err(CoreError::Transport(format!(
                            "unsupported WebSocket opcode 0x{other:x}"
                        )));
                    }
                }
            }
        }
    }

    pub struct WsWriter {
        inner: WriteHalf<WsTransport>,
    }

    impl WsWriter {
        async fn send_frame(&mut self, opcode: u8, payload: &[u8]) -> CoreResult<()> {
            let mask_key = uuid::Uuid::new_v4().into_bytes();
            let mask = [mask_key[0], mask_key[1], mask_key[2], mask_key[3]];
            let frame = encode_client_frame(opcode, payload, mask);
            self.inner
                .write_all(&frame)
                .await
                .map_err(|e| CoreError::Transport(format!("voice ws write: {e}")))?;
            self.inner
                .flush()
                .await
                .map_err(|e| CoreError::Transport(format!("voice ws flush: {e}")))?;
            Ok(())
        }

        pub async fn send_binary(&mut self, payload: &[u8]) -> CoreResult<()> {
            self.send_frame(0x2, payload).await
        }

        pub async fn send_pong(&mut self, payload: &[u8]) -> CoreResult<()> {
            self.send_frame(0xA, payload).await
        }

        pub async fn send_close(&mut self, code: u16, reason: &str) -> CoreResult<()> {
            let mut payload = Vec::with_capacity(2 + reason.len());
            payload.extend_from_slice(&code.to_be_bytes());
            payload.extend_from_slice(reason.as_bytes());
            self.send_frame(0x8, &payload).await
        }
    }

    pub fn encode_client_frame(opcode: u8, payload: &[u8], mask: [u8; 4]) -> Vec<u8> {
        let len = payload.len();
        let header_len = if len <= 125 {
            2 + 4
        } else if len <= u16::MAX as usize {
            2 + 2 + 4
        } else {
            2 + 8 + 4
        };
        let mut frame = Vec::with_capacity(header_len + len);
        frame.push(0x80 | (opcode & 0x0f));
        if len <= 125 {
            frame.push(0x80 | (len as u8));
        } else if len <= u16::MAX as usize {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(len as u64).to_be_bytes());
        }
        frame.extend_from_slice(&mask);
        for (i, &b) in payload.iter().enumerate() {
            frame.push(b ^ mask[i & 3]);
        }
        frame
    }

    pub fn build_voice_ws_path(params: &VoiceWsParams) -> String {
        let mut url = Url::parse("http://127.0.0.1/voice/ws").expect("static voice ws url");
        {
            let mut pairs = url.query_pairs_mut();
            pairs.append_pair("conversation_id", &params.conversation_id);
            pairs.append_pair("sample_rate", &VOICE_SAMPLE_RATE.to_string());
            pairs.append_pair("speed", &format!("{:.2}", params.playback_speed));
            pairs.append_pair("speak_progress", "true");
            pairs.append_pair("client_version", env!("CARGO_PKG_VERSION"));
            if let Some(ref voice) = params.voice_name {
                pairs.append_pair("voice", voice);
            }
            if let Some(model) = params.plan_model.filter(|m| *m > 0) {
                pairs.append_pair("plan_model", &model.to_string());
            }
        }
        match url.query() {
            Some(q) => format!("{}?{}", url.path(), q),
            None => url.path().to_string(),
        }
    }

    pub async fn connect_voice_ws(
        base_url: &str,
        csrf_token: &str,
        params: &VoiceWsParams,
    ) -> CoreResult<WsConnection> {
        let parsed = Url::parse(base_url)
            .map_err(|e| CoreError::InvalidInput(format!("invalid language_server url: {e}")))?;
        let use_tls = match parsed.scheme() {
            "https" | "wss" => true,
            "http" | "ws" => false,
            other => {
                return Err(CoreError::InvalidInput(format!(
                    "unsupported language_server scheme: {other}"
                )));
            }
        };
        let host = parsed.host_str().unwrap_or("127.0.0.1");
        if host != "127.0.0.1" && host != "localhost" && host != "::1" && host != "[::1]" {
            return Err(CoreError::InvalidInput(format!(
                "refusing non-loopback voice WebSocket host: {host}"
            )));
        }
        let port = parsed
            .port_or_known_default()
            .ok_or_else(|| CoreError::InvalidInput("missing language_server port".to_string()))?;

        let tcp = TcpStream::connect((host, port))
            .await
            .map_err(|e| CoreError::Transport(format!("voice ws tcp connect: {e}")))?;
        let _ = tcp.set_nodelay(true);

        let mut transport = if use_tls {
            #[allow(deprecated)]
            let provider = Arc::new(rustls::crypto::ring::default_provider());
            let mut tls_config = rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .map_err(|e| CoreError::Transport(format!("voice ws tls versions: {e}")))?
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(LoopbackSelfSignedVerifier))
            .with_no_client_auth();
            // Force HTTP/1.1 so Go net/http accepts RFC 6455 Upgrade instead of negotiating h2.
            tls_config.alpn_protocols = vec![b"http/1.1".to_vec()];
            let connector = tokio_rustls::TlsConnector::from(Arc::new(tls_config));
            let server_name = ServerName::try_from("localhost".to_string())
                .map_err(|e| CoreError::Transport(format!("voice ws server name: {e}")))?;
            let tls_stream = connector
                .connect(server_name, tcp)
                .await
                .map_err(|e| CoreError::Transport(format!("voice ws tls handshake: {e}")))?;
            WsTransport::Tls(Box::new(tls_stream))
        } else {
            WsTransport::Plain(tcp)
        };

        let key_bytes = uuid::Uuid::new_v4().into_bytes();
        let ws_key = base64::engine::general_purpose::STANDARD.encode(key_bytes);
        let expected_accept = compute_ws_accept(&ws_key);
        let path_and_query = build_voice_ws_path(params);

        let mut req = format!(
            "GET {path_and_query} HTTP/1.1\r\n\
             Host: {host}:{port}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: {ws_key}\r\n\
             Sec-WebSocket-Version: 13\r\n\
             Sec-WebSocket-Protocol: {VOICE_WS_SUBPROTOCOL}\r\n\
             {CSRF_HEADER}: {csrf_token}\r\n"
        );
        if let Some(ref lang) = params.language {
            let clean = lang.replace(['\r', '\n'], "");
            if !clean.is_empty() {
                req.push_str(&format!("Accept-Language: {clean}\r\n"));
            }
        }
        req.push_str("\r\n");

        transport
            .write_all(req.as_bytes())
            .await
            .map_err(|e| CoreError::Transport(format!("voice ws handshake write: {e}")))?;
        transport
            .flush()
            .await
            .map_err(|e| CoreError::Transport(format!("voice ws handshake flush: {e}")))?;

        let mut resp_buf = Vec::with_capacity(1024);
        let mut tmp = [0u8; 512];
        let header_end = loop {
            let n = transport
                .read(&mut tmp)
                .await
                .map_err(|e| CoreError::Transport(format!("voice ws handshake read: {e}")))?;
            if n == 0 {
                return Err(CoreError::Transport(
                    "language_server closed connection during Voice mode handshake.".to_string(),
                ));
            }
            resp_buf.extend_from_slice(&tmp[..n]);
            if let Some(idx) = find_header_end(&resp_buf) {
                break idx;
            }
            if resp_buf.len() > 16 * 1024 {
                return Err(CoreError::Transport(
                    "voice ws handshake response headers too large".to_string(),
                ));
            }
        };

        let header_bytes = &resp_buf[..header_end];
        let leftover = resp_buf[header_end + 4..].to_vec();
        validate_handshake_response(header_bytes, &leftover, &expected_accept)?;

        Ok(WsConnection {
            transport,
            leftover,
        })
    }

    fn find_header_end(buf: &[u8]) -> Option<usize> {
        buf.windows(4).position(|w| w == b"\r\n\r\n")
    }

    pub fn validate_handshake_response(
        header_bytes: &[u8],
        body_preview: &[u8],
        expected_accept: &str,
    ) -> CoreResult<()> {
        let header_str = String::from_utf8_lossy(header_bytes);
        let mut lines = header_str.split("\r\n");
        let status_line = lines.next().unwrap_or_default();
        let status_code = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);

        if status_code != 101 {
            let body = String::from_utf8_lossy(body_preview).trim().to_string();
            let detail = if body.is_empty() {
                status_line.to_string()
            } else {
                format!("{status_line}: {body}")
            };
            return Err(CoreError::Rpc {
                code: status_code.to_string(),
                message: format!("Voice mode handshake rejected ({detail})"),
            });
        }

        let mut got_accept = None;
        let mut got_protocol = None;
        for line in lines {
            if let Some((name, value)) = line.split_once(':') {
                let name_lower = name.trim().to_ascii_lowercase();
                let val = value.trim();
                if name_lower == "sec-websocket-accept" {
                    got_accept = Some(val.to_string());
                } else if name_lower == "sec-websocket-protocol" {
                    got_protocol = Some(val.to_string());
                }
            }
        }

        if got_accept.as_deref() != Some(expected_accept) {
            return Err(CoreError::Transport(
                "Invalid Sec-WebSocket-Accept header from language_server.".to_string(),
            ));
        }
        if let Some(proto) = got_protocol {
            if !proto
                .to_ascii_lowercase()
                .starts_with(VOICE_WS_SUBPROTOCOL)
            {
                return Err(CoreError::Transport(format!(
                    "Unexpected Voice WebSocket subprotocol: {proto}"
                )));
            }
        }
        Ok(())
    }

    pub fn compute_ws_accept(ws_key: &str) -> String {
        let mut input = Vec::with_capacity(ws_key.len() + WS_GUID.len());
        input.extend_from_slice(ws_key.as_bytes());
        input.extend_from_slice(WS_GUID.as_bytes());
        let digest = sha1(&input);
        base64::engine::general_purpose::STANDARD.encode(digest)
    }

    /// Minimal RFC 3174 SHA-1 used exclusively for RFC 6455 Sec-WebSocket-Accept.
    pub fn sha1(data: &[u8]) -> [u8; 20] {
        let mut h0: u32 = 0x6745_2301;
        let mut h1: u32 = 0xEFCD_AB89;
        let mut h2: u32 = 0x98BA_DCFE;
        let mut h3: u32 = 0x1032_5476;
        let mut h4: u32 = 0xC3D2_E1F0;

        let bit_len = (data.len() as u64).wrapping_mul(8);
        let mut msg = data.to_vec();
        msg.push(0x80);
        while (msg.len() % 64) != 56 {
            msg.push(0);
        }
        msg.extend_from_slice(&bit_len.to_be_bytes());

        for chunk in msg.as_chunks::<64>().0 {
            let mut w = [0u32; 80];
            for i in 0..16 {
                w[i] = u32::from_be_bytes([
                    chunk[i * 4],
                    chunk[i * 4 + 1],
                    chunk[i * 4 + 2],
                    chunk[i * 4 + 3],
                ]);
            }
            for i in 16..80 {
                w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
            }

            let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
            for (i, &wi) in w.iter().enumerate() {
                let (f, k) = match i {
                    0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                    20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                    40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                    _ => (b ^ c ^ d, 0xCA62_C1D6),
                };
                let temp = a
                    .rotate_left(5)
                    .wrapping_add(f)
                    .wrapping_add(e)
                    .wrapping_add(k)
                    .wrapping_add(wi);
                e = d;
                d = c;
                c = b.rotate_left(30);
                b = a;
                a = temp;
            }
            h0 = h0.wrapping_add(a);
            h1 = h1.wrapping_add(b);
            h2 = h2.wrapping_add(c);
            h3 = h3.wrapping_add(d);
            h4 = h4.wrapping_add(e);
        }

        let mut out = [0u8; 20];
        out[0..4].copy_from_slice(&h0.to_be_bytes());
        out[4..8].copy_from_slice(&h1.to_be_bytes());
        out[8..12].copy_from_slice(&h2.to_be_bytes());
        out[12..16].copy_from_slice(&h3.to_be_bytes());
        out[16..20].copy_from_slice(&h4.to_be_bytes());
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc6455_ws_accept_matches_spec_vector() {
        // RFC 6455 Section 4.2.2 example key & accept.
        assert_eq!(
            ws::compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn voice_ws_path_encodes_query_params() {
        let path = ws::build_voice_ws_path(&VoiceWsParams {
            conversation_id: "conv-123".to_string(),
            voice_name: Some("Aoede".to_string()),
            playback_speed: 1.25,
            plan_model: Some(1026),
            language: Some("ru".to_string()),
        });
        assert!(path.starts_with("/voice/ws?"));
        assert!(path.contains("conversation_id=conv-123"));
        assert!(path.contains("sample_rate=16000"));
        assert!(path.contains("speed=1.25"));
        assert!(path.contains("speak_progress=true"));
        assert!(path.contains("voice=Aoede"));
        assert!(path.contains("plan_model=1026"));
    }

    #[test]
    fn protobuf_client_encode_mic_and_settings() {
        let mic = proto::encode_mic_audio(&[1, 2, 3, 4], 42);
        // field 2 (tag 0x12), len 4, [1,2,3,4], field 7 (tag 0x38), varint 42 (0x2a)
        assert_eq!(mic, vec![0x12, 0x04, 1, 2, 3, 4, 0x38, 42]);

        let settings = proto::encode_settings_update(Some(5), Some(1.5));
        // field 3 (tag 0x1a), len 11, [0x08, 5, 0x11, 1.5f64 le bytes]
        let mut expected = vec![0x1a, 11, 0x08, 5, 0x11];
        expected.extend_from_slice(&1.5f64.to_le_bytes());
        assert_eq!(settings, expected);
    }

    #[test]
    fn protobuf_server_decode_all_message_types() {
        // Pack VoiceAudio (field 1), SessionStatus (field 2), VoiceTranscript (field 7),
        // UserSpeech (field 8), ClearAudio (field 9), AudioTiming (field 10),
        // AckMicSeq (field 12), AgentVoiceConversation (field 13).
        let mut raw = Vec::new();
        // 1: voice_audio = [0xaa, 0xbb]
        raw.extend_from_slice(&[0x0a, 0x02, 0xaa, 0xbb]);
        // 2: session_status { state=2 (LISTENING), cascade_id="c1" }
        raw.extend_from_slice(&[0x12, 0x06, 0x08, 0x02, 0x32, 0x02, b'c', b'1']);
        // 7: voice_transcript { text="hi", seq=3, audio_ms=120 }
        raw.extend_from_slice(&[0x3a, 0x08, 0x0a, 0x02, b'h', b'i', 0x10, 0x03, 0x18, 120]);
        // 8: user_speech { text="yo", seq=1, interim=true }
        raw.extend_from_slice(&[0x42, 0x08, 0x0a, 0x02, b'y', b'o', 0x10, 0x01, 0x18, 0x01]);
        // 9: clear_audio {}
        raw.extend_from_slice(&[0x4a, 0x00]);
        // 10: audio_timing { seq=3, audio_ms=120, playback_speed=1.25 }
        let mut timing = vec![0x08, 0x03, 0x10, 120, 0x19];
        timing.extend_from_slice(&1.25f64.to_le_bytes());
        raw.push(0x52);
        raw.push(timing.len() as u8);
        raw.extend_from_slice(&timing);
        // 12: ack_mic_seq = 9
        raw.extend_from_slice(&[0x60, 0x09]);
        // 13: agent_voice_conversation { conversation_id = "conv-9" }
        raw.extend_from_slice(&[0x6a, 0x08, 0x0a, 0x06, b'c', b'o', b'n', b'v', b'-', b'9']);

        let msgs = proto::decode_server_messages(&raw).expect("decode server messages");
        assert_eq!(msgs.len(), 8);
        assert_eq!(msgs[0], proto::ServerMessage::VoiceAudio(vec![0xaa, 0xbb]));
        assert_eq!(
            msgs[1],
            proto::ServerMessage::SessionStatus {
                state: 2,
                failure_reason: 0,
                message: String::new(),
                attempt: 0,
                max_attempts: 0,
                cascade_id: "c1".to_string(),
            }
        );
        assert_eq!(
            msgs[2],
            proto::ServerMessage::VoiceTranscript {
                text: "hi".to_string(),
                seq: 3,
                audio_ms: 120,
            }
        );
        assert_eq!(
            msgs[3],
            proto::ServerMessage::UserSpeech {
                text: "yo".to_string(),
                seq: 1,
                interim: true,
            }
        );
        assert_eq!(msgs[4], proto::ServerMessage::ClearAudio);
        assert_eq!(
            msgs[5],
            proto::ServerMessage::AudioTiming {
                seq: 3,
                audio_ms: 120,
                playback_speed: 1.25,
            }
        );
        assert_eq!(msgs[6], proto::ServerMessage::AckMicSeq(9));
        assert_eq!(
            msgs[7],
            proto::ServerMessage::AgentVoiceConversation {
                conversation_id: "conv-9".to_string(),
            }
        );
    }

    #[test]
    fn transcript_merging_handles_deltas_and_cumulative_updates() {
        assert_eq!(
            merge_transcript_piece(None, None, 1, "Hello"),
            "Hello"
        );
        assert_eq!(
            merge_transcript_piece(Some("Hello"), Some(1), 1, "Hello world"),
            "Hello world"
        );
        assert_eq!(
            merge_transcript_piece(Some("Hello"), Some(1), 1, " world"),
            "Hello world"
        );
        // Punctuation and casing revisions in cumulative ASR updates must replace, not duplicate.
        assert_eq!(
            merge_transcript_piece(
                Some("Привет,"),
                Some(1),
                1,
                "Привет. Проверь, сколько"
            ),
            "Привет. Проверь, сколько"
        );
        assert_eq!(
            merge_transcript_piece(
                Some("Привет. Проверь, сколько"),
                Some(1),
                1,
                "Привет, проверь, сколько места на диске C."
            ),
            "Привет, проверь, сколько места на диске C."
        );
        assert_eq!(
            merge_transcript_piece(Some("Hello world"), Some(1), 2, "Next turn"),
            "Next turn"
        );
    }

    #[test]
    fn ws_client_frame_encoding_masks_payload() {
        let mask = [0x12, 0x34, 0x56, 0x78];
        let payload = b"abcd";
        let frame = ws::encode_client_frame(0x2, payload, mask);
        assert_eq!(frame[0], 0x82); // FIN + Binary
        assert_eq!(frame[1], 0x84); // MASK + len 4
        assert_eq!(&frame[2..6], &mask);
        assert_eq!(
            &frame[6..10],
            &[b'a' ^ 0x12, b'b' ^ 0x34, b'c' ^ 0x56, b'd' ^ 0x78]
        );
    }

    #[test]
    fn handshake_validation_checks_status_and_accept() {
        let accept = ws::compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ==");
        let ok_resp = format!(
            "HTTP/1.1 101 Switching Protocols\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Accept: {accept}\r\n\
             Sec-WebSocket-Protocol: jetski-voice-proto"
        );
        assert!(ws::validate_handshake_response(ok_resp.as_bytes(), b"", &accept).is_ok());

        let bad_status = b"HTTP/1.1 404 Not Found\r\nContent-Type: text/plain";
        assert!(ws::validate_handshake_response(bad_status, b"missing", &accept).is_err());

        let bad_accept = b"HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: wrong";
        assert!(ws::validate_handshake_response(bad_accept, b"", &accept).is_err());
    }

    #[tokio::test]
    async fn ws_client_roundtrips_with_local_loopback_server() {
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = vec![0u8; 2048];
            let n = sock.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.contains("GET /voice/ws?"));
            assert!(req.contains("Sec-WebSocket-Protocol: jetski-voice-proto"));
            assert!(req.contains("x-codeium-csrf-token: test-csrf"));
            let key = req
                .lines()
                .find_map(|l| l.strip_prefix("Sec-WebSocket-Key: "))
                .unwrap()
                .trim();
            let accept = ws::compute_ws_accept(key);
            let resp = format!(
                "HTTP/1.1 101 Switching Protocols\r\n\
                 Upgrade: websocket\r\n\
                 Connection: Upgrade\r\n\
                 Sec-WebSocket-Accept: {accept}\r\n\
                 Sec-WebSocket-Protocol: jetski-voice-proto\r\n\r\n"
            );
            sock.write_all(resp.as_bytes()).await.unwrap();

            // Send an unmasked server binary frame containing SessionStatus(LISTENING).
            let status_pb = [0x12u8, 0x02, 0x08, 0x02];
            let mut server_frame = vec![0x82, status_pb.len() as u8];
            server_frame.extend_from_slice(&status_pb);
            sock.write_all(&server_frame).await.unwrap();

            // Read one masked binary frame from client and echo close.
            let mut client_buf = [0u8; 64];
            let cn = sock.read(&mut client_buf).await.unwrap();
            assert!(cn >= 6);
            assert_eq!(client_buf[0], 0x82);
            // Send close frame 1000
            sock.write_all(&[0x88, 0x02, 0x03, 0xe8]).await.unwrap();
        });

        let conn = ws::connect_voice_ws(
            &format!("http://127.0.0.1:{}", addr.port()),
            "test-csrf",
            &VoiceWsParams {
                conversation_id: "conv-test".to_string(),
                voice_name: None,
                playback_speed: 1.0,
                plan_model: None,
                language: None,
            },
        )
        .await
        .expect("connect to loopback ws");

        let (mut reader, mut writer) = conn.split();
        let frame = reader.read_frame().await.expect("read server frame");
        match frame {
            ws::WsFrame::Binary(bytes) => {
                let msgs = proto::decode_server_messages(&bytes).unwrap();
                assert_eq!(
                    msgs,
                    vec![proto::ServerMessage::SessionStatus {
                        state: 2,
                        failure_reason: 0,
                        message: String::new(),
                        attempt: 0,
                        max_attempts: 0,
                        cascade_id: String::new(),
                    }]
                );
            }
            _ => panic!("expected binary frame"),
        }

        let mic_pb = proto::encode_mic_audio(&[0, 1, 2, 3], 1);
        writer.send_binary(&mic_pb).await.unwrap();
        let close = reader.read_frame().await.unwrap();
        assert!(matches!(close, ws::WsFrame::Close(1000, _)));
        server.await.unwrap();
    }

    #[tokio::test]
    async fn dedicated_ws_reader_task_preserves_partial_frames_during_concurrent_select_events() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 2048];
            let n = sock.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            let key = req
                .lines()
                .find_map(|line| {
                    let (k, v) = line.split_once(':')?;
                    if k.eq_ignore_ascii_case("sec-websocket-key") {
                        Some(v.trim().to_string())
                    } else {
                        None
                    }
                })
                .unwrap();
            let accept = ws::compute_ws_accept(&key);
            let resp = format!(
                "HTTP/1.1 101 Switching Protocols\r\n\
                 Upgrade: websocket\r\n\
                 Connection: Upgrade\r\n\
                 Sec-WebSocket-Accept: {accept}\r\n\
                 Sec-WebSocket-Protocol: jetski-voice-proto\r\n\r\n"
            );
            sock.write_all(resp.as_bytes()).await.unwrap();

            // Drip-feed a binary frame byte-by-byte while the client services timer ticks.
            let payload: Vec<u8> = (0u8..48).collect();
            let mut frame = vec![0x82, payload.len() as u8];
            frame.extend_from_slice(&payload);
            for byte in frame {
                sock.write_all(&[byte]).await.unwrap();
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
            sock.write_all(&[0x88, 0x02, 0x03, 0xe8]).await.unwrap();
        });

        let conn = ws::connect_voice_ws(
            &format!("http://127.0.0.1:{}", addr.port()),
            "test-csrf",
            &VoiceWsParams {
                conversation_id: "conv-partial".to_string(),
                voice_name: None,
                playback_speed: 1.0,
                plan_model: None,
                language: None,
            },
        )
        .await
        .unwrap();

        let (ws_reader, _writer) = conn.split();
        let (frame_tx, mut frame_rx) = mpsc::channel::<CoreResult<ws::WsFrame>>(8);
        let reader_task = tokio::spawn(async move {
            let mut ws_reader = ws_reader;
            loop {
                let res = ws_reader.read_frame().await;
                let is_terminal = matches!(res, Err(_) | Ok(ws::WsFrame::Close(_, _)));
                if frame_tx.send(res).await.is_err() || is_terminal {
                    break;
                }
            }
        });

        let mut tick = tokio::time::interval(Duration::from_millis(1));
        let mut tick_count = 0usize;
        let mut received = Vec::new();
        loop {
            tokio::select! {
                biased;
                _ = tick.tick() => {
                    tick_count += 1;
                }
                maybe_frame = frame_rx.recv() => {
                    match maybe_frame {
                        Some(Ok(ws::WsFrame::Binary(bytes))) => received.push(bytes),
                        Some(Ok(ws::WsFrame::Close(1000, _))) | None => break,
                        Some(other) => panic!("unexpected ws frame: {other:?}"),
                    }
                }
            }
        }
        reader_task.abort();
        server.await.unwrap();

        assert!(tick_count >= 5, "select! should have fired concurrent ticks");
        assert_eq!(received, vec![(0u8..48).collect::<Vec<u8>>()]);
    }
}
