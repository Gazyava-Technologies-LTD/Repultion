use std::borrow::Cow;
use std::fmt::{self, Write as _};
use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use once_cell::sync::Lazy;
use regex::{Captures, Regex};

use crate::config::resolve_data_dir;
use crate::lock_or_recover;

const MAX_LOG_FILE_BYTES: u64 = 2 * 1024 * 1024;
const MAX_LOG_ENTRY_BYTES: usize = 16 * 1024;
const LOG_CHANNEL_CAPACITY: usize = 1024;
const TRUNCATED: &str = " [truncated]\n";
const FREEZE_THRESHOLD_MS: u64 = 5_000;
const FREEZE_REPEAT_MS: u64 = 15_000;
const SLOW_FFI_WARN_MS: u64 = 250;

static MONO_EPOCH: Lazy<Instant> = Lazy::new(Instant::now);

static LOG_FILE_STATE: Lazy<Mutex<LogFileState>> =
    Lazy::new(|| Mutex::new(LogFileState::default()));
static LOG_WRITE: Mutex<()> = Mutex::new(());
static LOG_WRITER: Lazy<Mutex<LogWriter>> = Lazy::new(|| Mutex::new(LogWriter::new(MAX_LOG_FILE_BYTES)));
static LOG_TX: OnceLock<mpsc::SyncSender<LogCmd>> = OnceLock::new();
static DROPPED_LOG_LINES: AtomicU64 = AtomicU64::new(0);
static WRITER_FAILED: AtomicBool = AtomicBool::new(false);

static LAST_HEARTBEAT_MS: AtomicU64 = AtomicU64::new(0);
static WATCHDOG_PAUSED: AtomicBool = AtomicBool::new(false);
static FREEZE_ACTIVE: AtomicBool = AtomicBool::new(false);
static FREEZE_STARTED_MS: AtomicU64 = AtomicU64::new(0);

static LAST_BREADCRUMB: Lazy<Mutex<String>> = Lazy::new(|| Mutex::new(String::new()));
static ACTIVE_FFI: Lazy<Mutex<Option<(&'static str, u64)>>> = Lazy::new(|| Mutex::new(None));
static WATCHDOG_THREAD: Mutex<Option<Watchdog>> = Mutex::new(None);

static COOKIE_HEADER_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?i)(\b(?:set-)?cookie[ \t]*:[ \t]*)[^ \t\r\n](?:[^\r\n]|\r+[^\r\n])*")
        .expect("cookie regex")
});
static BEARER_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?i)\bBearer(?:[ \t]+|%20)(?:[A-Za-z0-9._~+/=-]|%[0-9A-Fa-f]{2})+")
        .expect("bearer regex")
});
static GOOGLE_API_KEY_RE: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"\bAIza[0-9A-Za-z\-_]{20,}").expect("api key regex"));
static GOOGLE_OAUTH_TOKEN_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"\bya29\.(?:[A-Za-z0-9._~+/=-]|%[0-9A-Fa-f]{2})+").expect("oauth token regex")
});
static GOOGLE_REFRESH_TOKEN_RE: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"\b1//0[\w-]+").expect("refresh token regex"));
static GOOGLE_OAUTH_CODE_RE: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"\b4/0A[\w-]+").expect("oauth code regex"));
static GITHUB_TOKEN_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"\b(?:gh[pousr]_[A-Za-z0-9_]{4,}|github_pat_[A-Za-z0-9_]{4,})")
        .expect("github token regex")
});
static QUERY_PARAM_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)([?&](?:code_challenge|access_token|refresh_token|code|state)=)[^&\s#"'<>\\]+"#)
        .expect("query param regex")
});
static AUTH_SCHEME_PREFIX_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?i)^(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20)")
        .expect("auth scheme prefix regex")
});
static QUOTED_SENSITIVE_ESCAPED_DQ_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)(\b(?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)(?:\\?")?[ \t]*[:=][ \t]*\\")((?:\\\\\\\\|\\\\\\"|\\\\[^"\\\r\n]|\\[^"\\\r\n]|[^"\\\r\n])*)(\\"|\\\\$|[\r\n]|$)"#)
        .expect("escaped quoted sensitive regex")
});
static QUOTED_SENSITIVE_DQ_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)(\b(?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)"?[ \t]*[:=][ \t]*")((?:\\.|[^"\\\r\n])*)("|[\r\n]|$)"#)
        .expect("double-quoted sensitive regex")
});
static QUOTED_SENSITIVE_SQ_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)(\b(?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)'?[ \t]*[:=][ \t]*')((?:\\.|[^'\\\r\n])*)('|[\r\n]|$)"#)
        .expect("single-quoted sensitive regex")
});
static SENSITIVE_FIELD_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(
        r#"(?i)\b((?:[A-Za-z0-9_]*(?:api[_-]?key|password|token|secret)|(?:csrf|access|refresh|id|auth)[_-]?token|client[_-]?secret|(?:set[_-]?)?cookie|authorization|passphrase|pass|pwd)(?:\\?["'])?[ \t]*[:=][ \t]*(?:\\?["'])?)((?:(?:Bearer|Basic|Token|ApiKey)(?:[ \t]+|%20))?)(?:[^\s"',}\]\)>&;#\\]|\\[^"'\s])+"#,
    )
    .expect("sensitive field regex")
});
static EMAIL_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(
        r"\b[A-Za-z0-9_%+-](?:[A-Za-z0-9._%+-]{0,62}[A-Za-z0-9_%+-])?@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.){1,16}[A-Za-z]{2,24}\b",
    )
    .expect("email regex")
});

enum LogCmd {
    Write { path: PathBuf, entry: String },
    Flush(mpsc::SyncSender<()>),
}

struct OpenLog {
    path: PathBuf,
    file: File,
    len: u64,
}

struct LogWriter {
    open: Option<OpenLog>,
    max_bytes: u64,
}

impl LogWriter {
    const fn new(max_bytes: u64) -> Self {
        Self {
            open: None,
            max_bytes,
        }
    }

    fn open_fresh(path: &Path) -> Option<OpenLog> {
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .ok()?;
        let len = file.metadata().map(|m| m.len()).unwrap_or(0);
        Some(OpenLog {
            path: path.to_path_buf(),
            file,
            len,
        })
    }

    fn rotate(path: &Path, mut file: File) -> Option<OpenLog> {
        let _ = file.flush();
        drop(file);
        let prev = path.with_file_name("agy_client.prev.log");
        match fs::rename(path, &prev) {
            Ok(()) => Self::open_fresh(path),
            Err(err) => {
                // Truncate the active log instead of growing unboundedly if rename fails
                // (e.g. locked target on Windows or directory collision). Log directly to
                // avoid recursing into log_line.
                if let Some(parent) = path.parent() {
                    let _ = fs::create_dir_all(parent);
                }
                // Rust's OpenOptions rejects `.append(true).truncate(true)` with EINVAL, so
                // truncate first with write+truncate, then reopen in append mode.
                {
                    let truncated = OpenOptions::new()
                        .create(true)
                        .write(true)
                        .truncate(true)
                        .open(path)
                        .ok()?;
                    let _ = truncated.set_len(0);
                }
                let mut reopened = OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(path)
                    .ok()?;
                let note = format_entry(
                    "WARN",
                    "DIAG_LOG",
                    &format!(
                        "log rotation rename failed ({} -> {}): {err}; truncated active log",
                        path.display(),
                        prev.display()
                    ),
                );
                if reopened.write_all(note.as_bytes()).is_err() {
                    return None;
                }
                Some(OpenLog {
                    path: path.to_path_buf(),
                    file: reopened,
                    len: note.len() as u64,
                })
            }
        }
    }

    fn write(&mut self, path: &Path, entry: &str) {
        if self.open.as_ref().is_some_and(|open| open.path != path) {
            if let Some(mut old) = self.open.take() {
                let _ = old.file.flush();
            }
        }
        if self.open.is_none() {
            self.open = Self::open_fresh(path);
        }
        if self
            .open
            .as_ref()
            .is_some_and(|open| open.len.saturating_add(entry.len() as u64) > self.max_bytes)
        {
            if let Some(old) = self.open.take() {
                self.open = Self::rotate(path, old.file);
            }
        }
        let Some(open) = self.open.as_mut() else {
            return;
        };
        if open.file.write_all(entry.as_bytes()).is_ok() {
            open.len = open.len.saturating_add(entry.len() as u64);
        } else {
            self.open = None;
        }
    }

    fn flush(&mut self) {
        if let Some(open) = self.open.as_mut() {
            let _ = open.file.flush();
        }
    }
}

fn apply_replace<'a, F>(input: Cow<'a, str>, re: &Regex, replacer: F) -> Cow<'a, str>
where
    F: regex::Replacer,
{
    match input {
        Cow::Borrowed(s) => re.replace_all(s, replacer),
        Cow::Owned(s) => match re.replace_all(&s, replacer) {
            Cow::Borrowed(_) => Cow::Owned(s),
            Cow::Owned(next) => Cow::Owned(next),
        },
    }
}

fn is_password_like_prefix(prefix: &str) -> bool {
    let key = prefix
        .trim_end_matches([' ', '\t', ':', '=', '"', '\'', '\\'])
        .to_ascii_lowercase();
    key.ends_with("password") || matches!(key.as_str(), "passphrase" | "pass" | "pwd")
}

fn redact_quoted_sensitive(caps: &Captures<'_>) -> String {
    let full = caps.get(0).map_or("", |m| m.as_str());
    let prefix = caps.get(1).map_or("", |m| m.as_str());
    let value = caps.get(2).map_or("", |m| m.as_str());
    let close = caps.get(3).map_or("", |m| m.as_str());
    if value.is_empty() || value == "[REDACTED]" || value == "[REDACTED_API_KEY]" {
        return full.to_owned();
    }
    if !is_password_like_prefix(prefix) {
        if let Some(m) = AUTH_SCHEME_PREFIX_RE.find(value) {
            let scheme = m.as_str();
            let rest = &value[m.end()..];
            if rest.is_empty() || rest == "[REDACTED]" {
                return full.to_owned();
            }
            return format!("{prefix}{scheme}[REDACTED]{close}");
        }
    }
    format!("{prefix}[REDACTED]{close}")
}

fn redact_emails(input: Cow<'_, str>) -> Cow<'_, str> {
    if !input.contains('@') {
        return input;
    }
    let src = input.as_ref();
    let mut result: Option<String> = None;
    let mut last_end = 0;
    for m in EMAIL_RE.find_iter(src) {
        let email = m.as_str();
        let after = src.as_bytes().get(m.end());
        if after == Some(&b':') && email.len() >= 4 && email[..4].eq_ignore_ascii_case("git@") {
            continue;
        }
        let buf = result.get_or_insert_with(|| String::with_capacity(src.len()));
        buf.push_str(&src[last_end..m.start()]);
        buf.push_str("[REDACTED_EMAIL]");
        last_end = m.end();
    }
    match result {
        None => input,
        Some(mut buf) => {
            buf.push_str(&src[last_end..]);
            Cow::Owned(buf)
        }
    }
}

/// Masks sensitive tokens, credentials, cookies, OAuth parameters, and email addresses.
/// Shares the same rule set as Dart's `redactSupportLogLine`.
pub fn redact_line(s: &str) -> Cow<'_, str> {
    let out = Cow::Borrowed(s);
    let out = apply_replace(out, &COOKIE_HEADER_RE, |caps: &Captures<'_>| {
        let full = caps.get(0).map_or("", |m| m.as_str());
        let prefix = caps.get(1).map_or("", |m| m.as_str());
        if full[prefix.len()..].trim_end_matches([' ', '\t']) == "[REDACTED]" {
            full.to_owned()
        } else {
            format!("{prefix}[REDACTED]")
        }
    });
    let out = apply_replace(out, &BEARER_RE, "Bearer [REDACTED]");
    let out = apply_replace(out, &GOOGLE_API_KEY_RE, "[REDACTED_API_KEY]");
    let out = apply_replace(out, &GOOGLE_OAUTH_TOKEN_RE, "[REDACTED]");
    let out = apply_replace(out, &GITHUB_TOKEN_RE, "[REDACTED]");
    let out = apply_replace(out, &QUERY_PARAM_RE, |caps: &Captures<'_>| {
        let full = caps.get(0).map_or("", |m| m.as_str());
        let prefix = caps.get(1).map_or("", |m| m.as_str());
        if full[prefix.len()..].starts_with("[REDACTED") {
            full.to_owned()
        } else {
            format!("{prefix}[REDACTED]")
        }
    });
    let out = apply_replace(
        out,
        &QUOTED_SENSITIVE_ESCAPED_DQ_RE,
        redact_quoted_sensitive,
    );
    let out = apply_replace(out, &QUOTED_SENSITIVE_DQ_RE, redact_quoted_sensitive);
    let out = apply_replace(out, &QUOTED_SENSITIVE_SQ_RE, redact_quoted_sensitive);
    let out = apply_replace(out, &SENSITIVE_FIELD_RE, |caps: &Captures<'_>| {
        let full = caps.get(0).map_or("", |m| m.as_str());
        let prefix = caps.get(1).map_or("", |m| m.as_str());
        let scheme = caps.get(2).map_or("", |m| m.as_str());
        if full[prefix.len() + scheme.len()..].starts_with("[REDACTED") {
            full.to_owned()
        } else {
            format!("{prefix}{scheme}[REDACTED]")
        }
    });
    let out = apply_replace(out, &GOOGLE_REFRESH_TOKEN_RE, "[REDACTED]");
    let out = apply_replace(out, &GOOGLE_OAUTH_CODE_RE, "[REDACTED]");
    redact_emails(out)
}

fn log_sender() -> &'static mpsc::SyncSender<LogCmd> {
    LOG_TX.get_or_init(|| {
        let (tx, rx) = mpsc::sync_channel::<LogCmd>(LOG_CHANNEL_CAPACITY);
        if let Err(err) = std::thread::Builder::new()
            .name("agy-log-writer".to_string())
            .spawn(move || {
                while let Ok(cmd) = rx.recv() {
                    match cmd {
                        LogCmd::Write { path, entry } => {
                            let dropped = DROPPED_LOG_LINES.swap(0, Ordering::Relaxed);
                            if dropped > 0 {
                                let note = format_entry(
                                    "WARN",
                                    "DIAG_LOG",
                                    &format!("dropped {dropped} log lines (writer queue full)"),
                                );
                                write_raw_to_path(&path, &note);
                            }
                            write_raw_to_path(&path, &entry);
                        }
                        LogCmd::Flush(ack) => {
                            let dropped = DROPPED_LOG_LINES.swap(0, Ordering::Relaxed);
                            if dropped > 0 {
                                if let Some(path) = current_log_path() {
                                    let note = format_entry(
                                        "WARN",
                                        "DIAG_LOG",
                                        &format!("dropped {dropped} log lines (writer queue full)"),
                                    );
                                    write_raw_to_path(&path, &note);
                                }
                            }
                            let _write = LOG_WRITE
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            LOG_WRITER
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .flush();
                            let _ = ack.send(());
                        }
                    }
                }
            })
        {
            if !WRITER_FAILED.swap(true, Ordering::Relaxed) {
                eprintln!("[WARN] [DIAG_LOG] failed to spawn log writer thread: {err}");
            }
        }
        tx
    })
}

/// Flushes queued diagnostic log entries on the background writer thread.
pub fn flush() {
    let Some(sender) = LOG_TX.get() else {
        return;
    };
    let (ack_tx, ack_rx) = mpsc::sync_channel(1);
    let deadline = Instant::now() + Duration::from_millis(200);
    let cmd = LogCmd::Flush(ack_tx);
    let mut pending = Some(cmd);
    loop {
        let Some(next) = pending.take() else {
            break;
        };
        match sender.try_send(next) {
            Ok(()) => {
                let _ = ack_rx.recv_timeout(Duration::from_secs(2));
                break;
            }
            Err(mpsc::TrySendError::Full(returned)) => {
                if Instant::now() >= deadline {
                    break;
                }
                pending = Some(returned);
                std::thread::sleep(Duration::from_millis(1));
            }
            Err(mpsc::TrySendError::Disconnected(_)) => break,
        }
    }
}

struct Watchdog {
    stop: Arc<(Mutex<bool>, Condvar)>,
    handle: JoinHandle<()>,
}

impl Watchdog {
    fn stop(self) {
        let (stopped, wake) = &*self.stop;
        *lock_or_recover(stopped) = true;
        wake.notify_all();
        if self.handle.thread().id() != std::thread::current().id() {
            let _ = self.handle.join();
        }
    }
}

#[derive(Default)]
struct LogFileState {
    path: Option<PathBuf>,
}

fn mono_ms() -> u64 {
    MONO_EPOCH.elapsed().as_millis() as u64
}

/// Formats the current UTC wall clock as `YYYY-MM-DDTHH:MM:SS.mmmZ` without extra crates.
fn format_utc_now() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let total_secs = dur.as_secs();
    let millis = dur.subsec_millis();
    format_unix_millis(total_secs, millis)
}

fn format_unix_millis(total_secs: u64, millis: u32) -> String {
    let days = (total_secs / 86_400) as i64;
    let sod = total_secs % 86_400;
    let hour = sod / 3_600;
    let minute = (sod % 3_600) / 60;
    let second = sod % 60;

    // Howard Hinnant's civil_from_days algorithm (UTC Gregorian calendar).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

pub fn default_log_path(override_dir: Option<&Path>) -> PathBuf {
    resolve_data_dir(override_dir)
        .join("logs")
        .join("agy_client.log")
}

pub fn init_log_path(override_dir: Option<&Path>) -> PathBuf {
    let path = default_log_path(override_dir);
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    LOG_FILE_STATE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .path = Some(path.clone());
    path
}

#[cfg(all(test, unix))]
static TEST_LOG_TAG_OVERRIDES: Lazy<Mutex<std::collections::HashMap<String, PathBuf>>> =
    Lazy::new(|| Mutex::new(std::collections::HashMap::new()));

#[cfg(all(test, unix))]
pub(crate) struct TestLogGuard {
    tag: String,
}

#[cfg(all(test, unix))]
impl Drop for TestLogGuard {
    fn drop(&mut self) {
        TEST_LOG_TAG_OVERRIDES
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&self.tag);
    }
}

#[cfg(all(test, unix))]
pub(crate) fn override_log_path_for_tag(
    dir: &Path,
    tag: impl Into<String>,
) -> (PathBuf, TestLogGuard) {
    let tag = tag.into();
    let path = default_log_path(Some(dir));
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    TEST_LOG_TAG_OVERRIDES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(tag.clone(), path.clone());
    (path, TestLogGuard { tag })
}

pub fn current_log_path() -> Option<PathBuf> {
    LOG_FILE_STATE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .path
        .clone()
}

fn write_raw_to_path(path: &Path, entry: &str) {
    let _write = LOG_WRITE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    LOG_WRITER
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .write(path, entry);
}

fn utf8_prefix(value: &str, max_bytes: usize) -> &str {
    let mut end = value.len().min(max_bytes);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    &value[..end]
}

fn format_entry(level: &str, tag: &str, message: &str) -> String {
    struct BoundedEntry(String);

    impl fmt::Write for BoundedEntry {
        fn write_str(&mut self, value: &str) -> fmt::Result {
            let remaining = MAX_LOG_ENTRY_BYTES - TRUNCATED.len() - self.0.len();
            let prefix = utf8_prefix(value, remaining);
            self.0.push_str(prefix);
            if prefix.len() == value.len() {
                Ok(())
            } else {
                Err(fmt::Error)
            }
        }
    }

    let ts = format_utc_now();
    let sanitized = message.trim_end_matches(['\r', '\n']);
    let mut lines = sanitized.split('\n').map(|line| {
        let trimmed = line.trim_end_matches('\r');
        // Bound input before running the redaction regex stack so huge single-line
        // entries do not scan megabytes that will be truncated anyway.
        let bounded = utf8_prefix(trimmed, MAX_LOG_ENTRY_BYTES + 1024);
        redact_line(bounded)
    });
    let first = lines.next().unwrap_or(Cow::Borrowed(""));
    let mut out = BoundedEntry(String::new());
    if writeln!(out, "[{ts}] [{level}] [{tag}] {first}")
        .and_then(|()| lines.try_for_each(|line| writeln!(out, "  | {line}")))
        .is_err()
    {
        out.0.push_str(TRUNCATED);
    }
    out.0
}

pub fn log_line(level: &str, tag: &str, message: &str) {
    #[cfg(all(test, unix))]
    if let Some(path) = TEST_LOG_TAG_OVERRIDES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(tag)
        .cloned()
    {
        write_raw_to_path(&path, &format_entry(level, tag, message));
        return;
    }
    if let Some(path) = current_log_path() {
        let entry = format_entry(level, tag, message);
        match log_sender().try_send(LogCmd::Write { path, entry }) {
            Ok(()) => {}
            Err(mpsc::TrySendError::Full(_)) => {
                DROPPED_LOG_LINES.fetch_add(1, Ordering::Relaxed);
            }
            Err(mpsc::TrySendError::Disconnected(_)) => {
                DROPPED_LOG_LINES.fetch_add(1, Ordering::Relaxed);
                if !WRITER_FAILED.swap(true, Ordering::Relaxed) {
                    eprintln!(
                        "[WARN] [DIAG_LOG] log writer thread disconnected; dropping log lines"
                    );
                }
            }
        }
    }
}

pub struct FfiCallGuard {
    fn_name: &'static str,
    started_ms: u64,
    track_slow: bool,
}

impl FfiCallGuard {
    pub fn enter(fn_name: &'static str) -> Self {
        let started_ms = mono_ms();
        let track_slow = !matches!(fn_name, "agy_core_free_string" | "agy_core_shutdown");
        if fn_name != "agy_core_free_string" {
            if let Ok(mut guard) = ACTIVE_FFI.try_lock() {
                *guard = Some((fn_name, started_ms));
            }
        }
        Self {
            fn_name,
            started_ms,
            track_slow,
        }
    }
}

impl Drop for FfiCallGuard {
    fn drop(&mut self) {
        if self.fn_name != "agy_core_free_string" {
            if let Ok(mut guard) = ACTIVE_FFI.try_lock() {
                if guard.is_some_and(|(name, _)| name == self.fn_name) {
                    *guard = None;
                }
            }
        }
        if self.track_slow {
            let elapsed = mono_ms().saturating_sub(self.started_ms);
            if elapsed >= SLOW_FFI_WARN_MS {
                log_line(
                    "WARN",
                    "SLOW_FFI",
                    &format!("{} took {}ms on caller thread", self.fn_name, elapsed),
                );
            }
        }
    }
}

pub fn record_heartbeat(breadcrumb: &str, paused: bool) {
    let now = mono_ms().max(1);
    let was_frozen = FREEZE_ACTIVE.swap(false, Ordering::SeqCst);
    let freeze_started = FREEZE_STARTED_MS.load(Ordering::Relaxed);
    WATCHDOG_PAUSED.store(paused, Ordering::SeqCst);
    LAST_HEARTBEAT_MS.store(now, Ordering::SeqCst);
    let breadcrumb = utf8_prefix(breadcrumb, MAX_LOG_ENTRY_BYTES);
    if !breadcrumb.is_empty() {
        if let Ok(mut guard) = LAST_BREADCRUMB.try_lock() {
            guard.clear();
            guard.push_str(breadcrumb);
        }
    }
    if was_frozen {
        let stalled = now.saturating_sub(freeze_started);
        log_line(
            "WARN",
            "UI_RECOVERED",
            &format!("UI heartbeat resumed after {stalled}ms (breadcrumb={breadcrumb})"),
        );
    }
}

pub fn start_watchdog<F>(snapshot_fn: F)
where
    F: Fn() -> String + Send + Sync + 'static,
{
    let stop = Arc::new((Mutex::new(false), Condvar::new()));
    let thread_stop = Arc::clone(&stop);
    let Ok(handle) = std::thread::Builder::new()
        .name("agy-watchdog".to_string())
        .spawn(move || {
            let mut last_report_ms: u64 = 0;
            let (stopped, wake) = &*thread_stop;
            loop {
                let (stopped, _) = wake
                    .wait_timeout_while(lock_or_recover(stopped), Duration::from_secs(1), |stop| !*stop)
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if *stopped {
                    break;
                }
                drop(stopped);
                if WATCHDOG_PAUSED.load(Ordering::Relaxed) {
                    continue;
                }
                let last_hb = LAST_HEARTBEAT_MS.load(Ordering::Relaxed);
                if last_hb == 0 {
                    continue;
                }
                let now = mono_ms();
                let stalled = now.saturating_sub(last_hb);
                if stalled < FREEZE_THRESHOLD_MS {
                    continue;
                }
                let first_report = !FREEZE_ACTIVE.swap(true, Ordering::SeqCst);
                if first_report {
                    FREEZE_STARTED_MS.store(last_hb, Ordering::Relaxed);
                } else if now.saturating_sub(last_report_ms) < FREEZE_REPEAT_MS {
                    continue;
                }
                last_report_ms = now;

                let active_ffi = match ACTIVE_FFI.try_lock() {
                    Ok(guard) => match *guard {
                        Some((name, since)) => {
                            format!("{name} ({}ms)", now.saturating_sub(since))
                        }
                        None => "none".to_string(),
                    },
                    Err(_) => "LOCKED".to_string(),
                };
                let breadcrumb = match LAST_BREADCRUMB.try_lock() {
                    Ok(guard) if !guard.is_empty() => guard.clone(),
                    Ok(_) => "<none>".to_string(),
                    Err(_) => "LOCKED".to_string(),
                };
                let snapshot = snapshot_fn();
                let snapshot = utf8_prefix(&snapshot, MAX_LOG_ENTRY_BYTES + TRUNCATED.len());
                log_line(
                    "ERROR",
                    "UI_FREEZE",
                    &format!(
                        "UI thread stalled for {stalled}ms | active_ffi={active_ffi} | breadcrumb={breadcrumb}\n{snapshot}"
                    ),
                );
            }
        }) else { return };
    let previous = lock_or_recover(&WATCHDOG_THREAD).replace(Watchdog { stop, handle });
    if let Some(previous) = previous {
        previous.stop();
    }
}

pub fn stop_watchdog() {
    let watchdog = lock_or_recover(&WATCHDOG_THREAD).take();
    if let Some(watchdog) = watchdog {
        watchdog.stop();
    }
    LAST_HEARTBEAT_MS.store(0, Ordering::SeqCst);
    FREEZE_ACTIVE.store(false, Ordering::SeqCst);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_utc_timestamps_accurately() {
        assert_eq!(format_unix_millis(0, 5), "1970-01-01T00:00:00.005Z");
        // 2026-12-18T14:36:28.123Z
        assert_eq!(
            format_unix_millis(1_797_604_588, 123),
            "2026-12-18T14:36:28.123Z"
        );
    }

    #[test]
    fn rotates_log_file_when_exceeding_max_size() {
        let dir = tempfile::tempdir().unwrap();
        let log_path = dir.path().join("agy_client.log");
        let prev = dir.path().join("agy_client.prev.log");
        fs::write(&prev, "older-entry\n").unwrap();
        let big = "x".repeat(MAX_LOG_FILE_BYTES as usize + 10);
        fs::write(&log_path, &big).unwrap();

        write_raw_to_path(&log_path, "fresh-entry\n");
        assert_eq!(fs::read_to_string(prev).unwrap(), big);
        assert_eq!(fs::read_to_string(&log_path).unwrap(), "fresh-entry\n");
    }

    #[test]
    fn oversized_entries_keep_utf8_and_cap_formatted_continuations() {
        for message in ["🦀".repeat(16_384), "🦀\n".repeat(16_384)] {
            let entry = format_entry("INFO", "TEST", &message);
            assert!(entry.len() <= 16 * 1024);
            assert!(entry.ends_with(" [truncated]\n"));
            assert!(entry.contains('🦀'));
        }
    }

    #[test]
    fn concurrent_appends_survive_rotation() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("agy_client.log");
        fs::write(&path, "x".repeat(MAX_LOG_FILE_BYTES as usize - 32) + "\n").unwrap();
        std::thread::scope(|scope| {
            for writer in 0..8 {
                let path = &path;
                scope.spawn(move || {
                    for line in 0..16 {
                        write_raw_to_path(path, &format!("entry-{writer}-{line}\n"));
                    }
                });
            }
        });
        let previous = fs::read_to_string(path.with_file_name("agy_client.prev.log")).unwrap();
        let active = fs::read_to_string(path).unwrap();
        let entries: std::collections::HashSet<_> =
            previous.lines().skip(1).chain(active.lines()).collect();
        assert_eq!(previous.lines().count() - 1 + active.lines().count(), 128);
        for writer in 0..8 {
            for line in 0..16 {
                assert!(entries.contains(format!("entry-{writer}-{line}").as_str()));
            }
        }
    }

    #[test]
    fn concurrent_watchdog_start_and_stop_allow_reentrant_shutdown() {
        struct StopOnDrop;
        impl Drop for StopOnDrop {
            fn drop(&mut self) {
                stop_watchdog();
            }
        }

        let (done, completed) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let callback = StopOnDrop;
            start_watchdog(move || {
                let _callback = &callback;
                String::new()
            });
            stop_watchdog();
            std::thread::scope(|scope| {
                for _ in 0..4 {
                    scope.spawn(|| {
                        for _ in 0..8 {
                            start_watchdog(String::new);
                            stop_watchdog();
                        }
                    });
                }
            });
            stop_watchdog();
            done.send(()).unwrap();
        });
        completed.recv_timeout(Duration::from_secs(5)).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn log_line_does_not_recurse_when_logger_mutexes_are_poisoned() {
        let dir = tempfile::tempdir().unwrap();
        let tag = format!("POISON_TEST_{}", uuid::Uuid::new_v4().simple());
        let (log_path, _guard) = override_log_path_for_tag(dir.path(), &tag);

        let _ = std::thread::spawn(|| {
            let _state = LOG_FILE_STATE
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            panic!("poison LOG_FILE_STATE");
        })
        .join();
        let _ = std::thread::spawn(|| {
            let _write = LOG_WRITE
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            panic!("poison LOG_WRITE");
        })
        .join();

        assert!(LOG_FILE_STATE.is_poisoned());
        assert!(LOG_WRITE.is_poisoned());

        let _ = current_log_path();
        log_line("ERROR", &tag, "after-logger-poison");

        let other = Arc::new(Mutex::new(1u8));
        let other_clone = Arc::clone(&other);
        let _ = std::thread::spawn(move || {
            let _guard = lock_or_recover(&other_clone);
            panic!("poison other mutex");
        })
        .join();
        assert_eq!(*lock_or_recover(&other), 1);

        let contents = fs::read_to_string(&log_path).unwrap();
        assert!(
            contents.contains(&format!("[{tag}] after-logger-poison")),
            "expected entry to be written despite poisoned logger mutexes, got:\n{contents}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn log_writer_keeps_file_open_and_rotates_by_counter() {
        let dir = tempfile::tempdir().unwrap();
        let log_path = dir.path().join("agy_client.log");
        write_raw_to_path(&log_path, "first\n");
        assert!(log_path.exists());

        // Unlink the path while the writer should still hold the open File descriptor.
        fs::remove_file(&log_path).unwrap();
        write_raw_to_path(&log_path, "second\n");
        assert!(
            !log_path.exists(),
            "expected writer to keep log File open instead of reopening per write"
        );

        // Rotate by tracked byte counter when exceeding MAX_LOG_FILE_BYTES.
        let rotate_dir = tempfile::tempdir().unwrap();
        let rotate_path = rotate_dir.path().join("agy_client.log");
        let prev = rotate_dir.path().join("agy_client.prev.log");
        let chunk = "a".repeat(MAX_LOG_ENTRY_BYTES - 1) + "\n";
        let writes = (MAX_LOG_FILE_BYTES as usize / chunk.len()) + 2;
        for _ in 0..writes {
            write_raw_to_path(&rotate_path, &chunk);
        }
        assert!(prev.exists(), "expected rotation to create agy_client.prev.log");
        assert!(
            fs::metadata(&rotate_path).unwrap().len() <= MAX_LOG_FILE_BYTES,
            "active log exceeded MAX_LOG_FILE_BYTES after rotation"
        );
    }

    #[test]
    fn failed_rename_truncates_instead_of_growing() {
        let dir = tempfile::tempdir().unwrap();
        let log_path = dir.path().join("agy_client.log");
        let prev = dir.path().join("agy_client.prev.log");
        // Non-empty directory guarantees fs::rename(file, prev) fails on Unix and Windows.
        fs::create_dir(&prev).unwrap();
        fs::write(prev.join("blocker"), "locked").unwrap();

        let big = "x".repeat(MAX_LOG_FILE_BYTES as usize + 128);
        fs::write(&log_path, &big).unwrap();

        write_raw_to_path(&log_path, "fresh-entry\n");

        let len = fs::metadata(&log_path).unwrap().len();
        assert!(
            len < MAX_LOG_FILE_BYTES,
            "expected active log to be truncated when rename fails, got {len} bytes"
        );
        let contents = fs::read_to_string(&log_path).unwrap();
        assert!(
            contents.contains("fresh-entry\n"),
            "expected new entry after truncate, got:\n{contents}"
        );
        assert!(
            contents.contains("DIAG_LOG") && contents.contains("rename"),
            "expected rename failure warning to be logged without recursion, got:\n{contents}"
        );
    }

    #[test]
    fn ui_freeze_snapshot_masks_oauth_url() {
        let dir = tempfile::tempdir().unwrap();
        let service = crate::service::AgyService::new_with_data_dir(dir.path().to_path_buf());
        let oauth_line = "ANTIGRAVITY_OPEN_URL: https://accounts.google.com/o/oauth2/auth?client_id=cid&code=4/0AeanSecretCode123&state=oauthState999&code_challenge=chalSecretXYZ&access_token=ya29.tokSecret&refresh_token=1//0gAbCSecret99";
        service.append_log_for_test(oauth_line);

        let snapshot = service.diagnostic_snapshot();
        for secret in [
            "4/0AeanSecretCode123",
            "oauthState999",
            "chalSecretXYZ",
            "ya29.tokSecret",
            "1//0gAbCSecret99",
        ] {
            assert!(
                !snapshot.contains(secret),
                "expected snapshot to mask {secret}, got:\n{snapshot}"
            );
        }
        assert!(
            snapshot.contains("[REDACTED]"),
            "expected [REDACTED] placeholder in snapshot, got:\n{snapshot}"
        );
        assert_eq!(redact_line("Cookie: SID=abc; HSID=def"), "Cookie: [REDACTED]");
        assert_eq!(redact_line("Cookie: [REDACTED]"), "Cookie: [REDACTED]");
        assert_eq!(
            redact_line("Cookie: [REDACTED]; SID=secret123"),
            "Cookie: [REDACTED]"
        );
        assert_eq!(
            redact_line(r#"{"refresh_token":"1//0gAbC+123/456="}"#),
            r#"{"refresh_token":"[REDACTED]"}"#
        );
        assert_eq!(redact_line("password=hunter2"), "password=[REDACTED]");
        assert_eq!(
            redact_line(r#"{"password":"my secret passphrase"}"#),
            r#"{"password":"[REDACTED]"}"#
        );
        assert_eq!(
            redact_line(r#"payload="{\"passphrase\":\"one two three\"}""#),
            r#"payload="{\"passphrase\":\"[REDACTED]\"}""#
        );
        assert_eq!(
            redact_line(r#"payload="{\"password\":\"abc\\\"def\",\"next\":\"ok\"}""#),
            r#"payload="{\"password\":\"[REDACTED]\",\"next\":\"ok\"}""#
        );
        assert_eq!(
            redact_line(r#"payload="{\"password\":\"abc\\\\\"}"#),
            r#"payload="{\"password\":\"[REDACTED]\"}"#
        );
        assert_eq!(
            redact_line(r#"payload="{\"password\":\"abc\\\\\\\"def\"}""#),
            r#"payload="{\"password\":\"[REDACTED]\"}""#
        );
        assert_eq!(
            redact_line(r#"payload="{\"password\":\"a\\nb\\\"c\"}""#),
            r#"payload="{\"password\":\"[REDACTED]\"}""#
        );
        assert_eq!(
            redact_line("{'pwd': 'alpha beta'}"),
            "{'pwd': '[REDACTED]'}"
        );
        assert_eq!(
            redact_line(r#"password="unclosed secret words"#),
            r#"password="[REDACTED]"#
        );
        assert_eq!(
            redact_line("user=jane.doe@example.com"),
            "user=[REDACTED_EMAIL]"
        );
        assert_eq!(
            redact_line("git@github.com:org/repo.git"),
            "git@github.com:org/repo.git"
        );
        assert_eq!(
            redact_line("git@github.com:org/repo.git author=jane.doe@example.com"),
            "git@github.com:org/repo.git author=[REDACTED_EMAIL]"
        );
        let long_email_like = format!("a@{}!", "b.".repeat(8_000));
        assert_eq!(redact_line(&long_email_like), long_email_like);
        assert!(matches!(
            redact_line("server: state=running port=1234"),
            Cow::Borrowed("server: state=running port=1234")
        ));
    }

    #[test]
    fn stop_watchdog_resets_heartbeat_and_freeze_flags() {
        LAST_HEARTBEAT_MS.store(1234, Ordering::SeqCst);
        FREEZE_ACTIVE.store(true, Ordering::SeqCst);
        stop_watchdog();
        assert_eq!(LAST_HEARTBEAT_MS.load(Ordering::SeqCst), 0);
        assert!(!FREEZE_ACTIVE.load(Ordering::SeqCst));
    }

    #[test]
    fn r2_1_1_redact_line_handles_escaped_quoted_prefixed_cookie_backslash_and_cr() {
        let cases = [
            (r#"password=\"my secret\""#, r#"password=\"[REDACTED]\""#),
            (
                r#"password=\"abc\\\"def\""#,
                r#"password=\"[REDACTED]\""#,
            ),
            (r#"api_key="my secret key""#, r#"api_key="[REDACTED]""#),
            (r#"token="my secret token""#, r#"token="[REDACTED]""#),
            (
                r#"client_secret="my secret value""#,
                r#"client_secret="[REDACTED]""#,
            ),
            (
                r#"authorization="Bearer tok extra""#,
                r#"authorization="Bearer [REDACTED]""#,
            ),
            (
                r#"payload="{\"authorization\":\"Bearer tok extra\"}""#,
                r#"payload="{\"authorization\":\"Bearer [REDACTED]\"}""#,
            ),
            ("OPENAI_API_KEY=sk-live-12345", "OPENAI_API_KEY=[REDACTED]"),
            ("voiceApiKey=vk-secret", "voiceApiKey=[REDACTED]"),
            ("voice_api_key=vk-secret", "voice_api_key=[REDACTED]"),
            ("DB_PASSWORD=supersecret", "DB_PASSWORD=[REDACTED]"),
            (
                r#"{"Cookie":"SID=secret; HSID=def"}"#,
                r#"{"Cookie":"[REDACTED]"}"#,
            ),
            (
                r#"{"Set-Cookie":"session=abc; HttpOnly"}"#,
                r#"{"Set-Cookie":"[REDACTED]"}"#,
            ),
            (r#"password=foo\bar"#, "password=[REDACTED]"),
            (r#"password=foo\bar next=ok"#, "password=[REDACTED] next=ok"),
            ("Cookie: SID=abc\rHSID=def", "Cookie: [REDACTED]"),
            ("Cookie: [REDACTED]\rHSID=def", "Cookie: [REDACTED]"),
            ("Cookie: SID=abc\r\n", "Cookie: [REDACTED]\r\n"),
            ("Cookie: [REDACTED]\r\n", "Cookie: [REDACTED]\r\n"),
            (
                "max_tokens=4096 token_count=12 tokenizer=cl100k",
                "max_tokens=4096 token_count=12 tokenizer=cl100k",
            ),
        ];
        for (input, expected) in cases {
            let actual = redact_line(input);
            assert_eq!(actual, expected, "input={input:?}");
            assert_eq!(
                redact_line(&actual),
                actual,
                "redaction not idempotent for {input:?} -> {actual:?}"
            );
        }

        // Guard against backtracking ReDoS on repeated backslashes inside escaped quotes.
        let redos_input = format!(r#"password=\"{}"x"#, r#"\\"#.repeat(40));
        let started = Instant::now();
        let _ = redact_line(&redos_input);
        assert!(
            started.elapsed() < Duration::from_millis(500),
            "escaped quoted redaction took {:?}",
            started.elapsed()
        );

        // R2-4-9: huge single-line entry without newlines is bounded and redacted cleanly.
        let huge = format!("password=secret123 {}", "a".repeat(256 * 1024));
        let started = Instant::now();
        let entry = format_entry("INFO", "TEST", &huge);
        assert!(started.elapsed() < Duration::from_millis(500));
        assert!(entry.contains("password=[REDACTED]"));
        assert!(!entry.contains("secret123"));
        assert!(entry.len() <= MAX_LOG_ENTRY_BYTES);
        assert!(entry.ends_with(TRUNCATED));
    }
}

