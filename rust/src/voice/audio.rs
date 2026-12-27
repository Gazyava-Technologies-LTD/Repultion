use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::error::{CoreError, CoreResult};

pub const VOICE_SAMPLE_RATE: u32 = 16_000;
pub const VOICE_MAX_DURATION_SECS: usize = 300;
pub const VOICE_MAX_SAMPLES: usize = VOICE_SAMPLE_RATE as usize * VOICE_MAX_DURATION_SECS;
pub const VOICE_MIN_DURATION_MS: u64 = 250;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
const CHUNK_FRAMES: usize = 960; // 60 ms at 16 kHz
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
const CHUNK_BYTES: usize = CHUNK_FRAMES * 2;
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
const PROGRESS_INTERVAL: Duration = Duration::from_millis(60);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VoiceInputDevice {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub is_default: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CaptureConfig {
    /// Maximum number of samples to record before stopping automatically (`None` = unlimited).
    pub max_samples: Option<usize>,
    /// Whether captured PCM samples should be accumulated in memory for `CaptureOutcome.samples`.
    pub retain_samples: bool,
}

impl CaptureConfig {
    pub const RECORDING: Self = Self {
        max_samples: Some(VOICE_MAX_SAMPLES),
        retain_samples: true,
    };

    pub const LIVE_STREAM: Self = Self {
        max_samples: None,
        retain_samples: false,
    };
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", test))]
struct CaptureAccumulator {
    config: CaptureConfig,
    samples: Vec<i16>,
    scratch: Vec<i16>,
    total_samples: u64,
    hit_max_duration: bool,
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", test))]
impl CaptureAccumulator {
    fn new(config: CaptureConfig) -> Self {
        let initial_cap = if config.retain_samples {
            VOICE_SAMPLE_RATE as usize * 15
        } else {
            0
        };
        Self {
            config,
            samples: Vec::with_capacity(initial_cap),
            scratch: Vec::new(),
            total_samples: 0,
            hit_max_duration: false,
        }
    }

    fn remaining_budget(&self) -> usize {
        match self.config.max_samples {
            Some(max) => (max as u64).saturating_sub(self.total_samples) as usize,
            None => usize::MAX,
        }
    }

    fn push_pcm16_le(&mut self, bytes: &[u8], carry: &mut Option<u8>) -> &[i16] {
        let remaining = self.remaining_budget();
        if self.config.retain_samples {
            let prev = self.samples.len();
            let max_total = self.config.max_samples.unwrap_or(usize::MAX);
            decode_pcm16_le_bytes(bytes, carry, &mut self.samples, max_total);
            let added = self.samples.len().saturating_sub(prev);
            self.total_samples = self.total_samples.saturating_add(added as u64);
            if self
                .config
                .max_samples
                .is_some_and(|max| self.total_samples >= max as u64)
            {
                self.hit_max_duration = true;
            }
            &self.samples[prev..]
        } else {
            self.scratch.clear();
            decode_pcm16_le_bytes(bytes, carry, &mut self.scratch, remaining);
            self.total_samples = self.total_samples.saturating_add(self.scratch.len() as u64);
            if self
                .config
                .max_samples
                .is_some_and(|max| self.total_samples >= max as u64)
            {
                self.hit_max_duration = true;
            }
            &self.scratch
        }
    }

    #[cfg(any(target_os = "linux", test))]
    fn push_i16_slice(&mut self, chunk: &[i16]) -> &[i16] {
        let take = chunk.len().min(self.remaining_budget());
        if self.config.retain_samples {
            let prev = self.samples.len();
            self.samples.extend_from_slice(&chunk[..take]);
            self.total_samples = self.total_samples.saturating_add(take as u64);
            if self
                .config
                .max_samples
                .is_some_and(|max| self.total_samples >= max as u64)
            {
                self.hit_max_duration = true;
            }
            &self.samples[prev..]
        } else {
            self.scratch.clear();
            self.scratch.extend_from_slice(&chunk[..take]);
            self.total_samples = self.total_samples.saturating_add(take as u64);
            if self
                .config
                .max_samples
                .is_some_and(|max| self.total_samples >= max as u64)
            {
                self.hit_max_duration = true;
            }
            &self.scratch
        }
    }

    #[cfg(any(target_os = "linux", test))]
    fn total_samples(&self) -> u64 {
        self.total_samples
    }

    fn hit_max_duration(&self) -> bool {
        self.hit_max_duration
    }

    fn elapsed_ms(&self) -> u64 {
        self.total_samples.saturating_mul(1000) / u64::from(VOICE_SAMPLE_RATE)
    }

    fn into_outcome(mut self, cancelled: bool) -> CaptureOutcome {
        if cancelled {
            self.samples.clear();
        }
        CaptureOutcome {
            samples: self.samples,
            hit_max_duration: self.hit_max_duration,
        }
    }
}

#[derive(Debug)]
pub struct CaptureOutcome {
    pub samples: Vec<i16>,
    pub hit_max_duration: bool,
}

pub struct CaptureHandle {
    stop: Arc<AtomicBool>,
    cancel: Arc<AtomicBool>,
    join: Option<JoinHandle<CoreResult<CaptureOutcome>>>,
}

impl CaptureHandle {
    pub fn request_stop(&self) {
        self.stop.store(true, std::sync::atomic::Ordering::Release);
    }

    pub fn request_cancel(&self) {
        self.cancel
            .store(true, std::sync::atomic::Ordering::Release);
        self.stop.store(true, std::sync::atomic::Ordering::Release);
    }

    pub fn finish(mut self) -> CoreResult<CaptureOutcome> {
        self.request_stop();
        match self.join.take() {
            Some(handle) => handle.join().map_err(|_| {
                CoreError::Io(std::io::Error::other("audio capture thread panicked"))
            })?,
            None => Ok(CaptureOutcome {
                samples: Vec::new(),
                hit_max_duration: false,
            }),
        }
    }

    pub fn cancel_and_join(mut self) {
        self.request_cancel();
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }

    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }

    pub fn take_result(&mut self) -> Option<CoreResult<CaptureOutcome>> {
        if self.join.as_ref().is_some_and(JoinHandle::is_finished) {
            return self.join.take().map(|handle| {
                handle.join().map_err(|_| {
                    CoreError::Io(std::io::Error::other("audio capture thread panicked"))
                })?
            });
        }
        None
    }
}

impl Drop for CaptureHandle {
    fn drop(&mut self) {
        self.request_cancel();
    }
}

pub fn compute_rms_level(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let sum_sq: f64 = samples
        .iter()
        .map(|&s| {
            let v = f64::from(s) / 32_768.0;
            v * v
        })
        .sum();
    let rms = (sum_sq / samples.len() as f64).sqrt();
    ((rms * 4.5).sqrt() as f32).clamp(0.0, 1.0)
}

pub fn validate_recorded_audio(samples: &[i16], sample_rate: u32) -> Result<(), String> {
    if sample_rate == 0 || samples.is_empty() {
        return Err("Recording too short".to_string());
    }
    let duration_ms = (samples.len() as u64).saturating_mul(1000) / u64::from(sample_rate);
    if duration_ms < VOICE_MIN_DURATION_MS {
        return Err("Recording too short".to_string());
    }
    let peak = samples.iter().map(|&s| s.unsigned_abs()).max().unwrap_or(0);
    if peak < 16 {
        return Err(
            "No microphone audio detected. Check your microphone and input permissions."
                .to_string(),
        );
    }
    Ok(())
}

pub fn encode_wav_pcm16_mono(samples: &[i16], sample_rate: u32) -> CoreResult<Vec<u8>> {
    if sample_rate == 0 {
        return Err(CoreError::InvalidInput(
            "WAV sample rate must be positive".to_string(),
        ));
    }
    let data_bytes = samples
        .len()
        .checked_mul(2)
        .and_then(|n| u32::try_from(n).ok())
        .ok_or_else(|| CoreError::InvalidInput("recorded audio exceeds WAV size limit".into()))?;
    let riff_size = data_bytes
        .checked_add(36)
        .ok_or_else(|| CoreError::InvalidInput("recorded audio exceeds WAV size limit".into()))?;
    let byte_rate = sample_rate
        .checked_mul(2)
        .ok_or_else(|| CoreError::InvalidInput("WAV sample rate overflow".into()))?;

    let mut out = Vec::with_capacity(44 + data_bytes as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff_size.to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes()); // PCM chunk size
    out.extend_from_slice(&1u16.to_le_bytes()); // audio format = PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // channels = 1
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&byte_rate.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes()); // block align
    out.extend_from_slice(&16u16.to_le_bytes()); // bits per sample
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_bytes.to_le_bytes());
    for &s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    Ok(out)
}

/// Splits PCM samples into chunks no longer than `max_chunk_secs`, preferring
/// the quietest 100 ms window within the final 5 seconds before the limit so
/// words are not cut mid-syllable.
pub fn split_pcm_chunks(samples: &[i16], sample_rate: u32, max_chunk_secs: usize) -> Vec<&[i16]> {
    if samples.is_empty() {
        return Vec::new();
    }
    let sr = sample_rate.max(1) as usize;
    let max_frames = max_chunk_secs.max(1).saturating_mul(sr);
    if samples.len() <= max_frames {
        return vec![samples];
    }

    let search_back = (5 * sr).min(max_frames / 2);
    let win = (sr / 10).max(1);
    let mut chunks = Vec::new();
    let mut start = 0usize;

    while start < samples.len() {
        let remaining = samples.len() - start;
        if remaining <= max_frames {
            chunks.push(&samples[start..]);
            break;
        }
        let hard_end = start + max_frames;
        let search_start = hard_end.saturating_sub(search_back).max(start + win);
        let mut best_split = hard_end;
        let mut best_energy = f64::INFINITY;

        let mut pos = search_start;
        while pos + win <= hard_end {
            let energy: f64 = samples[pos..pos + win]
                .iter()
                .map(|&s| {
                    let v = f64::from(s);
                    v * v
                })
                .sum();
            if energy < best_energy {
                best_energy = energy;
                best_split = pos + win / 2;
            }
            pos += (win / 2).max(1);
        }

        if best_split <= start {
            best_split = hard_end;
        }
        chunks.push(&samples[start..best_split]);
        start = best_split;
    }
    chunks
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos", test))]
pub(crate) fn decode_pcm16_le_bytes(
    bytes: &[u8],
    carry: &mut Option<u8>,
    out: &mut Vec<i16>,
    max_samples: usize,
) -> usize {
    let mut added = 0usize;
    let mut idx = 0usize;
    if out.len() >= max_samples {
        return 0;
    }
    if let Some(prev) = carry.take() {
        if let Some(&first) = bytes.first() {
            out.push(i16::from_le_bytes([prev, first]));
            added += 1;
            idx = 1;
        } else {
            *carry = Some(prev);
            return 0;
        }
    }
    while idx + 1 < bytes.len() && out.len() < max_samples {
        out.push(i16::from_le_bytes([bytes[idx], bytes[idx + 1]]));
        added += 1;
        idx += 2;
    }
    if idx < bytes.len() && out.len() < max_samples {
        *carry = Some(bytes[idx]);
    }
    added
}

#[cfg(any(target_os = "linux", test))]
pub fn parse_pactl_sources(stdout: &str) -> Vec<VoiceInputDevice> {
    let mut out = Vec::new();
    for line in stdout.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut cols = trimmed.split('\t');
        let Some(_index) = cols.next() else {
            continue;
        };
        let Some(name) = cols.next().map(str::trim) else {
            continue;
        };
        if name.is_empty() || name.ends_with(".monitor") {
            continue;
        }
        if !out.iter().any(|d: &VoiceInputDevice| d.id == name) {
            out.push(VoiceInputDevice {
                id: name.to_string(),
                name: name.to_string(),
                is_default: false,
            });
        }
    }
    out
}

#[cfg(any(target_os = "linux", test))]
pub fn parse_arecord_devices(stdout: &str) -> Vec<VoiceInputDevice> {
    let mut out = Vec::new();
    for line in stdout.lines() {
        if line.is_empty() || line.starts_with(char::is_whitespace) {
            continue;
        }
        let id = line.trim();
        if id.is_empty()
            || id == "null"
            || id == "discard"
            || id.starts_with("surround")
            || id.starts_with("iec958")
            || id.starts_with("hdmi")
            || id.starts_with("dshare")
            || id.starts_with("dmix")
            || id.starts_with("usbstream")
            || id.starts_with("speex")
            || id.starts_with("samplerate")
            || id.starts_with("upmix")
            || id.starts_with("vdownmix")
        {
            continue;
        }
        if !out.iter().any(|d: &VoiceInputDevice| d.id == id) {
            out.push(VoiceInputDevice {
                id: id.to_string(),
                name: id.to_string(),
                is_default: id == "default",
            });
        }
    }
    out
}

#[cfg(any(target_os = "linux", test))]
const MAX_WAV_HEADER_BYTES: usize = 64 * 1024;

#[cfg(any(target_os = "linux", test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WavHeaderParse {
    NotWav,
    Incomplete,
    DataStart(usize),
    Invalid,
}

#[cfg(any(target_os = "linux", test))]
pub(crate) fn parse_wav_header(buf: &[u8]) -> WavHeaderParse {
    if buf.len() < 4 {
        return if b"RIFF".starts_with(buf) {
            WavHeaderParse::Incomplete
        } else {
            WavHeaderParse::NotWav
        };
    }
    if &buf[0..4] != b"RIFF" {
        return WavHeaderParse::NotWav;
    }
    if buf.len() < 12 {
        return if buf.len() > 8 && !b"WAVE".starts_with(&buf[8..]) {
            WavHeaderParse::NotWav
        } else {
            WavHeaderParse::Incomplete
        };
    }
    if &buf[8..12] != b"WAVE" {
        return WavHeaderParse::NotWav;
    }

    let mut offset: usize = 12;
    loop {
        if buf.len() < offset.saturating_add(8) {
            return WavHeaderParse::Incomplete;
        }
        let id = &buf[offset..offset + 4];
        let size = u32::from_le_bytes([
            buf[offset + 4],
            buf[offset + 5],
            buf[offset + 6],
            buf[offset + 7],
        ]) as u64;
        if id == b"data" {
            return offset
                .checked_add(8)
                .map_or(WavHeaderParse::Invalid, WavHeaderParse::DataStart);
        }
        let Some(padded_size) = size.checked_add(size & 1) else {
            return WavHeaderParse::Invalid;
        };
        let Some(next) = (offset as u64)
            .checked_add(8)
            .and_then(|v| v.checked_add(padded_size))
        else {
            return WavHeaderParse::Invalid;
        };
        if next > MAX_WAV_HEADER_BYTES as u64 {
            return WavHeaderParse::Invalid;
        }
        let next_usize = next as usize;
        if buf.len() < next_usize {
            return WavHeaderParse::Incomplete;
        }
        offset = next_usize;
    }
}

pub fn list_input_devices() -> Vec<VoiceInputDevice> {
    #[cfg(target_os = "windows")]
    {
        winmm::list_input_devices()
    }
    #[cfg(target_os = "linux")]
    {
        linux::list_input_devices()
    }
    #[cfg(target_os = "macos")]
    {
        Vec::new()
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        Vec::new()
    }
}

pub type PcmChunkCallback = Arc<dyn Fn(&[i16]) + Send + Sync>;

#[allow(dead_code)]
pub fn spawn_capture(
    device_id: Option<String>,
    on_progress: impl Fn(f32, u64) + Send + 'static,
) -> CoreResult<CaptureHandle> {
    spawn_capture_with_chunks(device_id, on_progress, None)
}

pub fn spawn_capture_with_chunks(
    device_id: Option<String>,
    on_progress: impl Fn(f32, u64) + Send + 'static,
    on_chunk: Option<PcmChunkCallback>,
) -> CoreResult<CaptureHandle> {
    spawn_capture_configured(device_id, on_progress, on_chunk, CaptureConfig::RECORDING)
}

pub fn spawn_capture_configured(
    device_id: Option<String>,
    on_progress: impl Fn(f32, u64) + Send + 'static,
    on_chunk: Option<PcmChunkCallback>,
    config: CaptureConfig,
) -> CoreResult<CaptureHandle> {
    let stop = Arc::new(AtomicBool::new(false));
    let cancel = Arc::new(AtomicBool::new(false));

    #[cfg(target_os = "windows")]
    {
        winmm::spawn_capture(device_id, stop, cancel, on_progress, on_chunk, config)
    }
    #[cfg(target_os = "linux")]
    {
        linux::spawn_capture(device_id, stop, cancel, on_progress, on_chunk, config)
    }
    #[cfg(target_os = "macos")]
    {
        macos::spawn_capture(device_id, stop, cancel, on_progress, on_chunk, config)
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = (device_id, on_progress, on_chunk, config, stop, cancel);
        Err(CoreError::InvalidInput(
            "Voice recording is not supported on this platform".to_string(),
        ))
    }
}

#[cfg(any(target_os = "windows", test))]
#[derive(Clone, Copy, Default)]
struct BufferState {
    done: bool,
    consumed: bool,
    bytes: usize,
}

#[cfg(any(target_os = "windows", test))]
fn drain_done_buffers(headers: &mut [BufferState], next_idx: usize, stopping: bool) -> Vec<usize> {
    if headers.is_empty() {
        return Vec::new();
    }
    let next_idx = next_idx % headers.len();
    let mut done = Vec::new();
    for idx in (next_idx..headers.len()).chain(0..next_idx) {
        let header = &mut headers[idx];
        if header.consumed {
            continue;
        }
        if !header.done {
            // During capture, leave buffers behind a pending one in queue order.
            if !stopping {
                break;
            }
            continue;
        }
        header.consumed = true;
        done.push(idx);
    }
    done
}

#[cfg(any(target_os = "windows", test))]
const WAVE_MAPPER: u32 = 0xFFFF_FFFF;
#[cfg(any(target_os = "windows", test))]
const MMSYSERR_NOERROR: u32 = 0;
#[cfg(any(target_os = "windows", test))]
const MMSYSERR_BADDEVICEID: u32 = 2;
#[cfg(any(target_os = "windows", test))]
const MMSYSERR_ALLOCATED: u32 = 4;
#[cfg(any(target_os = "windows", test))]
const MMSYSERR_NODRIVER: u32 = 6;
#[cfg(any(target_os = "windows", test))]
const MMSYSERR_NOMEM: u32 = 7;
#[cfg(any(target_os = "windows", test))]
const WAVERR_BADFORMAT: u32 = 32;
#[cfg(any(target_os = "windows", test))]
const WINMM_STALL_TIMEOUT: Duration = Duration::from_secs(3);

#[cfg(any(target_os = "windows", test))]
fn mm_error_message(code: u32) -> String {
    match code {
        MMSYSERR_BADDEVICEID => "Selected microphone device was not found.".to_string(),
        MMSYSERR_ALLOCATED => {
            "Microphone is currently in use by another application.".to_string()
        }
        MMSYSERR_NODRIVER => "No audio input driver is available.".to_string(),
        MMSYSERR_NOMEM => "Not enough memory to open the microphone.".to_string(),
        WAVERR_BADFORMAT => "Microphone does not support 16 kHz mono PCM recording.".to_string(),
        other => format!("Failed to access microphone (WinMM error {other})."),
    }
}

#[cfg(any(target_os = "windows", test))]
fn format_winmm_device_id(idx: u32, name: &str) -> String {
    format!("winmm:{idx}:{name}")
}

#[cfg(any(target_os = "windows", test))]
fn build_winmm_devices(
    raw_devices: &[(u32, String)],
    preferred_default: Option<u32>,
) -> Vec<VoiceInputDevice> {
    let default_idx = preferred_default.filter(|def| raw_devices.iter().any(|(idx, _)| idx == def));
    raw_devices
        .iter()
        .filter(|(_, name)| !name.is_empty())
        .map(|(idx, name)| VoiceInputDevice {
            id: format_winmm_device_id(*idx, name),
            name: name.clone(),
            is_default: default_idx == Some(*idx),
        })
        .collect()
}

#[cfg(any(target_os = "windows", test))]
fn resolve_winmm_device(device_id: Option<&str>, devices: &[(u32, String)]) -> Result<u32, String> {
    let Some(raw) = device_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(WAVE_MAPPER);
    };
    if raw.eq_ignore_ascii_case("default") {
        return Ok(WAVE_MAPPER);
    }
    if let Some(rest) = raw.strip_prefix("winmm:") {
        if let Some((idx_str, name)) = rest.split_once(':') {
            let Ok(idx) = idx_str.parse::<u32>() else {
                return Err(mm_error_message(MMSYSERR_BADDEVICEID));
            };
            if devices.iter().any(|(d_idx, d_name)| *d_idx == idx && d_name == name) {
                return Ok(idx);
            }
            if !name.is_empty() {
                if let Some((d_idx, _)) = devices.iter().find(|(_, d_name)| d_name == name) {
                    return Ok(*d_idx);
                }
            }
            return Err(mm_error_message(MMSYSERR_BADDEVICEID));
        }
        if let Ok(idx) = rest.parse::<u32>() {
            if devices.iter().any(|(d_idx, _)| *d_idx == idx) {
                return Ok(idx);
            }
        }
        return Err(mm_error_message(MMSYSERR_BADDEVICEID));
    }
    if let Some((d_idx, _)) = devices.iter().find(|(_, d_name)| d_name == raw) {
        return Ok(*d_idx);
    }
    Err(mm_error_message(MMSYSERR_BADDEVICEID))
}

#[cfg(any(target_os = "windows", test))]
fn check_winmm_add_buffer(code: u32) -> Result<(), String> {
    if code == MMSYSERR_NOERROR {
        Ok(())
    } else {
        Err(mm_error_message(code))
    }
}

#[cfg(any(target_os = "windows", test))]
fn check_winmm_done_timeout(
    drained_any: bool,
    last_done_at: &mut std::time::Instant,
    now: std::time::Instant,
    stopping: bool,
    timeout: Duration,
) -> CoreResult<()> {
    if drained_any {
        *last_done_at = now;
        return Ok(());
    }
    if !stopping && now.saturating_duration_since(*last_done_at) >= timeout {
        return Err(CoreError::Io(std::io::Error::other(
            "Microphone disconnected during recording.",
        )));
    }
    Ok(())
}

#[cfg(target_os = "windows")]
mod winmm {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;
    use std::sync::atomic::Ordering;
    use std::sync::mpsc;
    use std::time::Instant;

    const WAVE_FORMAT_PCM: u16 = 1;
    const CALLBACK_EVENT: u32 = 0x0005_0000;
    const WHDR_DONE: u32 = 0x0000_0001;
    const DRVM_MAPPER_PREFERRED_GET: u32 = 0x2015;
    const BUFFER_COUNT: usize = 6;

    #[repr(C, packed(1))]
    #[derive(Clone, Copy)]
    struct WaveFormatEx {
        w_format_tag: u16,
        n_channels: u16,
        n_samples_per_sec: u32,
        n_avg_bytes_per_sec: u32,
        n_block_align: u16,
        w_bits_per_sample: u16,
        cb_size: u16,
    }

    #[repr(C, packed(1))]
    #[derive(Clone, Copy)]
    struct WaveHdr {
        lp_data: *mut u8,
        dw_buffer_length: u32,
        dw_bytes_recorded: u32,
        dw_user: usize,
        dw_flags: u32,
        dw_loops: u32,
        lp_next: *mut WaveHdr,
        reserved: usize,
    }

    impl Default for WaveHdr {
        fn default() -> Self {
            Self {
                lp_data: ptr::null_mut(),
                dw_buffer_length: 0,
                dw_bytes_recorded: 0,
                dw_user: 0,
                dw_flags: 0,
                dw_loops: 0,
                lp_next: ptr::null_mut(),
                reserved: 0,
            }
        }
    }

    #[repr(C, packed(1))]
    #[derive(Clone, Copy, Default)]
    struct WaveInCapsW {
        w_mid: u16,
        w_pid: u16,
        v_driver_version: u32,
        sz_pname: [u16; 32],
        dw_formats: u32,
        w_channels: u16,
        w_reserved1: u16,
    }

    #[link(name = "winmm")]
    extern "system" {
        fn waveInGetNumDevs() -> u32;
        fn waveInGetDevCapsW(device_id: usize, caps: *mut WaveInCapsW, size: u32) -> u32;
        fn waveInMessage(hwi: *mut c_void, u_msg: u32, dw1: usize, dw2: usize) -> u32;
        fn waveInOpen(
            phwi: *mut *mut c_void,
            device_id: u32,
            pwfx: *const WaveFormatEx,
            dw_callback: usize,
            dw_instance: usize,
            fdw_open: u32,
        ) -> u32;
        fn waveInPrepareHeader(hwi: *mut c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
        fn waveInUnprepareHeader(hwi: *mut c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
        fn waveInAddBuffer(hwi: *mut c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
        fn waveInStart(hwi: *mut c_void) -> u32;
        fn waveInStop(hwi: *mut c_void) -> u32;
        fn waveInReset(hwi: *mut c_void) -> u32;
        fn waveInClose(hwi: *mut c_void) -> u32;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateEventW(
            attrs: *mut c_void,
            manual_reset: i32,
            initial_state: i32,
            name: *const u16,
        ) -> *mut c_void;
        fn WaitForSingleObject(handle: *mut c_void, timeout_ms: u32) -> u32;
        fn CloseHandle(handle: *mut c_void) -> i32;
    }

    struct EventGuard(*mut c_void);
    impl Drop for EventGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe {
                    CloseHandle(self.0);
                }
            }
        }
    }

    fn decode_caps_name(caps: &WaveInCapsW) -> String {
        let name_units = caps.sz_pname;
        let len = name_units
            .iter()
            .position(|&c| c == 0)
            .unwrap_or(name_units.len());
        String::from_utf16_lossy(&name_units[..len])
            .trim()
            .to_string()
    }

    fn enumerate_input_devices() -> Vec<(u32, String)> {
        let count = unsafe { waveInGetNumDevs() };
        let mut out = Vec::new();
        for idx in 0..count {
            let mut caps = WaveInCapsW::default();
            let res = unsafe {
                waveInGetDevCapsW(
                    idx as usize,
                    &mut caps,
                    std::mem::size_of::<WaveInCapsW>() as u32,
                )
            };
            if res == MMSYSERR_NOERROR {
                let name = decode_caps_name(&caps);
                if !name.is_empty() {
                    out.push((idx, name));
                }
            }
        }
        out
    }

    fn query_preferred_default_device() -> Option<u32> {
        let mut default_id: u32 = WAVE_MAPPER;
        let mut flags: u32 = 0;
        let res = unsafe {
            waveInMessage(
                std::ptr::without_provenance_mut(WAVE_MAPPER as usize),
                DRVM_MAPPER_PREFERRED_GET,
                (&mut default_id as *mut u32) as usize,
                (&mut flags as *mut u32) as usize,
            )
        };
        if res == MMSYSERR_NOERROR && default_id != WAVE_MAPPER {
            Some(default_id)
        } else {
            None
        }
    }

    pub fn list_input_devices() -> Vec<VoiceInputDevice> {
        build_winmm_devices(&enumerate_input_devices(), query_preferred_default_device())
    }

    fn resolve_device_id(device_id: Option<&str>) -> Result<u32, String> {
        let raw = device_id.map(str::trim).filter(|s| !s.is_empty());
        if raw.is_none() || raw.is_some_and(|s| s.eq_ignore_ascii_case("default")) {
            return Ok(WAVE_MAPPER);
        }
        resolve_winmm_device(raw, &enumerate_input_devices())
    }

    pub fn spawn_capture(
        device_id: Option<String>,
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
        on_chunk: Option<PcmChunkCallback>,
        config: CaptureConfig,
    ) -> CoreResult<CaptureHandle> {
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let thread_stop = Arc::clone(&stop);
        let thread_cancel = Arc::clone(&cancel);

        let join = std::thread::Builder::new()
            .name("agy-voice-winmm".to_string())
            .spawn(move || {
                capture_thread(
                    device_id,
                    thread_stop,
                    thread_cancel,
                    on_progress,
                    on_chunk,
                    config,
                    ready_tx,
                )
            })
            .map_err(CoreError::Io)?;

        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(())) => Ok(CaptureHandle {
                stop,
                cancel,
                join: Some(join),
            }),
            Ok(Err(err)) => {
                cancel.store(true, Ordering::Release);
                stop.store(true, Ordering::Release);
                let _ = join.join();
                Err(err)
            }
            Err(_) => {
                cancel.store(true, Ordering::Release);
                stop.store(true, Ordering::Release);
                Err(CoreError::Io(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "Microphone initialization timed out.",
                )))
            }
        }
    }

    fn capture_thread(
        device_id: Option<String>,
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
        on_chunk: Option<PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) -> CoreResult<CaptureOutcome> {
        let event = unsafe { CreateEventW(ptr::null_mut(), 0, 0, ptr::null()) };
        if event.is_null() {
            let err = CoreError::Io(std::io::Error::last_os_error());
            let _ = ready_tx.send(Err(CoreError::Io(std::io::Error::other(
                "Failed to create audio event handle.",
            ))));
            return Err(err);
        }
        let _event_guard = EventGuard(event);

        let fmt = WaveFormatEx {
            w_format_tag: WAVE_FORMAT_PCM,
            n_channels: 1,
            n_samples_per_sec: VOICE_SAMPLE_RATE,
            n_avg_bytes_per_sec: VOICE_SAMPLE_RATE * 2,
            n_block_align: 2,
            w_bits_per_sample: 16,
            cb_size: 0,
        };
        let win_device = match resolve_device_id(device_id.as_deref()) {
            Ok(id) => id,
            Err(msg) => {
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return Err(CoreError::InvalidInput(msg));
            }
        };
        let mut hwi: *mut c_void = ptr::null_mut();
        let open_res = unsafe {
            waveInOpen(
                &mut hwi,
                win_device,
                &fmt,
                event as usize,
                0,
                CALLBACK_EVENT,
            )
        };
        if open_res != MMSYSERR_NOERROR || hwi.is_null() {
            let msg = mm_error_message(open_res);
            let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
            return Err(CoreError::InvalidInput(msg));
        }

        let hdr_size = std::mem::size_of::<WaveHdr>() as u32;
        let mut buffers: Vec<Vec<u8>> = (0..BUFFER_COUNT).map(|_| vec![0u8; CHUNK_BYTES]).collect();
        let mut headers: Vec<Box<WaveHdr>> = buffers
            .iter_mut()
            .map(|buf| {
                Box::new(WaveHdr {
                    lp_data: buf.as_mut_ptr(),
                    dw_buffer_length: buf.len() as u32,
                    ..WaveHdr::default()
                })
            })
            .collect();
        let mut prepared = [false; BUFFER_COUNT];

        let cleanup = |hwi: *mut c_void,
                       headers: &mut [Box<WaveHdr>],
                       prepared: &[bool; BUFFER_COUNT]| {
            unsafe {
                waveInStop(hwi);
                waveInReset(hwi);
                for (i, hdr) in headers.iter_mut().enumerate() {
                    if prepared[i] {
                        waveInUnprepareHeader(hwi, hdr.as_mut(), hdr_size);
                    }
                }
                waveInClose(hwi);
            }
        };

        for (i, hdr) in headers.iter_mut().enumerate() {
            let prep = unsafe { waveInPrepareHeader(hwi, hdr.as_mut(), hdr_size) };
            if prep != MMSYSERR_NOERROR {
                cleanup(hwi, &mut headers, &prepared);
                let msg = mm_error_message(prep);
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return Err(CoreError::InvalidInput(msg));
            }
            prepared[i] = true;
            let add = unsafe { waveInAddBuffer(hwi, hdr.as_mut(), hdr_size) };
            if let Err(msg) = check_winmm_add_buffer(add) {
                cleanup(hwi, &mut headers, &prepared);
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return Err(CoreError::InvalidInput(msg));
            }
        }

        let start_res = unsafe { waveInStart(hwi) };
        if start_res != MMSYSERR_NOERROR {
            cleanup(hwi, &mut headers, &prepared);
            let msg = mm_error_message(start_res);
            let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
            return Err(CoreError::InvalidInput(msg));
        }

        let _ = ready_tx.send(Ok(()));

        let mut acc = CaptureAccumulator::new(config);
        let mut last_progress = Instant::now() - PROGRESS_INTERVAL;
        let mut last_done_at = Instant::now();
        let mut next_idx = 0usize;
        let mut buffer_states = [BufferState::default(); BUFFER_COUNT];

        loop {
            let stopping = stop.load(Ordering::Acquire)
                || cancel.load(Ordering::Acquire)
                || acc.hit_max_duration();
            if stopping {
                unsafe {
                    waveInStop(hwi);
                    waveInReset(hwi);
                }
                if cancel.load(Ordering::Acquire) || acc.hit_max_duration() {
                    break;
                }
            } else {
                unsafe {
                    WaitForSingleObject(event, 50);
                }
            }

            for (state, header) in buffer_states.iter_mut().zip(&headers) {
                state.done = header.dw_flags & WHDR_DONE != 0;
                if state.done {
                    state.bytes = header.dw_bytes_recorded as usize;
                }
            }
            let drained = drain_done_buffers(&mut buffer_states, next_idx, stopping);
            let drained_any = !drained.is_empty();
            for idx in drained {
                let valid_bytes = buffer_states[idx].bytes.min(buffers[idx].len()) & !1;
                let mut carry = None;
                let new_chunk = acc.push_pcm16_le(&buffers[idx][..valid_bytes], &mut carry);
                let chunk_level = if !new_chunk.is_empty() {
                    if !cancel.load(Ordering::Acquire) {
                        if let Some(cb) = &on_chunk {
                            cb(new_chunk);
                        }
                    }
                    Some(compute_rms_level(new_chunk))
                } else {
                    None
                };
                headers[idx].dw_bytes_recorded = 0;
                headers[idx].dw_flags &= !WHDR_DONE;
                next_idx = (idx + 1) % BUFFER_COUNT;

                if stopping {
                    continue;
                }
                if last_progress.elapsed() >= PROGRESS_INTERVAL {
                    if let Some(level) = chunk_level {
                        on_progress(level, acc.elapsed_ms());
                        last_progress = Instant::now();
                    }
                }
                if acc.hit_max_duration() {
                    break;
                }
                if !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
                    let add = unsafe { waveInAddBuffer(hwi, headers[idx].as_mut(), hdr_size) };
                    if let Err(msg) = check_winmm_add_buffer(add) {
                        cleanup(hwi, &mut headers, &prepared);
                        return Err(CoreError::InvalidInput(msg));
                    }
                    buffer_states[idx].consumed = false;
                }
            }
            if stopping {
                break;
            }
            let stopping_now = stop.load(Ordering::Acquire)
                || cancel.load(Ordering::Acquire)
                || acc.hit_max_duration();
            if let Err(err) = check_winmm_done_timeout(
                drained_any,
                &mut last_done_at,
                Instant::now(),
                stopping_now,
                WINMM_STALL_TIMEOUT,
            ) {
                cleanup(hwi, &mut headers, &prepared);
                return Err(err);
            }
        }

        for (i, hdr) in headers.iter_mut().enumerate() {
            if prepared[i] {
                unsafe {
                    waveInUnprepareHeader(hwi, hdr.as_mut(), hdr_size);
                }
            }
        }
        unsafe {
            waveInClose(hwi);
        }

        Ok(acc.into_outcome(cancel.load(Ordering::Acquire)))
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use std::ffi::{CStr, CString};
    use std::io::Read;
    use std::os::raw::{c_char, c_int, c_long, c_uint, c_ulong, c_void};
    use std::os::unix::process::CommandExt;
    use std::process::{Child, Command, Stdio};
    use std::sync::atomic::Ordering;
    use std::sync::mpsc;
    use std::time::Instant;

    const PA_SAMPLE_S16LE: c_int = 3;
    const PA_STREAM_RECORD: c_int = 2;
    const SND_PCM_STREAM_CAPTURE: c_int = 1;
    const SND_PCM_FORMAT_S16_LE: c_int = 2;
    const SND_PCM_ACCESS_RW_INTERLEAVED: c_int = 3;
    const SND_PCM_NONBLOCK: c_int = 1;

    struct DynLib(*mut c_void);

    impl DynLib {
        unsafe fn open(soname: &str) -> Option<Self> {
            let name = CString::new(soname).ok()?;
            let handle = libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
            if handle.is_null() {
                None
            } else {
                Some(Self(handle))
            }
        }

        unsafe fn symbol<T: Copy>(&self, name: &str) -> Option<T> {
            let cname = CString::new(name).ok()?;
            let ptr = libc::dlsym(self.0, cname.as_ptr());
            if ptr.is_null() {
                None
            } else {
                Some(std::mem::transmute_copy(&ptr))
            }
        }
    }

    impl Drop for DynLib {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe {
                    libc::dlclose(self.0);
                }
            }
        }
    }

    #[repr(C)]
    struct PaSampleSpec {
        format: c_int,
        rate: u32,
        channels: u8,
    }

    #[repr(C)]
    struct PaBufferAttr {
        maxlength: u32,
        tlength: u32,
        prebuf: u32,
        minreq: u32,
        fragsize: u32,
    }

    pub fn list_input_devices() -> Vec<VoiceInputDevice> {
        if let Some(stdout) = run_probe("pactl", &["list", "short", "sources"]) {
            let devices = parse_pactl_sources(&stdout);
            if !devices.is_empty() {
                return devices;
            }
        }
        if let Some(stdout) = run_probe("arecord", &["-L"]) {
            return parse_arecord_devices(&stdout);
        }
        Vec::new()
    }

    fn run_probe(program: &str, args: &[&str]) -> Option<String> {
        let mut child = Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .ok()?;
        let mut stdout = child.stdout.take()?;
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let ok = stdout
                .by_ref()
                .take(128 * 1024)
                .read_to_end(&mut buf)
                .is_ok();
            let _ = tx.send((ok, buf));
        });
        let deadline = Instant::now() + Duration::from_secs(1);
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break Some(status),
                Ok(None) => {
                    if Instant::now() >= deadline {
                        kill_child_group(&mut child);
                        break None;
                    }
                    std::thread::sleep(Duration::from_millis(15));
                }
                Err(_) => {
                    kill_child_group(&mut child);
                    break None;
                }
            }
        }?;
        if !status.success() {
            return None;
        }
        let (ok, buf) = rx.recv_timeout(Duration::from_millis(200)).ok()?;
        ok.then(|| String::from_utf8_lossy(&buf).into_owned())
    }

    fn kill_child_group(child: &mut Child) {
        let pid = child.id();
        if let Ok(pgid) = i32::try_from(pid) {
            if pgid > 0 {
                unsafe {
                    libc::kill(-pgid, libc::SIGTERM);
                }
            }
        }
        let deadline = Instant::now() + Duration::from_millis(200);
        while Instant::now() < deadline {
            if let Ok(Some(_)) = child.try_wait() {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if let Ok(pgid) = i32::try_from(pid) {
            if pgid > 0 {
                unsafe {
                    libc::kill(-pgid, libc::SIGKILL);
                }
            }
        }
        let _ = child.kill();
        let _ = child.wait();
    }

    pub fn spawn_capture(
        device_id: Option<String>,
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
        on_chunk: Option<PcmChunkCallback>,
        config: CaptureConfig,
    ) -> CoreResult<CaptureHandle> {
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let thread_stop = Arc::clone(&stop);
        let thread_cancel = Arc::clone(&cancel);

        let join = std::thread::Builder::new()
            .name("agy-voice-linux".to_string())
            .spawn(move || {
                capture_thread(
                    device_id,
                    thread_stop,
                    thread_cancel,
                    on_progress,
                    on_chunk,
                    config,
                    ready_tx,
                )
            })
            .map_err(CoreError::Io)?;

        // Covers probing plus up to 3 CLI candidates waiting CLI_FIRST_DATA_TIMEOUT + kill_child_group grace.
        const LINUX_READY_TIMEOUT: Duration = Duration::from_secs(8);
        match ready_rx.recv_timeout(LINUX_READY_TIMEOUT) {
            Ok(Ok(())) => Ok(CaptureHandle {
                stop,
                cancel,
                join: Some(join),
            }),
            Ok(Err(err)) => {
                cancel.store(true, Ordering::Release);
                stop.store(true, Ordering::Release);
                let _ = join.join();
                Err(err)
            }
            Err(_) => {
                cancel.store(true, Ordering::Release);
                stop.store(true, Ordering::Release);
                Err(CoreError::Io(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "Microphone initialization timed out.",
                )))
            }
        }
    }

    fn normalized_device(device_id: Option<&str>) -> Option<&str> {
        device_id
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"))
    }

    fn capture_thread(
        device_id: Option<String>,
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
        on_chunk: Option<PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) -> CoreResult<CaptureOutcome> {
        let dev = normalized_device(device_id.as_deref());
        let mut errors = Vec::new();

        match try_capture_pulse(
            dev,
            &stop,
            &cancel,
            &on_progress,
            on_chunk.as_ref(),
            config,
            &ready_tx,
        ) {
            PulseOrAlsa::Done(res) => return res,
            PulseOrAlsa::Unavailable(reason) => errors.push(reason),
        }
        match try_capture_alsa(
            dev,
            &stop,
            &cancel,
            &on_progress,
            on_chunk.as_ref(),
            config,
            &ready_tx,
        ) {
            PulseOrAlsa::Done(res) => return res,
            PulseOrAlsa::Unavailable(reason) => errors.push(reason),
        }
        match try_capture_cli(
            dev,
            &stop,
            &cancel,
            &on_progress,
            on_chunk.as_ref(),
            config,
            &ready_tx,
        ) {
            PulseOrAlsa::Done(res) => return res,
            PulseOrAlsa::Unavailable(reason) => errors.push(reason),
        }

        let msg = format!(
            "No usable Linux audio capture backend found ({}). Install PulseAudio/PipeWire or ALSA.",
            errors.join("; ")
        );
        let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
        Err(CoreError::InvalidInput(msg))
    }

    pub(super) enum PulseOrAlsa {
        Done(CoreResult<CaptureOutcome>),
        Unavailable(String),
    }

    unsafe fn c_str_or_code(ptr: *const c_char, code: c_int) -> String {
        if ptr.is_null() {
            format!("code {code}")
        } else {
            CStr::from_ptr(ptr).to_string_lossy().into_owned()
        }
    }

    fn try_capture_pulse(
        device: Option<&str>,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
        on_chunk: Option<&PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: &mpsc::SyncSender<CoreResult<()>>,
    ) -> PulseOrAlsa {
        type PaSimpleNewFn = unsafe extern "C" fn(
            server: *const c_char,
            name: *const c_char,
            dir: c_int,
            dev: *const c_char,
            stream_name: *const c_char,
            ss: *const PaSampleSpec,
            map: *const c_void,
            attr: *const PaBufferAttr,
            error: *mut c_int,
        ) -> *mut c_void;
        type PaSimpleReadFn = unsafe extern "C" fn(
            s: *mut c_void,
            data: *mut c_void,
            bytes: usize,
            error: *mut c_int,
        ) -> c_int;
        type PaSimpleFreeFn = unsafe extern "C" fn(s: *mut c_void);
        type PaStrErrorFn = unsafe extern "C" fn(error: c_int) -> *const c_char;

        let Some(lib) = (unsafe { DynLib::open("libpulse-simple.so.0") }) else {
            return PulseOrAlsa::Unavailable("libpulse-simple unavailable".to_string());
        };
        let (Some(pa_new), Some(pa_read), Some(pa_free), pa_strerror) = (unsafe {
            (
                lib.symbol::<PaSimpleNewFn>("pa_simple_new"),
                lib.symbol::<PaSimpleReadFn>("pa_simple_read"),
                lib.symbol::<PaSimpleFreeFn>("pa_simple_free"),
                lib.symbol::<PaStrErrorFn>("pa_strerror"),
            )
        }) else {
            return PulseOrAlsa::Unavailable("libpulse-simple symbols missing".to_string());
        };

        let app_name = CString::new("Repultion").expect("static cstring");
        let stream_name = CString::new("Voice input").expect("static cstring");
        let dev_cstr = device.and_then(|d| CString::new(d).ok());
        let ss = PaSampleSpec {
            format: PA_SAMPLE_S16LE,
            rate: VOICE_SAMPLE_RATE,
            channels: 1,
        };
        let attr = PaBufferAttr {
            maxlength: u32::MAX,
            tlength: u32::MAX,
            prebuf: u32::MAX,
            minreq: u32::MAX,
            fragsize: CHUNK_BYTES as u32,
        };
        let mut pa_err: c_int = 0;
        let handle = unsafe {
            pa_new(
                std::ptr::null(),
                app_name.as_ptr(),
                PA_STREAM_RECORD,
                dev_cstr.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
                stream_name.as_ptr(),
                &ss,
                std::ptr::null(),
                &attr,
                &mut pa_err,
            )
        };
        if handle.is_null() {
            let detail = pa_strerror
                .map(|f| unsafe { c_str_or_code(f(pa_err), pa_err) })
                .unwrap_or_else(|| format!("code {pa_err}"));
            return PulseOrAlsa::Unavailable(format!("PulseAudio: {detail}"));
        }

        struct PaGuard {
            handle: *mut c_void,
            free: PaSimpleFreeFn,
        }
        impl Drop for PaGuard {
            fn drop(&mut self) {
                unsafe {
                    (self.free)(self.handle);
                }
            }
        }
        let _guard = PaGuard {
            handle,
            free: pa_free,
        };

        let _ = ready_tx.send(Ok(()));
        let mut buf = vec![0u8; CHUNK_BYTES];
        let mut acc = CaptureAccumulator::new(config);
        let mut carry = None;
        let mut last_progress = Instant::now() - PROGRESS_INTERVAL;

        while !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
            let mut read_err: c_int = 0;
            let rc = unsafe {
                pa_read(
                    handle,
                    buf.as_mut_ptr().cast::<c_void>(),
                    buf.len(),
                    &mut read_err,
                )
            };
            if rc < 0 {
                let detail = pa_strerror
                    .map(|f| unsafe { c_str_or_code(f(read_err), read_err) })
                    .unwrap_or_else(|| format!("code {read_err}"));
                return PulseOrAlsa::Done(Err(CoreError::Io(std::io::Error::other(format!(
                    "Microphone read failed: {detail}"
                )))));
            }
            let new_chunk = acc.push_pcm16_le(&buf, &mut carry);
            let chunk_level = if !new_chunk.is_empty() {
                if let Some(cb) = on_chunk {
                    cb(new_chunk);
                }
                Some(compute_rms_level(new_chunk))
            } else {
                None
            };
            if last_progress.elapsed() >= PROGRESS_INTERVAL {
                if let Some(level) = chunk_level {
                    on_progress(level, acc.elapsed_ms());
                    last_progress = Instant::now();
                }
            }
            if acc.hit_max_duration() {
                break;
            }
        }

        PulseOrAlsa::Done(Ok(acc.into_outcome(cancel.load(Ordering::Acquire))))
    }

    fn try_capture_alsa(
        device: Option<&str>,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
        on_chunk: Option<&PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: &mpsc::SyncSender<CoreResult<()>>,
    ) -> PulseOrAlsa {
        type SndPcmOpenFn = unsafe extern "C" fn(
            pcm: *mut *mut c_void,
            name: *const c_char,
            stream: c_int,
            mode: c_int,
        ) -> c_int;
        type SndPcmSetParamsFn = unsafe extern "C" fn(
            pcm: *mut c_void,
            format: c_int,
            access: c_int,
            channels: c_uint,
            rate: c_uint,
            soft_resample: c_int,
            latency: c_uint,
        ) -> c_int;
        type SndPcmReadiFn =
            unsafe extern "C" fn(pcm: *mut c_void, buffer: *mut c_void, size: c_ulong) -> c_long;
        type SndPcmRecoverFn =
            unsafe extern "C" fn(pcm: *mut c_void, err: c_int, silent: c_int) -> c_int;
        type SndPcmCloseFn = unsafe extern "C" fn(pcm: *mut c_void) -> c_int;
        type SndStrErrorFn = unsafe extern "C" fn(errnum: c_int) -> *const c_char;

        let Some(lib) = (unsafe { DynLib::open("libasound.so.2") }) else {
            return PulseOrAlsa::Unavailable("libasound unavailable".to_string());
        };
        let (
            Some(pcm_open),
            Some(pcm_set_params),
            Some(pcm_readi),
            Some(pcm_recover),
            Some(pcm_close),
            snd_strerror,
        ) = (unsafe {
            (
                lib.symbol::<SndPcmOpenFn>("snd_pcm_open"),
                lib.symbol::<SndPcmSetParamsFn>("snd_pcm_set_params"),
                lib.symbol::<SndPcmReadiFn>("snd_pcm_readi"),
                lib.symbol::<SndPcmRecoverFn>("snd_pcm_recover"),
                lib.symbol::<SndPcmCloseFn>("snd_pcm_close"),
                lib.symbol::<SndStrErrorFn>("snd_strerror"),
            )
        })
        else {
            return PulseOrAlsa::Unavailable("libasound symbols missing".to_string());
        };

        let pcm_name = CString::new(device.unwrap_or("default")).ok();
        let Some(pcm_name) = pcm_name else {
            return PulseOrAlsa::Unavailable("ALSA invalid device name".to_string());
        };
        let mut pcm: *mut c_void = std::ptr::null_mut();
        let rc = unsafe {
            pcm_open(
                &mut pcm,
                pcm_name.as_ptr(),
                SND_PCM_STREAM_CAPTURE,
                SND_PCM_NONBLOCK,
            )
        };
        if rc < 0 || pcm.is_null() {
            let detail = snd_strerror
                .map(|f| unsafe { c_str_or_code(f(rc), rc) })
                .unwrap_or_else(|| format!("code {rc}"));
            return PulseOrAlsa::Unavailable(format!("ALSA: {detail}"));
        }

        struct AlsaGuard {
            pcm: *mut c_void,
            close: SndPcmCloseFn,
        }
        impl Drop for AlsaGuard {
            fn drop(&mut self) {
                unsafe {
                    (self.close)(self.pcm);
                }
            }
        }
        let _guard = AlsaGuard {
            pcm,
            close: pcm_close,
        };

        let set_rc = unsafe {
            pcm_set_params(
                pcm,
                SND_PCM_FORMAT_S16_LE,
                SND_PCM_ACCESS_RW_INTERLEAVED,
                1,
                VOICE_SAMPLE_RATE,
                1,
                60_000,
            )
        };
        if set_rc < 0 {
            let detail = snd_strerror
                .map(|f| unsafe { c_str_or_code(f(set_rc), set_rc) })
                .unwrap_or_else(|| format!("code {set_rc}"));
            return PulseOrAlsa::Unavailable(format!("ALSA params: {detail}"));
        }

        let _ = ready_tx.send(Ok(()));
        let mut chunk = vec![0i16; CHUNK_FRAMES];
        let mut acc = CaptureAccumulator::new(config);
        let mut last_progress = Instant::now() - PROGRESS_INTERVAL;

        while !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
            let read = unsafe {
                pcm_readi(
                    pcm,
                    chunk.as_mut_ptr().cast::<c_void>(),
                    chunk.len() as c_ulong,
                )
            };
            if read == -(libc::EAGAIN as c_long) {
                std::thread::sleep(Duration::from_millis(10));
                continue;
            }
            if read < 0 {
                let recovered = unsafe { pcm_recover(pcm, read as c_int, 1) };
                if recovered < 0 {
                    let detail = snd_strerror
                        .map(|f| unsafe { c_str_or_code(f(recovered), recovered) })
                        .unwrap_or_else(|| format!("code {recovered}"));
                    return PulseOrAlsa::Done(Err(CoreError::Io(std::io::Error::other(format!(
                        "ALSA read failed: {detail}"
                    )))));
                }
                continue;
            }
            if read == 0 {
                std::thread::sleep(Duration::from_millis(10));
                continue;
            }
            let frames = (read as usize).min(chunk.len());
            let new_chunk = acc.push_i16_slice(&chunk[..frames]);
            let chunk_level = if !new_chunk.is_empty() {
                if let Some(cb) = on_chunk {
                    cb(new_chunk);
                }
                Some(compute_rms_level(new_chunk))
            } else {
                None
            };
            if last_progress.elapsed() >= PROGRESS_INTERVAL {
                if let Some(level) = chunk_level {
                    on_progress(level, acc.elapsed_ms());
                    last_progress = Instant::now();
                }
            }
            if acc.hit_max_duration() {
                break;
            }
        }

        PulseOrAlsa::Done(Ok(acc.into_outcome(cancel.load(Ordering::Acquire))))
    }

    const CLI_FIRST_DATA_TIMEOUT: Duration = Duration::from_millis(1200);

    fn try_capture_cli(
        device: Option<&str>,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
        on_chunk: Option<&PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: &mpsc::SyncSender<CoreResult<()>>,
    ) -> PulseOrAlsa {
        let mut candidates: Vec<(String, Vec<String>)> = Vec::new();
        let mut pw_args = vec![
            "--format".to_string(),
            "s16".to_string(),
            "--rate".to_string(),
            VOICE_SAMPLE_RATE.to_string(),
            "--channels".to_string(),
            "1".to_string(),
        ];
        if let Some(d) = device {
            pw_args.push("--target".to_string());
            pw_args.push(d.to_string());
        }
        pw_args.push("-".to_string());
        candidates.push(("pw-record".to_string(), pw_args));

        let mut parec_args = vec![
            "--format=s16le".to_string(),
            format!("--rate={VOICE_SAMPLE_RATE}"),
            "--channels=1".to_string(),
            "--raw".to_string(),
        ];
        if let Some(d) = device {
            parec_args.push(format!("--device={d}"));
        }
        candidates.push(("parec".to_string(), parec_args));

        let mut arecord_args = vec![
            "-q".to_string(),
            "-t".to_string(),
            "raw".to_string(),
            "-f".to_string(),
            "S16_LE".to_string(),
            "-r".to_string(),
            VOICE_SAMPLE_RATE.to_string(),
            "-c".to_string(),
            "1".to_string(),
        ];
        if let Some(d) = device {
            arecord_args.push("-D".to_string());
            arecord_args.push(d.to_string());
        }
        candidates.push(("arecord".to_string(), arecord_args));

        try_capture_cli_candidates_with_chunks(
            candidates,
            CLI_FIRST_DATA_TIMEOUT,
            stop,
            cancel,
            on_progress,
            on_chunk,
            config,
            ready_tx,
        )
    }

    #[cfg(test)]
    pub(super) fn try_capture_cli_candidates(
        candidates: Vec<(String, Vec<String>)>,
        first_data_timeout: Duration,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
        ready_tx: &mpsc::SyncSender<CoreResult<()>>,
    ) -> PulseOrAlsa {
        try_capture_cli_candidates_with_chunks(
            candidates,
            first_data_timeout,
            stop,
            cancel,
            on_progress,
            None,
            CaptureConfig::RECORDING,
            ready_tx,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn try_capture_cli_candidates_with_chunks(
        candidates: Vec<(String, Vec<String>)>,
        first_data_timeout: Duration,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
        on_chunk: Option<&PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: &mpsc::SyncSender<CoreResult<()>>,
    ) -> PulseOrAlsa {
        for (program, args) in candidates {
            if stop.load(Ordering::Acquire) || cancel.load(Ordering::Acquire) {
                let msg = "Voice input start was cancelled.".to_string();
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return PulseOrAlsa::Done(Err(CoreError::InvalidInput(msg)));
            }
            let Ok(mut child) = Command::new(&program)
                .args(&args)
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .process_group(0)
                .spawn()
            else {
                continue;
            };
            let Some(mut stdout) = child.stdout.take() else {
                kill_child_group(&mut child);
                continue;
            };

            let (tx, rx) = mpsc::sync_channel::<Vec<u8>>(32);
            std::thread::spawn(move || {
                let mut buf = vec![0u8; CHUNK_BYTES];
                loop {
                    match stdout.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if tx.send(buf[..n].to_vec()).is_err() {
                                break;
                            }
                        }
                    }
                }
            });

            let mut acc = CaptureAccumulator::new(config);
            let mut carry = None;
            let mut header_checked = false;
            let mut header_buf = Vec::with_capacity(128);
            let mut got_first_data = false;
            let first_data_deadline = Instant::now() + first_data_timeout;
            let mut last_progress = Instant::now() - PROGRESS_INTERVAL;
            let mut candidate_failed = false;

            while !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
                let recv_wait = if got_first_data {
                    Duration::from_millis(50)
                } else {
                    let now = Instant::now();
                    if now >= first_data_deadline {
                        candidate_failed = true;
                        break;
                    }
                    (first_data_deadline - now).min(Duration::from_millis(50))
                };
                match rx.recv_timeout(recv_wait) {
                    Ok(chunk) => {
                        if chunk.is_empty() {
                            continue;
                        }
                        let slice = if !header_checked {
                            header_buf.extend_from_slice(&chunk);
                            match parse_wav_header(&header_buf) {
                                WavHeaderParse::NotWav => {
                                    header_checked = true;
                                    &header_buf[..]
                                }
                                WavHeaderParse::Incomplete => {
                                    if header_buf.len() > MAX_WAV_HEADER_BYTES {
                                        candidate_failed = true;
                                        break;
                                    }
                                    continue;
                                }
                                WavHeaderParse::DataStart(offset) => {
                                    header_checked = true;
                                    &header_buf[offset..]
                                }
                                WavHeaderParse::Invalid => {
                                    candidate_failed = true;
                                    break;
                                }
                            }
                        } else {
                            &chunk[..]
                        };
                        if slice.is_empty() {
                            continue;
                        }
                        let new_chunk = acc.push_pcm16_le(slice, &mut carry);
                        let chunk_level = if !new_chunk.is_empty() {
                            if let Some(cb) = on_chunk {
                                cb(new_chunk);
                            }
                            Some(compute_rms_level(new_chunk))
                        } else {
                            None
                        };
                        if !got_first_data {
                            if acc.total_samples() == 0 {
                                continue;
                            }
                            got_first_data = true;
                            let _ = ready_tx.send(Ok(()));
                        }
                        if last_progress.elapsed() >= PROGRESS_INTERVAL {
                            if let Some(level) = chunk_level {
                                on_progress(level, acc.elapsed_ms());
                                last_progress = Instant::now();
                            }
                        }
                        if acc.hit_max_duration() {
                            break;
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => {
                        if !got_first_data {
                            candidate_failed = true;
                        }
                        break;
                    }
                }
            }

            drop(rx);
            kill_child_group(&mut child);
            if candidate_failed {
                continue;
            }
            if !got_first_data {
                let msg = "Voice input start was cancelled.".to_string();
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return PulseOrAlsa::Done(Err(CoreError::InvalidInput(msg)));
            }
            return PulseOrAlsa::Done(Ok(acc.into_outcome(cancel.load(Ordering::Acquire))));
        }

        PulseOrAlsa::Unavailable("pw-record/parec/arecord unavailable".to_string())
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;
    use std::sync::atomic::Ordering;
    use std::sync::{mpsc, Mutex};
    use std::time::Instant;

    const K_AUDIO_FORMAT_LINEAR_PCM: u32 = 0x6C70_636D; // 'lpcm'
    const K_LINEAR_PCM_FORMAT_FLAG_IS_SIGNED_INTEGER: u32 = 1 << 2;
    const K_LINEAR_PCM_FORMAT_FLAG_IS_PACKED: u32 = 1 << 3;
    const BUFFER_COUNT: usize = 4;

    #[repr(C)]
    struct AudioStreamBasicDescription {
        m_sample_rate: f64,
        m_format_id: u32,
        m_format_flags: u32,
        m_bytes_per_packet: u32,
        m_frames_per_packet: u32,
        m_bytes_per_frame: u32,
        m_channels_per_frame: u32,
        m_bits_per_channel: u32,
        m_reserved: u32,
    }

    #[repr(C)]
    struct AudioQueueBuffer {
        m_audio_data_bytes_capacity: u32,
        m_audio_data: *mut c_void,
        m_audio_data_byte_size: u32,
        m_user_data: *mut c_void,
        m_packet_description_capacity: u32,
        m_packet_descriptions: *mut c_void,
        m_packet_description_count: u32,
    }

    type AudioQueueInputCallback = unsafe extern "C" fn(
        in_user_data: *mut c_void,
        in_aq: *mut c_void,
        in_buffer: *mut AudioQueueBuffer,
        in_start_time: *const c_void,
        in_num_packets: u32,
        in_packet_descs: *const c_void,
    );

    #[link(name = "AudioToolbox", kind = "framework")]
    extern "C" {
        fn AudioQueueNewInput(
            in_format: *const AudioStreamBasicDescription,
            in_callback_proc: AudioQueueInputCallback,
            in_user_data: *mut c_void,
            in_callback_run_loop: *mut c_void,
            in_callback_run_loop_mode: *mut c_void,
            in_flags: u32,
            out_aq: *mut *mut c_void,
        ) -> i32;
        fn AudioQueueAllocateBuffer(
            in_aq: *mut c_void,
            in_buffer_byte_size: u32,
            out_buffer: *mut *mut AudioQueueBuffer,
        ) -> i32;
        fn AudioQueueEnqueueBuffer(
            in_aq: *mut c_void,
            in_buffer: *mut AudioQueueBuffer,
            in_num_packet_descs: u32,
            in_packet_descs: *const c_void,
        ) -> i32;
        fn AudioQueueStart(in_aq: *mut c_void, in_start_time: *const c_void) -> i32;
        fn AudioQueueStop(in_aq: *mut c_void, in_immediate: u8) -> i32;
        fn AudioQueueDispose(in_aq: *mut c_void, in_immediate: u8) -> i32;
    }

    struct MacState {
        acc: CaptureAccumulator,
        last_level: f32,
        stopping: bool,
        on_chunk: Option<PcmChunkCallback>,
    }

    unsafe extern "C" fn input_callback(
        user_data: *mut c_void,
        aq: *mut c_void,
        buf: *mut AudioQueueBuffer,
        _start_time: *const c_void,
        _num_packets: u32,
        _packet_descs: *const c_void,
    ) {
        if user_data.is_null() || buf.is_null() {
            return;
        }
        let state = &*(user_data as *const Mutex<MacState>);
        let byte_size = (*buf).m_audio_data_byte_size as usize;
        let data_ptr = (*buf).m_audio_data as *const u8;
        let keep_enqueueing = if let Ok(mut guard) = state.lock() {
            if byte_size >= 2 && !data_ptr.is_null() && !guard.stopping {
                let bytes = std::slice::from_raw_parts(data_ptr, byte_size & !1);
                let mut carry = None;
                let on_chunk = guard.on_chunk.clone();
                let new_chunk = guard.acc.push_pcm16_le(bytes, &mut carry);
                let level = if !new_chunk.is_empty() {
                    if let Some(cb) = on_chunk {
                        cb(new_chunk);
                    }
                    Some(compute_rms_level(new_chunk))
                } else {
                    None
                };
                if let Some(level) = level {
                    guard.last_level = level;
                }
                if guard.acc.hit_max_duration() {
                    guard.stopping = true;
                }
            }
            !guard.stopping
        } else {
            false
        };
        if keep_enqueueing {
            AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null());
        }
    }

    pub fn spawn_capture(
        _device_id: Option<String>,
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
        on_chunk: Option<PcmChunkCallback>,
        config: CaptureConfig,
    ) -> CoreResult<CaptureHandle> {
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let thread_stop = Arc::clone(&stop);
        let thread_cancel = Arc::clone(&cancel);

        let join = std::thread::Builder::new()
            .name("agy-voice-macos".to_string())
            .spawn(move || {
                capture_thread(
                    thread_stop,
                    thread_cancel,
                    on_progress,
                    on_chunk,
                    config,
                    ready_tx,
                )
            })
            .map_err(CoreError::Io)?;

        match ready_rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Ok(())) => Ok(CaptureHandle {
                stop,
                cancel,
                join: Some(join),
            }),
            Ok(Err(err)) => {
                cancel.store(true, Ordering::Release);
                stop.store(true, Ordering::Release);
                let _ = join.join();
                Err(err)
            }
            Err(_) => {
                cancel.store(true, Ordering::Release);
                stop.store(true, Ordering::Release);
                Err(CoreError::Io(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "Microphone initialization timed out.",
                )))
            }
        }
    }

    fn capture_thread(
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
        on_chunk: Option<PcmChunkCallback>,
        config: CaptureConfig,
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) -> CoreResult<CaptureOutcome> {
        let format = AudioStreamBasicDescription {
            m_sample_rate: f64::from(VOICE_SAMPLE_RATE),
            m_format_id: K_AUDIO_FORMAT_LINEAR_PCM,
            m_format_flags: K_LINEAR_PCM_FORMAT_FLAG_IS_SIGNED_INTEGER
                | K_LINEAR_PCM_FORMAT_FLAG_IS_PACKED,
            m_bytes_per_packet: 2,
            m_frames_per_packet: 1,
            m_bytes_per_frame: 2,
            m_channels_per_frame: 1,
            m_bits_per_channel: 16,
            m_reserved: 0,
        };
        let state = Box::new(Mutex::new(MacState {
            acc: CaptureAccumulator::new(config),
            last_level: 0.0,
            stopping: false,
            on_chunk,
        }));
        let state_ptr = (&*state as *const Mutex<MacState>) as *mut c_void;
        let mut aq: *mut c_void = ptr::null_mut();
        let status = unsafe {
            AudioQueueNewInput(
                &format,
                input_callback,
                state_ptr,
                ptr::null_mut(),
                ptr::null_mut(),
                0,
                &mut aq,
            )
        };
        if status != 0 || aq.is_null() {
            let msg = format!("Failed to open microphone (AudioQueue error {status}).");
            let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
            return Err(CoreError::InvalidInput(msg));
        }

        for _ in 0..BUFFER_COUNT {
            let mut buf: *mut AudioQueueBuffer = ptr::null_mut();
            let alloc = unsafe { AudioQueueAllocateBuffer(aq, CHUNK_BYTES as u32, &mut buf) };
            if alloc != 0 || buf.is_null() {
                unsafe {
                    AudioQueueDispose(aq, 1);
                }
                let msg = format!("Failed to allocate audio buffer (error {alloc}).");
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return Err(CoreError::InvalidInput(msg));
            }
            let enq = unsafe { AudioQueueEnqueueBuffer(aq, buf, 0, ptr::null()) };
            if enq != 0 {
                unsafe {
                    AudioQueueDispose(aq, 1);
                }
                let msg = format!("Failed to enqueue audio buffer (error {enq}).");
                let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
                return Err(CoreError::InvalidInput(msg));
            }
        }

        let start = unsafe { AudioQueueStart(aq, ptr::null()) };
        if start != 0 {
            unsafe {
                AudioQueueDispose(aq, 1);
            }
            let msg = format!("Failed to start microphone capture (error {start}).");
            let _ = ready_tx.send(Err(CoreError::InvalidInput(msg.clone())));
            return Err(CoreError::InvalidInput(msg));
        }

        let _ = ready_tx.send(Ok(()));
        let mut last_progress = Instant::now() - PROGRESS_INTERVAL;
        while !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
            std::thread::sleep(Duration::from_millis(30));
            if let Ok(guard) = state.lock() {
                if last_progress.elapsed() >= PROGRESS_INTERVAL {
                    on_progress(guard.last_level, guard.acc.elapsed_ms());
                    last_progress = Instant::now();
                }
                if guard.acc.hit_max_duration() {
                    break;
                }
            }
        }

        if let Ok(mut guard) = state.lock() {
            guard.stopping = true;
        }
        unsafe {
            AudioQueueStop(aq, 1);
            AudioQueueDispose(aq, 1);
        }

        let cancelled = cancel.load(Ordering::Acquire);
        let outcome = if let Ok(mut guard) = state.lock() {
            let acc = std::mem::replace(&mut guard.acc, CaptureAccumulator::new(config));
            acc.into_outcome(cancelled)
        } else {
            CaptureOutcome {
                samples: Vec::new(),
                hit_max_duration: false,
            }
        };
        Ok(outcome)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn final_drain_after_stop_never_repeats_a_consumed_buffer() {
        let mut headers = vec![
            BufferState {
                done: true,
                consumed: false,
                bytes: 3200,
            };
            4
        ];
        let first = drain_done_buffers(&mut headers, 0, true);
        assert!(!first.is_empty());
        let final_pass = drain_done_buffers(&mut headers, 0, true);
        assert!(
            first.iter().all(|i| !final_pass.contains(i)),
            "first pass: {first:?}, final pass: {final_pass:?}"
        );
        assert_eq!(first, vec![0, 1, 2, 3]);
        assert!(headers.iter().all(|header| header.consumed));
    }

    #[test]
    fn drain_done_buffers_keeps_cyclic_order_and_partial_tail() {
        let mut headers = [
            BufferState {
                done: true,
                consumed: false,
                bytes: 8,
            };
            4
        ];
        headers[1].done = false;
        let normal_pass = drain_done_buffers(&mut headers, 2, false);
        assert_eq!(normal_pass, vec![2, 3, 0]);

        // Reset returns the final, partially filled buffer.
        headers[1].done = true;
        headers[1].bytes = 2;
        let final_pass = drain_done_buffers(&mut headers, 1, true);
        assert_eq!(final_pass, vec![1]);
        assert_eq!(headers[final_pass[0]].bytes, 2);
    }

    #[test]
    fn compute_rms_level_bounds_and_distinguishes_silence_from_speech() {
        assert_eq!(compute_rms_level(&[]), 0.0);
        assert_eq!(compute_rms_level(&[0; 200]), 0.0);
        let quiet = compute_rms_level(&[400, -400, 400, -400]);
        let loud = compute_rms_level(&[16_000, -16_000, 16_000, -16_000]);
        assert!(quiet > 0.0 && quiet < loud);
        assert!((0.0..=1.0).contains(&loud));
        assert_eq!(compute_rms_level(&[i16::MAX, i16::MIN]), 1.0);
    }

    #[test]
    fn validate_recorded_audio_rejects_short_and_silent_buffers() {
        assert!(validate_recorded_audio(&[], 16_000).is_err());
        assert!(validate_recorded_audio(&[500; 1000], 16_000).is_err());
        assert!(validate_recorded_audio(&[0; 8000], 16_000).is_err());
        assert!(validate_recorded_audio(&[10; 8000], 16_000).is_err());
        assert!(validate_recorded_audio(&[500; 4000], 16_000).is_ok());
    }

    #[test]
    fn encode_wav_pcm16_mono_writes_valid_riff_header_and_samples() {
        let samples = vec![0i16, 1234, -1234, i16::MAX];
        let wav = encode_wav_pcm16_mono(&samples, 16_000).unwrap();
        assert_eq!(wav.len(), 44 + 8);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(u32::from_le_bytes(wav[4..8].try_into().unwrap()), 44);
        assert_eq!(&wav[8..12], b"WAVE");
        assert_eq!(&wav[12..16], b"fmt ");
        assert_eq!(u32::from_le_bytes(wav[16..20].try_into().unwrap()), 16);
        assert_eq!(u16::from_le_bytes(wav[20..22].try_into().unwrap()), 1);
        assert_eq!(u16::from_le_bytes(wav[22..24].try_into().unwrap()), 1);
        assert_eq!(u32::from_le_bytes(wav[24..28].try_into().unwrap()), 16_000);
        assert_eq!(u32::from_le_bytes(wav[28..32].try_into().unwrap()), 32_000);
        assert_eq!(u16::from_le_bytes(wav[32..34].try_into().unwrap()), 2);
        assert_eq!(u16::from_le_bytes(wav[34..36].try_into().unwrap()), 16);
        assert_eq!(&wav[36..40], b"data");
        assert_eq!(u32::from_le_bytes(wav[40..44].try_into().unwrap()), 8);
        assert_eq!(i16::from_le_bytes(wav[46..48].try_into().unwrap()), 1234);
        assert_eq!(i16::from_le_bytes(wav[48..50].try_into().unwrap()), -1234);
    }

    #[test]
    fn split_pcm_chunks_prefers_quiet_gap_near_chunk_limit() {
        let sr = 100u32;
        let mut audio = vec![8000i16; 1500]; // 15 seconds loud
                                             // Silence gap between 7.5s and 8.5s inside [5s, 10s] search window.
        for s in &mut audio[750..850] {
            *s = 0;
        }
        let chunks = split_pcm_chunks(&audio, sr, 10);
        assert_eq!(chunks.len(), 2);
        assert!(chunks[0].len() >= 750 && chunks[0].len() <= 850);
        assert_eq!(chunks[0].len() + chunks[1].len(), audio.len());
    }

    #[test]
    fn decode_pcm16_le_bytes_preserves_odd_trailing_byte() {
        let mut carry = None;
        let mut out = Vec::new();
        decode_pcm16_le_bytes(&[0x34, 0x12, 0x78], &mut carry, &mut out, 10);
        assert_eq!(out, vec![0x1234]);
        assert_eq!(carry, Some(0x78));
        decode_pcm16_le_bytes(&[0x56], &mut carry, &mut out, 10);
        assert_eq!(out, vec![0x1234, 0x5678]);
        assert_eq!(carry, None);
    }

    #[test]
    fn parses_pactl_and_arecord_devices_and_filters_monitors() {
        let pactl = "\
42\talsa_output.pci-0000_00_1f.3.analog-stereo.monitor\tPipeWire\ts32le 2ch 48000Hz\tSUSPENDED
43\talsa_input.usb-Blue_Microphones.mono-fallback\tPipeWire\ts16le 1ch 48000Hz\tRUNNING
44\talsa_input.usb-Blue_Microphones.mono-fallback\tPipeWire\ts16le 1ch 48000Hz\tRUNNING
";
        let devs = parse_pactl_sources(pactl);
        assert_eq!(devs.len(), 1);
        assert_eq!(devs[0].id, "alsa_input.usb-Blue_Microphones.mono-fallback");

        let arecord = "\
null
    Discard all samples
default
    Default Audio Device
hdmi:CARD=NVidia,DEV=0
    HDMI output
plughw:CARD=Mic,DEV=0
    USB Mic
";
        let alsa_devs = parse_arecord_devices(arecord);
        assert_eq!(
            alsa_devs.iter().map(|d| d.id.as_str()).collect::<Vec<_>>(),
            vec!["default", "plughw:CARD=Mic,DEV=0"]
        );
        assert!(alsa_devs[0].is_default);
    }

    #[test]
    fn device_id_survives_reorder_by_storing_name_with_index() {
        let initial = vec![
            (0, "Built-in Mic".to_string()),
            (1, "USB: Podcast Mic".to_string()),
            (2, "Headset Mic".to_string()),
        ];
        let listed = build_winmm_devices(&initial, Some(1));
        assert_eq!(listed.len(), 3);
        assert_eq!(listed[0].id, "winmm:0:Built-in Mic");
        assert!(!listed[0].is_default);
        assert_eq!(listed[1].id, "winmm:1:USB: Podcast Mic");
        assert!(listed[1].is_default);
        assert_eq!(listed[2].id, "winmm:2:Headset Mic");
        assert!(!listed[2].is_default);

        // When preferred default cannot be determined, no device is falsely marked default.
        let unknown_default = build_winmm_devices(&initial, None);
        assert!(unknown_default.iter().all(|d| !d.is_default));
        let oob_default = build_winmm_devices(&initial, Some(99));
        assert!(oob_default.iter().all(|d| !d.is_default));

        let saved_usb_id = listed[1].id.clone();

        // Devices reorder: USB mic moves from index 1 to index 0, index 1 becomes Headset Mic.
        let reordered = vec![
            (0, "USB: Podcast Mic".to_string()),
            (1, "Headset Mic".to_string()),
            (2, "Built-in Mic".to_string()),
        ];
        assert_eq!(
            resolve_winmm_device(Some(&saved_usb_id), &reordered).unwrap(),
            0
        );

        // Exact (index, name) match is preferred when duplicate names exist.
        let dupes = vec![
            (0, "USB Mic".to_string()),
            (1, "USB Mic".to_string()),
        ];
        assert_eq!(
            resolve_winmm_device(Some("winmm:1:USB Mic"), &dupes).unwrap(),
            1
        );

        // Explicit default / empty map to WAVE_MAPPER.
        assert_eq!(resolve_winmm_device(None, &reordered).unwrap(), WAVE_MAPPER);
        assert_eq!(
            resolve_winmm_device(Some("  "), &reordered).unwrap(),
            WAVE_MAPPER
        );
        assert_eq!(
            resolve_winmm_device(Some("Default"), &reordered).unwrap(),
            WAVE_MAPPER
        );

        // Legacy index-only IDs still work when in range, and fail instead of silently mapping to WAVE_MAPPER when invalid.
        assert_eq!(
            resolve_winmm_device(Some("winmm:2"), &reordered).unwrap(),
            2
        );
        assert!(resolve_winmm_device(Some("winmm:99"), &reordered).is_err());
        assert!(resolve_winmm_device(Some("winmm:abc:Headset Mic"), &reordered).is_err());
        assert!(resolve_winmm_device(Some("winmm:1:Unplugged Mic"), &reordered).is_err());
        assert!(resolve_winmm_device(Some("Missing Mic"), &reordered).is_err());
    }

    #[test]
    fn missing_done_buffers_end_capture_with_error() {
        let start = std::time::Instant::now();
        let mut last_done_at = start;

        // No progress before timeout keeps running.
        assert!(check_winmm_done_timeout(
            false,
            &mut last_done_at,
            start + WINMM_STALL_TIMEOUT - Duration::from_millis(1),
            false,
            WINMM_STALL_TIMEOUT,
        )
        .is_ok());

        // Progress resets the deadline.
        let progress_at = start + WINMM_STALL_TIMEOUT - Duration::from_millis(100);
        assert!(check_winmm_done_timeout(
            true,
            &mut last_done_at,
            progress_at,
            false,
            WINMM_STALL_TIMEOUT,
        )
        .is_ok());
        assert_eq!(last_done_at, progress_at);
        assert!(check_winmm_done_timeout(
            false,
            &mut last_done_at,
            progress_at + WINMM_STALL_TIMEOUT - Duration::from_millis(1),
            false,
            WINMM_STALL_TIMEOUT,
        )
        .is_ok());

        // Missing DONE buffers past timeout ends capture with an error.
        let err = check_winmm_done_timeout(
            false,
            &mut last_done_at,
            progress_at + WINMM_STALL_TIMEOUT,
            false,
            WINMM_STALL_TIMEOUT,
        )
        .expect_err("stalled WinMM capture must fail");
        assert!(
            err.to_string().contains("Microphone disconnected"),
            "unexpected stall error: {err}"
        );

        // During stop/cancel drain, missing DONE does not raise a disconnect error.
        assert!(check_winmm_done_timeout(
            false,
            &mut last_done_at,
            progress_at + WINMM_STALL_TIMEOUT * 2,
            true,
            WINMM_STALL_TIMEOUT,
        )
        .is_ok());

        // waveInAddBuffer non-zero return ends capture with error.
        assert!(check_winmm_add_buffer(0).is_ok());
        let add_err = check_winmm_add_buffer(6).expect_err("waveInAddBuffer error must fail");
        assert!(add_err.contains("driver"));
    }

    fn build_extensible_wav_with_chunks(samples: &[i16]) -> Vec<u8> {
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&u32::MAX.to_le_bytes()); // streaming unknown size
        wav.extend_from_slice(b"WAVE");

        // WAVE_FORMAT_EXTENSIBLE fmt chunk (40 bytes)
        wav.extend_from_slice(b"fmt ");
        wav.extend_from_slice(&40u32.to_le_bytes());
        wav.extend_from_slice(&0xFFFEu16.to_le_bytes()); // wFormatTag = WAVE_FORMAT_EXTENSIBLE
        wav.extend_from_slice(&1u16.to_le_bytes()); // channels
        wav.extend_from_slice(&16_000u32.to_le_bytes()); // sample rate
        wav.extend_from_slice(&32_000u32.to_le_bytes()); // byte rate
        wav.extend_from_slice(&2u16.to_le_bytes()); // block align
        wav.extend_from_slice(&16u16.to_le_bytes()); // bits per sample
        wav.extend_from_slice(&22u16.to_le_bytes()); // cbSize
        wav.extend_from_slice(&16u16.to_le_bytes()); // wValidBitsPerSample
        wav.extend_from_slice(&4u32.to_le_bytes()); // dwChannelMask (front center)
        // KSDATAFORMAT_SUBTYPE_PCM GUID
        wav.extend_from_slice(&[
            0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38,
            0x9b, 0x71,
        ]);

        // LIST chunk with odd payload size (13 bytes + 1 padding byte)
        wav.extend_from_slice(b"LIST");
        wav.extend_from_slice(&13u32.to_le_bytes());
        wav.extend_from_slice(b"INFOISFT\x01\x00\x00\x00x");
        wav.push(0); // odd-size RIFF padding byte

        // JUNK chunk with odd payload size (5 bytes + 1 padding byte)
        wav.extend_from_slice(b"JUNK");
        wav.extend_from_slice(&5u32.to_le_bytes());
        wav.extend_from_slice(b"12345");
        wav.push(0); // odd-size RIFF padding byte

        // data chunk (streaming unknown size)
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&u32::MAX.to_le_bytes());
        for &s in samples {
            wav.extend_from_slice(&s.to_le_bytes());
        }
        wav
    }

    #[test]
    fn wav_header_with_extensible_format_and_list_chunk_is_parsed_to_data() {
        let samples = vec![1234i16, -5678, 9012, -3456];
        let standard = encode_wav_pcm16_mono(&samples, 16_000).unwrap();
        assert_eq!(parse_wav_header(&standard), WavHeaderParse::DataStart(44));

        let ext = build_extensible_wav_with_chunks(&samples);
        let expected_offset = 12 + (8 + 40) + (8 + 13 + 1) + (8 + 5 + 1) + 8;
        assert_eq!(
            parse_wav_header(&ext),
            WavHeaderParse::DataStart(expected_offset)
        );
        let mut decoded = Vec::new();
        let mut carry = None;
        decode_pcm16_le_bytes(&ext[expected_offset..], &mut carry, &mut decoded, 16);
        assert_eq!(decoded, samples);

        // Truncated headers at every boundary before `data` payload stay Incomplete.
        for cut in [1, 3, 4, 11, 12, 20, 60, expected_offset - 1] {
            assert_eq!(
                parse_wav_header(&ext[..cut]),
                WavHeaderParse::Incomplete,
                "cut={cut}"
            );
        }

        // Oversized non-data chunk size is rejected as Invalid instead of buffering unboundedly.
        let mut bad = b"RIFF\x24\x00\x00\x00WAVEJUNK".to_vec();
        bad.extend_from_slice(&u32::MAX.to_le_bytes());
        bad.extend_from_slice(b"abcd");
        assert_eq!(parse_wav_header(&bad), WavHeaderParse::Invalid);

        // Raw PCM (even starting with 'R', 'I' followed by non-'F') is NotWav.
        assert_eq!(parse_wav_header(&[0x34, 0x12]), WavHeaderParse::NotWav);
        assert_eq!(parse_wav_header(b"RI"), WavHeaderParse::Incomplete);
        assert_eq!(parse_wav_header(b"RIXX"), WavHeaderParse::NotWav);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn cli_backend_is_chosen_only_after_first_data() {
        use std::os::unix::fs::PermissionsExt;
        use std::sync::mpsc;

        let dir = tempfile::tempdir().unwrap();
        let write_script = |name: &str, body: &str| {
            let path = dir.path().join(name);
            std::fs::write(&path, body).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
            path.to_string_lossy().into_owned()
        };

        let samples = vec![111i16, -222, 333, -444];
        let wav_path = dir.path().join("ext.wav");
        std::fs::write(&wav_path, build_extensible_wav_with_chunks(&samples)).unwrap();
        let header_only_path = dir.path().join("hdr.wav");
        let hdr_len = 12 + (8 + 40) + (8 + 13 + 1) + (8 + 5 + 1) + 8;
        std::fs::write(
            &header_only_path,
            &build_extensible_wav_with_chunks(&samples)[..hdr_len],
        )
        .unwrap();

        let odd_byte_path = dir.path().join("odd.wav");
        std::fs::write(
            &odd_byte_path,
            &build_extensible_wav_with_chunks(&samples)[..hdr_len + 1],
        )
        .unwrap();

        let slow_fail = write_script("slow_fail.sh", "#!/bin/sh\nsleep 0.12\nexit 1\n");
        let silent_hang = write_script("silent_hang.sh", "#!/bin/sh\nexec sleep 30\n");
        let hdr_only = write_script(
            "hdr_only.sh",
            &format!("#!/bin/sh\ncat \"{}\"\nexit 1\n", header_only_path.display()),
        );
        let odd_byte = write_script(
            "odd_byte.sh",
            &format!("#!/bin/sh\ncat \"{}\"\nexit 1\n", odd_byte_path.display()),
        );
        let working = write_script(
            "working.sh",
            &format!("#!/bin/sh\ncat \"{}\"\n", wav_path.display()),
        );

        let stop = AtomicBool::new(false);
        let cancel = AtomicBool::new(false);
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let candidates = vec![
            (slow_fail, Vec::new()),
            (hdr_only, Vec::new()),
            (odd_byte, Vec::new()),
            (silent_hang, Vec::new()),
            (working, Vec::new()),
        ];

        let outcome = linux::try_capture_cli_candidates(
            candidates,
            Duration::from_millis(200),
            &stop,
            &cancel,
            &|_, _| {},
            &ready_tx,
        );
        assert!(ready_rx.recv_timeout(Duration::from_secs(10)).unwrap().is_ok());
        match outcome {
            linux::PulseOrAlsa::Done(Ok(res)) => assert_eq!(res.samples, samples),
            linux::PulseOrAlsa::Done(Err(err)) => panic!("unexpected capture error: {err}"),
            linux::PulseOrAlsa::Unavailable(reason) => {
                panic!("expected working candidate: {reason}")
            }
        }
    }

    #[test]
    fn live_stream_capture_config_has_no_300s_limit_and_constant_memory() {
        let mut acc = CaptureAccumulator::new(CaptureConfig::LIVE_STREAM);
        let mut carry = None;
        let one_sec_pcm = vec![0x34u8; VOICE_SAMPLE_RATE as usize * 2];
        for _ in 0..(VOICE_MAX_DURATION_SECS + 15) {
            let chunk = acc.push_pcm16_le(&one_sec_pcm, &mut carry);
            assert_eq!(chunk.len(), VOICE_SAMPLE_RATE as usize);
            assert!(!acc.hit_max_duration());
        }
        let extra = acc.push_i16_slice(&[123i16; 160]);
        assert_eq!(extra.len(), 160);
        assert_eq!(
            acc.total_samples(),
            ((VOICE_MAX_DURATION_SECS + 15) as u64) * u64::from(VOICE_SAMPLE_RATE) + 160
        );
        assert!(acc.elapsed_ms() >= ((VOICE_MAX_DURATION_SECS + 15) as u64) * 1000);
        let outcome = acc.into_outcome(false);
        assert!(!outcome.hit_max_duration);
        assert!(outcome.samples.is_empty());
    }
}
