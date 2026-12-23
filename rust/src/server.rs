use std::collections::VecDeque;
#[cfg(target_os = "windows")]
use std::os::windows::io::{BorrowedHandle, OwnedHandle};
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use directories::BaseDirs;
use regex::Regex;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

use crate::config::{
    build_ls_args_with_sidecars, DEFAULT_APP_DATA_DIR_NAME, DEFAULT_IDE_VERSION, LS_SERVICE,
};
use crate::connect::ConnectClient;
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;

const MAX_LOG_LINES: usize = 600;
pub(crate) const MAX_STDERR_TAIL_LINES: usize = 32;
const MAX_LAST_ERROR_STDERR_LINES: usize = 3;
const MAX_LAST_ERROR_OUTPUT_BYTES: usize = 2048;
const PIPE_EOF_TIMEOUT: Duration = Duration::from_millis(200);
const GRACEFUL_STOP_TIMEOUT: Duration = Duration::from_secs(3);
#[cfg(unix)]
const SIGKILL_WAIT_TIMEOUT: Duration = Duration::from_millis(500);
const TERMINATE_WAIT_TIMEOUT: Duration = Duration::from_secs(10);
#[cfg(target_os = "windows")]
const TASKKILL_FORCE_TIMEOUT: Duration = Duration::from_secs(5);
const STARTUP_TIMEOUT_SECS: u64 = 60;
const READY_WAIT_TIMEOUT_SECS: u64 = 30;

static PORT_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)listening on \w+ port at (\d+) for HTTP(S)?\b").expect("valid port regex")
});

static OPEN_URL_REGEX: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"ANTIGRAVITY_OPEN_URL:\s*(\S+)").expect("valid open url regex"));

static OAUTH_URL_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"https://accounts\.google\.com/o/oauth2/auth\S+").expect("valid oauth url regex")
});

static BEARER_TOKEN_REGEX: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)Bearer\s+\S+").expect("valid bearer token regex"));

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ServerStatus {
    pub state: String, // "stopped" | "starting" | "running" | "error"
    pub port: u16,
    pub pid: Option<u32>,
    pub binary_path: Option<String>,
    pub base_url: Option<String>,
    pub last_error: Option<String>,
}

impl Default for ServerStatus {
    fn default() -> Self {
        Self {
            state: "stopped".to_string(),
            port: 0,
            pid: None,
            binary_path: None,
            base_url: None,
            last_error: None,
        }
    }
}

#[derive(Debug, Clone)]
pub enum ServerEvent {
    StatusChanged(ServerStatus),
    OpenExternalUrl(String),
    LogLine(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ListeningEndpoint {
    pub port: u16,
    pub use_https: bool,
}

pub fn parse_listening_endpoint(line: &str) -> Option<ListeningEndpoint> {
    let caps = PORT_REGEX.captures(line)?;
    let port = caps.get(1)?.as_str().parse::<u16>().ok()?;
    let use_https = caps.get(2).is_some();
    Some(ListeningEndpoint { port, use_https })
}

pub fn parse_listening_port(line: &str) -> Option<u16> {
    parse_listening_endpoint(line).map(|endpoint| endpoint.port)
}

pub fn extract_open_url(line: &str) -> Option<String> {
    if let Some(caps) = OPEN_URL_REGEX.captures(line) {
        let candidate = caps.get(1)?.as_str();
        if candidate.starts_with("https://") || candidate.starts_with("http://") {
            return Some(candidate.to_string());
        }
    }
    if let Some(m) = OAUTH_URL_REGEX.find(line) {
        return Some(m.as_str().to_string());
    }
    None
}

pub struct RunningServer {
    pub child: Child,
    pub pid: Option<u32>,
    pub port: u16,
    pub csrf_token: String,
    pub binary_path: PathBuf,
    pub client: ConnectClient,
    pub(crate) stderr_tail: Arc<Mutex<VecDeque<String>>>,
    readers: PipeReaders,
    #[cfg(unix)]
    pub(crate) process_group: Option<ProcessGroup>,
    #[cfg(target_os = "windows")]
    _job_guard: Option<WinJobGuard>,
    #[cfg(target_os = "windows")]
    process_handle: Option<OwnedHandle>,
}

#[derive(Default)]
pub(crate) struct PipeReaders(Vec<JoinHandle<()>>);

impl PipeReaders {
    /// Waits up to `PIPE_EOF_TIMEOUT` total for stdout/stderr readers to reach EOF before aborting stragglers.
    pub(crate) async fn drain(&mut self) {
        let deadline = tokio::time::Instant::now() + PIPE_EOF_TIMEOUT;
        let mut idx = 0;
        let _ = tokio::time::timeout_at(deadline, async {
            while idx < self.0.len() {
                let _ = (&mut self.0[idx]).await;
                idx += 1;
            }
        })
        .await;
        self.stop_from(idx, deadline).await;
    }

    #[cfg(test)]
    async fn stop(&mut self) {
        self.stop_from(0, tokio::time::Instant::now() + PIPE_EOF_TIMEOUT)
            .await;
    }

    async fn stop_from(&mut self, start: usize, deadline: tokio::time::Instant) {
        for task in &self.0[start..] {
            task.abort();
        }
        let remaining = self.0.split_off(start);
        self.0.clear();
        let _ = tokio::time::timeout_at(deadline, async {
            for task in remaining {
                let _ = task.await;
            }
        })
        .await;
    }
}

impl Drop for PipeReaders {
    fn drop(&mut self) {
        for task in &self.0 {
            task.abort();
        }
    }
}

#[cfg(target_os = "windows")]
struct WinJobGuard(*mut std::ffi::c_void);

#[cfg(target_os = "windows")]
unsafe impl Send for WinJobGuard {}
#[cfg(target_os = "windows")]
unsafe impl Sync for WinJobGuard {}

#[cfg(target_os = "windows")]
impl Drop for WinJobGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            #[link(name = "kernel32")]
            extern "system" {
                fn CloseHandle(h_object: *mut std::ffi::c_void) -> i32;
            }
            unsafe {
                CloseHandle(self.0);
            }
        }
    }
}

#[cfg(target_os = "windows")]
fn retain_process_handle(child: &Child) -> Option<OwnedHandle> {
    let handle = child.raw_handle()?;
    // Keep the process object alive so a reaped child's PID cannot refer to a new process.
    unsafe { BorrowedHandle::borrow_raw(handle) }
        .try_clone_to_owned()
        .ok()
}

/// Attaches a spawned child process to a Win32 Job Object configured with
/// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, guaranteeing that `language_server.exe`
/// and all of its child processes (sidecars/node) are terminated by the OS if
/// `agy_client.exe` exits or crashes.
#[cfg(target_os = "windows")]
fn attach_kill_on_close_job(pid: u32) -> Option<WinJobGuard> {
    use std::ffi::c_void;
    use std::ptr;

    const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS: u32 = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x0000_2000;
    const PROCESS_SET_QUOTA: u32 = 0x0100;
    const PROCESS_TERMINATE: u32 = 0x0001;

    #[repr(C)]
    struct JobObjectBasicLimitInformation {
        per_process_user_time_limit: i64,
        per_job_user_time_limit: i64,
        limit_flags: u32,
        minimum_working_set_size: usize,
        maximum_working_set_size: usize,
        active_process_limit: u32,
        affinity: usize,
        priority_class: u32,
        scheduling_class: u32,
    }

    #[repr(C)]
    struct IoCounters {
        read_operation_count: u64,
        write_operation_count: u64,
        other_operation_count: u64,
        read_transfer_count: u64,
        write_transfer_count: u64,
        other_transfer_count: u64,
    }

    #[repr(C)]
    struct JobObjectExtendedLimitInformation {
        basic_limit_information: JobObjectBasicLimitInformation,
        io_info: IoCounters,
        process_memory_limit: usize,
        job_memory_limit: usize,
        peak_process_memory_used: usize,
        peak_job_memory_used: usize,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateJobObjectW(lp_job_attributes: *mut c_void, lp_name: *const u16) -> *mut c_void;
        fn SetInformationJobObject(
            h_job: *mut c_void,
            job_object_information_class: u32,
            lp_job_object_information: *const c_void,
            cb_job_object_information_length: u32,
        ) -> i32;
        fn OpenProcess(
            dw_desired_access: u32,
            b_inherit_handle: i32,
            dw_process_id: u32,
        ) -> *mut c_void;
        fn AssignProcessToJobObject(h_job: *mut c_void, h_process: *mut c_void) -> i32;
        fn CloseHandle(h_object: *mut c_void) -> i32;
    }

    unsafe {
        let job = CreateJobObjectW(ptr::null_mut(), ptr::null());
        if job.is_null() {
            return None;
        }
        let mut info: JobObjectExtendedLimitInformation = std::mem::zeroed();
        info.basic_limit_information.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let ok = SetInformationJobObject(
            job,
            JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
            (&info as *const JobObjectExtendedLimitInformation).cast::<c_void>(),
            std::mem::size_of::<JobObjectExtendedLimitInformation>() as u32,
        );
        if ok == 0 {
            CloseHandle(job);
            return None;
        }
        let proc_handle = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, pid);
        if proc_handle.is_null() {
            CloseHandle(job);
            return None;
        }
        let assigned = AssignProcessToJobObject(job, proc_handle);
        CloseHandle(proc_handle);
        if assigned == 0 {
            CloseHandle(job);
            return None;
        }
        Some(WinJobGuard(job))
    }
}

impl RunningServer {
    #[cfg(all(test, any(unix, windows)))]
    pub(crate) fn spawn_test(mut command: Command) -> Self {
        command.kill_on_drop(true);
        #[cfg(unix)]
        command.process_group(0);
        let child = command.spawn().unwrap();
        let pid = child.id();
        Self {
            #[cfg(target_os = "windows")]
            process_handle: retain_process_handle(&child),
            child,
            pid,
            port: 12345,
            csrf_token: "test".to_string(),
            binary_path: command.as_std().get_program().into(),
            client: ConnectClient::new(12345, "test".to_string()).unwrap(),
            stderr_tail: Arc::new(Mutex::new(VecDeque::new())),
            readers: PipeReaders::default(),
            #[cfg(unix)]
            process_group: pid.and_then(ProcessGroup::new),
            #[cfg(target_os = "windows")]
            _job_guard: None,
        }
    }

    pub(crate) fn take_readers(&mut self) -> PipeReaders {
        std::mem::take(&mut self.readers)
    }

    pub async fn terminate(&mut self) {
        terminate_child(
            &mut self.child,
            #[cfg(target_os = "windows")]
            self.pid.filter(|_| self.process_handle.is_some()),
            #[cfg(unix)]
            &mut self.process_group,
        )
        .await;
        self.readers.drain().await;
    }
}

#[cfg(unix)]
pub(crate) struct ProcessGroup {
    id: libc::pid_t,
    kill_on_drop: bool,
}

#[cfg(unix)]
impl ProcessGroup {
    fn new(id: u32) -> Option<Self> {
        let pid: libc::pid_t = id.try_into().ok()?;
        if pid <= 0 {
            return None;
        }
        Some(Self {
            id: pid,
            kill_on_drop: true,
        })
    }

    fn signal(&self, signal: libc::c_int) -> std::io::Result<()> {
        if self.id <= 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "refusing to signal non-positive process group",
            ));
        }
        // The child's PID is positive. Its negative value addresses the whole process group.
        if unsafe { libc::kill(-self.id, signal) } == 0 {
            return Ok(());
        }
        Err(std::io::Error::last_os_error())
    }

    fn exists(&self) -> bool {
        if self.id <= 0 {
            return false;
        }
        match self.signal(0) {
            Ok(()) => true,
            Err(error) => error.raw_os_error() != Some(libc::ESRCH),
        }
    }

    async fn wait_until_gone(&self, child: &mut Child, timeout: Duration) -> bool {
        tokio::time::timeout(timeout, async {
            let _ = child.wait().await;
            // Descendants can outlive the direct child and have no Child handle to wait on.
            while self.exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .is_ok()
    }
}

#[cfg(unix)]
impl Drop for ProcessGroup {
    fn drop(&mut self) {
        if self.kill_on_drop {
            let _ = self.signal(libc::SIGKILL);
        }
    }
}

#[cfg(target_os = "windows")]
async fn run_taskkill(pid: u32, force: bool, deadline: tokio::time::Instant) -> Option<bool> {
    let mut cmd = Command::new("taskkill");
    let pid_arg = pid.to_string();
    cmd.args(["/pid", &pid_arg, "/T"]);
    if force {
        cmd.arg("/F");
    }
    cmd.stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    match tokio::time::timeout_at(deadline, cmd.status()).await {
        Ok(Ok(status)) => Some(status.success()),
        Ok(Err(_)) | Err(_) => None,
    }
}

async fn terminate_child(
    child: &mut Child,
    #[cfg(target_os = "windows")] spawn_pid: Option<u32>,
    #[cfg(unix)] process_group: &mut Option<ProcessGroup>,
) {
    let deadline = tokio::time::Instant::now() + TERMINATE_WAIT_TIMEOUT;
    #[cfg(target_os = "windows")]
    let target_pid = child.id().or(spawn_pid);
    #[cfg(not(target_os = "windows"))]
    let target_pid = child.id();

    #[cfg(unix)]
    if let Some(mut group) = process_group.take() {
        let _ = group.signal(libc::SIGTERM);
        if !group.wait_until_gone(child, GRACEFUL_STOP_TIMEOUT).await {
            let _ = group.signal(libc::SIGKILL);
            // Orphaned zombies can remain visible until the OS reaps them.
            group.wait_until_gone(child, SIGKILL_WAIT_TIMEOUT).await;
        }
        // The group has already been signalled, and its ID can be reused after it exits.
        group.kill_on_drop = false;
    }
    #[cfg(target_os = "windows")]
    if let Some(pid) = target_pid {
        let graceful_deadline = (tokio::time::Instant::now() + GRACEFUL_STOP_TIMEOUT).min(deadline);
        let graceful_ok = run_taskkill(pid, false, graceful_deadline).await;
        let exited_gracefully = if graceful_ok == Some(true) {
            matches!(child.try_wait(), Ok(Some(_)))
                || matches!(
                    tokio::time::timeout_at(graceful_deadline, child.wait()).await,
                    Ok(Ok(_))
                )
        } else {
            false
        };
        if !exited_gracefully {
            let force_deadline =
                (tokio::time::Instant::now() + TASKKILL_FORCE_TIMEOUT).min(deadline);
            let _ = run_taskkill(pid, true, force_deadline).await;
        }
    }
    if !matches!(child.try_wait(), Ok(Some(_))) {
        let _ = child.start_kill();
    }
    if tokio::time::timeout_at(deadline, child.wait())
        .await
        .is_err()
    {
        crate::diag_log::log_line(
            "WARN",
            "SERVER",
            &format!(
                "timed out waiting for language server termination (pid={target_pid:?}) after {}s; abandoning wait",
                TERMINATE_WAIT_TIMEOUT.as_secs()
            ),
        );
    }
}

pub(crate) const MAX_LOG_BYTES: usize = 16 * 1024;

fn bounded_utf8(value: &str, max_bytes: usize) -> &str {
    let mut end = value.len().min(max_bytes);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    &value[..end]
}

pub(crate) fn bounded_log_line(line: &str) -> &str {
    bounded_utf8(line, MAX_LOG_BYTES)
}

pub(crate) fn redact_server_secrets(line: &str, csrf_token: &str) -> String {
    let after_csrf = if csrf_token.len() >= 8 {
        line.replace(csrf_token, "[REDACTED]")
    } else {
        line.to_owned()
    };
    BEARER_TOKEN_REGEX
        .replace_all(&after_csrf, "Bearer [REDACTED]")
        .into_owned()
}

fn append_bounded(buf: &Mutex<VecDeque<String>>, line: &str, max_lines: usize) {
    let mut buf = lock_or_recover(buf);
    while buf.len() >= max_lines {
        buf.pop_front();
    }
    buf.push_back(bounded_log_line(line).to_string());
}

pub(crate) fn append_log(logs: &Mutex<VecDeque<String>>, line: &str) {
    append_bounded(logs, line, MAX_LOG_LINES);
}

pub(crate) fn format_last_stderr_output_from_lines(lines: &[String]) -> Option<String> {
    let mut selected: Vec<&str> = lines
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .rev()
        .take(MAX_LAST_ERROR_STDERR_LINES)
        .collect();
    if selected.is_empty() {
        return None;
    }
    selected.reverse();
    let joined = selected.join(" | ");
    Some(bounded_utf8(&joined, MAX_LAST_ERROR_OUTPUT_BYTES).to_owned())
}

pub(crate) fn process_exited_error_from_lines(detail: String, lines: &[String]) -> CoreError {
    match format_last_stderr_output_from_lines(lines) {
        Some(output) => CoreError::ProcessExited(format!("{detail}; last output: {output}")),
        None => CoreError::ProcessExited(detail),
    }
}

pub(crate) fn process_exited_error(
    detail: String,
    tail: &Mutex<VecDeque<String>>,
    csrf_token: &str,
) -> CoreError {
    let lines: Vec<String> = lock_or_recover(tail)
        .iter()
        .map(|s| redact_server_secrets(s, csrf_token))
        .collect();
    process_exited_error_from_lines(detail, &lines)
}

/// Keeps only a bounded prefix, consuming the remainder through the next newline.
async fn read_log_line(
    reader: &mut (impl AsyncBufRead + Unpin),
    prefix: &mut Vec<u8>,
) -> std::io::Result<Option<bool>> {
    prefix.clear();
    let mut truncated = false;
    loop {
        let buf = reader.fill_buf().await?;
        if buf.is_empty() {
            return Ok((!prefix.is_empty()).then_some(truncated));
        }
        let newline = buf.iter().position(|byte| *byte == b'\n');
        let line_end = newline.unwrap_or(buf.len());
        let retain = line_end.min(MAX_LOG_BYTES - prefix.len());
        prefix.extend_from_slice(&buf[..retain]);
        truncated |= retain < line_end;
        reader.consume(line_end + usize::from(newline.is_some()));
        if newline.is_some() {
            if !truncated && prefix.last() == Some(&b'\r') {
                prefix.pop();
            }
            return Ok(Some(truncated));
        }
    }
}

async fn wait_for_port(
    child: &mut Child,
    port_rx: oneshot::Receiver<ListeningEndpoint>,
) -> CoreResult<ListeningEndpoint> {
    let endpoint = async {
        match port_rx.await {
            Ok(endpoint) => endpoint,
            // The log readers can see EOF just before the child becomes waitable.
            Err(_) => std::future::pending().await,
        }
    };
    tokio::select! {
        biased;
        exit = child.wait() => {
            Err(CoreError::ProcessExited(format!("exited before reporting port ({})", exit?)))
        }
        result = tokio::time::timeout(Duration::from_secs(STARTUP_TIMEOUT_SECS), endpoint) => {
            result.map_err(|_| CoreError::StartupTimeout(STARTUP_TIMEOUT_SECS))
        }
    }
}

async fn wait_for_readiness(
    child: &mut Child,
    client: &ConnectClient,
    timeout: Duration,
) -> CoreResult<()> {
    let probe = async {
        loop {
            // An RPC error still confirms the HTTPS/Connect listener is responding.
            match client
                .call_unary(LS_SERVICE, "GetStatus", &serde_json::json!({}))
                .await
            {
                Ok(_) | Err(CoreError::Rpc { .. }) => return,
                Err(_) => tokio::time::sleep(Duration::from_millis(200)).await,
            }
        }
    };
    tokio::select! {
        biased;
        exit = child.wait() => {
            Err(CoreError::ProcessExited(format!("language_server exited during startup ({})", exit?)))
        }
        result = tokio::time::timeout(timeout, probe) => {
            result.map_err(|_| CoreError::ReadinessTimeout(timeout.as_secs()))
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn spawn_language_server_cancellable<F>(
    binary_path: PathBuf,
    app_data_dir: Option<String>,
    profile_home_dir: Option<PathBuf>,
    force_file_token_storage: bool,
    disable_sidecars: bool,
    kill_on_exit_job: bool,
    alpha_channel_override: bool,
    data_dir: Option<PathBuf>,
    on_event: Arc<F>,
    cancelled: impl std::future::Future<Output = ()>,
) -> CoreResult<RunningServer>
where
    F: Fn(ServerEvent) + Send + Sync + 'static,
{
    if !binary_path.is_file() {
        return Err(CoreError::BinaryNotFound(
            binary_path.to_string_lossy().to_string(),
        ));
    }

    let csrf_token = uuid::Uuid::new_v4().to_string();
    let data_dir_name = app_data_dir
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_APP_DATA_DIR_NAME.to_string());

    // When running an isolated account profile, point `USERPROFILE` / `HOME` to the
    // profile's own home directory (where `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` stores
    // `.gemini/jetski-standalone-oauth-token`) while keeping `--gemini_dir` pointed
    // directly at the user's real `~/.gemini` so conversations, projects, brain, and
    // MCP configs remain 100% shared across all accounts.
    let native_gemini_str = if let Some(ref home_dir) = profile_home_dir {
        std::fs::create_dir_all(home_dir.join(".gemini"))?;
        BaseDirs::new().map(|b| b.home_dir().join(".gemini").to_string_lossy().to_string())
    } else {
        None
    };

    let args = build_ls_args_with_sidecars(
        DEFAULT_IDE_VERSION,
        0,
        &data_dir_name,
        native_gemini_str.as_deref(),
        !disable_sidecars,
    );

    if alpha_channel_override
        || data_dir
            .as_deref()
            .is_some_and(|d| d.join("alpha_gate_backup.json").is_file())
    {
        let log_line = match crate::alpha_patch::sync_alpha_override_on_disk(
            &binary_path,
            data_dir.as_deref(),
            alpha_channel_override,
        ) {
            Ok(crate::alpha_patch::AlphaDiskOutcome::Updated {
                enabled,
                file_offset,
            }) => Some(format!(
                "[alpha-override] Disk binary set to {} at file+0x{file_offset:X}",
                if enabled { 1 } else { 0 }
            )),
            Ok(crate::alpha_patch::AlphaDiskOutcome::AlreadyMatches(true)) => {
                Some("[alpha-override] Disk binary already set to 1".to_string())
            }
            Ok(crate::alpha_patch::AlphaDiskOutcome::AlreadyMatches(false)) => None,
            Err(err) => Some(format!("[alpha-override] Skipped: {err}")),
        };
        if let Some(msg) = log_line {
            on_event(ServerEvent::LogLine(msg));
        }
    }

    let mut cmd = Command::new(&binary_path);
    cmd.args(&args)
        .env("ANTIGRAVITY_SERVER_CSRF_TOKEN", &csrf_token)
        .env("AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if force_file_token_storage {
        cmd.env("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1");
    }
    if let Some(ref home_dir) = profile_home_dir {
        #[cfg(target_os = "windows")]
        {
            cmd.env("USERPROFILE", home_dir);
        }
        #[cfg(not(target_os = "windows"))]
        {
            cmd.env("HOME", home_dir);
        }
    }

    #[cfg(unix)]
    cmd.process_group(0);

    #[cfg(target_os = "linux")]
    unsafe {
        let parent_pid = libc::getpid();
        cmd.pre_exec(move || {
            let unused: libc::c_ulong = 0;
            if libc::prctl(
                libc::PR_SET_PDEATHSIG,
                libc::SIGKILL as libc::c_ulong,
                unused,
                unused,
                unused,
            ) == -1
            {
                return Err(std::io::Error::last_os_error());
            }
            if libc::getppid() != parent_pid {
                libc::_exit(1);
            }
            Ok(())
        });
    }

    #[cfg(target_os = "windows")]
    {
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }

    // queue_server_start polls this on a long-lived Tokio worker. Keep spawn off
    // spawn_blocking: Linux delivers PDEATHSIG when the forking thread exits.
    let mut child = cmd.spawn().map_err(|e| {
        CoreError::Transport(format!(
            "failed to spawn {}: {e}",
            binary_path.to_string_lossy()
        ))
    })?;

    let pid = child.id();
    #[cfg(target_os = "windows")]
    let process_handle = retain_process_handle(&child);
    #[cfg(unix)]
    let mut process_group = pid.and_then(ProcessGroup::new);

    #[cfg(target_os = "windows")]
    let job_guard = if kill_on_exit_job {
        pid.and_then(attach_kill_on_close_job)
    } else {
        None
    };
    #[cfg(not(target_os = "windows"))]
    let _ = kill_on_exit_job;

    // Desktop local mode: close stdin immediately so language_server does not block waiting for stdin metadata.
    drop(child.stdin.take());

    let (Some(stdout), Some(stderr)) = (child.stdout.take(), child.stderr.take()) else {
        terminate_child(
            &mut child,
            #[cfg(target_os = "windows")]
            pid.filter(|_| process_handle.is_some()),
            #[cfg(unix)]
            &mut process_group,
        )
        .await;
        return Err(CoreError::Transport(
            "failed to capture server output".to_string(),
        ));
    };

    let (port_tx, port_rx) = oneshot::channel::<ListeningEndpoint>();
    let port_tx = Arc::new(Mutex::new(Some(port_tx)));
    let stderr_tail = Arc::new(Mutex::new(VecDeque::with_capacity(MAX_STDERR_TAIL_LINES)));

    let spawn_reader = |reader: Box<dyn tokio::io::AsyncRead + Unpin + Send>,
                        port_tx: Arc<Mutex<Option<oneshot::Sender<ListeningEndpoint>>>>,
                        on_event: Arc<F>,
                        stderr_tail: Option<Arc<Mutex<VecDeque<String>>>>,
                        reader_csrf: String| {
        tokio::spawn(async move {
            let mut reader = BufReader::new(reader);
            let mut bytes = Vec::with_capacity(MAX_LOG_BYTES);
            while let Ok(Some(truncated)) = read_log_line(&mut reader, &mut bytes).await {
                let decoded = String::from_utf8_lossy(&bytes);
                let line = bounded_log_line(&decoded);
                if let Some(endpoint) = parse_listening_endpoint(line) {
                    if let Some(tx) = lock_or_recover(&port_tx).take() {
                        let _ = tx.send(endpoint);
                    }
                }
                if !truncated && line.len() == decoded.len() {
                    if let Some(url) = extract_open_url(line) {
                        on_event(ServerEvent::OpenExternalUrl(url));
                    }
                }
                let redacted = redact_server_secrets(line, &reader_csrf);
                if let Some(ref tail) = stderr_tail {
                    append_bounded(tail, &redacted, MAX_STDERR_TAIL_LINES);
                }
                on_event(ServerEvent::LogLine(redacted));
            }
        })
    };

    let mut readers = PipeReaders(vec![
        spawn_reader(
            Box::new(stdout),
            Arc::clone(&port_tx),
            Arc::clone(&on_event),
            None,
            csrf_token.clone(),
        ),
        spawn_reader(
            Box::new(stderr),
            port_tx,
            on_event,
            Some(Arc::clone(&stderr_tail)),
            csrf_token.clone(),
        ),
    ]);

    // Wait until the reported HTTP/HTTPS listener actually accepts ConnectRPC calls (bridges
    // the gap between port binding and SQLite/plugin startup migrations).
    let startup = tokio::select! {
        biased;
        () = cancelled => Err(CoreError::StartSuperseded),
        result = async {
            let endpoint = wait_for_port(&mut child, port_rx).await?;
            let client = ConnectClient::new_with_scheme(
                endpoint.port,
                endpoint.use_https,
                csrf_token.clone(),
            )?;
            wait_for_readiness(
                &mut child,
                &client,
                Duration::from_secs(READY_WAIT_TIMEOUT_SECS),
            )
            .await?;
            Ok((endpoint.port, client))
        } => result,
    };
    let (port, client) = match startup {
        Ok(ready) => ready,
        Err(err) => {
            terminate_child(
                &mut child,
                #[cfg(target_os = "windows")]
                pid.filter(|_| process_handle.is_some()),
                #[cfg(unix)]
                &mut process_group,
            )
            .await;
            readers.drain().await;
            return Err(match err {
                CoreError::ProcessExited(detail) => {
                    process_exited_error(detail, &stderr_tail, &csrf_token)
                }
                other => other,
            });
        }
    };

    Ok(RunningServer {
        child,
        pid,
        port,
        csrf_token,
        binary_path,
        client,
        stderr_tail,
        readers,
        #[cfg(unix)]
        process_group,
        #[cfg(target_os = "windows")]
        _job_guard: job_guard,
        #[cfg(target_os = "windows")]
        process_handle,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn log_reader_discards_long_line_suffix_and_preserves_next_port_line() {
        let mut input = vec![0xFF; MAX_LOG_BYTES * 8];
        input.extend_from_slice(b"\nlistening on tcp port at 54321 for HTTPS\r\nlast line");
        let mut reader = BufReader::with_capacity(257, input.as_slice());
        let mut bytes = Vec::with_capacity(MAX_LOG_BYTES);
        assert_eq!(
            read_log_line(&mut reader, &mut bytes).await.unwrap(),
            Some(true)
        );
        assert_eq!(bytes.len(), MAX_LOG_BYTES);
        assert_eq!(bytes.capacity(), MAX_LOG_BYTES);
        assert!(String::from_utf8_lossy(&bytes).starts_with('\u{FFFD}'));

        assert_eq!(
            read_log_line(&mut reader, &mut bytes).await.unwrap(),
            Some(false)
        );
        assert_eq!(
            parse_listening_port(&String::from_utf8_lossy(&bytes)),
            Some(54321)
        );
        assert_eq!(bytes.last(), Some(&b'S'));
        assert_eq!(
            read_log_line(&mut reader, &mut bytes).await.unwrap(),
            Some(false)
        );
        assert_eq!(bytes, b"last line");
        assert_eq!(read_log_line(&mut reader, &mut bytes).await.unwrap(), None);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn termination_closes_pipe_held_by_sidecar_that_ignores_term() {
        let mut child = Command::new("sh")
            .args([
                "-c",
                "sh -c 'trap \"\" TERM; echo ready; exec sleep 30' & wait",
            ])
            .process_group(0)
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let mut group = child.id().and_then(ProcessGroup::new);
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), lines.next_line())
                .await
                .unwrap()
                .unwrap()
                .as_deref(),
            Some("ready")
        );
        terminate_child(&mut child, &mut group).await;
        assert!(child.try_wait().unwrap().is_some());
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(1), lines.next_line())
                .await
                .unwrap()
                .unwrap(),
            None
        );
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn early_process_exit_does_not_wait_for_port() {
        let mut child = Command::new("sh")
            .args(["-c", "exit 7"])
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let (_port_tx, port_rx) = oneshot::channel();
        let result =
            tokio::time::timeout(Duration::from_secs(2), wait_for_port(&mut child, port_rx))
                .await
                .unwrap();
        assert!(matches!(result, Err(CoreError::ProcessExited(message)) if message.contains('7')));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn readiness_deadline_bounds_unresponsive_https_listener() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let client = ConnectClient::new(port, "test".to_string()).unwrap();
        let mut child = Command::new("sleep")
            .arg("30")
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            wait_for_readiness(&mut child, &client, Duration::from_millis(100)),
        )
        .await
        .unwrap();
        assert!(matches!(result, Err(CoreError::ReadinessTimeout(_))));
        child.kill().await.unwrap();
    }

    #[test]
    fn parses_ls_listening_port_lines() {
        assert_eq!(
            parse_listening_endpoint("I1214 00:10:00 listening on tcp port at 54321 for HTTPS"),
            Some(ListeningEndpoint {
                port: 54321,
                use_https: true,
            })
        );
        assert_eq!(
            parse_listening_endpoint(
                "I1218 14:39:12 listening on random port at 6755 for HTTPS (gRPC)"
            ),
            Some(ListeningEndpoint {
                port: 6755,
                use_https: true,
            })
        );
        assert_eq!(
            parse_listening_endpoint("listening on random port at 49152 for HTTP"),
            Some(ListeningEndpoint {
                port: 49152,
                use_https: false,
            })
        );
        assert_eq!(
            parse_listening_port("listening on random port at 49152 for HTTP"),
            Some(49152)
        );
        assert_eq!(parse_listening_endpoint("unrelated log line"), None);
    }

    #[tokio::test]
    async fn connect_client_uses_http_scheme_when_server_reports_http() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 2048];
            let _ = socket.read(&mut buf).await;
            let response = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}";
            socket.write_all(response).await.unwrap();
        });

        let client = ConnectClient::new_with_scheme(port, false, "csrf-tok".to_string()).unwrap();
        assert_eq!(client.base_url(), format!("http://127.0.0.1:{port}"));
        let value = client
            .call_unary(LS_SERVICE, "GetStatus", &serde_json::json!({}))
            .await
            .unwrap();
        assert_eq!(value, serde_json::json!({}));
        server_task.await.unwrap();
    }

    #[test]
    fn extracts_open_and_oauth_urls() {
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: https://example.com/auth?x=1"),
            Some("https://example.com/auth?x=1".to_string())
        );
        assert_eq!(
            extract_open_url("Visit https://accounts.google.com/o/oauth2/auth?client_id=abc"),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc".to_string())
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: javascript:alert(1)"),
            None
        );
    }

    #[cfg(unix)]
    #[test]
    fn process_group_guards_against_zero_id() {
        assert!(ProcessGroup::new(0).is_none());
        let mut positive = ProcessGroup::new(12345).unwrap();
        positive.kill_on_drop = false;

        let zero_group = ProcessGroup {
            id: 0,
            kill_on_drop: true,
        };
        let err = zero_group.signal(libc::SIGTERM).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidInput);
        assert!(!zero_group.exists());
        drop(zero_group);
    }

    #[tokio::test]
    async fn pipe_reader_tasks_are_cancelled_on_stop_and_drop() {
        for stop in [true, false] {
            let (send, receive) = oneshot::channel::<()>();
            let reader = tokio::spawn(async move {
                let _send = send;
                std::future::pending::<()>().await;
            });
            let mut readers = PipeReaders(vec![reader]);
            if stop {
                readers.stop().await;
                assert!(readers.0.is_empty());
            }
            drop(readers);
            assert!(tokio::time::timeout(Duration::from_secs(2), receive)
                .await
                .unwrap()
                .is_err());
        }
    }

    #[tokio::test]
    async fn pipe_reader_drain_is_cancel_safe_and_shares_single_deadline() {
        use std::future::Future;
        use std::task::{Context, Poll, Waker};

        // 1) Dropping drain() mid-await must leave handles in PipeReaders so Drop aborts them.
        let (send, receive) = oneshot::channel::<()>();
        let reader = tokio::spawn(async move {
            let _send = send;
            std::future::pending::<()>().await;
        });
        let mut readers = PipeReaders(vec![reader]);
        {
            let mut drain = Box::pin(readers.drain());
            let waker = Waker::noop();
            let mut cx = Context::from_waker(waker);
            assert!(matches!(drain.as_mut().poll(&mut cx), Poll::Pending));
        }
        drop(readers);
        assert!(
            tokio::time::timeout(Duration::from_millis(500), receive)
                .await
                .expect("aborted task should release sender promptly")
                .is_err(),
            "reader task leaked after drain() cancellation"
        );

        // 2) drain() + abort must share a single PIPE_EOF_TIMEOUT budget (not 2x).
        let (send, receive) = oneshot::channel::<()>();
        let reader = tokio::spawn(async move {
            let _send = send;
            std::future::pending::<()>().await;
        });
        let mut readers = PipeReaders(vec![reader]);
        let start = std::time::Instant::now();
        readers.drain().await;
        let elapsed = start.elapsed();
        assert!(
            elapsed < PIPE_EOF_TIMEOUT + Duration::from_millis(150),
            "drain() exceeded single PIPE_EOF_TIMEOUT budget: {elapsed:?}"
        );
        assert!(tokio::time::timeout(Duration::from_millis(500), receive)
            .await
            .unwrap()
            .is_err());
    }

    #[test]
    fn stderr_tail_caps_at_32_lines_truncates_last_error_and_redacts_secrets() {
        let tail = Mutex::new(VecDeque::new());
        for i in 0..40 {
            append_bounded(&tail, &format!("line-{i}"), MAX_STDERR_TAIL_LINES);
        }
        {
            let buf = lock_or_recover(&tail);
            assert_eq!(buf.len(), MAX_STDERR_TAIL_LINES);
            assert_eq!(buf.front().map(String::as_str), Some("line-8"));
            assert_eq!(buf.back().map(String::as_str), Some("line-39"));
        }

        let csrf = "csrf-super-secret-token";
        let secret_tail = Mutex::new(VecDeque::from([
            format!("csrf={csrf}"),
            "Authorization: Bearer ya29.secret-token".to_string(),
            "header: bearer   other-secret-value".to_string(),
        ]));
        let err = process_exited_error("exit status: 2".to_string(), &secret_tail, csrf).to_string();
        assert!(!err.contains(csrf), "csrf leaked: {err}");
        assert!(!err.contains("ya29.secret-token"), "bearer leaked: {err}");
        assert!(!err.contains("other-secret-value"), "lowercase bearer leaked: {err}");
        assert!(err.contains("csrf=[REDACTED]"), "missing csrf mask: {err}");
        assert!(
            err.contains("Authorization: Bearer [REDACTED]"),
            "missing Bearer mask: {err}"
        );
        assert!(
            err.contains("header: Bearer [REDACTED]"),
            "missing case-insensitive bearer mask: {err}"
        );
        assert_eq!(redact_server_secrets("short12 token", "short12"), "short12 token");

        let utf8_tail = Mutex::new(VecDeque::from(["🦀".repeat(1000)]));
        let long_err =
            process_exited_error("exit status: 2".to_string(), &utf8_tail, "").to_string();
        let output = long_err
            .split_once("; last output: ")
            .expect("expected last output suffix")
            .1;
        assert!(
            output.len() <= MAX_LAST_ERROR_OUTPUT_BYTES,
            "last output exceeded {MAX_LAST_ERROR_OUTPUT_BYTES} bytes: {}",
            output.len()
        );
        assert!(output.starts_with('🦀'));
    }
}
