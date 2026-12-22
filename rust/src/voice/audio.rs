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

pub fn spawn_capture(
    device_id: Option<String>,
    on_progress: impl Fn(f32, u64) + Send + 'static,
) -> CoreResult<CaptureHandle> {
    let stop = Arc::new(AtomicBool::new(false));
    let cancel = Arc::new(AtomicBool::new(false));

    #[cfg(target_os = "windows")]
    {
        winmm::spawn_capture(device_id, stop, cancel, on_progress)
    }
    #[cfg(target_os = "linux")]
    {
        linux::spawn_capture(device_id, stop, cancel, on_progress)
    }
    #[cfg(target_os = "macos")]
    {
        macos::spawn_capture(device_id, stop, cancel, on_progress)
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = (device_id, on_progress, stop, cancel);
        Err(CoreError::InvalidInput(
            "Voice recording is not supported on this platform".to_string(),
        ))
    }
}

#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
fn elapsed_ms_for_samples(samples_len: usize) -> u64 {
    (samples_len as u64).saturating_mul(1000) / u64::from(VOICE_SAMPLE_RATE)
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

#[cfg(target_os = "windows")]
mod winmm {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;
    use std::sync::atomic::Ordering;
    use std::sync::mpsc;
    use std::time::Instant;

    const WAVE_MAPPER: u32 = 0xFFFF_FFFF;
    const WAVE_FORMAT_PCM: u16 = 1;
    const CALLBACK_EVENT: u32 = 0x0005_0000;
    const WHDR_DONE: u32 = 0x0000_0001;
    const MMSYSERR_NOERROR: u32 = 0;
    const MMSYSERR_BADDEVICEID: u32 = 2;
    const MMSYSERR_ALLOCATED: u32 = 4;
    const MMSYSERR_NODRIVER: u32 = 6;
    const MMSYSERR_NOMEM: u32 = 7;
    const WAVERR_BADFORMAT: u32 = 32;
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

    fn mm_error_message(code: u32) -> String {
        match code {
            MMSYSERR_BADDEVICEID => "Selected microphone device was not found.".to_string(),
            MMSYSERR_ALLOCATED => {
                "Microphone is currently in use by another application.".to_string()
            }
            MMSYSERR_NODRIVER => "No audio input driver is available.".to_string(),
            MMSYSERR_NOMEM => "Not enough memory to open the microphone.".to_string(),
            WAVERR_BADFORMAT => {
                "Microphone does not support 16 kHz mono PCM recording.".to_string()
            }
            other => format!("Failed to access microphone (WinMM error {other})."),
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

    pub fn list_input_devices() -> Vec<VoiceInputDevice> {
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
                    out.push(VoiceInputDevice {
                        id: format!("winmm:{idx}"),
                        name,
                        is_default: idx == 0,
                    });
                }
            }
        }
        out
    }

    fn resolve_device_id(device_id: Option<&str>) -> u32 {
        let Some(raw) = device_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return WAVE_MAPPER;
        };
        if raw.eq_ignore_ascii_case("default") {
            return WAVE_MAPPER;
        }
        if let Some(rest) = raw.strip_prefix("winmm:") {
            if let Ok(idx) = rest.parse::<u32>() {
                let count = unsafe { waveInGetNumDevs() };
                if idx < count {
                    return idx;
                }
            }
            return WAVE_MAPPER;
        }
        let count = unsafe { waveInGetNumDevs() };
        for idx in 0..count {
            let mut caps = WaveInCapsW::default();
            let res = unsafe {
                waveInGetDevCapsW(
                    idx as usize,
                    &mut caps,
                    std::mem::size_of::<WaveInCapsW>() as u32,
                )
            };
            if res == MMSYSERR_NOERROR && decode_caps_name(&caps) == raw {
                return idx;
            }
        }
        WAVE_MAPPER
    }

    pub fn spawn_capture(
        device_id: Option<String>,
        stop: Arc<AtomicBool>,
        cancel: Arc<AtomicBool>,
        on_progress: impl Fn(f32, u64) + Send + 'static,
    ) -> CoreResult<CaptureHandle> {
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let thread_stop = Arc::clone(&stop);
        let thread_cancel = Arc::clone(&cancel);

        let join = std::thread::Builder::new()
            .name("agy-voice-winmm".to_string())
            .spawn(move || {
                capture_thread(device_id, thread_stop, thread_cancel, on_progress, ready_tx)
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
        let win_device = resolve_device_id(device_id.as_deref());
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
            if add != MMSYSERR_NOERROR {
                cleanup(hwi, &mut headers, &prepared);
                let msg = mm_error_message(add);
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

        let mut samples = Vec::with_capacity(VOICE_SAMPLE_RATE as usize * 15);
        let mut hit_max_duration = false;
        let mut last_progress = Instant::now() - PROGRESS_INTERVAL;
        let mut next_idx = 0usize;
        let mut buffer_states = [BufferState::default(); BUFFER_COUNT];

        loop {
            let stopping =
                stop.load(Ordering::Acquire) || cancel.load(Ordering::Acquire) || hit_max_duration;
            if stopping {
                unsafe {
                    waveInStop(hwi);
                    waveInReset(hwi);
                }
                if cancel.load(Ordering::Acquire) || hit_max_duration {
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
            for idx in drain_done_buffers(&mut buffer_states, next_idx, stopping) {
                let prev_len = samples.len();
                let valid_bytes = buffer_states[idx].bytes.min(buffers[idx].len()) & !1;
                decode_pcm16_le_bytes(
                    &buffers[idx][..valid_bytes],
                    &mut None,
                    &mut samples,
                    VOICE_MAX_SAMPLES,
                );
                headers[idx].dw_bytes_recorded = 0;
                headers[idx].dw_flags &= !WHDR_DONE;
                next_idx = (idx + 1) % BUFFER_COUNT;

                if stopping {
                    continue;
                }
                if last_progress.elapsed() >= PROGRESS_INTERVAL && samples.len() > prev_len {
                    let level = compute_rms_level(&samples[prev_len..]);
                    on_progress(level, elapsed_ms_for_samples(samples.len()));
                    last_progress = Instant::now();
                }
                if samples.len() >= VOICE_MAX_SAMPLES {
                    hit_max_duration = true;
                    break;
                }
                if !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
                    let add = unsafe { waveInAddBuffer(hwi, headers[idx].as_mut(), hdr_size) };
                    if add != MMSYSERR_NOERROR {
                        cleanup(hwi, &mut headers, &prepared);
                        return Err(CoreError::InvalidInput(mm_error_message(add)));
                    }
                    buffer_states[idx].consumed = false;
                }
            }
            if stopping {
                break;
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

        if cancel.load(Ordering::Acquire) {
            samples.clear();
        }
        Ok(CaptureOutcome {
            samples,
            hit_max_duration,
        })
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
    ) -> CoreResult<CaptureHandle> {
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let thread_stop = Arc::clone(&stop);
        let thread_cancel = Arc::clone(&cancel);

        let join = std::thread::Builder::new()
            .name("agy-voice-linux".to_string())
            .spawn(move || {
                capture_thread(device_id, thread_stop, thread_cancel, on_progress, ready_tx)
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
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) -> CoreResult<CaptureOutcome> {
        let dev = normalized_device(device_id.as_deref());
        let mut errors = Vec::new();

        match try_capture_pulse(dev, &stop, &cancel, &on_progress, &ready_tx) {
            PulseOrAlsa::Done(res) => return res,
            PulseOrAlsa::Unavailable(reason) => errors.push(reason),
        }
        match try_capture_alsa(dev, &stop, &cancel, &on_progress, &ready_tx) {
            PulseOrAlsa::Done(res) => return res,
            PulseOrAlsa::Unavailable(reason) => errors.push(reason),
        }
        match try_capture_cli(dev, &stop, &cancel, &on_progress, &ready_tx) {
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

    enum PulseOrAlsa {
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
        let mut samples = Vec::with_capacity(VOICE_SAMPLE_RATE as usize * 15);
        let mut carry = None;
        let mut hit_max_duration = false;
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
            let prev_len = samples.len();
            decode_pcm16_le_bytes(&buf, &mut carry, &mut samples, VOICE_MAX_SAMPLES);
            if last_progress.elapsed() >= PROGRESS_INTERVAL && samples.len() > prev_len {
                on_progress(
                    compute_rms_level(&samples[prev_len..]),
                    elapsed_ms_for_samples(samples.len()),
                );
                last_progress = Instant::now();
            }
            if samples.len() >= VOICE_MAX_SAMPLES {
                hit_max_duration = true;
                break;
            }
        }

        if cancel.load(Ordering::Acquire) {
            samples.clear();
        }
        PulseOrAlsa::Done(Ok(CaptureOutcome {
            samples,
            hit_max_duration,
        }))
    }

    fn try_capture_alsa(
        device: Option<&str>,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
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
        let mut samples = Vec::with_capacity(VOICE_SAMPLE_RATE as usize * 15);
        let mut hit_max_duration = false;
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
            let take = frames.min(VOICE_MAX_SAMPLES.saturating_sub(samples.len()));
            let prev_len = samples.len();
            samples.extend_from_slice(&chunk[..take]);
            if last_progress.elapsed() >= PROGRESS_INTERVAL && samples.len() > prev_len {
                on_progress(
                    compute_rms_level(&samples[prev_len..]),
                    elapsed_ms_for_samples(samples.len()),
                );
                last_progress = Instant::now();
            }
            if samples.len() >= VOICE_MAX_SAMPLES {
                hit_max_duration = true;
                break;
            }
        }

        if cancel.load(Ordering::Acquire) {
            samples.clear();
        }
        PulseOrAlsa::Done(Ok(CaptureOutcome {
            samples,
            hit_max_duration,
        }))
    }

    fn try_capture_cli(
        device: Option<&str>,
        stop: &AtomicBool,
        cancel: &AtomicBool,
        on_progress: &impl Fn(f32, u64),
        ready_tx: &mpsc::SyncSender<CoreResult<()>>,
    ) -> PulseOrAlsa {
        let mut candidates: Vec<(&str, Vec<String>)> = Vec::new();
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
        candidates.push(("pw-record", pw_args));

        let mut parec_args = vec![
            "--format=s16le".to_string(),
            format!("--rate={VOICE_SAMPLE_RATE}"),
            "--channels=1".to_string(),
            "--raw".to_string(),
        ];
        if let Some(d) = device {
            parec_args.push(format!("--device={d}"));
        }
        candidates.push(("parec", parec_args));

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
        candidates.push(("arecord", arecord_args));

        for (program, args) in candidates {
            let Ok(mut child) = Command::new(program)
                .args(&args)
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .process_group(0)
                .spawn()
            else {
                continue;
            };
            std::thread::sleep(Duration::from_millis(40));
            if let Ok(Some(_)) = child.try_wait() {
                continue;
            }
            let Some(mut stdout) = child.stdout.take() else {
                kill_child_group(&mut child);
                continue;
            };
            let _ = ready_tx.send(Ok(()));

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

            let mut samples = Vec::with_capacity(VOICE_SAMPLE_RATE as usize * 15);
            let mut carry = None;
            let mut header_checked = false;
            let mut header_buf = Vec::with_capacity(44);
            let mut hit_max_duration = false;
            let mut last_progress = Instant::now() - PROGRESS_INTERVAL;

            while !stop.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire) {
                match rx.recv_timeout(Duration::from_millis(50)) {
                    Ok(chunk) => {
                        let slice = if !header_checked {
                            header_buf.extend_from_slice(&chunk);
                            if header_buf.len() < 44 {
                                continue;
                            }
                            header_checked = true;
                            if header_buf.starts_with(b"RIFF") && &header_buf[8..12] == b"WAVE" {
                                &header_buf[44..]
                            } else {
                                &header_buf[..]
                            }
                        } else {
                            &chunk[..]
                        };
                        let prev_len = samples.len();
                        decode_pcm16_le_bytes(slice, &mut carry, &mut samples, VOICE_MAX_SAMPLES);
                        if last_progress.elapsed() >= PROGRESS_INTERVAL && samples.len() > prev_len
                        {
                            on_progress(
                                compute_rms_level(&samples[prev_len..]),
                                elapsed_ms_for_samples(samples.len()),
                            );
                            last_progress = Instant::now();
                        }
                        if samples.len() >= VOICE_MAX_SAMPLES {
                            hit_max_duration = true;
                            break;
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }

            kill_child_group(&mut child);
            if !cancel.load(Ordering::Acquire)
                && !header_checked
                && !header_buf.is_empty()
                && !(header_buf.len() >= 12
                    && header_buf.starts_with(b"RIFF")
                    && &header_buf[8..12] == b"WAVE")
            {
                decode_pcm16_le_bytes(&header_buf, &mut carry, &mut samples, VOICE_MAX_SAMPLES);
            }
            if cancel.load(Ordering::Acquire) {
                samples.clear();
            }
            return PulseOrAlsa::Done(Ok(CaptureOutcome {
                samples,
                hit_max_duration,
            }));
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
        samples: Vec<i16>,
        last_level: f32,
        stopping: bool,
        hit_max: bool,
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
                let prev = guard.samples.len();
                let mut carry = None;
                decode_pcm16_le_bytes(bytes, &mut carry, &mut guard.samples, VOICE_MAX_SAMPLES);
                if guard.samples.len() > prev {
                    guard.last_level = compute_rms_level(&guard.samples[prev..]);
                }
                if guard.samples.len() >= VOICE_MAX_SAMPLES {
                    guard.hit_max = true;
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
    ) -> CoreResult<CaptureHandle> {
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);
        let thread_stop = Arc::clone(&stop);
        let thread_cancel = Arc::clone(&cancel);

        let join = std::thread::Builder::new()
            .name("agy-voice-macos".to_string())
            .spawn(move || capture_thread(thread_stop, thread_cancel, on_progress, ready_tx))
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
            samples: Vec::with_capacity(VOICE_SAMPLE_RATE as usize * 15),
            last_level: 0.0,
            stopping: false,
            hit_max: false,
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
                    on_progress(
                        guard.last_level,
                        elapsed_ms_for_samples(guard.samples.len()),
                    );
                    last_progress = Instant::now();
                }
                if guard.hit_max {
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

        let mut samples = Vec::new();
        let mut hit_max_duration = false;
        if let Ok(mut guard) = state.lock() {
            hit_max_duration = guard.hit_max;
            if !cancel.load(Ordering::Acquire) {
                samples = std::mem::take(&mut guard.samples);
            }
        }
        Ok(CaptureOutcome {
            samples,
            hit_max_duration,
        })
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
}
