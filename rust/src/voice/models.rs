use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::process::Command;
use tokio::sync::watch;

use crate::error::{CoreError, CoreResult};

use super::{apply_no_window_tokio, is_dir_older_than, run_command_cancellable, CommandOutcome};

pub const SHERPA_RUNTIME_VERSION: &str = "v2.0.4";
pub const DEFAULT_VOICE_MODEL_ID: &str = "giga-am-v4-ru-en";
const READY_MARKER: &str = ".ready";
const STAGING_PREFIX: &str = ".staging-";
const STAGING_DEST_MARKER: &str = "old-dest-rel.txt";
const STALE_STAGING_MAX_AGE: Duration = Duration::from_secs(15 * 60);
const MAX_DOWNLOAD_BYTES: u64 = 1024 * 1024 * 1024; // 1 GiB
const DOWNLOAD_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
const DOWNLOAD_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

#[derive(Debug, Clone, Copy)]
pub struct RuntimeAsset {
    pub version: &'static str,
    pub archive_name: &'static str,
    pub url: &'static str,
    pub expected_size: u64,
    pub sha256: &'static str,
}

#[derive(Debug, Clone, Copy)]
pub struct VoiceModelSpec {
    pub id: &'static str,
    pub display_name: &'static str,
    pub description: &'static str,
    pub kind: &'static str, // "nemo_transducer" | "whisper"
    pub archive_name: &'static str,
    pub url: &'static str,
    pub expected_size: u64,
    pub sha256: &'static str,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedModelFiles {
    pub kind: String,
    pub encoder: PathBuf,
    pub decoder: PathBuf,
    pub joiner: Option<PathBuf>,
    pub tokens: PathBuf,
}

pub const MODEL_CATALOG: &[VoiceModelSpec] = &[
    VoiceModelSpec {
        id: "giga-am-v4-ru-en",
        display_name: "GigaAM v4 (RU + EN)",
        description: "Fast offline Russian and English with punctuation",
        kind: "nemo_transducer",
        archive_name: "sherpa-onnx-nemo-transducer-punct-giga-am-v4-ru-en-2026-11-28.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-transducer-punct-giga-am-v4-ru-en-2026-11-28.tar.bz2",
        expected_size: 166_999_918,
        sha256: "e4221f872c942dd8b552df3c855eb7a7a01ab11893a0aceae7578bef2b5b2b23",
    },
    VoiceModelSpec {
        id: "fast-conformer-multilingual",
        display_name: "FastConformer Multilingual (int8)",
        description: "10 European languages (RU, EN, UK, DE, FR, ES, IT, PL, BE, HR)",
        kind: "nemo_transducer",
        archive_name: "sherpa-onnx-nemo-fast-conformer-transducer-be-de-en-es-fr-hr-it-pl-ru-uk-20k-int8.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-fast-conformer-transducer-be-de-en-es-fr-hr-it-pl-ru-uk-20k-int8.tar.bz2",
        expected_size: 106_546_673,
        sha256: "06072bad277f0f4c29cc866d7c62b0e47936da39afafeae453faa925025ccad6",
    },
    VoiceModelSpec {
        id: "whisper-tiny",
        display_name: "Whisper Tiny (99 languages)",
        description: "Lightweight multilingual Whisper",
        kind: "whisper",
        archive_name: "sherpa-onnx-whisper-tiny.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-tiny.tar.bz2",
        expected_size: 116_204_861,
        sha256: "c46116994e539aa165266d96b325252728429c12535eb9d8b6a2b10f129e66b1",
    },
    VoiceModelSpec {
        id: "whisper-base",
        display_name: "Whisper Base (99 languages)",
        description: "Balanced speed and accuracy",
        kind: "whisper",
        archive_name: "sherpa-onnx-whisper-base.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-base.tar.bz2",
        expected_size: 207_557_382,
        sha256: "911b2083efd7c0dca2ac3b358b75222660dc09fb716d64fbfc417ba6c99ff3de",
    },
    VoiceModelSpec {
        id: "whisper-small",
        display_name: "Whisper Small (99 languages)",
        description: "Higher multilingual accuracy",
        kind: "whisper",
        archive_name: "sherpa-onnx-whisper-small.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-small.tar.bz2",
        expected_size: 639_387_718,
        sha256: "486a46afbb7ba798507190ffe02fea2dd726049af212e774537efac6afb210a6",
    },
    VoiceModelSpec {
        id: "whisper-turbo",
        display_name: "Whisper Large-v3 Turbo (99 languages)",
        description: "Highest local accuracy",
        kind: "whisper",
        archive_name: "sherpa-onnx-whisper-turbo.tar.bz2",
        url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-turbo.tar.bz2",
        expected_size: 563_790_207,
        sha256: "b11acbbcd660b44a8e0df33724feb5aaa709cf65668f2823d59f656312544f22",
    },
];

pub fn current_runtime_asset() -> Option<RuntimeAsset> {
    #[cfg(all(target_os = "windows", target_arch = "x86_64"))]
    {
        Some(RuntimeAsset {
            version: SHERPA_RUNTIME_VERSION,
            archive_name: "sherpa-onnx-v2.0.4-win-x64-shared-MT-Release-no-tts.tar.bz2",
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-win-x64-shared-MT-Release-no-tts.tar.bz2",
            expected_size: 32_427_158,
            sha256: "156c0bc9d11c2e487988af145b1884e52b407930e4fbe5f0ff16fb65c7a639a8",
        })
    }
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    {
        Some(RuntimeAsset {
            version: SHERPA_RUNTIME_VERSION,
            archive_name: "sherpa-onnx-v2.0.4-linux-x64-shared-no-tts.tar.bz2",
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-linux-x64-shared-no-tts.tar.bz2",
            expected_size: 41_877_951,
            sha256: "cfcec5d93bf52bd3d4653fe766a6cf6018ca2986563a4245617b9353c1eb1327",
        })
    }
    #[cfg(target_os = "macos")]
    {
        Some(RuntimeAsset {
            version: SHERPA_RUNTIME_VERSION,
            archive_name: "sherpa-onnx-v2.0.4-osx-universal2-shared-no-tts.tar.bz2",
            url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-universal2-shared-no-tts.tar.bz2",
            expected_size: 63_946_322,
            sha256: "45b7e718e7cc33421b1f19351578b8fbe74badc7672e58eb1f61314254c93a0d",
        })
    }
    #[cfg(not(any(
        all(target_os = "windows", target_arch = "x86_64"),
        all(target_os = "linux", target_arch = "x86_64"),
        target_os = "macos"
    )))]
    {
        None
    }
}

pub fn find_model_spec(model_id: &str) -> Option<&'static VoiceModelSpec> {
    MODEL_CATALOG.iter().find(|m| m.id == model_id)
}

pub fn runtime_dir(voice_root: &Path) -> PathBuf {
    voice_root.join("runtime").join(SHERPA_RUNTIME_VERSION)
}

pub fn model_dir(voice_root: &Path, model_id: &str) -> PathBuf {
    voice_root.join("models").join(model_id)
}

pub fn sherpa_exe_name() -> &'static str {
    #[cfg(target_os = "windows")]
    {
        "sherpa-onnx-offline.exe"
    }
    #[cfg(not(target_os = "windows"))]
    {
        "sherpa-onnx-offline"
    }
}

pub fn list_model_statuses(voice_root: &Path) -> Vec<VoiceModelStatus> {
    MODEL_CATALOG
        .iter()
        .map(|spec| {
            let dir = model_dir(voice_root, spec.id);
            let installed =
                dir.join(READY_MARKER).is_file() && resolve_model_files(&dir, spec.kind).is_some();
            VoiceModelStatus {
                id: spec.id.to_string(),
                display_name: spec.display_name.to_string(),
                description: spec.description.to_string(),
                kind: spec.kind.to_string(),
                size_bytes: spec.expected_size,
                installed,
                is_default: spec.id == DEFAULT_VOICE_MODEL_ID,
            }
        })
        .collect()
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.is_file() && (meta.permissions().mode() & 0o111 != 0)
    }
    #[cfg(not(unix))]
    {
        meta.is_file()
    }
}

fn find_file_bounded(root: &Path, file_name: &str, max_depth: usize) -> Option<PathBuf> {
    if max_depth == 0 {
        return None;
    }
    let entries = fs::read_dir(root).ok()?;
    let mut subdirs = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_file() && entry.file_name().to_string_lossy() == file_name {
            return Some(path);
        }
        if meta.is_dir() {
            subdirs.push(path);
        }
    }
    subdirs.sort();
    for subdir in subdirs {
        if let Some(found) = find_file_bounded(&subdir, file_name, max_depth - 1) {
            return Some(found);
        }
    }
    None
}

fn find_in_path(exe_name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        if dir.as_os_str().is_empty() || !dir.is_absolute() {
            continue;
        }
        let candidate = dir.join(exe_name);
        if is_executable_file(&candidate) {
            return Some(candidate);
        }
    }
    None
}

pub fn discover_sherpa_binary(
    explicit_override: Option<&str>,
    voice_root: &Path,
) -> Option<PathBuf> {
    if let Some(raw) = explicit_override.map(str::trim).filter(|s| !s.is_empty()) {
        let path = PathBuf::from(raw);
        if is_executable_file(&path) {
            return Some(path);
        }
    }

    let managed = runtime_dir(voice_root);
    if managed.join(READY_MARKER).is_file() {
        if let Some(found) = find_file_bounded(&managed, sherpa_exe_name(), 4) {
            if is_executable_file(&found) {
                return Some(found);
            }
        }
    }

    find_in_path(sherpa_exe_name())
}

pub fn sherpa_lib_dirs(bin_path: &Path) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(bin_dir) = bin_path.parent() {
        if let Some(parent) = bin_dir.parent() {
            let lib_dir = parent.join("lib");
            if lib_dir.is_dir() {
                dirs.push(lib_dir);
            }
        }
        if bin_dir.is_dir() {
            dirs.push(bin_dir.to_path_buf());
        }
    }
    dirs
}

fn collect_files_bounded(root: &Path, max_depth: usize, out: &mut Vec<PathBuf>) {
    if max_depth == 0 {
        return;
    }
    let Ok(entries) = fs::read_dir(root) else {
        return;
    };
    let mut subdirs = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_file() {
            out.push(path);
        } else if meta.is_dir() {
            let name = entry.file_name().to_string_lossy().to_lowercase();
            if name != "test_wavs" {
                subdirs.push(path);
            }
        }
    }
    subdirs.sort();
    for subdir in subdirs {
        collect_files_bounded(&subdir, max_depth - 1, out);
    }
}

fn pick_preferred(files: &[PathBuf], int8_suffix: &str, full_suffix: &str) -> Option<PathBuf> {
    let lower_matches = |suffix: &str| {
        files.iter().find(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.to_lowercase().ends_with(suffix))
        })
    };
    lower_matches(int8_suffix)
        .or_else(|| lower_matches(full_suffix))
        .cloned()
}

pub fn resolve_model_files(dir: &Path, kind: &str) -> Option<ResolvedModelFiles> {
    if !dir.is_dir() {
        return None;
    }
    let mut files = Vec::new();
    collect_files_bounded(dir, 3, &mut files);
    files.sort();

    let tokens = files
        .iter()
        .find(|p| {
            p.file_name().and_then(|n| n.to_str()).is_some_and(|n| {
                let lower = n.to_lowercase();
                lower == "tokens.txt" || lower.ends_with("-tokens.txt")
            })
        })?
        .clone();

    let encoder = pick_preferred(&files, "encoder.int8.onnx", "encoder.onnx")?;
    let decoder = pick_preferred(&files, "decoder.int8.onnx", "decoder.onnx")?;
    let joiner = if kind == "nemo_transducer" {
        Some(pick_preferred(&files, "joiner.int8.onnx", "joiner.onnx")?)
    } else {
        None
    };

    Some(ResolvedModelFiles {
        kind: kind.to_string(),
        encoder,
        decoder,
        joiner,
        tokens,
    })
}

pub fn is_model_installed(voice_root: &Path, model_id: &str) -> bool {
    let Some(spec) = find_model_spec(model_id) else {
        return false;
    };
    let dir = model_dir(voice_root, spec.id);
    dir.join(READY_MARKER).is_file() && resolve_model_files(&dir, spec.kind).is_some()
}

pub fn delete_local_model(model_id: &str, voice_root: &Path) -> CoreResult<bool> {
    let Some(spec) = find_model_spec(model_id) else {
        return Err(CoreError::InvalidInput(format!(
            "Unknown voice model id: {model_id}"
        )));
    };
    let dir = model_dir(voice_root, spec.id);
    let meta = match fs::symlink_metadata(&dir) {
        Ok(meta) => meta,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(CoreError::Io(err)),
    };
    if meta.file_type().is_symlink() {
        return Err(CoreError::InvalidInput(
            "Refusing to delete symlinked voice model directory".to_string(),
        ));
    }
    fs::remove_dir_all(&dir)?;
    Ok(true)
}

pub async fn install_local_voice(
    voice_root: &Path,
    model_id: &str,
    explicit_runtime: Option<&str>,
    mut cancel_rx: watch::Receiver<bool>,
    on_progress: impl Fn(f32, String) + Send + Sync,
) -> CoreResult<()> {
    let spec = find_model_spec(model_id)
        .ok_or_else(|| CoreError::InvalidInput(format!("Unknown voice model: {model_id}")))?;
    fs::create_dir_all(voice_root)?;

    let root_for_sweep = voice_root.to_path_buf();
    let _ = tokio::task::spawn_blocking(move || {
        sweep_stale_staging_dirs(&root_for_sweep, STALE_STAGING_MAX_AGE);
    })
    .await;

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput("Cancelled".to_string()));
    }

    let need_runtime = discover_sherpa_binary(explicit_runtime, voice_root).is_none();
    let need_model = !is_model_installed(voice_root, spec.id);

    if !need_runtime && !need_model {
        on_progress(1.0, "Ready".to_string());
        return Ok(());
    }

    let runtime_asset = if need_runtime {
        Some(current_runtime_asset().ok_or_else(|| {
            CoreError::InvalidInput(
                "Prebuilt local speech engine is not available for this platform/architecture."
                    .to_string(),
            )
        })?)
    } else {
        None
    };

    let total_bytes = runtime_asset.map_or(0, |a| a.expected_size)
        + if need_model { spec.expected_size } else { 0 };
    let mut completed_bytes = 0u64;

    if let Some(asset) = runtime_asset {
        let dest = runtime_dir(voice_root);
        let stage_label = format!("Downloading speech engine ({})…", asset.version);
        on_progress(0.0, stage_label.clone());
        let expected_size = asset.expected_size;
        download_and_install_archive(
            voice_root,
            &dest,
            asset.url,
            asset.archive_name,
            asset.sha256,
            expected_size,
            &mut cancel_rx,
            |received, file_total| {
                let denom = total_bytes.max(1) as f32;
                let progress = ((completed_bytes + received) as f32 / denom).clamp(0.0, 0.99);
                let label = if file_total > 0 {
                    format!(
                        "Downloading speech engine… {} / {} MB",
                        received / (1024 * 1024),
                        file_total / (1024 * 1024)
                    )
                } else {
                    stage_label.clone()
                };
                on_progress(progress, label);
            },
            || {
                on_progress(
                    ((completed_bytes + expected_size) as f32 / total_bytes.max(1) as f32)
                        .clamp(0.0, 0.99),
                    "Extracting speech engine…".to_string(),
                );
            },
        )
        .await?;
        let exe = find_file_bounded(&dest, sherpa_exe_name(), 4).ok_or_else(|| {
            CoreError::InvalidInput(
                "Extracted runtime archive does not contain sherpa-onnx-offline".to_string(),
            )
        })?;
        ensure_executable(&exe)?;
        completed_bytes = completed_bytes.saturating_add(expected_size);
    }

    if need_model {
        let dest = model_dir(voice_root, spec.id);
        let stage_label = format!("Downloading {}…", spec.display_name);
        let expected_size = spec.expected_size;
        download_and_install_archive(
            voice_root,
            &dest,
            spec.url,
            spec.archive_name,
            spec.sha256,
            expected_size,
            &mut cancel_rx,
            |received, file_total| {
                let denom = total_bytes.max(1) as f32;
                let progress = ((completed_bytes + received) as f32 / denom).clamp(0.0, 0.99);
                let label = if file_total > 0 {
                    format!(
                        "Downloading {}… {} / {} MB",
                        spec.display_name,
                        received / (1024 * 1024),
                        file_total / (1024 * 1024)
                    )
                } else {
                    stage_label.clone()
                };
                on_progress(progress, label);
            },
            || {
                on_progress(
                    ((completed_bytes + expected_size) as f32 / total_bytes.max(1) as f32)
                        .clamp(0.0, 0.99),
                    format!("Extracting {}…", spec.display_name),
                );
            },
        )
        .await?;
        if resolve_model_files(&dest, spec.kind).is_none() {
            let _ = fs::remove_dir_all(&dest);
            return Err(CoreError::InvalidInput(format!(
                "Downloaded model {} is missing required ONNX files",
                spec.display_name
            )));
        }
    }

    on_progress(1.0, "Voice engine ready".to_string());
    Ok(())
}

struct StagingGuard(PathBuf);
impl Drop for StagingGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn parse_allowed_dest_rel(raw: &str) -> Option<PathBuf> {
    let trimmed = raw.trim();
    let mut parts = trimmed.split('/');
    let category = parts.next()?;
    let name = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    match category {
        "models" => {
            find_model_spec(name)?;
            Some(PathBuf::from("models").join(name))
        }
        "runtime" => {
            if name.is_empty()
                || name == "."
                || name == ".."
                || !name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
            {
                return None;
            }
            Some(PathBuf::from("runtime").join(name))
        }
        _ => None,
    }
}

fn format_dest_rel_marker(voice_root: &Path, dest: &Path) -> Option<String> {
    let rel = dest.strip_prefix(voice_root).ok()?;
    let mut segments = Vec::new();
    for comp in rel.components() {
        match comp {
            Component::Normal(s) => segments.push(s.to_str()?.to_string()),
            _ => return None,
        }
    }
    let formatted = segments.join("/");
    parse_allowed_dest_rel(&formatted)?;
    Some(formatted)
}

fn try_restore_old_dest(voice_root: &Path, staging: &Path, backup: &Path) -> bool {
    let marker_path = staging.join(STAGING_DEST_MARKER);
    if !fs::symlink_metadata(&marker_path)
        .is_ok_and(|m| m.is_file() && !m.file_type().is_symlink())
    {
        return true;
    }
    let Ok(marker) = fs::read_to_string(&marker_path) else {
        return true;
    };
    let Some(rel) = parse_allowed_dest_rel(&marker) else {
        return true;
    };
    let target = voice_root.join(rel);
    match fs::symlink_metadata(&target) {
        Ok(_) => true,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            if let Some(parent) = target.parent() {
                if fs::create_dir_all(parent).is_err() {
                    return false;
                }
                if fs::symlink_metadata(parent).is_ok_and(|m| m.file_type().is_symlink()) {
                    return true;
                }
            }
            fs::rename(backup, &target).is_ok()
        }
        Err(_) => false,
    }
}

/// Removes orphaned `.staging-*` directories older than `max_age`.
/// If a crashed replacement left `old-dest` while its recorded target directory
/// is missing, restores `old-dest` before deleting the staging directory.
pub fn sweep_stale_staging_dirs(voice_root: &Path, max_age: Duration) {
    let Ok(entries) = fs::read_dir(voice_root) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if !name.to_string_lossy().starts_with(STAGING_PREFIX) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.is_dir() {
            continue;
        }
        if !is_dir_older_than(&path, max_age) {
            continue;
        }
        let backup = path.join("old-dest");
        let backup_is_real_dir = fs::symlink_metadata(&backup)
            .is_ok_and(|m| m.is_dir() && !m.file_type().is_symlink());
        let safe_to_remove = if backup_is_real_dir {
            try_restore_old_dest(voice_root, &path, &backup)
        } else {
            true
        };
        if safe_to_remove {
            let _ = fs::remove_dir_all(&path);
        }
    }
}

pub(crate) fn verify_downloaded_archive(
    received: u64,
    content_length: u64,
    expected_size: u64,
    digest: &str,
    expected_sha256: &str,
) -> CoreResult<()> {
    if received == 0 || received != expected_size || (content_length > 0 && received != content_length)
    {
        return Err(CoreError::Transport(format!(
            "Downloaded archive is incomplete (received {received} bytes, expected {expected_size} bytes)"
        )));
    }
    if !digest.eq_ignore_ascii_case(expected_sha256) {
        return Err(CoreError::InvalidInput(
            "Downloaded archive failed SHA-256 verification".to_string(),
        ));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn download_and_install_archive(
    voice_root: &Path,
    dest: &Path,
    url: &str,
    archive_name: &str,
    expected_sha256: &str,
    expected_size: u64,
    cancel_rx: &mut watch::Receiver<bool>,
    on_download_progress: impl Fn(u64, u64) + Send + Sync,
    on_extracting: impl Fn() + Send + Sync,
) -> CoreResult<()> {
    let staging = voice_root.join(format!("{STAGING_PREFIX}{}", uuid::Uuid::new_v4()));
    fs::create_dir_all(&staging)?;
    let _guard = StagingGuard(staging.clone());

    let archive_path = staging.join(archive_name);
    let extract_dir = staging.join("extracted");
    fs::create_dir_all(&extract_dir)?;

    let client = reqwest::Client::builder()
        .connect_timeout(DOWNLOAD_CONNECT_TIMEOUT)
        .user_agent(concat!("Repultion/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| CoreError::Transport(format!("HTTP client error: {e}")))?;

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput("Cancelled".to_string()));
    }
    let response = tokio::select! {
        biased;
        _ = cancel_rx.changed() => return Err(CoreError::InvalidInput("Cancelled".to_string())),
        res = client.get(url).send() => res.map_err(|e| CoreError::Transport(format!("Download failed: {e}")))?,
    };
    if !response.status().is_success() {
        return Err(CoreError::Transport(format!(
            "Download failed with HTTP {}",
            response.status().as_u16()
        )));
    }
    let content_length = response.content_length().unwrap_or(0);
    if content_length > MAX_DOWNLOAD_BYTES {
        return Err(CoreError::InvalidInput(
            "Download archive exceeds maximum allowed size".to_string(),
        ));
    }
    if content_length > 0 && content_length != expected_size {
        return Err(CoreError::Transport(format!(
            "Downloaded archive size mismatch (server reported {content_length} bytes, expected {expected_size} bytes)"
        )));
    }
    let total = if content_length > 0 {
        content_length
    } else {
        expected_size
    };

    let mut file = File::create(&archive_path)?;
    let mut hasher = Sha256::new();
    let mut received = 0u64;
    let mut last_emit = Instant::now();
    let mut stream = response.bytes_stream();

    loop {
        if *cancel_rx.borrow() {
            return Err(CoreError::InvalidInput("Cancelled".to_string()));
        }
        let next = tokio::select! {
            biased;
            _ = cancel_rx.changed() => return Err(CoreError::InvalidInput("Cancelled".to_string())),
            item = tokio::time::timeout(DOWNLOAD_IDLE_TIMEOUT, stream.next()) => {
                item.map_err(|_| CoreError::Transport("Download timed out".to_string()))?
            }
        };
        let Some(chunk_res) = next else {
            break;
        };
        let chunk =
            chunk_res.map_err(|e| CoreError::Transport(format!("Download interrupted: {e}")))?;
        received = received.saturating_add(chunk.len() as u64);
        if received > MAX_DOWNLOAD_BYTES {
            return Err(CoreError::InvalidInput(
                "Download archive exceeds maximum allowed size".to_string(),
            ));
        }
        if received > expected_size {
            return Err(CoreError::Transport(format!(
                "Downloaded archive exceeds expected size ({expected_size} bytes)"
            )));
        }
        hasher.update(&chunk);
        file.write_all(&chunk)?;
        if last_emit.elapsed() >= Duration::from_millis(120) {
            on_download_progress(received, total);
            last_emit = Instant::now();
        }
    }
    file.flush()?;
    drop(file);
    on_download_progress(received, total);

    let digest = hasher.finalize_hex();
    verify_downloaded_archive(received, content_length, expected_size, &digest, expected_sha256)?;

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput("Cancelled".to_string()));
    }

    on_extracting();
    extract_tar_bz2_async(&archive_path, &extract_dir, cancel_rx).await?;

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput("Cancelled".to_string()));
    }

    let extract_validate = extract_dir.clone();
    tokio::task::spawn_blocking(move || validate_extracted_tree(&extract_validate))
        .await
        .map_err(|e| CoreError::Io(io::Error::other(format!("validate task failed: {e}"))))??;

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput("Cancelled".to_string()));
    }

    fs::write(extract_dir.join(READY_MARKER), format!("{digest}\n"))?;

    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    if let Some(marker) = format_dest_rel_marker(voice_root, dest) {
        fs::write(staging.join(STAGING_DEST_MARKER), format!("{marker}\n"))?;
    }
    let backup = staging.join("old-dest");
    match fs::symlink_metadata(dest) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(CoreError::InvalidInput(
                    "Refusing to replace symlinked voice directory".to_string(),
                ));
            }
            fs::rename(dest, &backup)?;
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(CoreError::Io(err)),
    }
    if let Err(err) = fs::rename(&extract_dir, dest) {
        if backup.exists() {
            let _ = fs::rename(&backup, dest);
        }
        return Err(CoreError::Io(err));
    }
    Ok(())
}

fn ensure_executable(path: &Path) -> CoreResult<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut perms = fs::metadata(path)?.permissions();
        perms.set_mode(perms.mode() | 0o755);
        fs::set_permissions(path, perms)?;
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
    Ok(())
}

async fn extract_tar_bz2_async(
    archive: &Path,
    dest: &Path,
    cancel_rx: &mut watch::Receiver<bool>,
) -> CoreResult<()> {
    let mut tar_cmd = Command::new("tar");
    tar_cmd.arg("-xjf").arg(archive).arg("-C").arg(dest);
    apply_no_window_tokio(&mut tar_cmd);

    let tar_error = match run_command_cancellable(tar_cmd, None, cancel_rx).await {
        CommandOutcome::Cancelled => return Err(CoreError::InvalidInput("Cancelled".to_string())),
        CommandOutcome::Exited(output) => {
            if output.status.success() {
                return Ok(());
            }
            let stderr = String::from_utf8_lossy(&output.stderr);
            CoreError::Io(io::Error::other(format!(
                "Failed to extract archive with tar: {}",
                stderr.trim()
            )))
        }
        CommandOutcome::SpawnFailed(err) | CommandOutcome::WaitFailed(err) => CoreError::Io(
            io::Error::new(err.kind(), format!("Failed to run tar: {err}")),
        ),
        CommandOutcome::TimedOut => {
            CoreError::Transport("Archive extraction with tar timed out".to_string())
        }
    };

    #[cfg(not(target_os = "windows"))]
    {
        Err(tar_error)
    }

    #[cfg(target_os = "windows")]
    {
        if let Some(seven_zip) = find_seven_zip_windows() {
            let inner_dir = dest
                .parent()
                .map(|p| p.join("inner-tar"))
                .unwrap_or_else(|| dest.to_path_buf());
            fs::create_dir_all(&inner_dir)?;
            let mut step1 = Command::new(&seven_zip);
            step1
                .arg("x")
                .arg("-y")
                .arg(format!("-o{}", inner_dir.display()))
                .arg(archive);
            apply_no_window_tokio(&mut step1);
            match run_command_cancellable(step1, None, cancel_rx).await {
                CommandOutcome::Cancelled => {
                    return Err(CoreError::InvalidInput("Cancelled".to_string()));
                }
                CommandOutcome::Exited(out1) if out1.status.success() => {}
                CommandOutcome::Exited(out1) => {
                    let stderr = String::from_utf8_lossy(&out1.stderr);
                    return Err(CoreError::Io(io::Error::other(format!(
                        "Failed to decompress bz2 archive with 7-Zip: {}",
                        stderr.trim()
                    ))));
                }
                CommandOutcome::SpawnFailed(err) | CommandOutcome::WaitFailed(err) => {
                    return Err(CoreError::Io(err));
                }
                CommandOutcome::TimedOut => {
                    return Err(CoreError::Transport(
                        "Archive decompression with 7-Zip timed out".to_string(),
                    ));
                }
            }
            let inner_tar = fs::read_dir(&inner_dir)?
                .flatten()
                .map(|e| e.path())
                .find(|p| p.extension().is_some_and(|e| e.eq_ignore_ascii_case("tar")))
                .ok_or_else(|| {
                    CoreError::Io(io::Error::other("7-Zip did not produce an inner .tar file"))
                })?;
            let mut step2 = Command::new(&seven_zip);
            step2
                .arg("x")
                .arg("-y")
                .arg(format!("-o{}", dest.display()))
                .arg(&inner_tar);
            apply_no_window_tokio(&mut step2);
            match run_command_cancellable(step2, None, cancel_rx).await {
                CommandOutcome::Cancelled => {
                    return Err(CoreError::InvalidInput("Cancelled".to_string()));
                }
                CommandOutcome::Exited(out2) if out2.status.success() => return Ok(()),
                CommandOutcome::Exited(out2) => {
                    let stderr = String::from_utf8_lossy(&out2.stderr);
                    return Err(CoreError::Io(io::Error::other(format!(
                        "Failed to extract inner .tar archive with 7-Zip: {}",
                        stderr.trim()
                    ))));
                }
                CommandOutcome::SpawnFailed(err) | CommandOutcome::WaitFailed(err) => {
                    return Err(CoreError::Io(err));
                }
                CommandOutcome::TimedOut => {
                    return Err(CoreError::Transport(
                        "Archive extraction with 7-Zip timed out".to_string(),
                    ));
                }
            }
        }

        Err(tar_error)
    }
}

#[cfg(target_os = "windows")]
fn find_seven_zip_windows() -> Option<PathBuf> {
    for var in ["ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"] {
        if let Ok(base) = std::env::var(var) {
            let cand = PathBuf::from(base).join("7-Zip").join("7z.exe");
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    find_in_path("7z.exe")
}

/// Walks an extracted directory rejecting unsafe path traversal components and
/// allowing only safe in-tree relative symbolic links targeting regular files
/// (required for versioned `.so` links in Linux sherpa-onnx archives).
pub fn validate_extracted_tree(root: &Path) -> CoreResult<()> {
    let canonical_root = fs::canonicalize(root)?;
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in fs::read_dir(&dir)? {
            let entry = entry?;
            let path = entry.path();
            let rel = path.strip_prefix(root).map_err(|_| {
                CoreError::InvalidInput("Archive entry escaped destination directory".to_string())
            })?;
            for comp in rel.components() {
                if matches!(
                    comp,
                    Component::ParentDir | Component::RootDir | Component::Prefix(_)
                ) {
                    return Err(CoreError::InvalidInput(
                        "Archive contains unsafe path component".to_string(),
                    ));
                }
            }
            let meta = fs::symlink_metadata(&path)?;
            if meta.file_type().is_symlink() {
                let target = fs::read_link(&path)?;
                if target.is_absolute() {
                    return Err(CoreError::InvalidInput(
                        "Archive contains absolute symbolic link".to_string(),
                    ));
                }
                let joined = path
                    .parent()
                    .ok_or_else(|| {
                        CoreError::InvalidInput("Invalid symlink parent directory".to_string())
                    })?
                    .join(&target);
                let resolved = fs::canonicalize(&joined).map_err(|_| {
                    CoreError::InvalidInput("Archive contains dangling symbolic link".to_string())
                })?;
                if !resolved.starts_with(&canonical_root) {
                    return Err(CoreError::InvalidInput(
                        "Archive symbolic link escapes destination root".to_string(),
                    ));
                }
                if !fs::metadata(&resolved)?.is_file() {
                    return Err(CoreError::InvalidInput(
                        "Archive symbolic link must target a regular file".to_string(),
                    ));
                }
                continue;
            }
            if meta.is_dir() {
                let canon = fs::canonicalize(&path)?;
                if !canon.starts_with(&canonical_root) {
                    return Err(CoreError::InvalidInput(
                        "Archive directory escapes destination root".to_string(),
                    ));
                }
                stack.push(path);
            }
        }
    }
    Ok(())
}

/// Pure-Rust FIPS 180-4 SHA-256 implementation (zero extra crate dependencies).
pub struct Sha256 {
    h: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_len: u64,
}

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

impl Default for Sha256 {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha256 {
    pub fn new() -> Self {
        Self {
            h: [
                0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
                0x5be0cd19,
            ],
            buf: [0u8; 64],
            buf_len: 0,
            total_len: 0,
        }
    }

    pub fn update(&mut self, mut data: &[u8]) {
        self.total_len = self.total_len.saturating_add(data.len() as u64);
        while !data.is_empty() {
            let take = (64 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let block = self.buf;
                self.compress(&block);
                self.buf_len = 0;
            }
        }
    }

    pub fn finalize_hex(mut self) -> String {
        let bit_len = self.total_len.wrapping_mul(8);
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 56 {
            self.buf[self.buf_len..64].fill(0);
            let block = self.buf;
            self.compress(&block);
            self.buf_len = 0;
        }
        self.buf[self.buf_len..56].fill(0);
        self.buf[56..64].copy_from_slice(&bit_len.to_be_bytes());
        let block = self.buf;
        self.compress(&block);
        let mut out = String::with_capacity(64);
        for word in self.h {
            out.push_str(&format!("{word:08x}"));
        }
        out
    }

    fn compress(&mut self, block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for (i, slot) in w[..16].iter_mut().enumerate() {
            let j = i * 4;
            *slot = u32::from_be_bytes([block[j], block[j + 1], block[j + 2], block[j + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = self.h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        self.h[0] = self.h[0].wrapping_add(a);
        self.h[1] = self.h[1].wrapping_add(b);
        self.h[2] = self.h[2].wrapping_add(c);
        self.h[3] = self.h[3].wrapping_add(d);
        self.h[4] = self.h[4].wrapping_add(e);
        self.h[5] = self.h[5].wrapping_add(f);
        self.h[6] = self.h[6].wrapping_add(g);
        self.h[7] = self.h[7].wrapping_add(h);
    }
}

#[cfg(test)]
pub(crate) fn sha256_bytes_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    h.finalize_hex()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_nist_test_vectors() {
        assert_eq!(
            sha256_bytes_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_bytes_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_bytes_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }

    #[test]
    fn model_catalog_has_unique_ids_and_valid_default() {
        assert!(find_model_spec(DEFAULT_VOICE_MODEL_ID).is_some());
        let mut ids = Vec::new();
        for m in MODEL_CATALOG {
            assert!(!ids.contains(&m.id), "duplicate model id {}", m.id);
            ids.push(m.id);
            assert!(m.expected_size > 0);
            assert!(m
                .url
                .starts_with("https://github.com/k2-fsa/sherpa-onnx/releases/download/"));
            assert_eq!(m.sha256.len(), 64);
            assert!(m.sha256.bytes().all(|b| b.is_ascii_hexdigit()));
        }
    }

    #[test]
    fn resolve_model_files_prefers_int8_and_handles_whisper_prefix() {
        let dir = tempfile::tempdir().unwrap();
        let sub = dir.path().join("sherpa-onnx-whisper-tiny");
        fs::create_dir_all(sub.join("test_wavs")).unwrap();
        fs::write(sub.join("tiny-encoder.onnx"), b"full").unwrap();
        fs::write(sub.join("tiny-encoder.int8.onnx"), b"int8").unwrap();
        fs::write(sub.join("tiny-decoder.onnx"), b"full").unwrap();
        fs::write(sub.join("tiny-decoder.int8.onnx"), b"int8").unwrap();
        fs::write(sub.join("tiny-tokens.txt"), b"tok").unwrap();

        let resolved = resolve_model_files(dir.path(), "whisper").unwrap();
        assert!(resolved.encoder.ends_with("tiny-encoder.int8.onnx"));
        assert!(resolved.decoder.ends_with("tiny-decoder.int8.onnx"));
        assert!(resolved.tokens.ends_with("tiny-tokens.txt"));
        assert!(resolved.joiner.is_none());

        let nemo = tempfile::tempdir().unwrap();
        let nsub = nemo.path().join("giga");
        fs::create_dir_all(&nsub).unwrap();
        fs::write(nsub.join("encoder.int8.onnx"), b"e").unwrap();
        fs::write(nsub.join("decoder.onnx"), b"d").unwrap();
        fs::write(nsub.join("joiner.onnx"), b"j").unwrap();
        fs::write(nsub.join("tokens.txt"), b"t").unwrap();
        let resolved_nemo = resolve_model_files(nemo.path(), "nemo_transducer").unwrap();
        assert!(resolved_nemo.joiner.is_some());
    }

    #[test]
    fn delete_local_model_rejects_unknown_ids_and_traversal() {
        let dir = tempfile::tempdir().unwrap();
        assert!(delete_local_model("../etc", dir.path()).is_err());
        assert!(delete_local_model("unknown-model", dir.path()).is_err());
        let ok_dir = model_dir(dir.path(), "whisper-tiny");
        fs::create_dir_all(&ok_dir).unwrap();
        assert!(delete_local_model("whisper-tiny", dir.path()).unwrap());
        assert!(!ok_dir.exists());
        assert!(!delete_local_model("whisper-tiny", dir.path()).unwrap());
    }

    #[cfg(unix)]
    #[test]
    fn validate_extracted_tree_allows_safe_relative_file_symlinks_only() {
        // Valid relative .so symlink inside tree.
        let ok = tempfile::tempdir().unwrap();
        let lib_dir = ok.path().join("lib");
        fs::create_dir_all(&lib_dir).unwrap();
        fs::write(lib_dir.join("libonnxruntime.so.1.20"), b"so").unwrap();
        std::os::unix::fs::symlink("libonnxruntime.so.1.20", lib_dir.join("libonnxruntime.so"))
            .unwrap();
        assert!(validate_extracted_tree(ok.path()).is_ok());

        // Absolute symlink rejected.
        let abs = tempfile::tempdir().unwrap();
        let real = abs.path().join("real.txt");
        fs::write(&real, b"ok").unwrap();
        std::os::unix::fs::symlink(&real, abs.path().join("abs.txt")).unwrap();
        assert!(validate_extracted_tree(abs.path()).is_err());

        // Escaping relative symlink rejected.
        let esc = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let outside_file = outside.path().join("secret.txt");
        fs::write(&outside_file, b"no").unwrap();
        let esc_link = esc.path().join("escape.txt");
        let rel_target = PathBuf::from("..")
            .join(outside.path().file_name().unwrap())
            .join("secret.txt");
        std::os::unix::fs::symlink(rel_target, &esc_link).unwrap();
        assert!(validate_extracted_tree(esc.path()).is_err());

        // Dangling symlink rejected.
        let dang = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink("missing.so", dang.path().join("link.so")).unwrap();
        assert!(validate_extracted_tree(dang.path()).is_err());

        // Directory symlink rejected.
        let dir_link = tempfile::tempdir().unwrap();
        let sub = dir_link.path().join("sub");
        fs::create_dir_all(&sub).unwrap();
        std::os::unix::fs::symlink("sub", dir_link.path().join("sub_link")).unwrap();
        assert!(validate_extracted_tree(dir_link.path()).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn delete_local_model_refuses_dangling_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let mdir = model_dir(dir.path(), "whisper-tiny");
        fs::create_dir_all(mdir.parent().unwrap()).unwrap();
        std::os::unix::fs::symlink("/nonexistent/voice-target", &mdir).unwrap();
        assert!(delete_local_model("whisper-tiny", dir.path()).is_err());
        assert!(fs::symlink_metadata(&mdir).is_ok());
    }

    #[tokio::test]
    async fn stale_staging_dirs_are_swept_and_old_dest_restored() {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join(sherpa_exe_name());
        fs::write(&bin, b"bin").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = fs::metadata(&bin).unwrap().permissions();
            perms.set_mode(0o755);
            fs::set_permissions(&bin, perms).unwrap();
        }

        // Simulate a crash between rename(dest -> old-dest) and rename(extracted -> dest).
        let broken_staging = dir.path().join(".staging-interrupted");
        let old_dest = broken_staging.join("old-dest");
        fs::create_dir_all(&old_dest).unwrap();
        fs::write(old_dest.join("tiny-encoder.int8.onnx"), b"e").unwrap();
        fs::write(old_dest.join("tiny-decoder.int8.onnx"), b"d").unwrap();
        fs::write(old_dest.join("tiny-tokens.txt"), b"t").unwrap();
        fs::write(old_dest.join(READY_MARKER), b"restored\n").unwrap();
        fs::write(
            broken_staging.join(STAGING_DEST_MARKER),
            "models/whisper-tiny\n",
        )
        .unwrap();

        let stale_orphan = dir.path().join(".staging-stale");
        fs::create_dir_all(&stale_orphan).unwrap();
        fs::write(stale_orphan.join("partial.tar.bz2"), b"partial").unwrap();

        // Marker escaping voice_root must not be restored.
        let evil_staging = dir.path().join(".staging-evil");
        let evil_backup = evil_staging.join("old-dest");
        fs::create_dir_all(&evil_backup).unwrap();
        fs::write(evil_staging.join(STAGING_DEST_MARKER), "../outside\n").unwrap();

        #[cfg(unix)]
        {
            fn set_tree_mtime(path: &Path, time: std::time::SystemTime) {
                if let Ok(entries) = fs::read_dir(path) {
                    for entry in entries.flatten() {
                        let p = entry.path();
                        if p.is_dir() {
                            set_tree_mtime(&p, time);
                        } else {
                            File::open(&p).unwrap().set_modified(time).unwrap();
                        }
                    }
                }
                File::open(path).unwrap().set_modified(time).unwrap();
            }

            let old_time =
                std::time::SystemTime::now() - (STALE_STAGING_MAX_AGE + Duration::from_secs(60));
            for root in [&stale_orphan, &broken_staging, &evil_staging] {
                set_tree_mtime(root, old_time);
            }

            let fresh = dir.path().join(".staging-fresh");
            fs::create_dir_all(&fresh).unwrap();

            // Old outer staging dir with a fresh nested file must not be swept.
            let nested_fresh = dir.path().join(".staging-nested-fresh");
            let nested_sub = nested_fresh.join("extracted").join("sub");
            fs::create_dir_all(&nested_sub).unwrap();
            let nested_file = nested_sub.join("part.onnx");
            fs::write(&nested_file, b"active").unwrap();
            for p in [
                nested_fresh.join("extracted"),
                nested_fresh.clone(),
            ] {
                File::open(&p).unwrap().set_modified(old_time).unwrap();
            }

            let outside = tempfile::tempdir().unwrap();
            let outside_keep = outside.path().join("keep.txt");
            fs::write(&outside_keep, b"keep").unwrap();
            let sym_staging = dir.path().join(".staging-symlink");
            std::os::unix::fs::symlink(outside.path(), &sym_staging).unwrap();

            let (_tx, rx) = watch::channel(false);
            install_local_voice(
                dir.path(),
                "whisper-tiny",
                Some(&bin.to_string_lossy()),
                rx,
                |_, _| {},
            )
            .await
            .unwrap();

            assert!(!stale_orphan.exists(), "stale .staging-* dir must be swept");
            assert!(!broken_staging.exists(), "recovered staging dir must be removed");
            assert!(!evil_staging.exists(), "invalid staging dir must be swept");
            assert!(fresh.exists(), "fresh .staging-* dir must not be swept");
            assert!(nested_fresh.exists(), "staging dir with fresh nested file must not be swept");
            assert!(fs::symlink_metadata(&sym_staging).is_ok(), "symlinked .staging-* entry must not be removed");
            assert!(outside_keep.exists(), "symlinked .staging-* target must not be deleted");
            assert!(is_model_installed(dir.path(), "whisper-tiny"), "old-dest must be restored");
            assert_eq!(
                fs::read_to_string(model_dir(dir.path(), "whisper-tiny").join(READY_MARKER))
                    .unwrap(),
                "restored\n"
            );

            // Symlinked marker file must be ignored rather than followed.
            let sym_marker_staging = dir.path().join(".staging-sym-marker");
            let sym_marker_backup = sym_marker_staging.join("old-dest");
            fs::create_dir_all(&sym_marker_backup).unwrap();
            let target_file = outside.path().join("marker.txt");
            fs::write(&target_file, "models/whisper-base\n").unwrap();
            let sym_marker = sym_marker_staging.join(STAGING_DEST_MARKER);
            std::os::unix::fs::symlink(&target_file, &sym_marker).unwrap();
            sweep_stale_staging_dirs(dir.path(), Duration::ZERO);
            assert!(!sym_marker_staging.exists());
            assert!(!model_dir(dir.path(), "whisper-base").exists());
        }

        #[cfg(not(unix))]
        {
            sweep_stale_staging_dirs(dir.path(), Duration::ZERO);
            assert!(!stale_orphan.exists());
            assert!(!broken_staging.exists());
            assert!(!evil_staging.exists());
            assert!(is_model_installed(dir.path(), "whisper-tiny"));
        }

        assert_eq!(
            parse_allowed_dest_rel("runtime/v2.0.4"),
            Some(PathBuf::from("runtime").join("v2.0.4"))
        );
        assert_eq!(
            parse_allowed_dest_rel("models/whisper-tiny"),
            Some(PathBuf::from("models").join("whisper-tiny"))
        );
        assert_eq!(parse_allowed_dest_rel("runtime/.."), None);
        assert_eq!(parse_allowed_dest_rel("runtime/."), None);
        assert_eq!(parse_allowed_dest_rel("runtime/"), None);
        assert_eq!(parse_allowed_dest_rel("models/unknown-id"), None);
        assert_eq!(parse_allowed_dest_rel("models/whisper-tiny/extra"), None);
        assert_eq!(parse_allowed_dest_rel("/etc/passwd"), None);
        assert_eq!(parse_allowed_dest_rel("C:/Windows/System32"), None);
        assert_eq!(parse_allowed_dest_rel("../outside"), None);
    }

    #[tokio::test]
    async fn every_catalog_entry_has_sha256_and_size_is_checked() {
        for m in MODEL_CATALOG {
            let sha: &str = m.sha256;
            assert_eq!(sha.len(), 64, "model {} sha256 length", m.id);
            assert!(sha.bytes().all(|b| b.is_ascii_hexdigit()));
            assert!(m.expected_size > 0);
        }
        if let Some(asset) = current_runtime_asset() {
            assert_eq!(asset.sha256.len(), 64);
            assert!(asset.sha256.bytes().all(|b| b.is_ascii_hexdigit()));
            assert!(asset.expected_size > 0);
        }

        let payload = b"hello";
        let digest = sha256_bytes_hex(payload);
        // Without Content-Length (0), truncated download must still be rejected by expected_size.
        assert!(verify_downloaded_archive(payload.len() as u64 - 1, 0, payload.len() as u64, &digest, &digest).is_err());
        assert!(verify_downloaded_archive(payload.len() as u64, 0, payload.len() as u64 + 1, &digest, &digest).is_err());
        assert!(verify_downloaded_archive(payload.len() as u64, 0, payload.len() as u64, "0".repeat(64).as_str(), &digest).is_err());
        assert!(verify_downloaded_archive(payload.len() as u64, 0, payload.len() as u64, &digest, &digest).is_ok());

        // End-to-end loopback check: chunked response without Content-Length that ends short of expected_size.
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            if let Ok((mut socket, _)) = listener.accept().await {
                let mut req_buf = [0u8; 1024];
                let _ = socket.read(&mut req_buf).await;
                let resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n";
                let _ = socket.write_all(resp.as_bytes()).await;
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let dest = model_dir(dir.path(), "whisper-tiny");
        let (_tx, mut rx) = watch::channel(false);
        let url = format!("http://{addr}/model.tar.bz2");
        let err = download_and_install_archive(
            dir.path(),
            &dest,
            &url,
            "model.tar.bz2",
            &digest,
            (payload.len() + 10) as u64,
            &mut rx,
            |_, _| {},
            || {},
        )
        .await
        .expect_err("truncated chunked response without Content-Length must fail");
        assert!(err.to_string().contains("incomplete"), "unexpected error: {err}");
        let _ = server.await;
    }
}
