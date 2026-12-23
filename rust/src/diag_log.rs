use std::fmt::{self, Write as _};
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use once_cell::sync::Lazy;

use crate::config::resolve_data_dir;
use crate::lock_or_recover;

const MAX_LOG_FILE_BYTES: u64 = 2 * 1024 * 1024;
const MAX_LOG_ENTRY_BYTES: usize = 16 * 1024;
const TRUNCATED: &str = " [truncated]\n";
const FREEZE_THRESHOLD_MS: u64 = 5_000;
const FREEZE_REPEAT_MS: u64 = 15_000;
const SLOW_FFI_WARN_MS: u64 = 250;

static MONO_EPOCH: Lazy<Instant> = Lazy::new(Instant::now);

static LOG_FILE_STATE: Lazy<Mutex<LogFileState>> =
    Lazy::new(|| Mutex::new(LogFileState::default()));
static LOG_WRITE: Mutex<()> = Mutex::new(());

static LAST_HEARTBEAT_MS: AtomicU64 = AtomicU64::new(0);
static WATCHDOG_PAUSED: AtomicBool = AtomicBool::new(false);
static FREEZE_ACTIVE: AtomicBool = AtomicBool::new(false);
static FREEZE_STARTED_MS: AtomicU64 = AtomicU64::new(0);

static LAST_BREADCRUMB: Lazy<Mutex<String>> = Lazy::new(|| Mutex::new(String::new()));
static ACTIVE_FFI: Lazy<Mutex<Option<(&'static str, u64)>>> = Lazy::new(|| Mutex::new(None));
static WATCHDOG_THREAD: Mutex<Option<Watchdog>> = Mutex::new(None);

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
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    if let Ok(meta) = fs::metadata(path) {
        if meta.len().saturating_add(entry.len() as u64) > MAX_LOG_FILE_BYTES {
            let prev = path.with_file_name("agy_client.prev.log");
            let _ = fs::rename(path, &prev);
        }
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) {
        let _ = file.write_all(entry.as_bytes());
        let _ = file.flush();
    }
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
    let mut lines = sanitized
        .split('\n')
        .map(|line| line.trim_end_matches('\r'));
    let first = lines.next().unwrap_or_default();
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
        write_raw_to_path(&path, &format_entry(level, tag, message));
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
        let track_slow = !matches!(
            fn_name,
            "agy_core_free_string" | "agy_core_stop_server" | "agy_core_shutdown"
        );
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
}
