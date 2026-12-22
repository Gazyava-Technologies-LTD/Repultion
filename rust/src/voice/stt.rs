use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::LazyLock;
use std::time::Duration;

use regex::Regex;
use tokio::process::Command;
use tokio::sync::watch;
use url::{Host, Url};

use crate::error::{CoreError, CoreResult};

use super::audio::{encode_wav_pcm16_mono, split_pcm_chunks, VOICE_SAMPLE_RATE};
use super::models::{sherpa_lib_dirs, ResolvedModelFiles};

const LOCAL_STT_TIMEOUT: Duration = Duration::from_secs(120);
const API_STT_TIMEOUT: Duration = Duration::from_secs(60);
const WHISPER_MAX_CHUNK_SECS: usize = 28;
const NEMO_MAX_CHUNK_SECS: usize = 120;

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
    mut cancel_rx: watch::Receiver<bool>,
) -> CoreResult<String> {
    let temp = tempfile::Builder::new()
        .prefix("agy-voice-")
        .tempdir()
        .map_err(CoreError::Io)?;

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
    cmd.args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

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
    #[cfg(target_os = "windows")]
    cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW

    if *cancel_rx.borrow() {
        return Err(CoreError::InvalidInput(
            "Transcription cancelled".to_string(),
        ));
    }

    let output = tokio::select! {
        biased;
        _ = cancel_rx.changed() => {
            return Err(CoreError::InvalidInput("Transcription cancelled".to_string()));
        }
        res = tokio::time::timeout(LOCAL_STT_TIMEOUT, cmd.output()) => {
            match res {
                Ok(Ok(out)) => out,
                Ok(Err(err)) => {
                    return Err(CoreError::Io(std::io::Error::new(
                        err.kind(),
                        format!("Failed to run speech engine: {err}"),
                    )));
                }
                Err(_) => {
                    return Err(CoreError::Transport(
                        "Local speech transcription timed out.".to_string(),
                    ));
                }
            }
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
            let allowed = url.host().is_some_and(|host| match host {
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
            });
            if !allowed {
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

    let client = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .timeout(API_STT_TIMEOUT)
        .user_agent("Repultion/0.2.0")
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
        res = req.send() => res.map_err(|e| {
            CoreError::Transport(redact_secret(&format!("Transcription request failed: {e}"), api_key))
        })?,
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
}
