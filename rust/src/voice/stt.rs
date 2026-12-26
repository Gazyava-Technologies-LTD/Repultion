use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, OnceLock};
use std::time::Duration;

use regex::Regex;
use tokio::process::Command;
use tokio::sync::watch;
use url::{Host, Url};

use crate::error::{CoreError, CoreResult};

use super::audio::{encode_wav_pcm16_mono, split_pcm_chunks, VOICE_SAMPLE_RATE};
use super::models::{sherpa_lib_dirs, ResolvedModelFiles};
use super::{apply_no_window_tokio, is_dir_older_than, run_command_cancellable, CommandOutcome};

const LOCAL_STT_TIMEOUT: Duration = Duration::from_secs(120);
const API_STT_TIMEOUT: Duration = Duration::from_secs(60);
const STALE_TEMP_PREFIX: &str = "agy-voice-";
const STALE_TEMP_MAX_AGE: Duration = Duration::from_secs(60 * 60);
const WHISPER_MAX_CHUNK_SECS: usize = 28;
const NEMO_MAX_CHUNK_SECS: usize = 120;

static TEMP_SWEEP_ONCE: OnceLock<()> = OnceLock::new();

pub fn audio_duration_secs(sample_count: usize, sample_rate: u32) -> u64 {
    let rate = u64::from(sample_rate.max(1));
    (sample_count as u64).div_ceil(rate)
}

pub fn stt_timeout_for_duration(secs: u64, local: bool) -> Duration {
    if local {
        Duration::from_secs(secs.saturating_mul(2).max(LOCAL_STT_TIMEOUT.as_secs()))
    } else {
        Duration::from_secs(secs.max(API_STT_TIMEOUT.as_secs()))
    }
}

pub(crate) fn sweep_stale_temp_dirs_in(base_dir: &Path, max_age: Duration) {
    let Ok(entries) = std::fs::read_dir(base_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if !name.to_string_lossy().starts_with(STALE_TEMP_PREFIX) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.is_dir() {
            continue;
        }
        if is_dir_older_than(&path, max_age) {
            let _ = std::fs::remove_dir_all(&path);
        }
    }
}

static BLANK_MARKER_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\[\s*(?:blank_audio|silence|music|inaudible|noise)\s*\]|\(\s*(?:silence|music|blank audio|inaudible)\s*\)")
        .expect("valid blank marker regex")
});

static MULTISPACE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\s+").expect("valid whitespace regex"));

pub fn sanitize_language_code(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
        return None;
    }
    if (2..=3).contains(&trimmed.len()) && trimmed.bytes().all(|b| b.is_ascii_lowercase()) {
        Some(trimmed)
    } else {
        None
    }
}

pub fn build_sherpa_args(
    model: &ResolvedModelFiles,
    language: &str,
    num_threads: usize,
    wav_paths: &[PathBuf],
) -> Vec<String> {
    let threads = num_threads.clamp(1, 4);
    let mut args = Vec::new();
    if model.kind == "whisper" {
        args.push(format!("--whisper-encoder={}", model.encoder.display()));
        args.push(format!("--whisper-decoder={}", model.decoder.display()));
        args.push(format!("--tokens={}", model.tokens.display()));
        args.push("--whisper-task=transcribe".to_string());
        if let Some(lang) = sanitize_language_code(language) {
            args.push(format!("--whisper-language={lang}"));
        }
        args.push(format!("--num-threads={threads}"));
    } else {
        args.push(format!("--encoder={}", model.encoder.display()));
        args.push(format!("--decoder={}", model.decoder.display()));
        if let Some(joiner) = &model.joiner {
            args.push(format!("--joiner={}", joiner.display()));
        }
        args.push(format!("--tokens={}", model.tokens.display()));
        args.push("--model-type=nemo_transducer".to_string());
        args.push("--decoding-method=greedy_search".to_string());
        args.push(format!("--num-threads={threads}"));
    }
    for wav in wav_paths {
        args.push(wav.to_string_lossy().into_owned());
    }
    args
}

pub fn clean_transcript_text(raw: &str) -> String {
    let without_markers = BLANK_MARKER_RE.replace_all(raw, " ");
    MULTISPACE_RE
        .replace_all(without_markers.trim(), " ")
        .into_owned()
}

pub fn parse_sherpa_stdout(stdout: &str) -> String {
    let mut parts = Vec::new();
    for line in stdout.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let text = match serde_json::from_str::<serde_json::Value>(trimmed) {
            Ok(value) => value
                .get("text")
                .and_then(|v| v.as_str())
                .map(ToOwned::to_owned)
                .unwrap_or_default(),
            Err(_) => continue,
        };
        let cleaned = clean_transcript_text(&text);
        if !cleaned.is_empty() {
            parts.push(cleaned);
        }
    }
    parts.join(" ")
}

fn prepend_env_paths(existing: Option<std::ffi::OsString>, dirs: &[PathBuf]) -> std::ffi::OsString {
    let mut combined: Vec<PathBuf> = dirs.to_vec();
    if let Some(prev) = existing {
        combined.extend(std::env::split_paths(&prev));
    }
    std::env::join_paths(combined).unwrap_or_else(|_| {
        dirs.iter()
            .map(|d| d.to_string_lossy().into_owned())
            .collect::<Vec<_>>()
            .join(if cfg!(windows) { ";" } else { ":" })
            .into()
    })
}

pub async fn transcribe_local_with_sherpa(
    binary: &Path,
    model: &ResolvedModelFiles,
    samples: &[i16],
    language: &str,
    cancel_rx: watch::Receiver<bool>,
) -> CoreResult<String> {
    if TEMP_SWEEP_ONCE.get().is_none() {
        let _ = tokio::task::spawn_blocking(|| {
            TEMP_SWEEP_ONCE.get_or_init(|| {
                sweep_stale_temp_dirs_in(&std::env::temp_dir(), STALE_TEMP_MAX_AGE);
            });
        })
        .await;
    }
    transcribe_local_with_sherpa_in_temp(None, binary, model, samples, language, cancel_rx).await
}

pub(crate) async fn transcribe_local_with_sherpa_in_temp(
    temp_parent: Option<&Path>,
    binary: &Path,
    model: &ResolvedModelFiles,
    samples: &[i16],
    language: &str,
    mut cancel_rx: watch::Receiver<bool>,
) -> CoreResult<String> {
    let mut builder = tempfile::Builder::new();
    builder.prefix(STALE_TEMP_PREFIX);
    let temp = match temp_parent {
        Some(parent) => builder.tempdir_in(parent).map_err(CoreError::Io)?,
        None => builder.tempdir().map_err(CoreError::Io)?,
    };

    let max_chunk_secs = if model.kind == "whisper" {
        WHISPER_MAX_CHUNK_SECS
    } else {
        NEMO_MAX_CHUNK_SECS
    };
    let chunks = split_pcm_chunks(samples, VOICE_SAMPLE_RATE, max_chunk_secs);
    if chunks.is_empty() {
        return Ok(String::new());
    }

    let mut wav_paths = Vec::with_capacity(chunks.len());
    for (idx, chunk) in chunks.iter().enumerate() {
        if *cancel_rx.borrow() {
            return Err(CoreError::InvalidInput(
                "Transcription cancelled".to_string(),
            ));
        }
        let wav_bytes = encode_wav_pcm16_mono(chunk, VOICE_SAMPLE_RATE)?;
        let path = temp.path().join(format!("chunk_{idx:03}.wav"));
        tokio::fs::write(&path, wav_bytes)
            .await
            .map_err(CoreError::Io)?;
        wav_paths.push(path);
    }

    let threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(2);
    let args = build_sherpa_args(model, language, threads, &wav_paths);

    let mut cmd = Command::new(binary);
    cmd.args(&args);

    let lib_dirs = sherpa_lib_dirs(binary);
    if !lib_dirs.is_empty() {
        #[cfg(target_os = "linux")]
        cmd.env(
            "LD_LIBRARY_PATH",
            prepend_env_paths(std::env::var_os("LD_LIBRARY_PATH"), &lib_dirs),
        );
        #[cfg(target_os = "macos")]
        cmd.env(
            "DYLD_LIBRARY_PATH",
            prepend_env_paths(std::env::var_os("DYLD_LIBRARY_PATH"), &lib_dirs),
        );
        #[cfg(target_os = "windows")]
        cmd.env(
            "PATH",
            prepend_env_paths(std::env::var_os("PATH"), &lib_dirs),
        );
    }
    apply_no_window_tokio(&mut cmd);

    let timeout = stt_timeout_for_duration(
        audio_duration_secs(samples.len(), VOICE_SAMPLE_RATE),
        true,
    );
    let outcome = run_command_cancellable(cmd, Some(timeout), &mut cancel_rx).await;
    // Remove temp WAV directory only after the child has exited (or been killed and reaped).
    drop(temp);

    let output = match outcome {
        CommandOutcome::Exited(out) => out,
        CommandOutcome::Cancelled => {
            return Err(CoreError::InvalidInput(
                "Transcription cancelled".to_string(),
            ));
        }
        CommandOutcome::TimedOut => {
            return Err(CoreError::Transport(
                "Local speech transcription timed out.".to_string(),
            ));
        }
        CommandOutcome::SpawnFailed(err) | CommandOutcome::WaitFailed(err) => {
            return Err(CoreError::Io(std::io::Error::new(
                err.kind(),
                format!("Failed to run speech engine: {err}"),
            )));
        }
    };

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let tail = stderr
            .lines()
            .rev()
            .find(|l| !l.trim().is_empty())
            .unwrap_or("unknown error");
        return Err(CoreError::InvalidInput(format!(
            "Speech engine failed ({}): {}",
            output.status,
            tail.chars().take(240).collect::<String>()
        )));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    Ok(parse_sherpa_stdout(&stdout))
}

fn is_local_or_private_host(host: Host<&str>) -> bool {
    match host {
        Host::Domain(domain) => domain.eq_ignore_ascii_case("localhost"),
        Host::Ipv4(ip) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        Host::Ipv6(ip) => {
            ip.is_loopback()
                || (ip.segments()[0] & 0xfe00) == 0xfc00
                || (ip.segments()[0] & 0xffc0) == 0xfe80
                || ip
                    .to_ipv4_mapped()
                    .is_some_and(|v4| is_local_or_private_host(Host::Ipv4(v4)))
        }
    }
}

fn url_is_local_or_private(url: &Url) -> bool {
    url.host().is_some_and(|host| match host {
        Host::Domain(d) => {
            if let Ok(ip) = d.parse::<IpAddr>() {
                match ip {
                    IpAddr::V4(v4) => is_local_or_private_host(Host::Ipv4(v4)),
                    IpAddr::V6(v6) => is_local_or_private_host(Host::Ipv6(v6)),
                }
            } else {
                is_local_or_private_host(Host::Domain(d))
            }
        }
        other => is_local_or_private_host(other),
    })
}

fn is_redirect_v4_local_or_private(ip: std::net::Ipv4Addr) -> bool {
    ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.octets()[0] == 0
}

fn is_redirect_v6_local_or_private(ip: std::net::Ipv6Addr) -> bool {
    ip.is_loopback()
        || ip.is_unspecified()
        || (ip.segments()[0] & 0xfe00) == 0xfc00
        || (ip.segments()[0] & 0xffc0) == 0xfe80
        || ip
            .to_ipv4_mapped()
            .is_some_and(is_redirect_v4_local_or_private)
}

fn is_redirect_target_local_or_private(url: &Url) -> bool {
    url.host().is_some_and(|host| match host {
        Host::Domain(domain) => {
            let trimmed = domain.trim_end_matches('.');
            if let Ok(ip) = trimmed.parse::<IpAddr>() {
                match ip {
                    IpAddr::V4(v4) => is_redirect_v4_local_or_private(v4),
                    IpAddr::V6(v6) => is_redirect_v6_local_or_private(v6),
                }
            } else {
                let lower = trimmed.to_ascii_lowercase();
                lower == "localhost" || lower.ends_with(".localhost")
            }
        }
        Host::Ipv4(v4) => is_redirect_v4_local_or_private(v4),
        Host::Ipv6(v6) => is_redirect_v6_local_or_private(v6),
    })
}

pub fn validate_api_url(raw: &str) -> CoreResult<Url> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(CoreError::InvalidInput(
            "Transcription API URL is required.".to_string(),
        ));
    }
    let url = Url::parse(trimmed)
        .map_err(|_| CoreError::InvalidInput("Transcription API URL is invalid.".to_string()))?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(CoreError::InvalidInput(
            "Transcription API URL must not embed credentials; use the API key field instead."
                .to_string(),
        ));
    }
    match url.scheme() {
        "https" => {}
        "http" => {
            if !url_is_local_or_private(&url) {
                return Err(CoreError::InvalidInput(
                    "HTTP is only allowed for localhost or private LAN endpoints; use HTTPS for remote APIs."
                        .to_string(),
                ));
            }
        }
        _ => {
            return Err(CoreError::InvalidInput(
                "Transcription API URL must use https:// or local http://.".to_string(),
            ));
        }
    }
    if url.host_str().is_none() {
        return Err(CoreError::InvalidInput(
            "Transcription API URL must include a host.".to_string(),
        ));
    }
    Ok(url)
}

pub fn build_multipart_wav_body(
    boundary: &str,
    wav_bytes: &[u8],
    model: &str,
    language: &str,
) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav_bytes.len() + 512);
    let safe_model = model.replace(['\r', '\n', '"'], "");

    // file part
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        b"Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n",
    );
    body.extend_from_slice(b"Content-Type: audio/wav\r\n\r\n");
    body.extend_from_slice(wav_bytes);
    body.extend_from_slice(b"\r\n");

    // model part
    if !safe_model.trim().is_empty() {
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(b"Content-Disposition: form-data; name=\"model\"\r\n\r\n");
        body.extend_from_slice(safe_model.trim().as_bytes());
        body.extend_from_slice(b"\r\n");
    }

    // optional language part
    if let Some(lang) = sanitize_language_code(language) {
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(b"Content-Disposition: form-data; name=\"language\"\r\n\r\n");
        body.extend_from_slice(lang.as_bytes());
        body.extend_from_slice(b"\r\n");
    }

    // response_format part
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(b"Content-Disposition: form-data; name=\"response_format\"\r\n\r\n");
    body.extend_from_slice(b"json\r\n");

    body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
    body
}

pub fn redact_secret(text: &str, secret: &str) -> String {
    let trimmed = secret.trim();
    if trimmed.is_empty() {
        return text.to_string();
    }
    text.replace(trimmed, "[REDACTED]")
}

pub fn format_api_http_error(status: u16, body: &str, api_key: &str) -> String {
    let base = match status {
        401 | 403 => format!("Transcription API rejected credentials (HTTP {status})."),
        404 => "Transcription API endpoint was not found (HTTP 404).".to_string(),
        413 => "Recorded audio exceeds the API file size limit (HTTP 413).".to_string(),
        429 => "Transcription API rate limit exceeded (HTTP 429).".to_string(),
        s if s >= 500 => format!("Transcription API server error (HTTP {s})."),
        s => format!("Transcription API request failed (HTTP {s})."),
    };
    let detail = serde_json::from_str::<serde_json::Value>(body)
        .ok()
        .and_then(|v| {
            v.get("error")
                .and_then(|e| e.get("message").or(Some(e)))
                .and_then(|m| m.as_str())
                .map(ToOwned::to_owned)
        })
        .unwrap_or_default();
    let redacted = redact_secret(detail.trim(), api_key);
    if redacted.is_empty() {
        base
    } else {
        let short: String = redacted.chars().take(180).collect();
        format!("{base} {short}")
    }
}

pub fn parse_api_response_body(body: &str) -> String {
    let trimmed = body.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(trimmed) {
        if let Some(text) = value.get("text").and_then(|v| v.as_str()) {
            return clean_transcript_text(text);
        }
    }
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        return String::new();
    }
    clean_transcript_text(trimmed)
}

const MAX_STT_REDIRECTS: usize = 10;

fn validate_stt_redirect(previous: &[Url], next: &Url) -> Result<(), String> {
    validate_api_url(next.as_str()).map_err(|err| match err {
        CoreError::InvalidInput(msg) => msg,
        other => other.to_string(),
    })?;
    if previous.iter().any(|u| u.scheme() == "https") && next.scheme() != "https" {
        return Err(
            "Transcription API redirect must not downgrade from HTTPS to HTTP.".to_string(),
        );
    }
    if previous
        .iter()
        .any(|u| !is_redirect_target_local_or_private(u))
        && is_redirect_target_local_or_private(next)
    {
        return Err(
            "Transcription API redirect from a remote host must not target a local or private endpoint."
                .to_string(),
        );
    }
    Ok(())
}

fn stt_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= MAX_STT_REDIRECTS {
            return attempt.error("too many redirects");
        }
        if let Err(reason) = validate_stt_redirect(attempt.previous(), attempt.url()) {
            return attempt.error(reason);
        }
        attempt.follow()
    })
}

fn format_request_error(err: &reqwest::Error, api_key: &str) -> String {
    let mut msg = format!("Transcription request failed: {err}");
    let mut source = std::error::Error::source(err);
    while let Some(cause) = source {
        msg.push_str(": ");
        msg.push_str(&cause.to_string());
        source = cause.source();
    }
    redact_secret(&msg, api_key)
}

pub async fn transcribe_openai_compatible(
    url_raw: &str,
    model: &str,
    language: &str,
    api_key: &str,
    samples: &[i16],
    mut cancel_rx: watch::Receiver<bool>,
) -> CoreResult<String> {
    let url = validate_api_url(url_raw)?;
    let wav_bytes = encode_wav_pcm16_mono(samples, VOICE_SAMPLE_RATE)?;
    let boundary = format!("----RepultionVoice{}", uuid::Uuid::new_v4().simple());
    let body = build_multipart_wav_body(&boundary, &wav_bytes, model, language);

    let api_timeout = stt_timeout_for_duration(
        audio_duration_secs(samples.len(), VOICE_SAMPLE_RATE),
        false,
    );
    let client = reqwest::Client::builder()
        .redirect(stt_redirect_policy())
        .connect_timeout(Duration::from_secs(15))
        .timeout(api_timeout)
        .user_agent(concat!("Repultion/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| {
            CoreError::Transport(redact_secret(&format!("HTTP client error: {e}"), api_key))
        })?;

    let mut req = client
        .post(url)
        .header(
            reqwest::header::CONTENT_TYPE,
            format!("multipart/form-data; boundary={boundary}"),
        )
        .body(body);
    let trimmed_key = api_key.trim();
    if !trimmed_key.is_empty() {
        req = req.bearer_auth(trimmed_key);
    }

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput(
            "Transcription cancelled".to_string(),
        ));
    }
    let response = tokio::select! {
        biased;
        _ = cancel_rx.changed() => {
            return Err(CoreError::InvalidInput("Transcription cancelled".to_string()));
        }
        res = req.send() => res.map_err(|e| CoreError::Transport(format_request_error(&e, api_key)))?,
    };

    let status = response.status();
    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput(
            "Transcription cancelled".to_string(),
        ));
    }
    let text = tokio::select! {
        biased;
        _ = cancel_rx.changed() => {
            return Err(CoreError::InvalidInput("Transcription cancelled".to_string()));
        }
        res = response.text() => res.map_err(|e| {
            CoreError::Transport(redact_secret(&format!("Failed to read API response: {e}"), api_key))
        })?,
    };

    if !status.is_success() {
        return Err(CoreError::Transport(format_api_http_error(
            status.as_u16(),
            &text,
            api_key,
        )));
    }

    Ok(parse_api_response_body(&text))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_sherpa_args_handles_nemo_and_whisper_language_sanitization() {
        let nemo = ResolvedModelFiles {
            kind: "nemo_transducer".to_string(),
            encoder: PathBuf::from("/m/encoder.int8.onnx"),
            decoder: PathBuf::from("/m/decoder.onnx"),
            joiner: Some(PathBuf::from("/m/joiner.onnx")),
            tokens: PathBuf::from("/m/tokens.txt"),
        };
        let args = build_sherpa_args(&nemo, "ru", 99, &[PathBuf::from("/t/0.wav")]);
        assert!(args.contains(&"--model-type=nemo_transducer".to_string()));
        assert!(args.contains(&"--num-threads=4".to_string()));
        assert!(args.contains(&"--joiner=/m/joiner.onnx".to_string()));
        assert!(!args.iter().any(|a| a.starts_with("--whisper-")));

        let whisper = ResolvedModelFiles {
            kind: "whisper".to_string(),
            encoder: PathBuf::from("/w/base-encoder.int8.onnx"),
            decoder: PathBuf::from("/w/base-decoder.int8.onnx"),
            joiner: None,
            tokens: PathBuf::from("/w/base-tokens.txt"),
        };
        let auto_args = build_sherpa_args(&whisper, "auto", 2, &[PathBuf::from("/t/0.wav")]);
        assert!(!auto_args
            .iter()
            .any(|a| a.starts_with("--whisper-language=")));
        let ru_args = build_sherpa_args(&whisper, "ru", 2, &[PathBuf::from("/t/0.wav")]);
        assert!(ru_args.contains(&"--whisper-language=ru".to_string()));
        let bad_args = build_sherpa_args(&whisper, "ru; rm -rf /", 2, &[PathBuf::from("/t/0.wav")]);
        assert!(!bad_args
            .iter()
            .any(|a| a.starts_with("--whisper-language=")));
    }

    #[test]
    fn parse_sherpa_stdout_extracts_json_and_strips_blank_markers() {
        let stdout = r#"
not json diagnostic line
{"text": "  Привет,   мир!  "}
{"text": "[BLANK_AUDIO] (silence)"}
{"text": "Как   дела?"}
"#;
        assert_eq!(parse_sherpa_stdout(stdout), "Привет, мир! Как дела?");
    }

    #[test]
    fn parse_sherpa_stdout_reads_real_v2_0_4_output() {
        // Captured sherpa-onnx-offline v2.0.4 shape: JSON transcript on stdout,
        // WAV filename and "----" separator on stderr.
        let stdout = concat!(
            r#"{"lang":"","emotion":"","event":"","text":" Привет, проверка записи. ","timestamps":[0.08,0.64,1.12],"tokens":[" При","вет",","," про","вер","ка"," за","пи","си","."],"words":[]}"#,
            "\n",
        );
        let stderr = "/tmp/agy-voice-fixture/chunk_000.wav\n----\n";

        assert_eq!(parse_sherpa_stdout(stdout), "Привет, проверка записи.");
        // Even if stderr lines were merged into stdout, non-JSON lines are ignored.
        let combined = format!("{stderr}{stdout}");
        assert_eq!(parse_sherpa_stdout(&combined), "Привет, проверка записи.");
    }

    #[test]
    fn validate_api_url_enforces_https_except_local_and_lan() {
        assert!(validate_api_url("https://api.openai.com/v1/audio/transcriptions").is_ok());
        assert!(validate_api_url("http://localhost:8080/inference").is_ok());
        assert!(validate_api_url("http://127.0.0.1:9000/v1/audio/transcriptions").is_ok());
        assert!(validate_api_url("http://[::1]:8000/v1/audio/transcriptions").is_ok());
        assert!(validate_api_url("http://192.168.1.10:8080/v1/audio/transcriptions").is_ok());
        assert!(validate_api_url("http://example.com/v1/audio/transcriptions").is_err());
        assert!(validate_api_url("file:///etc/passwd").is_err());
        assert!(validate_api_url("ftp://localhost/audio").is_err());
        assert!(validate_api_url("").is_err());
        assert!(
            validate_api_url("https://user:pass@api.openai.com/v1/audio/transcriptions").is_err()
        );
        assert!(validate_api_url("http://user@127.0.0.1:8000/v1/audio/transcriptions").is_err());
        assert!(validate_api_url("http://[::ffff:127.0.0.1]:8000/v1/audio/transcriptions").is_ok());
        assert!(validate_api_url("http://[::ffff:8.8.8.8]:8000/v1/audio/transcriptions").is_err());
    }

    #[test]
    fn build_multipart_wav_body_contains_expected_parts_and_wav_payload() {
        let wav = b"RIFFdemoWAVE";
        let body = build_multipart_wav_body("BOUND123", wav, "whisper-large-v3-turbo", "ru");
        let text = String::from_utf8_lossy(&body);
        assert!(text.contains("--BOUND123\r\n"));
        assert!(text.contains("name=\"file\"; filename=\"audio.wav\""));
        assert!(text.contains("Content-Type: audio/wav"));
        assert!(text.contains("RIFFdemoWAVE"));
        assert!(text.contains("name=\"model\"\r\n\r\nwhisper-large-v3-turbo\r\n"));
        assert!(text.contains("name=\"language\"\r\n\r\nru\r\n"));
        assert!(text.contains("name=\"response_format\"\r\n\r\njson\r\n"));
        assert!(text.ends_with("--BOUND123--\r\n"));

        let auto = build_multipart_wav_body("B", wav, "whisper-1", "auto");
        assert!(!String::from_utf8_lossy(&auto).contains("name=\"language\""));
    }

    #[test]
    fn api_error_redacts_api_key_and_parses_json_or_text_response() {
        let secret = "sk-secret-value-12345";
        let err = format_api_http_error(
            401,
            &format!(r#"{{"error":{{"message":"Bad key {secret}"}}}}"#),
            secret,
        );
        assert!(!err.contains(secret));
        assert!(err.contains("[REDACTED]"));
        assert!(err.contains("401"));

        assert_eq!(
            parse_api_response_body(r#"{"text": "Hello world"}"#),
            "Hello world"
        );
        assert_eq!(
            parse_api_response_body("Plain transcript"),
            "Plain transcript"
        );
        assert_eq!(parse_api_response_body(r#"{"unexpected": 1}"#), "");
    }

    #[test]
    fn stt_timeout_scales_with_duration() {
        assert_eq!(audio_duration_secs(0, 16_000), 0);
        assert_eq!(audio_duration_secs(0, 0), 0);
        assert_eq!(audio_duration_secs(16_000, 0), 16_000);
        assert_eq!(audio_duration_secs(16_000, 16_000), 1);
        assert_eq!(audio_duration_secs(16_001, 16_000), 2);
        assert_eq!(audio_duration_secs(300 * 16_000, 16_000), 300);

        assert_eq!(stt_timeout_for_duration(0, true), Duration::from_secs(120));
        assert_eq!(stt_timeout_for_duration(60, true), Duration::from_secs(120));
        assert_eq!(stt_timeout_for_duration(61, true), Duration::from_secs(122));
        assert_eq!(stt_timeout_for_duration(300, true), Duration::from_secs(600));
        assert_eq!(
            stt_timeout_for_duration(u64::MAX, true),
            Duration::from_secs(u64::MAX)
        );

        assert_eq!(stt_timeout_for_duration(0, false), Duration::from_secs(60));
        assert_eq!(stt_timeout_for_duration(60, false), Duration::from_secs(60));
        assert_eq!(stt_timeout_for_duration(61, false), Duration::from_secs(61));
        assert_eq!(stt_timeout_for_duration(300, false), Duration::from_secs(300));
        assert_eq!(
            stt_timeout_for_duration(u64::MAX, false),
            Duration::from_secs(u64::MAX)
        );
    }

    #[tokio::test]
    async fn temp_wav_dir_removed_after_child_is_killed() {
        let base = tempfile::tempdir().unwrap();
        let stale_temp = base.path().join("agy-voice-stale");
        let keep_other = base.path().join("other-dir");
        std::fs::create_dir_all(&stale_temp).unwrap();
        std::fs::write(stale_temp.join("chunk_000.wav"), b"wav").unwrap();
        std::fs::create_dir_all(&keep_other).unwrap();

        #[cfg(unix)]
        {
            let old_time =
                std::time::SystemTime::now() - (STALE_TEMP_MAX_AGE + Duration::from_secs(60));
            for p in [stale_temp.join("chunk_000.wav"), stale_temp.clone()] {
                std::fs::File::open(&p)
                    .unwrap()
                    .set_modified(old_time)
                    .unwrap();
            }
            let fresh_temp = base.path().join("agy-voice-fresh");
            std::fs::create_dir_all(&fresh_temp).unwrap();

            let outside = tempfile::tempdir().unwrap();
            let outside_keep = outside.path().join("keep.txt");
            std::fs::write(&outside_keep, b"keep").unwrap();
            let sym_temp = base.path().join("agy-voice-symlink");
            std::os::unix::fs::symlink(outside.path(), &sym_temp).unwrap();

            sweep_stale_temp_dirs_in(base.path(), STALE_TEMP_MAX_AGE);
            assert!(!stale_temp.exists());
            assert!(fresh_temp.exists());
            assert!(keep_other.exists());
            assert!(outside_keep.exists());
        }
        #[cfg(not(unix))]
        {
            sweep_stale_temp_dirs_in(base.path(), Duration::ZERO);
            assert!(!stale_temp.exists());
            assert!(keep_other.exists());
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;

            struct CancelOnDrop {
                tx: watch::Sender<bool>,
                abort: Option<tokio::task::AbortHandle>,
            }
            impl Drop for CancelOnDrop {
                fn drop(&mut self) {
                    let _ = self.tx.send(true);
                    if let Some(abort) = self.abort.take() {
                        abort.abort();
                    }
                }
            }

            let pid_file = base.path().join("child.pid");
            let dir_file = base.path().join("temp.dir");
            let pid_tmp = base.path().join("child.pid.tmp");
            let dir_tmp = base.path().join("temp.dir.tmp");
            let script = base.path().join("fake-sherpa.sh");
            let body = format!(
                "#!/bin/sh\n\
                 last=\"\"\n\
                 for a in \"$@\"; do last=\"$a\"; done\n\
                 echo $$ > \"{pid_tmp}\" && mv \"{pid_tmp}\" \"{pid}\"\n\
                 dirname \"$last\" > \"{dir_tmp}\" && mv \"{dir_tmp}\" \"{dir}\"\n\
                 exec sleep 60\n",
                pid_tmp = pid_tmp.display(),
                pid = pid_file.display(),
                dir_tmp = dir_tmp.display(),
                dir = dir_file.display(),
            );
            std::fs::write(&script, body).unwrap();
            let mut perms = std::fs::metadata(&script).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&script, perms).unwrap();

            let model = ResolvedModelFiles {
                kind: "whisper".to_string(),
                encoder: base.path().join("e.onnx"),
                decoder: base.path().join("d.onnx"),
                joiner: None,
                tokens: base.path().join("t.txt"),
            };
            let samples: Vec<i16> = vec![1000; 16_000];
            let (cancel_tx, cancel_rx) = watch::channel(false);
            let temp_parent = base.path().to_path_buf();
            let task = tokio::spawn(async move {
                transcribe_local_with_sherpa_in_temp(
                    Some(&temp_parent),
                    &script,
                    &model,
                    &samples,
                    "en",
                    cancel_rx,
                )
                .await
            });
            let mut guard = CancelOnDrop {
                tx: cancel_tx,
                abort: Some(task.abort_handle()),
            };

            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            while !pid_file.is_file() || !dir_file.is_file() {
                assert!(
                    tokio::time::Instant::now() < deadline,
                    "fake sherpa child did not write pid/dir markers"
                );
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            let pid_str = std::fs::read_to_string(&pid_file).unwrap();
            let pid: i32 = pid_str.trim().parse().unwrap();
            let wav_dir = PathBuf::from(std::fs::read_to_string(&dir_file).unwrap().trim());
            assert!(
                !wav_dir.as_os_str().is_empty() && wav_dir.is_dir(),
                "temp WAV dir should be non-empty and exist while child runs: {wav_dir:?}"
            );

            guard.tx.send(true).unwrap();
            guard.abort = None;
            let res = tokio::time::timeout(Duration::from_secs(10), task)
                .await
                .expect("transcription cancel timed out")
                .unwrap();
            assert!(
                matches!(&res, Err(CoreError::InvalidInput(msg)) if msg == "Transcription cancelled"),
                "unexpected result: {res:?}"
            );
            assert!(
                !wav_dir.exists(),
                "temp WAV dir must be removed after child is killed"
            );
            // SAFETY: kill(pid, 0) only probes process existence without delivering a signal.
            let alive = unsafe { libc::kill(pid, 0) == 0 };
            assert!(!alive, "child process {pid} must be terminated and reaped");
        }
    }

    async fn read_http_request(socket: &mut tokio::net::TcpStream) {
        use tokio::io::AsyncReadExt;

        const MAX_REQ_BYTES: usize = 256 * 1024;
        let mut buf = Vec::with_capacity(4096);
        let mut tmp = [0u8; 4096];
        let mut header_end: Option<usize> = None;
        let mut content_length: usize = 0;

        loop {
            if buf.len() >= MAX_REQ_BYTES {
                break;
            }
            let Ok(Ok(n)) =
                tokio::time::timeout(Duration::from_secs(10), socket.read(&mut tmp)).await
            else {
                break;
            };
            if n == 0 {
                break;
            }
            let keep = n.min(MAX_REQ_BYTES - buf.len());
            buf.extend_from_slice(&tmp[..keep]);

            if header_end.is_none() {
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    let end = pos + 4;
                    let headers = String::from_utf8_lossy(&buf[..pos]);
                    for line in headers.lines() {
                        if let Some((name, val)) = line.split_once(':') {
                            if name.trim().eq_ignore_ascii_case("content-length") {
                                content_length = val
                                    .trim()
                                    .parse::<usize>()
                                    .unwrap_or(0)
                                    .min(MAX_REQ_BYTES.saturating_sub(end));
                            }
                        }
                    }
                    header_end = Some(end);
                }
            }
            if let Some(end) = header_end {
                if buf.len() >= end.saturating_add(content_length) {
                    break;
                }
            }
        }
    }

    async fn spawn_one_shot_http_server(
        response: String,
    ) -> (
        u16,
        std::sync::Arc<std::sync::atomic::AtomicBool>,
        tokio::task::JoinHandle<()>,
    ) {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;
        use tokio::io::AsyncWriteExt;

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let hit = Arc::new(AtomicBool::new(false));
        let hit_task = Arc::clone(&hit);
        let handle = tokio::spawn(async move {
            if let Ok((mut socket, _)) = listener.accept().await {
                hit_task.store(true, Ordering::Release);
                read_http_request(&mut socket).await;
                let _ = socket.write_all(response.as_bytes()).await;
                let _ = socket.flush().await;
            }
        });
        (port, hit, handle)
    }

    #[test]
    fn validate_stt_redirect_blocks_downgrade_and_cross_zone_ssrf() {
        let remote_https = Url::parse("https://remote.example.com/v1/audio/transcriptions").unwrap();
        let remote_cdn = Url::parse("https://cdn.example.com/v1/audio/transcriptions").unwrap();
        let local_http = Url::parse("http://127.0.0.1:8080/v1/audio/transcriptions").unwrap();
        let local_http_2 = Url::parse("http://127.0.0.1:9090/ok").unwrap();

        // Unspecified addresses must remain rejected by validate_api_url directly.
        assert!(validate_api_url("http://0.0.0.0:8080/v1/audio/transcriptions").is_err());
        assert!(validate_api_url("http://[::]:8080/v1/audio/transcriptions").is_err());

        // Negative cases: HTTPS downgrade, cross-zone SSRF, remote plain HTTP.
        for bad in [
            "http://127.0.0.1:8080/leak",
            "http://192.168.1.10:8080/leak",
            "http://169.254.169.254/latest/meta-data",
            "https://127.0.0.1:8080/leak",
            "https://192.168.1.10:8080/leak",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]:8080/leak",
            "https://localhost/leak",
            "https://localhost./leak",
            "https://a.localhost/leak",
            "https://a.localhost./leak",
            "https://0.0.0.0/leak",
            "https://[::]/leak",
            "https://[::ffff:0.0.0.0]/leak",
            "https://[::ffff:127.0.0.1]:8080/leak",
            "https://[::ffff:169.254.169.254]/latest/meta-data",
            "https://10.0.0.1/leak",
            "https://172.16.0.1/leak",
            "https://[fc00::1]/leak",
            "https://[fe80::1]/leak",
            "http://remote.example.com/leak",
        ] {
            let next = Url::parse(bad).unwrap();
            assert!(
                validate_stt_redirect(std::slice::from_ref(&remote_https), &next).is_err(),
                "expected redirect {remote_https} -> {next} to be refused"
            );
        }

        // Multi-hop: downgrade after an intermediate HTTPS hop or SSRF across any hop in chain.
        assert!(validate_stt_redirect(
            &[local_http.clone(), remote_https.clone()],
            &local_http_2,
        )
        .is_err());
        assert!(validate_stt_redirect(
            &[local_http.clone(), remote_https.clone()],
            &Url::parse("https://169.254.169.254/latest/meta-data").unwrap(),
        )
        .is_err());
        assert!(validate_stt_redirect(
            &[remote_https.clone(), remote_cdn.clone()],
            &Url::parse("https://127.0.0.1:8443/leak").unwrap(),
        )
        .is_err());

        // Isolated HTTPS -> HTTP downgrade on loopback (not covered by remote/SSRF checks).
        let local_https = Url::parse("https://127.0.0.1:8443/start").unwrap();
        let local_http_downgrade = Url::parse("http://127.0.0.1:8080/next").unwrap();
        assert!(
            validate_stt_redirect(
                std::slice::from_ref(&local_https),
                &local_http_downgrade,
            )
            .is_err(),
            "expected loopback HTTPS -> HTTP downgrade to be refused"
        );

        // Positive cases.
        assert!(validate_stt_redirect(std::slice::from_ref(&remote_https), &remote_cdn).is_ok());
        assert!(validate_stt_redirect(std::slice::from_ref(&local_http), &local_http_2).is_ok());
    }

    #[tokio::test]
    async fn stt_redirect_to_http_is_refused() {
        use std::sync::atomic::Ordering;

        let samples: Vec<i16> = vec![1000; 1600];

        // 1) 307 redirect from loopback HTTP to remote plain HTTP must be refused by validate_api_url.
        let (redir_http_port, redir_http_hit, redir_http_task) = spawn_one_shot_http_server(
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://198.51.100.1:9/leak\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_string(),
        )
        .await;
        let (_tx1, rx1) = watch::channel(false);
        let err = tokio::time::timeout(
            Duration::from_secs(10),
            transcribe_openai_compatible(
                &format!("http://127.0.0.1:{redir_http_port}/v1/audio/transcriptions"),
                "whisper-1",
                "en",
                "sk-test-secret",
                &samples,
                rx1,
            ),
        )
        .await
        .expect("redirect refusal should not hang")
        .expect_err("redirect to remote HTTP must be refused");
        assert!(redir_http_hit.load(Ordering::Acquire));
        tokio::time::timeout(Duration::from_secs(10), redir_http_task)
            .await
            .expect("redir_http_task timed out")
            .unwrap();
        let msg = err.to_string();
        assert!(
            msg.contains("HTTP is only allowed for localhost or private LAN endpoints"),
            "unexpected error for remote HTTP redirect: {msg}"
        );
        assert!(!msg.contains("sk-test-secret"));

        // 2) 308 redirect carrying embedded credentials must be refused before connecting to target.
        let (sink_port, sink_hit, sink_task) = spawn_one_shot_http_server(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 14\r\nConnection: close\r\n\r\n{\"text\":\"bad\"}".to_string(),
        )
        .await;
        let (redir_cred_port, redir_cred_hit, redir_cred_task) = spawn_one_shot_http_server(
            format!(
                "HTTP/1.1 308 Permanent Redirect\r\nLocation: http://user:pass@127.0.0.1:{sink_port}/leak\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            ),
        )
        .await;
        let (_tx2, rx2) = watch::channel(false);
        let cred_err = tokio::time::timeout(
            Duration::from_secs(10),
            transcribe_openai_compatible(
                &format!("http://127.0.0.1:{redir_cred_port}/v1/audio/transcriptions"),
                "whisper-1",
                "en",
                "sk-test-secret",
                &samples,
                rx2,
            ),
        )
        .await
        .expect("credentialed redirect refusal should not hang")
        .expect_err("redirect with embedded credentials must be refused");
        assert!(redir_cred_hit.load(Ordering::Acquire));
        tokio::time::timeout(Duration::from_secs(10), redir_cred_task)
            .await
            .expect("redir_cred_task timed out")
            .unwrap();
        sink_task.abort();
        let _ = tokio::time::timeout(Duration::from_secs(10), sink_task)
            .await
            .expect("sink_task abort timed out");
        assert!(
            !sink_hit.load(Ordering::Acquire),
            "target must not receive WAV payload on refused redirect"
        );
        assert!(
            cred_err.to_string().contains("must not embed credentials"),
            "unexpected error for credentialed redirect: {cred_err}"
        );

        // 3) Valid 307 redirect to loopback HTTP still succeeds.
        let (ok_port, ok_hit, ok_task) = spawn_one_shot_http_server(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"text\":\"good\"}".to_string(),
        )
        .await;
        let (ok_redir_port, ok_redir_hit, ok_redir_task) = spawn_one_shot_http_server(format!(
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:{ok_port}/ok\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        ))
        .await;
        let (_tx3, rx3) = watch::channel(false);
        let transcript = tokio::time::timeout(
            Duration::from_secs(10),
            transcribe_openai_compatible(
                &format!("http://127.0.0.1:{ok_redir_port}/start"),
                "whisper-1",
                "en",
                "sk-test-secret",
                &samples,
                rx3,
            ),
        )
        .await
        .expect("valid local redirect should not hang")
        .expect("valid local redirect must succeed");
        assert!(ok_redir_hit.load(Ordering::Acquire));
        tokio::time::timeout(Duration::from_secs(10), ok_redir_task)
            .await
            .expect("ok_redir_task timed out")
            .unwrap();
        tokio::time::timeout(Duration::from_secs(10), ok_task)
            .await
            .expect("ok_task timed out")
            .unwrap();
        assert!(ok_hit.load(Ordering::Acquire));
        assert_eq!(transcript, "good");
    }
}
