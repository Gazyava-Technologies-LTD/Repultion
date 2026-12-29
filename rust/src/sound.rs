use std::borrow::Cow;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const MAX_SOUND_BYTES: usize = 512 * 1024;
const MIN_VALID_SOUND_BYTES: usize = 1024;
const SOUND_COOLDOWN_MS: u64 = 2000;
const MAX_ZIP_SEARCH_AFTER_NAME: usize = 16 * 1024 * 1024;
const VOICE_PREVIEW_POLL_INTERVAL: Duration = Duration::from_millis(30);
const MAX_VOICE_PREVIEW_DURATION: Duration = Duration::from_secs(15);

const OFFICIAL_VOICE_PRESETS: &[&str] = &[
    "arlo", "cleo", "finn", "fola", "gero", "lora", "neno", "olin", "tari",
];

static LAST_PLAY_EPOCH_MS: AtomicU64 = AtomicU64::new(0);
#[cfg(target_os = "windows")]
static MCI_ALIAS_SEQ: AtomicU64 = AtomicU64::new(1);
static TMP_WRITE_SEQ: AtomicU64 = AtomicU64::new(1);

/// Maps a logical notification sound kind or voice preview (`voice:<name>:<1..3>`)
/// to the relative entry path embedded in Antigravity's `language_server` UI bundle.
pub fn sound_filename_for_kind(kind: &str) -> Option<Cow<'static, str>> {
    match kind {
        "cascadeDone" => Some(Cow::Borrowed("antigravityCascadeDone.mp3")),
        "actionRequired" => Some(Cow::Borrowed("antigravityActionRequired.mp3")),
        _ => {
            let rest = kind.strip_prefix("voice:")?;
            let (raw_name, raw_idx) = rest.split_once(':')?;
            let name = raw_name.trim().to_ascii_lowercase();
            if !OFFICIAL_VOICE_PRESETS.contains(&name.as_str()) {
                return None;
            }
            let sample: u8 = raw_idx.trim().parse().ok()?;
            if !(1..=3).contains(&sample) {
                return None;
            }
            Some(Cow::Owned(format!("voices/{name}_{sample}.mp3")))
        }
    }
}

fn is_voice_preview_kind(kind: &str) -> bool {
    kind.starts_with("voice:")
}

fn is_official_voice_filename(name: &str) -> bool {
    let Some(stem) = name
        .strip_prefix("voices/")
        .and_then(|rest| rest.strip_suffix(".mp3"))
    else {
        return false;
    };
    let Some((preset, sample)) = stem.rsplit_once('_') else {
        return false;
    };
    OFFICIAL_VOICE_PRESETS.contains(&preset) && matches!(sample, "1" | "2" | "3")
}

/// Checks whether bytes look like a valid MP3 stream (ID3v2 header or MPEG frame sync).
pub fn is_valid_mp3_bytes(bytes: &[u8]) -> bool {
    if bytes.len() < 4 || bytes.len() > MAX_SOUND_BYTES {
        return false;
    }
    if bytes.starts_with(b"ID3") {
        return true;
    }
    bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0
}

fn cache_path_for(data_dir: &Path, filename: &str) -> PathBuf {
    data_dir.join("cache").join("sounds").join(filename)
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or(Duration::ZERO)
        .as_millis() as u64
}

fn try_acquire_cooldown() -> bool {
    let now = now_epoch_ms();
    loop {
        let prev = LAST_PLAY_EPOCH_MS.load(Ordering::Acquire);
        if prev != 0 && now.saturating_sub(prev) < SOUND_COOLDOWN_MS {
            return false;
        }
        if LAST_PLAY_EPOCH_MS
            .compare_exchange(prev, now, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            return true;
        }
    }
}

fn read_u16_le(buf: &[u8], off: usize) -> Option<u16> {
    let slice = buf.get(off..off.checked_add(2)?)?;
    Some(u16::from_le_bytes([slice[0], slice[1]]))
}

fn read_u32_le(buf: &[u8], off: usize) -> Option<u32> {
    let slice = buf.get(off..off.checked_add(4)?)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn find_subslice(haystack: &[u8], needle: &[u8], start: usize) -> Option<usize> {
    if needle.is_empty() || start >= haystack.len() {
        return None;
    }
    haystack[start..]
        .windows(needle.len())
        .position(|w| w == needle)
        .map(|rel| start + rel)
}

/// Extracts entries matching `include` from a standard ZIP archive embedded at an
/// arbitrary offset inside `data` (for example, `language_server`'s embedded UI bundle),
/// anchored by `anchor_name`. Supports compression methods 0 (stored) and 8 (deflate).
fn extract_embedded_zip_entries(
    data: &[u8],
    anchor_name: &str,
    mut include: impl FnMut(&str) -> bool,
) -> Vec<(String, Vec<u8>)> {
    let needle = anchor_name.as_bytes();
    let mut search_from = 0usize;
    while let Some(name_pos) = find_subslice(data, needle, search_from) {
        search_from = name_pos.saturating_add(needle.len());
        let eocd_limit = name_pos
            .saturating_add(MAX_ZIP_SEARCH_AFTER_NAME)
            .min(data.len());
        let mut eocd_search = name_pos;
        while let Some(eocd_pos) = find_subslice(&data[..eocd_limit], b"PK\x05\x06", eocd_search) {
            eocd_search = eocd_pos.saturating_add(4);
            if eocd_pos.saturating_add(22) > data.len() {
                continue;
            }
            let Some(cd_size) = read_u32_le(data, eocd_pos + 12).map(|v| v as usize) else {
                continue;
            };
            let Some(cd_offset) = read_u32_le(data, eocd_pos + 16).map(|v| v as usize) else {
                continue;
            };
            let Some(total_entries) = read_u16_le(data, eocd_pos + 10).map(|v| v as usize) else {
                continue;
            };
            let Some(comment_len) = read_u16_le(data, eocd_pos + 20).map(|v| v as usize) else {
                continue;
            };
            if eocd_pos.saturating_add(22).saturating_add(comment_len) > data.len() {
                continue;
            }
            let Some(cd_start) = eocd_pos.checked_sub(cd_size) else {
                continue;
            };
            let Some(zip_start) = cd_start.checked_sub(cd_offset) else {
                continue;
            };
            if data.get(zip_start..zip_start.saturating_add(4)) != Some(b"PK\x03\x04") {
                continue;
            }

            let mut results = Vec::new();
            let mut cur = cd_start;
            for _ in 0..total_entries {
                if cur.saturating_add(46) > eocd_pos {
                    break;
                }
                if data.get(cur..cur + 4) != Some(b"PK\x01\x02") {
                    break;
                }
                let (
                    Some(method),
                    Some(comp_size),
                    Some(uncomp_size),
                    Some(fname_len),
                    Some(extra_len),
                    Some(fcomment_len),
                    Some(local_off),
                ) = (
                    read_u16_le(data, cur + 10),
                    read_u32_le(data, cur + 20).map(|v| v as usize),
                    read_u32_le(data, cur + 24).map(|v| v as usize),
                    read_u16_le(data, cur + 28).map(|v| v as usize),
                    read_u16_le(data, cur + 30).map(|v| v as usize),
                    read_u16_le(data, cur + 32).map(|v| v as usize),
                    read_u32_le(data, cur + 42).map(|v| v as usize),
                )
                else {
                    break;
                };

                let name_start = cur + 46;
                let Some(name_end) = name_start.checked_add(fname_len) else {
                    break;
                };
                if name_end > eocd_pos {
                    break;
                }
                let entry_bytes = &data[name_start..name_end];
                let Some(next_cur) = name_end
                    .checked_add(extra_len)
                    .and_then(|v| v.checked_add(fcomment_len))
                else {
                    break;
                };
                cur = next_cur;

                let Ok(entry_str) = std::str::from_utf8(entry_bytes) else {
                    continue;
                };
                if !include(entry_str) {
                    continue;
                }
                if uncomp_size > MAX_SOUND_BYTES || comp_size > MAX_SOUND_BYTES {
                    continue;
                }

                let Some(lfh) = zip_start.checked_add(local_off) else {
                    continue;
                };
                if lfh.checked_add(30).is_none_or(|end| end > data.len())
                    || data.get(lfh..lfh + 4) != Some(b"PK\x03\x04")
                {
                    continue;
                }
                let (Some(l_fname_len), Some(l_extra_len)) = (
                    read_u16_le(data, lfh + 26).map(|v| v as usize),
                    read_u16_le(data, lfh + 28).map(|v| v as usize),
                ) else {
                    continue;
                };
                let Some(payload_start) = lfh
                    .checked_add(30)
                    .and_then(|v| v.checked_add(l_fname_len))
                    .and_then(|v| v.checked_add(l_extra_len))
                else {
                    continue;
                };
                let Some(payload_end) = payload_start.checked_add(comp_size) else {
                    continue;
                };
                let Some(payload) = data.get(payload_start..payload_end) else {
                    continue;
                };

                let out = match method {
                    0 => payload.to_vec(),
                    8 => match miniz_oxide::inflate::decompress_to_vec_with_limit(
                        payload,
                        MAX_SOUND_BYTES,
                    ) {
                        Ok(v) => v,
                        Err(_) => continue,
                    },
                    _ => continue,
                };
                if out.len() <= MAX_SOUND_BYTES {
                    results.push((entry_str.to_string(), out));
                }
            }
            if !results.is_empty() {
                return results;
            }
        }
    }
    Vec::new()
}

/// Extracts `entry_name` from a standard ZIP archive embedded at an arbitrary
/// offset inside `data` (for example, `language_server`'s embedded UI bundle).
/// Supports compression methods 0 (stored) and 8 (deflate).
pub fn extract_embedded_zip_entry(data: &[u8], entry_name: &str) -> Option<Vec<u8>> {
    extract_embedded_zip_entries(data, entry_name, |name| name == entry_name)
        .into_iter()
        .next()
        .map(|(_, bytes)| bytes)
}

fn write_cache_atomic(dest: &Path, bytes: &[u8]) -> Option<PathBuf> {
    let parent = dest.parent()?;
    fs::create_dir_all(parent).ok()?;
    let seq = TMP_WRITE_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = dest.with_extension(format!("mp3.tmp.{}_{}", std::process::id(), seq));
    fs::write(&tmp, bytes).ok()?;
    if fs::rename(&tmp, dest).is_err() {
        let _ = fs::remove_file(&tmp);
        fs::write(dest, bytes).ok()?;
    }
    Some(dest.to_path_buf())
}

fn fetch_sound_from_http(
    base_url: &str,
    filename: &str,
    rt_handle: &tokio::runtime::Handle,
) -> Option<Vec<u8>> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return None;
    }
    let url = format!("{trimmed}/{filename}");
    rt_handle.block_on(async move {
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(true)
            .timeout(Duration::from_secs(2))
            .build()
            .ok()?;
        let resp = client.get(&url).send().await.ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let bytes = resp.bytes().await.ok()?;
        if bytes.len() <= MAX_SOUND_BYTES && is_valid_mp3_bytes(&bytes) {
            Some(bytes.to_vec())
        } else {
            None
        }
    })
}

/// Result of attempting to play a notification sound or voice preview.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SoundPlaybackOutcome {
    /// Sound file was resolved and playback succeeded (or voice preview was scheduled).
    Played,
    /// Intentionally suppressed (0% volume or notification cooldown window).
    Suppressed,
    /// Playback failed (unknown kind, missing/invalid file, or no audio player succeeded).
    Failed,
}

fn is_valid_cached_mp3_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() || meta.len() < MIN_VALID_SOUND_BYTES as u64 {
        return false;
    }
    fs::read(path).is_ok_and(|bytes| is_valid_mp3_bytes(&bytes))
}

/// Resolves a local cached path for the requested Antigravity notification MP3,
/// extracting it from `binary_path` or fetching from `base_url` on cache miss.
pub fn resolve_sound_file(
    kind: &str,
    data_dir: &Path,
    base_url: Option<&str>,
    binary_path: Option<&Path>,
    rt_handle: Option<&tokio::runtime::Handle>,
) -> Option<PathBuf> {
    let filename = sound_filename_for_kind(kind)?;
    let cached = cache_path_for(data_dir, &filename);
    if is_valid_cached_mp3_file(&cached) {
        return Some(cached);
    }

    if let Some(bin) = binary_path {
        if bin.is_file() {
            if let Ok(data) = fs::read(bin) {
                if is_voice_preview_kind(kind) {
                    // Cache every official voice preview sample from the embedded ZIP
                    // in a single pass so subsequent previews avoid re-reading the binary.
                    let entries =
                        extract_embedded_zip_entries(&data, &filename, is_official_voice_filename);
                    let mut requested_path = None;
                    for (entry_name, bytes) in entries {
                        if bytes.len() < MIN_VALID_SOUND_BYTES || !is_valid_mp3_bytes(&bytes) {
                            continue;
                        }
                        let dest = cache_path_for(data_dir, &entry_name);
                        let written = if is_valid_cached_mp3_file(&dest) {
                            Some(dest)
                        } else {
                            write_cache_atomic(&dest, &bytes)
                        };
                        if entry_name == filename {
                            requested_path = written;
                        }
                    }
                    if requested_path.is_some() {
                        return requested_path;
                    }
                } else if let Some(bytes) = extract_embedded_zip_entry(&data, &filename) {
                    if bytes.len() >= MIN_VALID_SOUND_BYTES && is_valid_mp3_bytes(&bytes) {
                        return write_cache_atomic(&cached, &bytes);
                    }
                }
            }
        }
    }

    if let (Some(url), Some(handle)) = (base_url, rt_handle) {
        if let Some(bytes) = fetch_sound_from_http(url, &filename, handle) {
            if bytes.len() >= MIN_VALID_SOUND_BYTES && is_valid_mp3_bytes(&bytes) {
                return write_cache_atomic(&cached, &bytes);
            }
        }
    }

    None
}

#[cfg(target_os = "windows")]
mod win_mci {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;

    #[link(name = "winmm")]
    extern "system" {
        fn mciSendStringW(
            lpsz_command: *const u16,
            lpsz_return_string: *mut u16,
            cch_return: u32,
            hwnd_callback: *mut std::ffi::c_void,
        ) -> u32;
    }

    pub fn send(cmd: &str) -> u32 {
        let wide: Vec<u16> = OsStr::new(cmd).encode_wide().chain(Some(0)).collect();
        unsafe { mciSendStringW(wide.as_ptr(), std::ptr::null_mut(), 0, std::ptr::null_mut()) }
    }

    pub fn query(cmd: &str) -> (u32, String) {
        let wide: Vec<u16> = OsStr::new(cmd).encode_wide().chain(Some(0)).collect();
        let mut buf = [0u16; 64];
        let rc = unsafe {
            mciSendStringW(
                wide.as_ptr(),
                buf.as_mut_ptr(),
                buf.len() as u32,
                std::ptr::null_mut(),
            )
        };
        let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        (rc, String::from_utf16_lossy(&buf[..end]))
    }
}

#[cfg(target_os = "windows")]
fn play_sound_file_blocking(path: &Path, volume: f64) -> bool {
    if volume <= 0.0 || !volume.is_finite() {
        return false;
    }
    let normalized = path.to_string_lossy().replace('/', "\\");
    if normalized.contains('"') {
        return false;
    }
    let seq = MCI_ALIAS_SEQ.fetch_add(1, Ordering::Relaxed);
    let alias = format!("agy_snd_{seq}");
    let vol = (volume.clamp(0.0, 1.0) * 1000.0).round() as u32;

    if win_mci::send(&format!(
        "open \"{normalized}\" type mpegvideo alias {alias}"
    )) != 0
    {
        return false;
    }
    let _ = win_mci::send(&format!("setaudio {alias} volume to {vol}"));
    let ok = win_mci::send(&format!("play {alias} wait")) == 0;
    let _ = win_mci::send(&format!("close {alias}"));
    ok
}

#[cfg(target_os = "windows")]
fn play_voice_preview_cancellable(
    path: &Path,
    volume: f64,
    mut wait_cancelled: impl FnMut(Duration) -> bool,
) {
    let normalized = path.to_string_lossy().replace('/', "\\");
    if normalized.contains('"') {
        return;
    }
    let seq = MCI_ALIAS_SEQ.fetch_add(1, Ordering::Relaxed);
    let alias = format!("agy_vp_{seq}");
    let vol = (volume.clamp(0.0, 1.0) * 1000.0).round() as u32;

    if win_mci::send(&format!(
        "open \"{normalized}\" type mpegvideo alias {alias}"
    )) != 0
    {
        return;
    }
    let _ = win_mci::send(&format!("setaudio {alias} volume to {vol}"));
    if win_mci::send(&format!("play {alias}")) == 0 {
        let started = Instant::now();
        while !wait_cancelled(VOICE_PREVIEW_POLL_INTERVAL) {
            if started.elapsed() >= MAX_VOICE_PREVIEW_DURATION {
                break;
            }
            let (rc, mode) = win_mci::query(&format!("status {alias} mode"));
            if rc != 0 || !mode.trim().eq_ignore_ascii_case("playing") {
                break;
            }
        }
        let _ = win_mci::send(&format!("stop {alias}"));
    }
    let _ = win_mci::send(&format!("close {alias}"));
}

#[cfg(target_os = "macos")]
fn play_sound_file_blocking(path: &Path, volume: f64) -> bool {
    if volume <= 0.0 || !volume.is_finite() {
        return false;
    }
    let vol = format!("{:.2}", volume.clamp(0.0, 1.0));
    std::process::Command::new("afplay")
        .args(["-v", &vol])
        .arg(path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

#[cfg(target_os = "macos")]
fn play_voice_preview_cancellable(
    path: &Path,
    volume: f64,
    mut wait_cancelled: impl FnMut(Duration) -> bool,
) {
    let vol = format!("{:.2}", volume.clamp(0.0, 1.0));
    let Ok(mut child) = std::process::Command::new("afplay")
        .args(["-v", &vol])
        .arg(path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
    else {
        return;
    };
    let started = Instant::now();
    loop {
        if child.try_wait().ok().flatten().is_some() {
            break;
        }
        if started.elapsed() >= MAX_VOICE_PREVIEW_DURATION
            || wait_cancelled(VOICE_PREVIEW_POLL_INTERVAL)
        {
            let _ = child.kill();
            let _ = child.wait();
            break;
        }
    }
}

/// Builds Linux audio player invocations with the requested volume (`0.0..=1.0`)
/// translated into each player's native volume flag.
#[cfg(any(target_os = "linux", test))]
fn linux_player_invocations(volume: f64) -> Vec<(&'static str, Vec<String>)> {
    if volume <= 0.0 || !volume.is_finite() {
        return Vec::new();
    }
    let v = volume.clamp(0.0, 1.0);
    let pw_vol = format!("{v:.3}");
    let pa_vol = ((v * 65536.0).round() as u32).clamp(1, 65536);
    let mpg_vol = ((v * 32768.0).round() as u32).clamp(1, 32768);
    let ff_vol = ((v * 100.0).round() as u32).clamp(1, 100);
    vec![
        ("pw-play", vec!["--volume".to_string(), pw_vol.clone()]),
        ("paplay", vec![format!("--volume={pa_vol}")]),
        (
            "mpg123",
            vec!["-q".to_string(), "-f".to_string(), mpg_vol.to_string()],
        ),
        (
            "ffplay",
            vec![
                "-nodisp".to_string(),
                "-autoexit".to_string(),
                "-loglevel".to_string(),
                "quiet".to_string(),
                "-volume".to_string(),
                ff_vol.to_string(),
            ],
        ),
        (
            "gst-play-1.0",
            vec!["--quiet".to_string(), format!("--volume={pw_vol}")],
        ),
    ]
}

#[cfg(any(target_os = "linux", test))]
fn run_player_candidates_blocking(
    path: &Path,
    candidates: &[(&str, Vec<String>)],
) -> bool {
    for (bin, args) in candidates {
        let ok = std::process::Command::new(bin)
            .args(args)
            .arg(path)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if ok {
            return true;
        }
    }
    false
}

#[cfg(target_os = "linux")]
fn play_sound_file_blocking(path: &Path, volume: f64) -> bool {
    let candidates = linux_player_invocations(volume);
    if candidates.is_empty() {
        return false;
    }
    run_player_candidates_blocking(path, &candidates)
}

#[cfg(target_os = "linux")]
fn play_voice_preview_cancellable(
    path: &Path,
    volume: f64,
    mut wait_cancelled: impl FnMut(Duration) -> bool,
) {
    let candidates = linux_player_invocations(volume);
    if candidates.is_empty() {
        return;
    }
    for (bin, args) in &candidates {
        let Ok(mut child) = std::process::Command::new(bin)
            .args(args)
            .arg(path)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        else {
            continue;
        };
        let started = Instant::now();
        let succeeded = loop {
            if let Ok(Some(status)) = child.try_wait() {
                break status.success();
            }
            if started.elapsed() >= MAX_VOICE_PREVIEW_DURATION
                || wait_cancelled(VOICE_PREVIEW_POLL_INTERVAL)
            {
                let _ = child.kill();
                let _ = child.wait();
                return;
            }
        };
        if succeeded {
            break;
        }
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
fn play_sound_file_blocking(_path: &Path, _volume: f64) -> bool {
    false
}

#[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
fn play_voice_preview_cancellable(
    _path: &Path,
    _volume: f64,
    _wait_cancelled: impl FnMut(Duration) -> bool,
) {
}

struct VoicePreviewRequest {
    kind: String,
    volume: f64,
    data_dir: PathBuf,
    base_url: Option<String>,
    binary_path: Option<PathBuf>,
    rt_handle: tokio::runtime::Handle,
    generation: u64,
}

struct VoicePreviewQueue {
    generation: u64,
    pending: Option<VoicePreviewRequest>,
}

struct VoicePreviewSlot {
    queue: Mutex<VoicePreviewQueue>,
    wake: Condvar,
}

impl VoicePreviewSlot {
    fn new() -> Self {
        Self {
            queue: Mutex::new(VoicePreviewQueue {
                generation: 0,
                pending: None,
            }),
            wake: Condvar::new(),
        }
    }

    fn enqueue(&self, req_builder: impl FnOnce(u64) -> VoicePreviewRequest) -> u64 {
        let mut guard = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        guard.generation = guard.generation.wrapping_add(1).max(1);
        let gen = guard.generation;
        guard.pending = Some(req_builder(gen));
        self.wake.notify_one();
        gen
    }

    fn take_next(&self) -> VoicePreviewRequest {
        let mut guard = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if let Some(req) = guard.pending.take() {
                return req;
            }
            guard = self.wake.wait(guard).unwrap_or_else(|e| e.into_inner());
        }
    }

    fn is_current(&self, generation: u64) -> bool {
        let guard = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        guard.generation == generation
    }

    fn wait_cancelled_or_timeout(&self, generation: u64, timeout: Duration) -> bool {
        let guard = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        if guard.generation != generation {
            return true;
        }
        let (guard, _) = self
            .wake
            .wait_timeout_while(guard, timeout, |q| q.generation == generation)
            .unwrap_or_else(|e| e.into_inner());
        guard.generation != generation
    }
}

static VOICE_PREVIEW_SLOT: OnceLock<Arc<VoicePreviewSlot>> = OnceLock::new();

fn voice_preview_slot() -> &'static Arc<VoicePreviewSlot> {
    VOICE_PREVIEW_SLOT.get_or_init(|| {
        let slot = Arc::new(VoicePreviewSlot::new());
        let worker_slot = Arc::clone(&slot);
        let _ = std::thread::Builder::new()
            .name("agy-voice-preview".to_string())
            .spawn(move || loop {
                let req = worker_slot.take_next();
                if !worker_slot.is_current(req.generation) {
                    continue;
                }
                let Some(path) = resolve_sound_file(
                    &req.kind,
                    &req.data_dir,
                    req.base_url.as_deref(),
                    req.binary_path.as_deref(),
                    Some(&req.rt_handle),
                ) else {
                    continue;
                };
                if !worker_slot.is_current(req.generation) {
                    continue;
                }
                play_voice_preview_cancellable(&path, req.volume, |dur| {
                    worker_slot.wait_cancelled_or_timeout(req.generation, dur)
                });
            });
        slot
    })
}

struct SoundResolveContext<'a> {
    data_dir: &'a Path,
    base_url: Option<&'a str>,
    binary_path: Option<&'a Path>,
    rt_handle: Option<&'a tokio::runtime::Handle>,
}

/// Core notification playback helper that distinguishes suppression (0% volume
/// or cooldown) from real failures (missing file or failed player).
fn play_notification_sound_with<FCooldown, FPlay>(
    kind: &str,
    volume: f64,
    ctx: SoundResolveContext<'_>,
    try_cooldown: FCooldown,
    play_blocking: FPlay,
) -> SoundPlaybackOutcome
where
    FCooldown: FnOnce() -> bool,
    FPlay: FnOnce(&Path, f64) -> bool,
{
    if sound_filename_for_kind(kind).is_none() || !volume.is_finite() {
        return SoundPlaybackOutcome::Failed;
    }
    if volume <= 0.0 {
        return SoundPlaybackOutcome::Suppressed;
    }
    if !try_cooldown() {
        return SoundPlaybackOutcome::Suppressed;
    }
    let Some(path) = resolve_sound_file(
        kind,
        ctx.data_dir,
        ctx.base_url,
        ctx.binary_path,
        ctx.rt_handle,
    ) else {
        return SoundPlaybackOutcome::Failed;
    };
    if play_blocking(&path, volume) {
        SoundPlaybackOutcome::Played
    } else {
        SoundPlaybackOutcome::Failed
    }
}

/// Plays an Antigravity notification sound (reporting actual resolution and
/// playback outcome so the caller can distinguish cooldown suppression from
/// playback failure) or schedules a cancellable single-slot voice preview.
pub fn play_notification_sound(
    kind: String,
    volume: f64,
    data_dir: PathBuf,
    base_url: Option<String>,
    binary_path: Option<PathBuf>,
    rt_handle: tokio::runtime::Handle,
) -> SoundPlaybackOutcome {
    if sound_filename_for_kind(&kind).is_none() || !volume.is_finite() {
        return SoundPlaybackOutcome::Failed;
    }
    if volume <= 0.0 {
        return SoundPlaybackOutcome::Suppressed;
    }
    if is_voice_preview_kind(&kind) {
        voice_preview_slot().enqueue(|generation| VoicePreviewRequest {
            kind,
            volume,
            data_dir,
            base_url,
            binary_path,
            rt_handle,
            generation,
        });
        return SoundPlaybackOutcome::Played;
    }
    play_notification_sound_with(
        &kind,
        volume,
        SoundResolveContext {
            data_dir: &data_dir,
            base_url: base_url.as_deref(),
            binary_path: binary_path.as_deref(),
            rt_handle: Some(&rt_handle),
        },
        try_acquire_cooldown,
        play_sound_file_blocking,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_synthetic_zip(entries: &[(&str, &[u8], u16)]) -> Vec<u8> {
        let mut buf = Vec::new();
        let mut cd = Vec::new();
        for (name, content, method) in entries {
            let compressed = match *method {
                0 => content.to_vec(),
                8 => miniz_oxide::deflate::compress_to_vec(content, 6),
                _ => panic!("unsupported method"),
            };
            let local_off = buf.len() as u32;
            let name_bytes = name.as_bytes();
            let comp_len = compressed.len() as u32;
            let uncomp_len = content.len() as u32;

            // Local file header
            buf.extend_from_slice(b"PK\x03\x04");
            buf.extend_from_slice(&20u16.to_le_bytes()); // version
            buf.extend_from_slice(&0u16.to_le_bytes()); // flags
            buf.extend_from_slice(&method.to_le_bytes());
            buf.extend_from_slice(&0u16.to_le_bytes()); // mod time
            buf.extend_from_slice(&0u16.to_le_bytes()); // mod date
            buf.extend_from_slice(&0u32.to_le_bytes()); // crc
            buf.extend_from_slice(&comp_len.to_le_bytes());
            buf.extend_from_slice(&uncomp_len.to_le_bytes());
            buf.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
            buf.extend_from_slice(&0u16.to_le_bytes()); // extra len
            buf.extend_from_slice(name_bytes);
            buf.extend_from_slice(&compressed);

            // Central directory header
            cd.extend_from_slice(b"PK\x01\x02");
            cd.extend_from_slice(&20u16.to_le_bytes()); // ver made by
            cd.extend_from_slice(&20u16.to_le_bytes()); // ver needed
            cd.extend_from_slice(&0u16.to_le_bytes()); // flags
            cd.extend_from_slice(&method.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes()); // mod time
            cd.extend_from_slice(&0u16.to_le_bytes()); // mod date
            cd.extend_from_slice(&0u32.to_le_bytes()); // crc
            cd.extend_from_slice(&comp_len.to_le_bytes());
            cd.extend_from_slice(&uncomp_len.to_le_bytes());
            cd.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes()); // extra len
            cd.extend_from_slice(&0u16.to_le_bytes()); // comment len
            cd.extend_from_slice(&0u16.to_le_bytes()); // disk
            cd.extend_from_slice(&0u16.to_le_bytes()); // int attrs
            cd.extend_from_slice(&0u32.to_le_bytes()); // ext attrs
            cd.extend_from_slice(&local_off.to_le_bytes());
            cd.extend_from_slice(name_bytes);
        }
        let cd_offset = buf.len() as u32;
        let cd_size = cd.len() as u32;
        buf.extend_from_slice(&cd);
        // EOCD
        buf.extend_from_slice(b"PK\x05\x06");
        buf.extend_from_slice(&0u16.to_le_bytes()); // disk
        buf.extend_from_slice(&0u16.to_le_bytes()); // cd disk
        buf.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        buf.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        buf.extend_from_slice(&cd_size.to_le_bytes());
        buf.extend_from_slice(&cd_offset.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes()); // comment len
        buf
    }

    #[test]
    fn extracts_stored_and_deflated_mp3_from_embedded_zip() {
        let mut fake_mp3_stored = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        fake_mp3_stored.resize(2048, 0x55);
        let mut fake_mp3_deflated = b"ID3\x02\x00\x00\x00\x00\x00\x00".to_vec();
        fake_mp3_deflated.resize(4096, 0xAA);

        let zip = build_synthetic_zip(&[
            ("other.txt", b"hello", 0),
            ("antigravityCascadeDone.mp3", &fake_mp3_stored, 0),
            ("antigravityActionRequired.mp3", &fake_mp3_deflated, 8),
        ]);
        let mut binary = vec![0x90u8; 512];
        binary.extend_from_slice(&zip);
        binary.extend_from_slice(&[0xCCu8; 256]);

        assert_eq!(
            extract_embedded_zip_entry(&binary, "antigravityCascadeDone.mp3").as_deref(),
            Some(fake_mp3_stored.as_slice())
        );
        assert_eq!(
            extract_embedded_zip_entry(&binary, "antigravityActionRequired.mp3").as_deref(),
            Some(fake_mp3_deflated.as_slice())
        );
        assert!(extract_embedded_zip_entry(&binary, "missing.mp3").is_none());
    }

    #[test]
    fn rejects_invalid_or_corrupt_mp3_and_caches_extracted_file() {
        let tmp = tempfile::tempdir().unwrap();
        let mut mp3 = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3.resize(1500, 0x42);
        let zip = build_synthetic_zip(&[("antigravityCascadeDone.mp3", &mp3, 8)]);
        let fake_bin = tmp.path().join("language_server.exe");
        fs::write(&fake_bin, &zip).unwrap();

        let resolved =
            resolve_sound_file("cascadeDone", tmp.path(), None, Some(&fake_bin), None)
                .expect("should extract and cache");
        assert_eq!(fs::read(&resolved).unwrap(), mp3);
        // Second call hits cache even without binary_path.
        assert_eq!(
            resolve_sound_file("cascadeDone", tmp.path(), None, None, None),
            Some(resolved)
        );
        assert!(resolve_sound_file("unknownKind", tmp.path(), None, Some(&fake_bin), None).is_none());
        assert!(!is_valid_mp3_bytes(b"NOT_MP3"));
        assert!(is_valid_mp3_bytes(&[0xFF, 0xFB, 0x90, 0x64]));
    }

    #[test]
    fn resolves_official_voice_preset_preview_and_rejects_invalid_names() {
        let tmp = tempfile::tempdir().unwrap();
        let mut mp3 = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3.resize(1600, 0x33);
        let zip = build_synthetic_zip(&[("voices/arlo_2.mp3", &mp3, 8)]);
        let fake_bin = tmp.path().join("language_server.exe");
        fs::write(&fake_bin, &zip).unwrap();

        let resolved =
            resolve_sound_file("voice:Arlo:2", tmp.path(), None, Some(&fake_bin), None)
                .expect("should extract and cache voice preview");
        assert!(resolved.ends_with(Path::new("voices").join("arlo_2.mp3")));
        assert_eq!(fs::read(&resolved).unwrap(), mp3);

        // Reject traversal, out-of-range sample index, and unknown voices.
        assert!(sound_filename_for_kind("voice:../evil:1").is_none());
        assert!(sound_filename_for_kind("voice:arlo:0").is_none());
        assert!(sound_filename_for_kind("voice:arlo:4").is_none());
        assert!(sound_filename_for_kind("voice:unknown:1").is_none());
    }

    #[test]
    fn voice_preview_extraction_caches_sibling_presets_in_one_pass() {
        let tmp = tempfile::tempdir().unwrap();
        let mut mp3_a = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3_a.resize(1600, 0x31);
        let mut mp3_b = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3_b.resize(1700, 0x32);
        let zip = build_synthetic_zip(&[
            ("voices/fola_1.mp3", &mp3_a, 8),
            ("voices/olin_2.mp3", &mp3_b, 8),
            ("voices/invalid.mp3", b"NOT_MP3", 0),
        ]);
        let fake_bin = tmp.path().join("language_server.exe");
        fs::write(&fake_bin, &zip).unwrap();

        let first = resolve_sound_file("voice:Fola:1", tmp.path(), None, Some(&fake_bin), None)
            .expect("should extract requested sample");
        assert_eq!(fs::read(&first).unwrap(), mp3_a);

        // Sibling voice sample must already be cached without needing binary_path.
        let sibling = resolve_sound_file("voice:Olin:2", tmp.path(), None, None, None)
            .expect("sibling voice sample should be pre-cached");
        assert_eq!(fs::read(&sibling).unwrap(), mp3_b);
    }

    #[test]
    fn voice_preview_slot_supersedes_pending_and_wakes_active_wait() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let slot = Arc::new(VoicePreviewSlot::new());
        let g1 = slot.enqueue(|generation| VoicePreviewRequest {
            kind: "voice:fola:1".to_string(),
            volume: 0.9,
            data_dir: PathBuf::new(),
            base_url: None,
            binary_path: None,
            rt_handle: rt.handle().clone(),
            generation,
        });
        assert!(slot.is_current(g1));

        // Enqueueing a newer preview immediately supersedes g1 and replaces pending.
        let g2 = slot.enqueue(|generation| VoicePreviewRequest {
            kind: "voice:olin:1".to_string(),
            volume: 0.9,
            data_dir: PathBuf::new(),
            base_url: None,
            binary_path: None,
            rt_handle: rt.handle().clone(),
            generation,
        });
        assert!(!slot.is_current(g1));
        assert!(slot.is_current(g2));
        let taken = slot.take_next();
        assert_eq!(taken.kind, "voice:olin:1");
        assert_eq!(taken.generation, g2);

        // Active wait for g2 wakes immediately once g3 arrives.
        let slot_for_wait = Arc::clone(&slot);
        let waiter = std::thread::spawn(move || {
            slot_for_wait.wait_cancelled_or_timeout(g2, Duration::from_secs(5))
        });
        std::thread::sleep(Duration::from_millis(20));
        let _g3 = slot.enqueue(|generation| VoicePreviewRequest {
            kind: "voice:arlo:1".to_string(),
            volume: 0.9,
            data_dir: PathBuf::new(),
            base_url: None,
            binary_path: None,
            rt_handle: rt.handle().clone(),
            generation,
        });
        assert!(waiter.join().unwrap());
    }

    #[test]
    fn corrupted_zero_byte_voice_preview_and_sibling_are_atomically_repaired() {
        let tmp = tempfile::tempdir().unwrap();
        let mut mp3_a = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3_a.resize(1600, 0x31);
        let mut mp3_b = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3_b.resize(1700, 0x32);
        let zip = build_synthetic_zip(&[
            ("voices/fola_1.mp3", &mp3_a, 8),
            ("voices/olin_2.mp3", &mp3_b, 8),
        ]);
        let fake_bin = tmp.path().join("language_server.exe");
        fs::write(&fake_bin, &zip).unwrap();

        // Seed corrupted zero-filled files larger than MIN_VALID_SOUND_BYTES.
        let corrupt_fola = cache_path_for(tmp.path(), "voices/fola_1.mp3");
        let corrupt_olin = cache_path_for(tmp.path(), "voices/olin_2.mp3");
        fs::create_dir_all(corrupt_fola.parent().unwrap()).unwrap();
        fs::write(&corrupt_fola, vec![0u8; 1600]).unwrap();
        fs::write(&corrupt_olin, vec![0u8; 1600]).unwrap();

        let repaired_fola =
            resolve_sound_file("voice:Fola:1", tmp.path(), None, Some(&fake_bin), None)
                .expect("should repair corrupted requested voice preview");
        assert_eq!(repaired_fola, corrupt_fola);
        assert_eq!(fs::read(&corrupt_fola).unwrap(), mp3_a);
        // Sibling corrupted file must also have been atomically replaced in the same pass.
        assert_eq!(fs::read(&corrupt_olin).unwrap(), mp3_b);
    }

    #[test]
    fn distinguishes_suppression_from_missing_file_and_missing_player() {
        let tmp = tempfile::tempdir().unwrap();
        let mut mp3 = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
        mp3.resize(1500, 0x42);
        let zip = build_synthetic_zip(&[("antigravityCascadeDone.mp3", &mp3, 8)]);
        let fake_bin = tmp.path().join("language_server.exe");
        fs::write(&fake_bin, &zip).unwrap();

        let ctx_ok = SoundResolveContext {
            data_dir: tmp.path(),
            base_url: None,
            binary_path: Some(&fake_bin),
            rt_handle: None,
        };

        // 0% volume is suppressed without invoking any player.
        let mut player_calls = 0usize;
        let out_zero = play_notification_sound_with(
            "cascadeDone",
            0.0,
            SoundResolveContext {
                data_dir: ctx_ok.data_dir,
                base_url: ctx_ok.base_url,
                binary_path: ctx_ok.binary_path,
                rt_handle: ctx_ok.rt_handle,
            },
            || true,
            |_, _| {
                player_calls += 1;
                true
            },
        );
        assert_eq!(out_zero, SoundPlaybackOutcome::Suppressed);
        assert_eq!(player_calls, 0);

        // First event plays; second event within cooldown is suppressed (not Failed).
        let mut cooldown_used = false;
        let mut next_cooldown = || {
            if cooldown_used {
                false
            } else {
                cooldown_used = true;
                true
            }
        };
        let first = play_notification_sound_with(
            "cascadeDone",
            0.25,
            SoundResolveContext {
                data_dir: ctx_ok.data_dir,
                base_url: ctx_ok.base_url,
                binary_path: ctx_ok.binary_path,
                rt_handle: ctx_ok.rt_handle,
            },
            &mut next_cooldown,
            |_, vol| {
                player_calls += 1;
                (vol - 0.25).abs() < 1e-6
            },
        );
        assert_eq!(first, SoundPlaybackOutcome::Played);
        assert_eq!(player_calls, 1);

        let second = play_notification_sound_with(
            "cascadeDone",
            0.25,
            SoundResolveContext {
                data_dir: ctx_ok.data_dir,
                base_url: ctx_ok.base_url,
                binary_path: ctx_ok.binary_path,
                rt_handle: ctx_ok.rt_handle,
            },
            &mut next_cooldown,
            |_, _| {
                player_calls += 1;
                true
            },
        );
        assert_eq!(second, SoundPlaybackOutcome::Suppressed);
        assert_eq!(player_calls, 1);

        // Missing file -> Failed.
        let empty_dir = tempfile::tempdir().unwrap();
        let missing_file = play_notification_sound_with(
            "cascadeDone",
            1.0,
            SoundResolveContext {
                data_dir: empty_dir.path(),
                base_url: None,
                binary_path: None,
                rt_handle: None,
            },
            || true,
            |_, _| true,
        );
        assert_eq!(missing_file, SoundPlaybackOutcome::Failed);

        // Missing/failing player -> Failed.
        let missing_player = play_notification_sound_with(
            "cascadeDone",
            1.0,
            ctx_ok,
            || true,
            |path, _| {
                run_player_candidates_blocking(
                    path,
                    &[("definitely_nonexistent_agy_audio_player_xyz", vec![])],
                )
            },
        );
        assert_eq!(missing_player, SoundPlaybackOutcome::Failed);
    }

    #[test]
    fn linux_player_invocations_encode_volume_and_fake_player_receives_args() {
        assert!(linux_player_invocations(0.0).is_empty());

        let inv_25 = linux_player_invocations(0.25);
        assert_eq!(inv_25[0], ("pw-play", vec!["--volume".to_string(), "0.250".to_string()]));
        assert_eq!(inv_25[1], ("paplay", vec!["--volume=16384".to_string()]));
        assert_eq!(inv_25[2], ("mpg123", vec!["-q".to_string(), "-f".to_string(), "8192".to_string()]));
        assert_eq!(
            inv_25[3],
            (
                "ffplay",
                vec![
                    "-nodisp".to_string(),
                    "-autoexit".to_string(),
                    "-loglevel".to_string(),
                    "quiet".to_string(),
                    "-volume".to_string(),
                    "25".to_string(),
                ]
            )
        );
        assert_eq!(
            inv_25[4],
            ("gst-play-1.0", vec!["--quiet".to_string(), "--volume=0.250".to_string()])
        );

        let inv_100 = linux_player_invocations(1.0);
        assert_eq!(inv_100[0], ("pw-play", vec!["--volume".to_string(), "1.000".to_string()]));
        assert_eq!(inv_100[1], ("paplay", vec!["--volume=65536".to_string()]));
        assert_eq!(inv_100[2], ("mpg123", vec!["-q".to_string(), "-f".to_string(), "32768".to_string()]));
        assert_eq!(inv_100[3].1.last().map(String::as_str), Some("100"));
        assert_eq!(inv_100[4].1.last().map(String::as_str), Some("--volume=1.000"));

        // Exercise run_player_candidates_blocking with an actual fake player script.
        let tmp = tempfile::tempdir().unwrap();
        let sample = tmp.path().join("sample.mp3");
        fs::write(&sample, b"ID3\x04\x00").unwrap();
        let log_file = tmp.path().join("player_args.txt");

        #[cfg(unix)]
        let fake_player = {
            use std::os::unix::fs::PermissionsExt;
            let script = tmp.path().join("fake_player.sh");
            fs::write(
                &script,
                format!("#!/bin/sh\necho \"$@\" >> \"{}\"\n", log_file.display()),
            )
            .unwrap();
            let mut perms = fs::metadata(&script).unwrap().permissions();
            perms.set_mode(0o755);
            fs::set_permissions(&script, perms).unwrap();
            script
        };

        #[cfg(windows)]
        let fake_player = {
            let script = tmp.path().join("fake_player.cmd");
            fs::write(
                &script,
                format!("@echo %*>>\"{}\"\r\n", log_file.display()),
            )
            .unwrap();
            script
        };

        let fake_bin = fake_player.to_string_lossy().to_string();
        assert!(run_player_candidates_blocking(
            &sample,
            &[
                ("nonexistent_player_abc", vec![]),
                (&fake_bin, inv_25[0].1.clone()),
            ],
        ));
        assert!(run_player_candidates_blocking(
            &sample,
            &[(&fake_bin, inv_100[0].1.clone())],
        ));

        let recorded = fs::read_to_string(&log_file).unwrap();
        assert!(recorded.contains("--volume 0.250"), "recorded: {recorded}");
        assert!(recorded.contains("--volume 1.000"), "recorded: {recorded}");
    }
}
