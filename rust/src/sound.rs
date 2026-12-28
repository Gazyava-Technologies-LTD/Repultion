use std::borrow::Cow;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const MAX_SOUND_BYTES: usize = 512 * 1024;
const MIN_VALID_SOUND_BYTES: usize = 1024;
const SOUND_COOLDOWN_MS: u64 = 2000;
const MAX_ZIP_SEARCH_AFTER_NAME: usize = 16 * 1024 * 1024;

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

/// Extracts `entry_name` from a standard ZIP archive embedded at an arbitrary
/// offset inside `data` (for example, `language_server`'s embedded UI bundle).
/// Supports compression methods 0 (stored) and 8 (deflate).
pub fn extract_embedded_zip_entry(data: &[u8], entry_name: &str) -> Option<Vec<u8>> {
    let needle = entry_name.as_bytes();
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
            let cd_size = read_u32_le(data, eocd_pos + 12)? as usize;
            let cd_offset = read_u32_le(data, eocd_pos + 16)? as usize;
            let total_entries = read_u16_le(data, eocd_pos + 10)? as usize;
            let comment_len = read_u16_le(data, eocd_pos + 20)? as usize;
            if eocd_pos.saturating_add(22).saturating_add(comment_len) > data.len() {
                continue;
            }
            let cd_start = match eocd_pos.checked_sub(cd_size) {
                Some(v) => v,
                None => continue,
            };
            let zip_start = match cd_start.checked_sub(cd_offset) {
                Some(v) => v,
                None => continue,
            };
            if data.get(zip_start..zip_start.saturating_add(4)) != Some(b"PK\x03\x04") {
                continue;
            }

            let mut cur = cd_start;
            for _ in 0..total_entries {
                if cur.saturating_add(46) > eocd_pos {
                    break;
                }
                if data.get(cur..cur + 4) != Some(b"PK\x01\x02") {
                    break;
                }
                let method = read_u16_le(data, cur + 10)?;
                let comp_size = read_u32_le(data, cur + 20)? as usize;
                let uncomp_size = read_u32_le(data, cur + 24)? as usize;
                let fname_len = read_u16_le(data, cur + 28)? as usize;
                let extra_len = read_u16_le(data, cur + 30)? as usize;
                let fcomment_len = read_u16_le(data, cur + 32)? as usize;
                let local_off = read_u32_le(data, cur + 42)? as usize;

                let name_start = cur + 46;
                let name_end = name_start.checked_add(fname_len)?;
                if name_end > eocd_pos {
                    break;
                }
                let entry_bytes = &data[name_start..name_end];
                cur = name_end
                    .checked_add(extra_len)?
                    .checked_add(fcomment_len)?;

                if entry_bytes != needle {
                    continue;
                }
                if uncomp_size > MAX_SOUND_BYTES || comp_size > MAX_SOUND_BYTES {
                    return None;
                }

                let lfh = zip_start.checked_add(local_off)?;
                if lfh.checked_add(30)? > data.len()
                    || data.get(lfh..lfh.checked_add(4)?) != Some(b"PK\x03\x04")
                {
                    return None;
                }
                let l_fname_len = read_u16_le(data, lfh + 26)? as usize;
                let l_extra_len = read_u16_le(data, lfh + 28)? as usize;
                let payload_start = lfh
                    .checked_add(30)?
                    .checked_add(l_fname_len)?
                    .checked_add(l_extra_len)?;
                let payload_end = payload_start.checked_add(comp_size)?;
                let payload = data.get(payload_start..payload_end)?;

                let out = match method {
                    0 => payload.to_vec(),
                    8 => miniz_oxide::inflate::decompress_to_vec_with_limit(
                        payload,
                        MAX_SOUND_BYTES,
                    )
                    .ok()?,
                    _ => return None,
                };
                if out.len() > MAX_SOUND_BYTES {
                    return None;
                }
                return Some(out);
            }
        }
    }
    None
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
    if let Ok(meta) = fs::metadata(&cached) {
        if meta.is_file() && meta.len() >= MIN_VALID_SOUND_BYTES as u64 {
            if let Ok(head) = fs::read(&cached) {
                if is_valid_mp3_bytes(&head) {
                    return Some(cached);
                }
            }
        }
    }

    if let Some(bin) = binary_path {
        if bin.is_file() {
            if let Ok(data) = fs::read(bin) {
                if let Some(bytes) = extract_embedded_zip_entry(&data, &filename) {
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
fn play_sound_file_blocking(path: &Path, volume: f64) {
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

    fn send_mci(cmd: &str) -> u32 {
        let wide: Vec<u16> = OsStr::new(cmd).encode_wide().chain(Some(0)).collect();
        unsafe { mciSendStringW(wide.as_ptr(), std::ptr::null_mut(), 0, std::ptr::null_mut()) }
    }

    let normalized = path.to_string_lossy().replace('/', "\\");
    if normalized.contains('"') {
        return;
    }
    let seq = MCI_ALIAS_SEQ.fetch_add(1, Ordering::Relaxed);
    let alias = format!("agy_snd_{seq}");
    let vol = (volume.clamp(0.0, 1.0) * 1000.0).round() as u32;

    if send_mci(&format!(
        "open \"{normalized}\" type mpegvideo alias {alias}"
    )) != 0
    {
        return;
    }
    let _ = send_mci(&format!("setaudio {alias} volume to {vol}"));
    let _ = send_mci(&format!("play {alias} wait"));
    let _ = send_mci(&format!("close {alias}"));
}

#[cfg(target_os = "macos")]
fn play_sound_file_blocking(path: &Path, volume: f64) {
    let vol = format!("{:.2}", volume.clamp(0.0, 1.0));
    let _ = std::process::Command::new("afplay")
        .args(["-v", &vol])
        .arg(path)
        .status();
}

#[cfg(target_os = "linux")]
fn play_sound_file_blocking(path: &Path, _volume: f64) {
    let candidates: &[(&str, &[&str])] = &[
        ("pw-play", &[]),
        ("paplay", &[]),
        ("mpg123", &["-q"]),
        ("ffplay", &["-nodisp", "-autoexit", "-loglevel", "quiet"]),
        ("gst-play-1.0", &["--quiet"]),
    ];
    for (bin, args) in candidates {
        let ok = std::process::Command::new(bin)
            .args(*args)
            .arg(path)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if ok {
            break;
        }
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
fn play_sound_file_blocking(_path: &Path, _volume: f64) {}

/// Dispatches non-blocking playback of an Antigravity notification sound.
/// Returns `true` when the request was accepted and scheduled on a worker thread.
pub fn play_notification_sound_async(
    kind: String,
    volume: f64,
    data_dir: PathBuf,
    base_url: Option<String>,
    binary_path: Option<PathBuf>,
    rt_handle: tokio::runtime::Handle,
) -> bool {
    if sound_filename_for_kind(&kind).is_none() {
        return false;
    }
    if volume <= 0.0 || !volume.is_finite() {
        return false;
    }
    if !is_voice_preview_kind(&kind) && !try_acquire_cooldown() {
        return false;
    }
    let spawned = std::thread::Builder::new()
        .name("agy-notify-sound".to_string())
        .spawn(move || {
            if let Some(path) = resolve_sound_file(
                &kind,
                &data_dir,
                base_url.as_deref(),
                binary_path.as_deref(),
                Some(&rt_handle),
            ) {
                play_sound_file_blocking(&path, volume);
            }
        });
    spawned.is_ok()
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
}
