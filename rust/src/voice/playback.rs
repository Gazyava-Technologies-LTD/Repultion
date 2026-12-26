use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{mpsc, Arc};
use std::thread::JoinHandle;

use crate::error::{CoreError, CoreResult};

/// Antigravity Live Voice Mode outputs 24 kHz, 16-bit signed little-endian mono PCM.
pub const VOICE_PLAYBACK_SAMPLE_RATE: u32 = 24_000;

enum PlaybackCommand {
    Pcm { generation: u64, bytes: Vec<u8> },
    Clear { generation: u64 },
    Stop,
}

pub struct VoicePlaybackHandle {
    tx: mpsc::Sender<PlaybackCommand>,
    generation: Arc<AtomicU64>,
    level_bits: Arc<AtomicU32>,
    speaking: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl VoicePlaybackHandle {
    pub fn spawn() -> CoreResult<Self> {
        let (tx, rx) = mpsc::channel::<PlaybackCommand>();
        let generation = Arc::new(AtomicU64::new(0));
        let level_bits = Arc::new(AtomicU32::new(0));
        let speaking = Arc::new(AtomicBool::new(false));
        let (ready_tx, ready_rx) = mpsc::sync_channel::<CoreResult<()>>(1);

        let gen_thread = Arc::clone(&generation);
        let level_thread = Arc::clone(&level_bits);
        let speaking_thread = Arc::clone(&speaking);

        let join = std::thread::Builder::new()
            .name("agy-voice-playback".to_string())
            .spawn(move || {
                playback_thread(rx, gen_thread, level_thread, speaking_thread, ready_tx);
            })
            .map_err(|e| CoreError::Io(std::io::Error::other(format!("voice playback thread: {e}"))))?;

        match ready_rx.recv() {
            Ok(Ok(())) => Ok(Self {
                tx,
                generation,
                level_bits,
                speaking,
                join: Some(join),
            }),
            Ok(Err(err)) => {
                let _ = join.join();
                Err(err)
            }
            Err(_) => {
                let _ = join.join();
                Err(CoreError::Io(std::io::Error::other(
                    "voice playback thread exited during startup",
                )))
            }
        }
    }

    /// Enqueues 24 kHz 16-bit signed LE mono PCM bytes for immediate playback.
    pub fn push_pcm(&self, bytes: &[u8]) {
        if bytes.len() < 2 {
            return;
        }
        let aligned_len = bytes.len() & !1;
        let gen = self.generation.load(Ordering::Acquire);
        let _ = self.tx.send(PlaybackCommand::Pcm {
            generation: gen,
            bytes: bytes[..aligned_len].to_vec(),
        });
    }

    /// Immediately flushes queued and playing audio (barge-in on `ClearAudio`).
    pub fn clear(&self) {
        let next_gen = self.generation.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
        self.speaking.store(false, Ordering::Release);
        self.level_bits.store(0.0f32.to_bits(), Ordering::Release);
        let _ = self.tx.send(PlaybackCommand::Clear {
            generation: next_gen,
        });
    }

    pub fn output_level(&self) -> f32 {
        f32::from_bits(self.level_bits.load(Ordering::Acquire))
    }

    pub fn is_speaking(&self) -> bool {
        self.speaking.load(Ordering::Acquire)
    }

    pub fn stop(mut self) {
        self.clear();
        let _ = self.tx.send(PlaybackCommand::Stop);
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for VoicePlaybackHandle {
    fn drop(&mut self) {
        let _ = self.tx.send(PlaybackCommand::Stop);
        if let Some(handle) = self.join.take() {
            // Avoid blocking a tokio worker if dropped unexpectedly; spawn a reaper or join.
            let _ = std::thread::Builder::new()
                .name("agy-voice-playback-reaper".to_string())
                .spawn(move || {
                    let _ = handle.join();
                });
        }
    }
}

/// Computes normalized RMS visual audio level (0.0..=1.0) from 16-bit signed LE PCM bytes.
pub fn compute_pcm16_le_rms_level(bytes: &[u8]) -> f32 {
    let sample_count = bytes.len() / 2;
    if sample_count == 0 {
        return 0.0;
    }
    let mut sum_sq = 0.0f64;
    for chunk in bytes.chunks_exact(2) {
        let sample = i16::from_le_bytes([chunk[0], chunk[1]]);
        let v = f64::from(sample) / 32_768.0;
        sum_sq += v * v;
    }
    let rms = (sum_sq / sample_count as f64).sqrt();
    ((rms * 4.5).sqrt() as f32).clamp(0.0, 1.0)
}

fn should_drop_stale_chunk(chunk_gen: u64, current_gen: u64) -> bool {
    chunk_gen != current_gen
}

fn playback_thread(
    rx: mpsc::Receiver<PlaybackCommand>,
    generation: Arc<AtomicU64>,
    level_bits: Arc<AtomicU32>,
    speaking: Arc<AtomicBool>,
    ready_tx: mpsc::SyncSender<CoreResult<()>>,
) {
    #[cfg(target_os = "windows")]
    {
        winmm::run_playback(rx, generation, level_bits, speaking, ready_tx);
    }
    #[cfg(target_os = "linux")]
    {
        linux::run_playback(rx, generation, level_bits, speaking, ready_tx);
    }
    #[cfg(target_os = "macos")]
    {
        macos::run_playback(rx, generation, level_bits, speaking, ready_tx);
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    {
        let _ = (rx, generation, level_bits, speaking);
        let _ = ready_tx.send(Err(CoreError::InvalidInput(
            "Voice audio playback is not supported on this platform.".to_string(),
        )));
    }
}

#[cfg(target_os = "windows")]
mod winmm {
    use super::*;
    use std::collections::VecDeque;
    use std::ffi::c_void;
    use std::ptr;
    use std::time::Duration;

    const WAVE_MAPPER: u32 = 0xFFFF_FFFF;
    const WAVE_FORMAT_PCM: u16 = 1;
    const CALLBACK_EVENT: u32 = 0x0005_0000;
    const WHDR_DONE: u32 = 0x0000_0001;
    const MMSYSERR_NOERROR: u32 = 0;
    const MAX_IN_FLIGHT_BUFFERS: usize = 128;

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

    #[link(name = "winmm")]
    extern "system" {
        fn waveOutOpen(
            phwo: *mut *mut c_void,
            device_id: u32,
            pwfx: *const WaveFormatEx,
            dw_callback: usize,
            dw_instance: usize,
            fdw_open: u32,
        ) -> u32;
        fn waveOutPrepareHeader(hwo: *mut c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
        fn waveOutUnprepareHeader(hwo: *mut c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
        fn waveOutWrite(hwo: *mut c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
        fn waveOutReset(hwo: *mut c_void) -> u32;
        fn waveOutClose(hwo: *mut c_void) -> u32;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateEventW(
            attrs: *mut c_void,
            manual_reset: i32,
            initial_state: i32,
            name: *const u16,
        ) -> *mut c_void;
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

    struct InFlightChunk {
        header: Box<WaveHdr>,
        _data: Vec<u8>,
        level: f32,
    }

    fn reclaim_completed(hwo: *mut c_void, in_flight: &mut VecDeque<InFlightChunk>) {
        while let Some(front) = in_flight.front() {
            let flags = front.header.dw_flags;
            if (flags & WHDR_DONE) == 0 {
                break;
            }
            if let Some(mut done) = in_flight.pop_front() {
                unsafe {
                    waveOutUnprepareHeader(
                        hwo,
                        done.header.as_mut(),
                        std::mem::size_of::<WaveHdr>() as u32,
                    );
                }
            }
        }
    }

    fn reset_and_drain(hwo: *mut c_void, in_flight: &mut VecDeque<InFlightChunk>) {
        unsafe {
            waveOutReset(hwo);
        }
        while let Some(mut chunk) = in_flight.pop_front() {
            unsafe {
                waveOutUnprepareHeader(
                    hwo,
                    chunk.header.as_mut(),
                    std::mem::size_of::<WaveHdr>() as u32,
                );
            }
        }
    }

    pub fn run_playback(
        rx: mpsc::Receiver<PlaybackCommand>,
        generation: Arc<AtomicU64>,
        level_bits: Arc<AtomicU32>,
        speaking: Arc<AtomicBool>,
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) {
        let event = unsafe { CreateEventW(ptr::null_mut(), 0, 0, ptr::null()) };
        if event.is_null() {
            let _ = ready_tx.send(Err(CoreError::Io(std::io::Error::other(
                "CreateEventW failed for voice playback",
            ))));
            return;
        }
        let _event_guard = EventGuard(event);

        let format = WaveFormatEx {
            w_format_tag: WAVE_FORMAT_PCM,
            n_channels: 1,
            n_samples_per_sec: VOICE_PLAYBACK_SAMPLE_RATE,
            n_avg_bytes_per_sec: VOICE_PLAYBACK_SAMPLE_RATE * 2,
            n_block_align: 2,
            w_bits_per_sample: 16,
            cb_size: 0,
        };

        let mut hwo: *mut c_void = ptr::null_mut();
        let open_res = unsafe {
            waveOutOpen(
                &mut hwo,
                WAVE_MAPPER,
                &format,
                event as usize,
                0,
                CALLBACK_EVENT,
            )
        };
        if open_res != MMSYSERR_NOERROR || hwo.is_null() {
            let _ = ready_tx.send(Err(CoreError::Io(std::io::Error::other(format!(
                "Failed to open audio output device (WinMM error {open_res})."
            )))));
            return;
        }

        let _ = ready_tx.send(Ok(()));

        let mut in_flight: VecDeque<InFlightChunk> = VecDeque::new();
        let mut active_generation = generation.load(Ordering::Acquire);

        loop {
            reclaim_completed(hwo, &mut in_flight);
            let is_active = !in_flight.is_empty();
            speaking.store(is_active, Ordering::Release);
            let current_level = in_flight.front().map_or(0.0, |c| c.level);
            level_bits.store(current_level.to_bits(), Ordering::Release);

            let wait = if is_active {
                Duration::from_millis(16)
            } else {
                Duration::from_millis(60)
            };

            match rx.recv_timeout(wait) {
                Ok(PlaybackCommand::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                    break;
                }
                Ok(PlaybackCommand::Clear { generation: next_gen }) => {
                    active_generation = next_gen;
                    reset_and_drain(hwo, &mut in_flight);
                    speaking.store(false, Ordering::Release);
                    level_bits.store(0.0f32.to_bits(), Ordering::Release);
                }
                Ok(PlaybackCommand::Pcm {
                    generation: chunk_gen,
                    mut bytes,
                }) => {
                    let latest_gen = generation.load(Ordering::Acquire);
                    if latest_gen != active_generation {
                        active_generation = latest_gen;
                        reset_and_drain(hwo, &mut in_flight);
                    }
                    if should_drop_stale_chunk(chunk_gen, active_generation) || bytes.len() < 2 {
                        continue;
                    }
                    reclaim_completed(hwo, &mut in_flight);
                    if in_flight.len() >= MAX_IN_FLIGHT_BUFFERS {
                        // Drop oldest buffer on extreme backlog so latency stays bounded.
                        reset_and_drain(hwo, &mut in_flight);
                    }
                    let level = compute_pcm16_le_rms_level(&bytes);
                    let mut header = Box::new(WaveHdr {
                        lp_data: bytes.as_mut_ptr(),
                        dw_buffer_length: bytes.len() as u32,
                        ..WaveHdr::default()
                    });
                    let prep = unsafe {
                        waveOutPrepareHeader(
                            hwo,
                            header.as_mut(),
                            std::mem::size_of::<WaveHdr>() as u32,
                        )
                    };
                    if prep != MMSYSERR_NOERROR {
                        continue;
                    }
                    let write = unsafe {
                        waveOutWrite(
                            hwo,
                            header.as_mut(),
                            std::mem::size_of::<WaveHdr>() as u32,
                        )
                    };
                    if write != MMSYSERR_NOERROR {
                        unsafe {
                            waveOutUnprepareHeader(
                                hwo,
                                header.as_mut(),
                                std::mem::size_of::<WaveHdr>() as u32,
                            );
                        }
                        continue;
                    }
                    in_flight.push_back(InFlightChunk {
                        header,
                        _data: bytes,
                        level,
                    });
                    speaking.store(true, Ordering::Release);
                    level_bits.store(
                        in_flight.front().map_or(level, |c| c.level).to_bits(),
                        Ordering::Release,
                    );
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }

        reset_and_drain(hwo, &mut in_flight);
        speaking.store(false, Ordering::Release);
        level_bits.store(0.0f32.to_bits(), Ordering::Release);
        unsafe {
            waveOutClose(hwo);
        }
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use std::io::Write;
    use std::process::{Child, Command, Stdio};
    use std::time::{Duration, Instant};

    fn spawn_player() -> Option<Child> {
        let rate = VOICE_PLAYBACK_SAMPLE_RATE.to_string();
        let candidates: [(&str, Vec<String>); 3] = [
            (
                "pw-play",
                vec![
                    "--format".into(),
                    "s16".into(),
                    "--rate".into(),
                    rate.clone(),
                    "--channels".into(),
                    "1".into(),
                    "-".into(),
                ],
            ),
            (
                "paplay",
                vec![
                    "--raw".into(),
                    format!("--rate={VOICE_PLAYBACK_SAMPLE_RATE}"),
                    "--channels=1".into(),
                    "--format=s16le".into(),
                ],
            ),
            (
                "aplay",
                vec![
                    "-q".into(),
                    "-t".into(),
                    "raw".into(),
                    "-f".into(),
                    "S16_LE".into(),
                    "-r".into(),
                    rate,
                    "-c".into(),
                    "1".into(),
                ],
            ),
        ];
        for (prog, args) in candidates {
            if let Ok(child) = Command::new(prog)
                .args(&args)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                return Some(child);
            }
        }
        None
    }

    fn kill_player(child: &mut Option<Child>) {
        if let Some(mut c) = child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }

    pub fn run_playback(
        rx: mpsc::Receiver<PlaybackCommand>,
        generation: Arc<AtomicU64>,
        level_bits: Arc<AtomicU32>,
        speaking: Arc<AtomicBool>,
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) {
        let mut child = spawn_player();
        if child.is_none() {
            let _ = ready_tx.send(Err(CoreError::Io(std::io::Error::other(
                "No Linux audio playback tool found (install pipewire/pulseaudio/alsa-utils).",
            ))));
            return;
        }
        let _ = ready_tx.send(Ok(()));

        let mut active_generation = generation.load(Ordering::Acquire);
        let mut speaking_until: Option<Instant> = None;

        loop {
            if let Some(until) = speaking_until {
                if Instant::now() >= until {
                    speaking_until = None;
                    speaking.store(false, Ordering::Release);
                    level_bits.store(0.0f32.to_bits(), Ordering::Release);
                }
            }
            match rx.recv_timeout(Duration::from_millis(40)) {
                Ok(PlaybackCommand::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Ok(PlaybackCommand::Clear { generation: next_gen }) => {
                    active_generation = next_gen;
                    kill_player(&mut child);
                    speaking_until = None;
                    speaking.store(false, Ordering::Release);
                    level_bits.store(0.0f32.to_bits(), Ordering::Release);
                }
                Ok(PlaybackCommand::Pcm {
                    generation: chunk_gen,
                    bytes,
                }) => {
                    let latest_gen = generation.load(Ordering::Acquire);
                    if latest_gen != active_generation {
                        active_generation = latest_gen;
                        kill_player(&mut child);
                    }
                    if should_drop_stale_chunk(chunk_gen, active_generation) || bytes.len() < 2 {
                        continue;
                    }
                    if child.is_none() {
                        child = spawn_player();
                    }
                    if let Some(ref mut proc_child) = child {
                        if let Some(ref mut stdin) = proc_child.stdin {
                            if stdin.write_all(&bytes).is_err() {
                                kill_player(&mut child);
                                continue;
                            }
                        }
                    }
                    let duration_ms = ((bytes.len() as u64) / 2).saturating_mul(1000)
                        / u64::from(VOICE_PLAYBACK_SAMPLE_RATE);
                    let now = Instant::now();
                    let base = speaking_until.filter(|t| *t > now).unwrap_or(now);
                    speaking_until = Some(base + Duration::from_millis(duration_ms.max(40)));
                    speaking.store(true, Ordering::Release);
                    level_bits.store(compute_pcm16_le_rms_level(&bytes).to_bits(), Ordering::Release);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }

        kill_player(&mut child);
        speaking.store(false, Ordering::Release);
        level_bits.store(0.0f32.to_bits(), Ordering::Release);
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;
    use std::time::{Duration, Instant};

    const K_AUDIO_FORMAT_LINEAR_PCM: u32 = 0x6C70_636D; // 'lpcm'
    const K_LINEAR_PCM_FORMAT_FLAG_IS_SIGNED_INTEGER: u32 = 1 << 2;
    const K_LINEAR_PCM_FORMAT_FLAG_IS_PACKED: u32 = 1 << 3;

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

    type AudioQueueRef = *mut c_void;
    type AudioQueueBufferRef = *mut AudioQueueBuffer;
    type AudioQueueOutputCallback =
        extern "C" fn(*mut c_void, AudioQueueRef, AudioQueueBufferRef);

    #[link(name = "AudioToolbox", kind = "framework")]
    extern "C" {
        fn AudioQueueNewOutput(
            in_format: *const AudioStreamBasicDescription,
            in_callback_proc: AudioQueueOutputCallback,
            in_user_data: *mut c_void,
            in_callback_run_loop: *mut c_void,
            in_callback_run_loop_mode: *mut c_void,
            in_flags: u32,
            out_aq: *mut AudioQueueRef,
        ) -> i32;
        fn AudioQueueAllocateBuffer(
            in_aq: AudioQueueRef,
            in_buffer_byte_size: u32,
            out_buffer: *mut AudioQueueBufferRef,
        ) -> i32;
        fn AudioQueueFreeBuffer(in_aq: AudioQueueRef, in_buffer: AudioQueueBufferRef) -> i32;
        fn AudioQueueEnqueueBuffer(
            in_aq: AudioQueueRef,
            in_buffer: AudioQueueBufferRef,
            in_num_packet_descs: u32,
            in_packet_descs: *const c_void,
        ) -> i32;
        fn AudioQueueStart(in_aq: AudioQueueRef, in_start_time: *const c_void) -> i32;
        fn AudioQueueReset(in_aq: AudioQueueRef) -> i32;
        fn AudioQueueStop(in_aq: AudioQueueRef, in_immediate: u8) -> i32;
        fn AudioQueueDispose(in_aq: AudioQueueRef, in_immediate: u8) -> i32;
    }

    extern "C" fn output_callback(
        _user_data: *mut c_void,
        queue: AudioQueueRef,
        buffer: AudioQueueBufferRef,
    ) {
        if !queue.is_null() && !buffer.is_null() {
            unsafe {
                let _ = AudioQueueFreeBuffer(queue, buffer);
            }
        }
    }

    pub fn run_playback(
        rx: mpsc::Receiver<PlaybackCommand>,
        generation: Arc<AtomicU64>,
        level_bits: Arc<AtomicU32>,
        speaking: Arc<AtomicBool>,
        ready_tx: mpsc::SyncSender<CoreResult<()>>,
    ) {
        let format = AudioStreamBasicDescription {
            m_sample_rate: f64::from(VOICE_PLAYBACK_SAMPLE_RATE),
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
        let mut queue: AudioQueueRef = ptr::null_mut();
        let status = unsafe {
            AudioQueueNewOutput(
                &format,
                output_callback,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                0,
                &mut queue,
            )
        };
        if status != 0 || queue.is_null() {
            let _ = ready_tx.send(Err(CoreError::Io(std::io::Error::other(format!(
                "Failed to open macOS AudioQueue output (OSStatus {status})."
            )))));
            return;
        }
        let _ = unsafe { AudioQueueStart(queue, ptr::null()) };
        let _ = ready_tx.send(Ok(()));

        let mut active_generation = generation.load(Ordering::Acquire);
        let mut speaking_until: Option<Instant> = None;

        loop {
            if let Some(until) = speaking_until {
                if Instant::now() >= until {
                    speaking_until = None;
                    speaking.store(false, Ordering::Release);
                    level_bits.store(0.0f32.to_bits(), Ordering::Release);
                }
            }
            match rx.recv_timeout(Duration::from_millis(40)) {
                Ok(PlaybackCommand::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Ok(PlaybackCommand::Clear { generation: next_gen }) => {
                    active_generation = next_gen;
                    unsafe {
                        let _ = AudioQueueReset(queue);
                        let _ = AudioQueueStart(queue, ptr::null());
                    }
                    speaking_until = None;
                    speaking.store(false, Ordering::Release);
                    level_bits.store(0.0f32.to_bits(), Ordering::Release);
                }
                Ok(PlaybackCommand::Pcm {
                    generation: chunk_gen,
                    bytes,
                }) => {
                    let latest_gen = generation.load(Ordering::Acquire);
                    if latest_gen != active_generation {
                        active_generation = latest_gen;
                        unsafe {
                            let _ = AudioQueueReset(queue);
                            let _ = AudioQueueStart(queue, ptr::null());
                        }
                    }
                    if should_drop_stale_chunk(chunk_gen, active_generation) || bytes.len() < 2 {
                        continue;
                    }
                    let mut buf: AudioQueueBufferRef = ptr::null_mut();
                    let alloc_res =
                        unsafe { AudioQueueAllocateBuffer(queue, bytes.len() as u32, &mut buf) };
                    if alloc_res != 0 || buf.is_null() {
                        continue;
                    }
                    unsafe {
                        ptr::copy_nonoverlapping(
                            bytes.as_ptr(),
                            (*buf).m_audio_data as *mut u8,
                            bytes.len(),
                        );
                        (*buf).m_audio_data_byte_size = bytes.len() as u32;
                        let enq_res = AudioQueueEnqueueBuffer(queue, buf, 0, ptr::null());
                        if enq_res != 0 {
                            let _ = AudioQueueFreeBuffer(queue, buf);
                            continue;
                        }
                    }
                    let duration_ms = ((bytes.len() as u64) / 2).saturating_mul(1000)
                        / u64::from(VOICE_PLAYBACK_SAMPLE_RATE);
                    let now = Instant::now();
                    let base = speaking_until.filter(|t| *t > now).unwrap_or(now);
                    speaking_until = Some(base + Duration::from_millis(duration_ms.max(40)));
                    speaking.store(true, Ordering::Release);
                    level_bits.store(compute_pcm16_le_rms_level(&bytes).to_bits(), Ordering::Release);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }

        unsafe {
            let _ = AudioQueueStop(queue, 1);
            let _ = AudioQueueDispose(queue, 1);
        }
        speaking.store(false, Ordering::Release);
        level_bits.store(0.0f32.to_bits(), Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rms_level_for_silence_and_tone() {
        assert_eq!(compute_pcm16_le_rms_level(&[]), 0.0);
        assert_eq!(compute_pcm16_le_rms_level(&[0, 0, 0, 0]), 0.0);
        let loud: Vec<u8> = [16_000i16, -16_000i16, 16_000i16, -16_000i16]
            .into_iter()
            .flat_map(i16::to_le_bytes)
            .collect();
        let level = compute_pcm16_le_rms_level(&loud);
        assert!(level > 0.7 && level <= 1.0, "unexpected level {level}");
    }

    #[test]
    fn stale_chunk_generation_is_filtered_after_clear() {
        assert!(!should_drop_stale_chunk(3, 3));
        assert!(should_drop_stale_chunk(2, 3));
    }
}
