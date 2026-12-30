use std::collections::VecDeque;
#[cfg(target_os = "linux")]
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
#[cfg(target_os = "windows")]
use std::os::windows::io::{BorrowedHandle, OwnedHandle};
use std::path::{Path, PathBuf};
#[cfg(any(test, not(target_os = "linux")))]
use std::process::Stdio;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use directories::BaseDirs;
use regex::Regex;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, BufReader};
#[cfg(any(test, not(target_os = "linux")))]
use tokio::process::Command;
use tokio::process::Child;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use url::Url;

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
const TRAILING_URL_PUNCT: &[char] = &['"', '\'', ')', ']', '.', ',', ';', '>'];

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

#[cfg(test)]
pub fn parse_listening_port(line: &str) -> Option<u16> {
    parse_listening_endpoint(line).map(|endpoint| endpoint.port)
}

fn parse_https_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim_end_matches(TRAILING_URL_PUNCT);
    let parsed = Url::parse(trimmed).ok()?;
    if parsed.scheme() != "https"
        || !parsed.has_host()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return None;
    }
    Some(parsed.into())
}

pub fn extract_open_url(line: &str) -> Option<String> {
    if let Some(caps) = OPEN_URL_REGEX.captures(line) {
        return parse_https_url(caps.get(1)?.as_str());
    }
    if let Some(m) = OAUTH_URL_REGEX.find(line) {
        return parse_https_url(m.as_str());
    }
    None
}

pub enum ServerChild {
    Tokio(Child),
    #[cfg(target_os = "linux")]
    Supervised(LinuxSupervisor),
}

impl ServerChild {
    pub fn id(&self) -> Option<u32> {
        match self {
            Self::Tokio(child) => child.id(),
            #[cfg(target_os = "linux")]
            Self::Supervised(sup) => Some(sup.child_pid as u32),
        }
    }

    pub fn try_wait(&mut self) -> std::io::Result<Option<std::process::ExitStatus>> {
        match self {
            Self::Tokio(child) => child.try_wait(),
            #[cfg(target_os = "linux")]
            Self::Supervised(sup) => sup.try_wait(),
        }
    }

    pub async fn wait(&mut self) -> std::io::Result<std::process::ExitStatus> {
        match self {
            Self::Tokio(child) => child.wait().await,
            #[cfg(target_os = "linux")]
            Self::Supervised(sup) => sup.wait().await,
        }
    }

    pub fn start_kill(&mut self) -> std::io::Result<()> {
        match self {
            Self::Tokio(child) => child.start_kill(),
            #[cfg(target_os = "linux")]
            Self::Supervised(sup) => {
                sup.start_kill();
                Ok(())
            }
        }
    }

    #[cfg(test)]
    pub fn take_stdout(&mut self) -> Option<tokio::process::ChildStdout> {
        match self {
            Self::Tokio(child) => child.stdout.take(),
            #[cfg(target_os = "linux")]
            Self::Supervised(_) => None,
        }
    }

    #[cfg(all(test, target_os = "windows"))]
    pub fn raw_handle(&self) -> Option<std::os::windows::io::RawHandle> {
        match self {
            Self::Tokio(child) => child.raw_handle(),
        }
    }
}

#[cfg(target_os = "linux")]
pub struct LinuxSupervisor {
    helper_pid: libc::pid_t,
    child_pid: libc::pid_t,
    exit: Option<std::process::ExitStatus>,
    pidfd: Option<tokio::io::unix::AsyncFd<OwnedFd>>,
    life_write: Option<OwnedFd>,
    fallback_sleep: Option<std::pin::Pin<Box<tokio::time::Sleep>>>,
}

#[cfg(target_os = "linux")]
fn try_waitpid_helper(helper_pid: libc::pid_t) -> std::io::Result<Option<std::process::ExitStatus>> {
    use std::os::unix::process::ExitStatusExt;
    loop {
        let mut raw_status: libc::c_int = 0;
        let rc = unsafe { libc::waitpid(helper_pid, &mut raw_status, libc::WNOHANG) };
        if rc == helper_pid {
            return Ok(Some(std::process::ExitStatus::from_raw(raw_status)));
        }
        if rc == 0 {
            return Ok(None);
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        return Err(err);
    }
}

#[cfg(target_os = "linux")]
impl LinuxSupervisor {
    fn try_wait(&mut self) -> std::io::Result<Option<std::process::ExitStatus>> {
        if let Some(status) = self.exit {
            return Ok(Some(status));
        }
        let status = try_waitpid_helper(self.helper_pid)?;
        if status.is_some() {
            self.exit = status;
            self.life_write.take();
        }
        Ok(status)
    }

    async fn wait(&mut self) -> std::io::Result<std::process::ExitStatus> {
        use std::future::Future;
        std::future::poll_fn(|cx| {
            if let Some(status) = self.exit {
                return std::task::Poll::Ready(Ok(status));
            }
            if let Some(status) = try_waitpid_helper(self.helper_pid)? {
                self.exit = Some(status);
                self.life_write.take();
                return std::task::Poll::Ready(Ok(status));
            }
            if let Some(ref pidfd) = self.pidfd {
                loop {
                    match pidfd.poll_read_ready(cx) {
                        std::task::Poll::Pending => return std::task::Poll::Pending,
                        std::task::Poll::Ready(Err(err)) => return std::task::Poll::Ready(Err(err)),
                        std::task::Poll::Ready(Ok(mut guard)) => {
                            if let Some(status) = try_waitpid_helper(self.helper_pid)? {
                                self.exit = Some(status);
                                self.life_write.take();
                                return std::task::Poll::Ready(Ok(status));
                            }
                            guard.clear_ready();
                        }
                    }
                }
            }
            loop {
                let sleep = self
                    .fallback_sleep
                    .get_or_insert_with(|| Box::pin(tokio::time::sleep(Duration::from_millis(20))));
                match sleep.as_mut().poll(cx) {
                    std::task::Poll::Pending => return std::task::Poll::Pending,
                    std::task::Poll::Ready(()) => {
                        self.fallback_sleep = None;
                        if let Some(status) = try_waitpid_helper(self.helper_pid)? {
                            self.exit = Some(status);
                            self.life_write.take();
                            return std::task::Poll::Ready(Ok(status));
                        }
                    }
                }
            }
        })
        .await
    }

    fn start_kill(&mut self) {
        self.life_write.take();
    }
}

#[cfg(target_os = "linux")]
impl Drop for LinuxSupervisor {
    fn drop(&mut self) {
        self.life_write.take();
        if self.exit.is_none() {
            let helper_pid = self.helper_pid;
            if let Ok(None) = try_waitpid_helper(helper_pid) {
                if let Err(err) = std::thread::Builder::new()
                    .name("agy-ls-reaper".to_string())
                    .spawn(move || unsafe {
                        linux_supervisor::reap_helper_sync(helper_pid);
                    })
                {
                    crate::diag_log::log_line(
                        "WARN",
                        "SERVER",
                        &format!(
                            "failed to spawn agy-ls-reaper thread for helper pid {helper_pid}: {err}"
                        ),
                    );
                }
            }
        }
    }
}

pub struct RunningServer {
    pub child: ServerChild,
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

/// Attaches a suspended child process to a Win32 Job Object configured with
/// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` so Windows attempts to terminate
/// `language_server.exe` and its descendants if the client exits or crashes.
#[cfg(target_os = "windows")]
fn attach_kill_on_close_job(process_handle: *mut std::ffi::c_void, pid: u32) -> Option<WinJobGuard> {
    use std::ffi::c_void;
    use std::ptr;

    const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS: u32 = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x0000_2000;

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
        fn AssignProcessToJobObject(h_job: *mut c_void, h_process: *mut c_void) -> i32;
        fn CloseHandle(h_object: *mut c_void) -> i32;
        fn GetLastError() -> u32;
    }

    unsafe {
        let job = CreateJobObjectW(ptr::null_mut(), ptr::null());
        if job.is_null() {
            let err = GetLastError();
            crate::diag_log::log_line(
                "WARN",
                "SERVER",
                &format!("CreateJobObjectW failed for language server pid={pid} (win32_err={err})"),
            );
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
            let err = GetLastError();
            CloseHandle(job);
            crate::diag_log::log_line(
                "WARN",
                "SERVER",
                &format!(
                    "SetInformationJobObject(KILL_ON_JOB_CLOSE) failed for language server pid={pid} (win32_err={err})"
                ),
            );
            return None;
        }
        if AssignProcessToJobObject(job, process_handle) == 0 {
            let err = GetLastError();
            CloseHandle(job);
            crate::diag_log::log_line(
                "WARN",
                "SERVER",
                &format!(
                    "AssignProcessToJobObject failed for language server pid={pid} (win32_err={err})"
                ),
            );
            return None;
        }
        Some(WinJobGuard(job))
    }
}

#[cfg(target_os = "windows")]
fn resume_process_main_thread(pid: u32) -> Result<(), String> {
    use std::ffi::c_void;

    const TH32CS_SNAPTHREAD: u32 = 0x0000_0004;
    const THREAD_SUSPEND_RESUME: u32 = 0x0002;
    let invalid_handle = (-1isize) as *mut c_void;

    #[repr(C)]
    struct ThreadEntry32 {
        dw_size: u32,
        cnt_usage: u32,
        th32_thread_id: u32,
        th32_owner_process_id: u32,
        tp_base_pri: i32,
        tp_delta_pri: i32,
        dw_flags: u32,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateToolhelp32Snapshot(dw_flags: u32, th32_process_id: u32) -> *mut c_void;
        fn Thread32First(h_snapshot: *mut c_void, lpte: *mut ThreadEntry32) -> i32;
        fn Thread32Next(h_snapshot: *mut c_void, lpte: *mut ThreadEntry32) -> i32;
        fn OpenThread(
            dw_desired_access: u32,
            b_inherit_handle: i32,
            dw_thread_id: u32,
        ) -> *mut c_void;
        fn ResumeThread(h_thread: *mut c_void) -> u32;
        fn CloseHandle(h_object: *mut c_void) -> i32;
        fn GetLastError() -> u32;
    }

    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        if snapshot.is_null() || snapshot == invalid_handle {
            return Err(format!(
                "CreateToolhelp32Snapshot failed (win32_err={})",
                GetLastError()
            ));
        }
        let mut entry: ThreadEntry32 = std::mem::zeroed();
        entry.dw_size = std::mem::size_of::<ThreadEntry32>() as u32;
        let mut resumed = 0usize;
        let mut first_error: Option<String> = None;
        let mut has_entry = Thread32First(snapshot, &mut entry);
        while has_entry != 0 {
            if entry.th32_owner_process_id == pid {
                let thread = OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32_thread_id);
                if thread.is_null() {
                    first_error.get_or_insert_with(|| {
                        format!(
                            "OpenThread(tid={}) failed (win32_err={})",
                            entry.th32_thread_id,
                            GetLastError()
                        )
                    });
                } else {
                    let prev_suspend = ResumeThread(thread);
                    let err = GetLastError();
                    CloseHandle(thread);
                    if prev_suspend == u32::MAX {
                        first_error.get_or_insert_with(|| {
                            format!(
                                "ResumeThread(tid={}) failed (win32_err={err})",
                                entry.th32_thread_id
                            )
                        });
                    } else {
                        resumed += 1;
                    }
                }
            }
            entry.dw_size = std::mem::size_of::<ThreadEntry32>() as u32;
            has_entry = Thread32Next(snapshot, &mut entry);
        }
        CloseHandle(snapshot);
        if resumed == 0 {
            return Err(first_error
                .unwrap_or_else(|| format!("no thread found for suspended pid={pid}")));
        }
        if let Some(err) = first_error {
            return Err(err);
        }
        Ok(())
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
            child: ServerChild::Tokio(child),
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

    async fn wait_until_gone(&self, child: &mut ServerChild, timeout: Duration) -> bool {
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
    child: &mut ServerChild,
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
    let after_bearer = BEARER_TOKEN_REGEX.replace_all(&after_csrf, "Bearer [REDACTED]");
    crate::diag_log::redact_line(&after_bearer).into_owned()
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
    child: &mut ServerChild,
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
    child: &mut ServerChild,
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

#[cfg(target_os = "linux")]
mod linux_supervisor {
    use super::*;
    use std::collections::BTreeMap;
    use std::ffi::{CString, OsString};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;

    fn make_cloexec_pipe() -> std::io::Result<(OwnedFd, OwnedFd)> {
        let mut fds = [0 as libc::c_int; 2];
        if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        unsafe { Ok((OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1]))) }
    }

    fn set_nonblock(fd: &OwnedFd) -> std::io::Result<()> {
        let raw = fd.as_raw_fd();
        let flags = unsafe { libc::fcntl(raw, libc::F_GETFL) };
        if flags < 0 {
            return Err(std::io::Error::last_os_error());
        }
        if unsafe { libc::fcntl(raw, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }

    fn cstring_from_bytes(bytes: &[u8], label: &str) -> CoreResult<CString> {
        CString::new(bytes)
            .map_err(|_| CoreError::InvalidInput(format!("{label} contains interior NUL byte")))
    }

    fn read_up_to(fd: libc::c_int, buf: &mut [u8]) -> usize {
        let mut total = 0;
        while total < buf.len() {
            let n = unsafe {
                libc::read(
                    fd,
                    buf[total..].as_mut_ptr().cast::<libc::c_void>(),
                    buf.len() - total,
                )
            };
            if n > 0 {
                total += n as usize;
                continue;
            }
            if n == 0 {
                break;
            }
            let err = unsafe { *libc::__errno_location() };
            if err == libc::EINTR {
                continue;
            }
            break;
        }
        total
    }

    unsafe fn write_all_raw(fd: libc::c_int, bytes: &[u8]) {
        let mut sent = 0;
        while sent < bytes.len() {
            let n = libc::write(
                fd,
                bytes[sent..].as_ptr().cast::<libc::c_void>(),
                bytes.len() - sent,
            );
            if n > 0 {
                sent += n as usize;
            } else if n == -1 && *libc::__errno_location() == libc::EINTR {
                continue;
            } else {
                break;
            }
        }
    }

    unsafe fn lift_above(fd: libc::c_int, min_fd: libc::c_int) -> Result<libc::c_int, libc::c_int> {
        if fd < min_fd {
            let lifted = libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, min_fd);
            if lifted < 0 {
                return Err(*libc::__errno_location());
            }
            Ok(lifted)
        } else {
            Ok(fd)
        }
    }

    #[cfg(any(target_arch = "x86_64", target_arch = "aarch64"))]
    unsafe fn raw_fork_no_atfork() -> libc::pid_t {
        libc::syscall(
            libc::SYS_clone,
            libc::SIGCHLD as libc::c_ulong,
            0usize,
            0usize,
            0usize,
            0usize,
        ) as libc::pid_t
    }

    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    unsafe fn raw_fork_no_atfork() -> libc::pid_t {
        libc::fork()
    }

    unsafe fn close_fds_from(min_fd: libc::c_int) {
        if libc::syscall(
            libc::SYS_close_range,
            min_fd as libc::c_uint,
            u32::MAX,
            0 as libc::c_uint,
        ) == 0
        {
            return;
        }
        let mut rlim = libc::rlimit {
            rlim_cur: 4096,
            rlim_max: 4096,
        };
        let limit = if libc::getrlimit(libc::RLIMIT_NOFILE, &mut rlim) == 0 {
            if rlim.rlim_cur == libc::RLIM_INFINITY {
                1_048_576
            } else {
                rlim.rlim_cur.min(libc::c_int::MAX as libc::rlim_t) as libc::c_int
            }
        } else {
            4096
        };
        let mut fd = min_fd;
        while fd < limit {
            libc::close(fd);
            fd += 1;
        }
    }

    unsafe fn build_children_path(h_pid: libc::pid_t, out: &mut [u8; 64]) -> usize {
        let prefix = b"/proc/self/task/";
        let suffix = b"/children\0";
        let mut pos = 0;
        for &b in prefix {
            out[pos] = b;
            pos += 1;
        }
        let mut digits = [0u8; 16];
        let mut dlen = 0;
        let mut n = h_pid.unsigned_abs();
        if n == 0 {
            digits[0] = b'0';
            dlen = 1;
        } else {
            while n > 0 {
                digits[dlen] = b'0' + (n % 10) as u8;
                n /= 10;
                dlen += 1;
            }
        }
        while dlen > 0 {
            dlen -= 1;
            out[pos] = digits[dlen];
            pos += 1;
        }
        for &b in suffix {
            out[pos] = b;
            pos += 1;
        }
        pos
    }

    unsafe fn kill_adopted_children(h_pid: libc::pid_t) -> bool {
        let mut path = [0u8; 64];
        let _ = build_children_path(h_pid, &mut path);
        let fd = libc::open(
            path.as_ptr().cast::<libc::c_char>(),
            libc::O_RDONLY | libc::O_CLOEXEC,
        );
        if fd < 0 {
            return false;
        }
        let mut buf = [0u8; 1024];
        let mut killed_any = false;
        let mut cur: libc::pid_t = 0;
        let mut in_num = false;
        let mut overflow = false;
        loop {
            let n = libc::read(fd, buf.as_mut_ptr().cast::<libc::c_void>(), buf.len());
            if n < 0 {
                if *libc::__errno_location() == libc::EINTR {
                    continue;
                }
                in_num = false;
                break;
            }
            if n == 0 {
                break;
            }
            for &b in &buf[..n as usize] {
                if b.is_ascii_digit() {
                    if !overflow {
                        if let Some(next) = cur
                            .checked_mul(10)
                            .and_then(|v| v.checked_add((b - b'0') as libc::pid_t))
                        {
                            cur = next;
                        } else {
                            overflow = true;
                        }
                    }
                    in_num = true;
                } else if in_num {
                    if !overflow && cur > 0 {
                        libc::kill(cur, libc::SIGKILL);
                        killed_any = true;
                    }
                    cur = 0;
                    in_num = false;
                    overflow = false;
                }
            }
        }
        libc::close(fd);
        if in_num && !overflow && cur > 0 {
            libc::kill(cur, libc::SIGKILL);
            killed_any = true;
        }
        killed_any
    }

    unsafe fn kill_remaining_adopted(h_pid: libc::pid_t) {
        for _ in 0..5 {
            loop {
                let mut status: libc::c_int = 0;
                if libc::waitpid(-1, &mut status, libc::WNOHANG) <= 0 {
                    break;
                }
            }
            if !kill_adopted_children(h_pid) {
                break;
            }
            let req = libc::timespec {
                tv_sec: 0,
                tv_nsec: 10_000_000,
            };
            libc::nanosleep(&req, std::ptr::null_mut());
        }
    }

    unsafe fn reap_and_kill_adopted(y_pid: libc::pid_t, h_pid: libc::pid_t) {
        loop {
            let mut status: libc::c_int = 0;
            let rc = libc::waitpid(y_pid, &mut status, 0);
            if rc >= 0 || *libc::__errno_location() != libc::EINTR {
                break;
            }
        }
        kill_remaining_adopted(h_pid);
    }

    pub(super) unsafe fn reap_helper_sync(helper_pid: libc::pid_t) {
        loop {
            let mut status: libc::c_int = 0;
            let rc = libc::waitpid(helper_pid, &mut status, 0);
            if rc >= 0 || *libc::__errno_location() != libc::EINTR {
                break;
            }
        }
    }

    struct HelperGuard {
        helper_pid: libc::pid_t,
        life_write: Option<OwnedFd>,
        armed: bool,
    }

    impl Drop for HelperGuard {
        fn drop(&mut self) {
            if self.armed {
                self.life_write.take();
                unsafe { reap_helper_sync(self.helper_pid) };
            }
        }
    }

    pub(super) fn spawn(
        binary_path: &Path,
        args: &[String],
        csrf_token: &str,
        force_file_token_storage: bool,
        profile_home_dir: Option<&Path>,
        real_home_dir: Option<&Path>,
    ) -> CoreResult<(
        ServerChild,
        tokio::net::unix::pipe::Receiver,
        tokio::net::unix::pipe::Receiver,
        u32,
    )> {
        let prog = cstring_from_bytes(binary_path.as_os_str().as_bytes(), "binary path")?;
        let mut argv_cstrs = Vec::with_capacity(args.len() + 1);
        argv_cstrs.push(prog.clone());
        for arg in args {
            argv_cstrs.push(cstring_from_bytes(arg.as_bytes(), "server arg")?);
        }
        let mut argv_ptrs: Vec<*const libc::c_char> =
            argv_cstrs.iter().map(|s| s.as_ptr()).collect();
        argv_ptrs.push(std::ptr::null());

        let mut env_map: BTreeMap<OsString, OsString> = std::env::vars_os().collect();
        for (key, value) in build_server_env_overrides(
            csrf_token,
            force_file_token_storage,
            profile_home_dir,
            real_home_dir,
            false,
        ) {
            env_map.insert(OsString::from(key), value);
        }
        let mut env_cstrs = Vec::with_capacity(env_map.len());
        for (k, v) in env_map {
            let mut entry = Vec::with_capacity(k.as_bytes().len() + 1 + v.as_bytes().len());
            entry.extend_from_slice(k.as_bytes());
            entry.push(b'=');
            entry.extend_from_slice(v.as_bytes());
            env_cstrs.push(cstring_from_bytes(&entry, "server env")?);
        }
        let mut env_ptrs: Vec<*const libc::c_char> =
            env_cstrs.iter().map(|s| s.as_ptr()).collect();
        env_ptrs.push(std::ptr::null());

        let devnull_raw = unsafe {
            libc::open(c"/dev/null".as_ptr(), libc::O_RDWR | libc::O_CLOEXEC)
        };
        if devnull_raw < 0 {
            return Err(CoreError::Io(std::io::Error::last_os_error()));
        }
        let devnull = unsafe { OwnedFd::from_raw_fd(devnull_raw) };

        let (stdout_r, stdout_w) = make_cloexec_pipe()?;
        let (stderr_r, stderr_w) = make_cloexec_pipe()?;
        let (life_r, life_w) = make_cloexec_pipe()?;
        let (ready_r, ready_w) = make_cloexec_pipe()?;
        let (exec_err_r, exec_err_w) = make_cloexec_pipe()?;

        let raw_stdout_r = stdout_r.as_raw_fd();
        let raw_stderr_r = stderr_r.as_raw_fd();
        let raw_life_w = life_w.as_raw_fd();
        let raw_ready_r = ready_r.as_raw_fd();
        let raw_exec_err_r = exec_err_r.as_raw_fd();

        let raw_devnull = devnull.as_raw_fd();
        let raw_stdout_w = stdout_w.as_raw_fd();
        let raw_stderr_w = stderr_w.as_raw_fd();
        let raw_life_r = life_r.as_raw_fd();
        let raw_ready_w = ready_w.as_raw_fd();
        let raw_exec_err_w = exec_err_w.as_raw_fd();

        let prog_ptr = prog.as_ptr();
        let argv_ptr = argv_ptrs.as_ptr();
        let env_ptr = env_ptrs.as_ptr();

        let h_pid = unsafe { libc::fork() };
        if h_pid < 0 {
            return Err(CoreError::Transport(format!(
                "failed to fork supervisor for {}: {}",
                binary_path.to_string_lossy(),
                std::io::Error::last_os_error()
            )));
        }

        if h_pid == 0 {
            unsafe {
                // Async-signal-safe helper process only (no allocations, no mutexes, no Rust drop).
                libc::close(raw_stdout_r);
                libc::close(raw_stderr_r);
                libc::close(raw_life_w);
                libc::close(raw_ready_r);
                libc::close(raw_exec_err_r);

                libc::setpgid(0, 0);
                libc::prctl(libc::PR_SET_CHILD_SUBREAPER, 1 as libc::c_ulong, 0, 0, 0);

                let mut chld_mask: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut chld_mask);
                libc::sigaddset(&mut chld_mask, libc::SIGCHLD);
                let mut orig_mask: libc::sigset_t = std::mem::zeroed();
                libc::sigprocmask(libc::SIG_BLOCK, &chld_mask, &mut orig_mask);
                let sfd = libc::signalfd(-1, &chld_mask, libc::SFD_NONBLOCK | libc::SFD_CLOEXEC);
                if sfd < 0 {
                    let err = -(*libc::__errno_location());
                    write_all_raw(raw_ready_w, &err.to_le_bytes());
                    libc::_exit(1);
                }

                let my_pid = libc::getpid();
                let y_pid = raw_fork_no_atfork();
                if y_pid < 0 {
                    let err = -(*libc::__errno_location());
                    write_all_raw(raw_ready_w, &err.to_le_bytes());
                    libc::_exit(1);
                }
                if y_pid == 0 {
                    libc::setpgid(0, 0);
                    if libc::prctl(
                        libc::PR_SET_PDEATHSIG,
                        libc::SIGKILL as libc::c_ulong,
                        0,
                        0,
                        0,
                    ) == -1
                    {
                        let err = *libc::__errno_location();
                        write_all_raw(raw_exec_err_w, &err.to_le_bytes());
                        libc::_exit(127);
                    }
                    if libc::getppid() != my_pid {
                        libc::_exit(127);
                    }
                    libc::sigprocmask(libc::SIG_SETMASK, &orig_mask, std::ptr::null_mut());

                    // Close helper-only fds BEFORE dup2 onto 0/1/2 so closed parent stdio cannot collide.
                    libc::close(raw_life_r);
                    libc::close(raw_ready_w);
                    libc::close(sfd);

                    let exec_err_w = match lift_above(raw_exec_err_w, 3) {
                        Ok(fd) => fd,
                        Err(err) => {
                            write_all_raw(raw_exec_err_w, &err.to_le_bytes());
                            libc::_exit(127);
                        }
                    };
                    let dn = match lift_above(raw_devnull, 3) {
                        Ok(fd) => fd,
                        Err(err) => {
                            write_all_raw(exec_err_w, &err.to_le_bytes());
                            libc::_exit(127);
                        }
                    };
                    let ow = match lift_above(raw_stdout_w, 3) {
                        Ok(fd) => fd,
                        Err(err) => {
                            write_all_raw(exec_err_w, &err.to_le_bytes());
                            libc::_exit(127);
                        }
                    };
                    let ew = match lift_above(raw_stderr_w, 3) {
                        Ok(fd) => fd,
                        Err(err) => {
                            write_all_raw(exec_err_w, &err.to_le_bytes());
                            libc::_exit(127);
                        }
                    };
                    for (src, dst) in [(dn, 0), (ow, 1), (ew, 2)] {
                        if libc::dup2(src, dst) < 0 {
                            let err = *libc::__errno_location();
                            write_all_raw(exec_err_w, &err.to_le_bytes());
                            libc::_exit(127);
                        }
                    }

                    libc::execve(prog_ptr, argv_ptr, env_ptr);
                    let err = *libc::__errno_location();
                    write_all_raw(exec_err_w, &err.to_le_bytes());
                    libc::_exit(127);
                }

                // Helper parent of language_server (`y_pid`).
                libc::setpgid(y_pid, y_pid);
                write_all_raw(raw_ready_w, &y_pid.to_le_bytes());
                libc::close(raw_stdout_w);
                libc::close(raw_stderr_w);
                libc::close(raw_exec_err_w);
                libc::close(raw_ready_w);

                let (Ok(dn_hi), Ok(life_hi), Ok(sfd_hi)) = (
                    lift_above(raw_devnull, 5),
                    lift_above(raw_life_r, 5),
                    lift_above(sfd, 5),
                ) else {
                    libc::kill(-y_pid, libc::SIGKILL);
                    reap_and_kill_adopted(y_pid, my_pid);
                    libc::_exit(1);
                };
                if libc::dup2(dn_hi, 0) < 0
                    || libc::dup2(dn_hi, 1) < 0
                    || libc::dup2(dn_hi, 2) < 0
                    || libc::dup2(life_hi, 3) < 0
                    || libc::dup2(sfd_hi, 4) < 0
                {
                    libc::kill(-y_pid, libc::SIGKILL);
                    reap_and_kill_adopted(y_pid, my_pid);
                    libc::_exit(1);
                }
                close_fds_from(5);

                let mut pfds = [
                    libc::pollfd {
                        fd: 3,
                        events: libc::POLLIN,
                        revents: 0,
                    },
                    libc::pollfd {
                        fd: 4,
                        events: libc::POLLIN,
                        revents: 0,
                    },
                ];
                loop {
                    let rc = libc::poll(pfds.as_mut_ptr(), 2, -1);
                    if rc < 0 {
                        if *libc::__errno_location() == libc::EINTR {
                            continue;
                        }
                        break;
                    }
                    if pfds[0].revents != 0 {
                        let mut buf = [0u8; 16];
                        let n = libc::read(3, buf.as_mut_ptr().cast::<libc::c_void>(), buf.len());
                        if n <= 0 {
                            libc::kill(-y_pid, libc::SIGKILL);
                            reap_and_kill_adopted(y_pid, my_pid);
                            libc::_exit(0);
                        }
                    }
                    if pfds[1].revents != 0 {
                        let mut siginfo = [0u8; 128];
                        while libc::read(
                            4,
                            siginfo.as_mut_ptr().cast::<libc::c_void>(),
                            siginfo.len(),
                        ) > 0
                        {}
                        loop {
                            let mut status: libc::c_int = 0;
                            let reaped = libc::waitpid(-1, &mut status, libc::WNOHANG);
                            if reaped <= 0 {
                                break;
                            }
                            if reaped == y_pid {
                                kill_remaining_adopted(my_pid);
                                if libc::WIFEXITED(status) {
                                    libc::_exit(libc::WEXITSTATUS(status));
                                }
                                if libc::WIFSIGNALED(status) {
                                    let sig = libc::WTERMSIG(status);
                                    libc::signal(sig, libc::SIG_DFL);
                                    libc::sigprocmask(
                                        libc::SIG_SETMASK,
                                        &orig_mask,
                                        std::ptr::null_mut(),
                                    );
                                    libc::raise(sig);
                                    libc::_exit(128 + sig);
                                }
                                libc::_exit(1);
                            }
                        }
                    }
                }
                libc::kill(-y_pid, libc::SIGKILL);
                reap_and_kill_adopted(y_pid, my_pid);
                libc::_exit(1);
            }
        }

        // Parent process: close child ends immediately and arm HelperGuard until LinuxSupervisor takes ownership.
        drop(devnull);
        drop(stdout_w);
        drop(stderr_w);
        drop(life_r);
        drop(ready_w);
        drop(exec_err_w);
        let mut guard = HelperGuard {
            helper_pid: h_pid,
            life_write: Some(life_w),
            armed: true,
        };

        let mut ready_buf = [0u8; 4];
        let ready_n = read_up_to(ready_r.as_raw_fd(), &mut ready_buf);
        drop(ready_r);
        if ready_n != 4 {
            return Err(CoreError::Transport(format!(
                "failed to spawn {}: supervisor did not report child pid",
                binary_path.to_string_lossy()
            )));
        }
        let y_pid = i32::from_le_bytes(ready_buf);
        if y_pid <= 0 {
            let os_err = std::io::Error::from_raw_os_error(-y_pid);
            return Err(CoreError::Transport(format!(
                "failed to spawn {}: {os_err}",
                binary_path.to_string_lossy()
            )));
        }

        let mut err_buf = [0u8; 4];
        let err_n = read_up_to(exec_err_r.as_raw_fd(), &mut err_buf);
        drop(exec_err_r);
        if err_n == 4 {
            let errno = i32::from_le_bytes(err_buf);
            let os_err = std::io::Error::from_raw_os_error(errno);
            return Err(CoreError::Transport(format!(
                "failed to spawn {}: {os_err}",
                binary_path.to_string_lossy()
            )));
        }

        set_nonblock(&stdout_r)?;
        set_nonblock(&stderr_r)?;
        let stdout = tokio::net::unix::pipe::Receiver::from_owned_fd(stdout_r)?;
        let stderr = tokio::net::unix::pipe::Receiver::from_owned_fd(stderr_r)?;

        let pidfd_raw =
            unsafe { libc::syscall(libc::SYS_pidfd_open, h_pid, 0 as libc::c_uint) } as libc::c_int;
        let pidfd = if pidfd_raw >= 0 {
            let owned = unsafe { OwnedFd::from_raw_fd(pidfd_raw) };
            if set_nonblock(&owned).is_ok() {
                // SAFETY: `owned` is a freshly created, exclusively owned pidfd.
                unsafe {
                    tokio::io::unix::AsyncFd::register_with_interest(
                        owned,
                        tokio::io::Interest::READABLE,
                    )
                }
                .ok()
            } else {
                None
            }
        } else {
            None
        };

        guard.armed = false;
        let supervisor = LinuxSupervisor {
            helper_pid: h_pid,
            child_pid: y_pid,
            exit: None,
            pidfd,
            life_write: guard.life_write.take(),
            fallback_sleep: None,
        };
        Ok((
            ServerChild::Supervised(supervisor),
            stdout,
            stderr,
            y_pid as u32,
        ))
    }
}

fn env_is_nonempty(lookup_env: &impl Fn(&str) -> Option<std::ffi::OsString>, key: &str) -> bool {
    lookup_env(key).is_some_and(|value| !value.is_empty())
}

fn profile_env_overrides_with(
    home_dir: &Path,
    real_home_dir: Option<&Path>,
    is_windows: bool,
    lookup_env: impl Fn(&str) -> Option<std::ffi::OsString>,
) -> Vec<(&'static str, std::ffi::OsString)> {
    let mut vars = Vec::new();
    if is_windows {
        // Go's `os.UserHomeDir()` reads `USERPROFILE` on Windows, which is the only
        // variable `language_server` uses to locate `.gemini/jetski-standalone-oauth-token`.
        // Leave `APPDATA` and `LOCALAPPDATA` inherited from the host environment so tools
        // spawned by the agent or terminal (e.g. `gh`, Inno Setup, Flutter/Dart) still
        // find user credentials and installed programs.
        vars.push(("USERPROFILE", home_dir.as_os_str().to_owned()));
    } else {
        // Go's `os.UserHomeDir()` reads `HOME` on Unix.
        vars.push(("HOME", home_dir.as_os_str().to_owned()));
        // Anchor unset XDG base directories to the real home so Unix CLIs (such as `gh`,
        // `git`, and `uv`) do not fall back to the isolated profile directory.
        if let Some(real_home) = real_home_dir {
            for (key, value) in [
                ("XDG_CONFIG_HOME", real_home.join(".config")),
                ("XDG_DATA_HOME", real_home.join(".local").join("share")),
                ("XDG_STATE_HOME", real_home.join(".local").join("state")),
                ("XDG_CACHE_HOME", real_home.join(".cache")),
            ] {
                if !env_is_nonempty(&lookup_env, key) {
                    vars.push((key, value.into_os_string()));
                }
            }
        }
    }
    if let Some(real_home) = real_home_dir {
        if !env_is_nonempty(&lookup_env, "CARGO_HOME") {
            vars.push(("CARGO_HOME", real_home.join(".cargo").into_os_string()));
        }
        if !env_is_nonempty(&lookup_env, "RUSTUP_HOME") {
            vars.push(("RUSTUP_HOME", real_home.join(".rustup").into_os_string()));
        }
        if !is_windows && !env_is_nonempty(&lookup_env, "PUB_CACHE") {
            vars.push(("PUB_CACHE", real_home.join(".pub-cache").into_os_string()));
        }
    }
    vars
}

/// Formats a filesystem path for Git `[include] path = ...` without relying on
/// `GIT_CONFIG_GLOBAL` (which would suppress `$XDG_CONFIG_HOME/git/config`).
fn format_gitconfig_include_path(path: &Path) -> String {
    let raw = path.to_string_lossy();
    let normalized = if cfg!(windows) {
        raw.replace('\\', "/")
    } else {
        raw.into_owned()
    };
    let escaped = normalized.replace('\\', "\\\\").replace('"', "\\\"");
    format!("\"{escaped}\"")
}

const MANAGED_GITCONFIG_START: &str = "# >>> repultion managed host gitconfig >>>\n";
const MANAGED_GITCONFIG_END: &str = "# <<< repultion managed host gitconfig <<<\n";
const LEGACY_MANAGED_GITCONFIG_HEADER: &str =
    "# Managed by Repultion to preserve host global git config inside isolated profile HOME.";

/// Atomically updates only the managed host-config `[include]` section of an
/// isolated profile `.gitconfig` in Git's native precedence order (XDG config
/// first on Windows when `XDG_CONFIG_HOME` is unset, then `~/.gitconfig`)
/// without setting `GIT_CONFIG_GLOBAL`. Preserves any user-authored profile
/// settings placed outside the managed markers and refuses to follow symlinks
/// or overwrite non-regular files.
pub(crate) fn sync_profile_gitconfig(
    profile_home_dir: &Path,
    real_home_dir: &Path,
    is_windows: bool,
    has_explicit_xdg_config_home: bool,
) -> std::io::Result<()> {
    use std::io::Write as _;

    let target = profile_home_dir.join(".gitconfig");
    let existing = match std::fs::symlink_metadata(&target) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "refusing to overwrite symlink or non-regular profile .gitconfig",
                ));
            }
            Some(std::fs::read_to_string(&target)?)
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => return Err(err),
    };

    let mut managed_block = String::from(MANAGED_GITCONFIG_START);
    if is_windows && !has_explicit_xdg_config_home {
        let xdg_git = real_home_dir.join(".config").join("git").join("config");
        managed_block.push_str("[include]\n\tpath = ");
        managed_block.push_str(&format_gitconfig_include_path(&xdg_git));
        managed_block.push('\n');
    }
    let real_gitconfig = real_home_dir.join(".gitconfig");
    managed_block.push_str("[include]\n\tpath = ");
    managed_block.push_str(&format_gitconfig_include_path(&real_gitconfig));
    managed_block.push('\n');
    managed_block.push_str(MANAGED_GITCONFIG_END);

    let updated = match existing {
        None => managed_block,
        Some(ref current) => {
            if let (Some(start), Some(rel_end)) = (
                current.find(MANAGED_GITCONFIG_START),
                current.find(MANAGED_GITCONFIG_END),
            ) {
                if start < rel_end {
                    let end = rel_end + MANAGED_GITCONFIG_END.len();
                    let mut next = String::with_capacity(current.len() + managed_block.len());
                    next.push_str(&current[..start]);
                    next.push_str(&managed_block);
                    next.push_str(&current[end..]);
                    next
                } else {
                    format!("{managed_block}\n{current}")
                }
            } else if current.is_empty()
                || (current.starts_with(LEGACY_MANAGED_GITCONFIG_HEADER)
                    && !current.lines().any(|line| {
                        let trimmed = line.trim();
                        trimmed.starts_with('[') && !trimmed.eq_ignore_ascii_case("[include]")
                    }))
            {
                managed_block
            } else {
                // Prepend host includes so any user-authored `git config --global`
                // entries already in the profile override host defaults (last wins).
                format!("{managed_block}\n{current}")
            }
        }
    };

    if existing.as_deref() == Some(updated.as_str()) {
        return Ok(());
    }

    let mut temp = tempfile::NamedTempFile::new_in(profile_home_dir)?;
    temp.write_all(updated.as_bytes())?;
    temp.as_file().sync_all()?;

    // Re-verify target is still not a symlink right before persisting.
    if let Ok(meta) = std::fs::symlink_metadata(&target) {
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "refusing to overwrite symlink or non-regular profile .gitconfig",
            ));
        }
    }

    temp.persist(&target).map(|_| ()).map_err(|e| e.error)
}

pub(crate) fn build_server_env_overrides_with(
    csrf_token: &str,
    force_file_token_storage: bool,
    profile_home_dir: Option<&Path>,
    real_home_dir: Option<&Path>,
    is_windows: bool,
    lookup_env: impl Fn(&str) -> Option<std::ffi::OsString>,
) -> Vec<(&'static str, std::ffi::OsString)> {
    let mut vars = vec![
        (
            "ANTIGRAVITY_SERVER_CSRF_TOKEN",
            std::ffi::OsString::from(csrf_token),
        ),
        (
            "AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP",
            std::ffi::OsString::from("1"),
        ),
    ];
    if force_file_token_storage {
        vars.push((
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE",
            std::ffi::OsString::from("1"),
        ));
    }
    if let Some(home_dir) = profile_home_dir {
        vars.extend(profile_env_overrides_with(
            home_dir,
            real_home_dir,
            is_windows,
            lookup_env,
        ));
    }
    vars
}

pub(crate) fn build_server_env_overrides(
    csrf_token: &str,
    force_file_token_storage: bool,
    profile_home_dir: Option<&Path>,
    real_home_dir: Option<&Path>,
    is_windows: bool,
) -> Vec<(&'static str, std::ffi::OsString)> {
    build_server_env_overrides_with(
        csrf_token,
        force_file_token_storage,
        profile_home_dir,
        real_home_dir,
        is_windows,
        |key| std::env::var_os(key),
    )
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
    // profile's own directory (where `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` stores
    // `.gemini/jetski-standalone-oauth-token`) while keeping `--gemini_dir` pointed
    // directly at the user's real `~/.gemini` (so conversations, projects, brain, and
    // MCP configs remain shared) and preserving host `APPDATA`/`LOCALAPPDATA`/XDG/toolchain
    // paths for tools spawned by the agent or terminal.
    let real_home_dir = BaseDirs::new().map(|b| b.home_dir().to_path_buf());
    let native_gemini_str = if let Some(ref home_dir) = profile_home_dir {
        std::fs::create_dir_all(home_dir.join(".gemini"))?;
        if let Some(ref real_home) = real_home_dir {
            let has_xdg = std::env::var_os("XDG_CONFIG_HOME")
                .is_some_and(|v| !v.is_empty());
            if let Err(err) = sync_profile_gitconfig(
                home_dir,
                real_home,
                cfg!(target_os = "windows"),
                has_xdg,
            ) {
                crate::diag_log::log_line(
                    "WARN",
                    "SERVER_ENV",
                    &format!("failed to write profile .gitconfig: {err}"),
                );
            }
        }
        real_home_dir
            .as_ref()
            .map(|home| home.join(".gemini").to_string_lossy().to_string())
    } else {
        None
    };

    let detected_ide_version = crate::config::detect_ide_version_for_binary(&binary_path);
    let ide_version = detected_ide_version
        .as_deref()
        .unwrap_or(DEFAULT_IDE_VERSION);
    let args = build_ls_args_with_sidecars(
        ide_version,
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
        let log_line = match crate::region_fix::sync_alpha_override_on_disk(
            &binary_path,
            data_dir.as_deref(),
            alpha_channel_override,
        ) {
            Ok(crate::region_fix::AlphaDiskOutcome::Updated {
                enabled,
                file_offset,
            }) => Some(format!(
                "[alpha-override] Disk binary set to {} at file+0x{file_offset:X}",
                if enabled { 1 } else { 0 }
            )),
            Ok(crate::region_fix::AlphaDiskOutcome::AlreadyMatches(true)) => {
                Some("[alpha-override] Disk binary already set to 1".to_string())
            }
            Ok(crate::region_fix::AlphaDiskOutcome::AlreadyMatches(false)) => None,
            Err(err) => Some(format!("[alpha-override] Skipped: {err}")),
        };
        if let Some(msg) = log_line {
            on_event(ServerEvent::LogLine(msg));
        }
    }

    struct SpawnParts {
        child: ServerChild,
        pid: Option<u32>,
        stdout: Box<dyn tokio::io::AsyncRead + Unpin + Send>,
        stderr: Box<dyn tokio::io::AsyncRead + Unpin + Send>,
        #[cfg(unix)]
        process_group: Option<ProcessGroup>,
        #[cfg(target_os = "windows")]
        job_guard: Option<WinJobGuard>,
        #[cfg(target_os = "windows")]
        process_handle: Option<OwnedHandle>,
    }

    #[cfg(target_os = "linux")]
    let parts = {
        let _ = kill_on_exit_job;
        let (child, stdout, stderr, y_pid) = linux_supervisor::spawn(
            &binary_path,
            &args,
            &csrf_token,
            force_file_token_storage,
            profile_home_dir.as_deref(),
            real_home_dir.as_deref(),
        )?;
        SpawnParts {
            child,
            pid: Some(y_pid),
            stdout: Box::new(stdout),
            stderr: Box::new(stderr),
            process_group: ProcessGroup::new(y_pid),
        }
    };

    #[cfg(not(target_os = "linux"))]
    let parts = {
        let mut cmd = Command::new(&binary_path);
        cmd.args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        for (key, value) in build_server_env_overrides(
            &csrf_token,
            force_file_token_storage,
            profile_home_dir.as_deref(),
            real_home_dir.as_deref(),
            cfg!(target_os = "windows"),
        ) {
            cmd.env(key, value);
        }

        #[cfg(unix)]
        cmd.process_group(0);

        #[cfg(target_os = "windows")]
        {
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            const CREATE_SUSPENDED: u32 = 0x0000_0004;
            let flags = if kill_on_exit_job {
                CREATE_NO_WINDOW | CREATE_SUSPENDED
            } else {
                CREATE_NO_WINDOW
            };
            cmd.creation_flags(flags);
        }

        let mut raw_child = cmd.spawn().map_err(|e| {
            CoreError::Transport(format!(
                "failed to spawn {}: {e}",
                binary_path.to_string_lossy()
            ))
        })?;

        let pid = raw_child.id();
        #[cfg(target_os = "windows")]
        let process_handle = retain_process_handle(&raw_child);
        #[cfg(unix)]
        let mut process_group = pid.and_then(ProcessGroup::new);

        #[cfg(target_os = "windows")]
        let job_guard = if kill_on_exit_job {
            let assigned = match (pid, raw_child.raw_handle()) {
                (Some(p), Some(handle)) => attach_kill_on_close_job(handle, p),
                _ => {
                    crate::diag_log::log_line(
                        "WARN",
                        "SERVER",
                        &format!(
                            "cannot attach language server (pid={pid:?}) to kill-on-close Job Object: missing process handle"
                        ),
                    );
                    None
                }
            };
            let resume_res = match pid {
                Some(p) => resume_process_main_thread(p),
                None => Err("missing child pid for suspended process".to_string()),
            };
            if let Err(err) = resume_res {
                crate::diag_log::log_line(
                    "ERROR",
                    "SERVER",
                    &format!("failed to resume suspended language server (pid={pid:?}): {err}"),
                );
                let mut wrapped = ServerChild::Tokio(raw_child);
                terminate_child(&mut wrapped, pid.filter(|_| process_handle.is_some())).await;
                return Err(CoreError::Transport(format!(
                    "failed to resume suspended language server: {err}"
                )));
            }
            assigned
        } else {
            None
        };
        #[cfg(not(target_os = "windows"))]
        let _ = kill_on_exit_job;

        // Desktop local mode: close stdin immediately so language_server does not block waiting for stdin metadata.
        drop(raw_child.stdin.take());

        let (Some(stdout), Some(stderr)) = (raw_child.stdout.take(), raw_child.stderr.take()) else {
            let mut wrapped = ServerChild::Tokio(raw_child);
            terminate_child(
                &mut wrapped,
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

        SpawnParts {
            child: ServerChild::Tokio(raw_child),
            pid,
            stdout: Box::new(stdout),
            stderr: Box::new(stderr),
            #[cfg(unix)]
            process_group,
            #[cfg(target_os = "windows")]
            job_guard,
            #[cfg(target_os = "windows")]
            process_handle,
        }
    };

    let SpawnParts {
        mut child,
        pid,
        stdout: stdout_box,
        stderr: stderr_box,
        #[cfg(unix)]
        mut process_group,
        #[cfg(target_os = "windows")]
        job_guard,
        #[cfg(target_os = "windows")]
        process_handle,
    } = parts;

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
            stdout_box,
            Arc::clone(&port_tx),
            Arc::clone(&on_event),
            None,
            csrf_token.clone(),
        ),
        spawn_reader(
            stderr_box,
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
        let mut child = ServerChild::Tokio(
            Command::new("sh")
                .args([
                    "-c",
                    "sh -c 'trap \"\" TERM; echo ready; exec sleep 30' & wait",
                ])
                .process_group(0)
                .stdout(Stdio::piped())
                .kill_on_drop(true)
                .spawn()
                .unwrap(),
        );
        let mut group = child.id().and_then(ProcessGroup::new);
        let mut lines = BufReader::new(child.take_stdout().unwrap()).lines();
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
        let mut child = ServerChild::Tokio(
            Command::new("sh")
                .args(["-c", "exit 7"])
                .kill_on_drop(true)
                .spawn()
                .unwrap(),
        );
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
        let mut child = ServerChild::Tokio(
            Command::new("sleep")
                .arg("30")
                .kill_on_drop(true)
                .spawn()
                .unwrap(),
        );
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            wait_for_readiness(&mut child, &client, Duration::from_millis(100)),
        )
        .await
        .unwrap();
        assert!(matches!(result, Err(CoreError::ReadinessTimeout(_))));
        let mut group = child.id().and_then(ProcessGroup::new);
        terminate_child(&mut child, &mut group).await;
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
            let mut drain = std::pin::pin!(readers.drain());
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
        assert_eq!(
            redact_server_secrets("Cookie: SID=abc; HSID=def", ""),
            "Cookie: [REDACTED]"
        );
        assert_eq!(
            redact_server_secrets("OPENAI_API_KEY=sk-secret user=a@example.com", ""),
            "OPENAI_API_KEY=[REDACTED] user=[REDACTED_EMAIL]"
        );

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

    #[test]
    fn oauth_url_capture_trims_trailing_punctuation_and_open_url_requires_https() {
        assert_eq!(
            extract_open_url(
                r#"Visit https://accounts.google.com/o/oauth2/auth?client_id=abc&state=123"')].,;>"#
            ),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc&state=123".to_string())
        );
        assert_eq!(
            extract_open_url("See (https://accounts.google.com/o/oauth2/auth?client_id=abc]."),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc".to_string())
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: https://example.com/auth?x=1),"),
            Some("https://example.com/auth?x=1".to_string())
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: http://example.com/auth?x=1"),
            None
        );
        assert_eq!(
            extract_open_url(
                "ANTIGRAVITY_OPEN_URL: http://evil.example/?next=https://accounts.google.com/o/oauth2/auth?x=1"
            ),
            None
        );
        assert_eq!(extract_open_url("ANTIGRAVITY_OPEN_URL: https://"), None);
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: https://[bad-url"),
            None
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: javascript:alert(1)"),
            None
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: https://accounts.google.com@evil.example/"),
            None
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: https://user:pass@example.com/auth"),
            None
        );
        assert_eq!(
            extract_open_url("ANTIGRAVITY_OPEN_URL: https://:pass@example.com/auth"),
            None
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn sidecars_die_with_the_client() {
        use std::os::unix::fs::PermissionsExt;

        fn is_gone(pid: i32) -> bool {
            if unsafe { libc::kill(pid, 0) } == -1 {
                return std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
            }
            if let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) {
                if let Some(after_comm) = stat.rsplit_once(") ").map(|(_, rest)| rest) {
                    return after_comm.starts_with("Z ");
                }
            }
            false
        }

        fn wait_for_file(path: &std::path::Path, timeout: Duration) -> String {
            let deadline = std::time::Instant::now() + timeout;
            loop {
                if let Ok(content) = std::fs::read_to_string(path) {
                    let trimmed = content.trim().to_string();
                    if !trimmed.is_empty() {
                        return trimmed;
                    }
                }
                assert!(
                    std::time::Instant::now() < deadline,
                    "timed out waiting for {}",
                    path.display()
                );
                std::thread::sleep(Duration::from_millis(10));
            }
        }

        if let Some(dir) = std::env::var_os("AGY_TEST_SIDECAR_CLIENT_DIR") {
            let dir = PathBuf::from(dir);
            let rt = tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .worker_threads(2)
                .build()
                .unwrap();
            let _running = rt.block_on(async {
                spawn_language_server_cancellable(
                    dir.join("fake-ls.sh"),
                    None,
                    None,
                    false,
                    false,
                    true,
                    false,
                    None,
                    Arc::new(|_| {}),
                    std::future::pending(),
                )
                .await
                .unwrap()
            });
            std::fs::write(dir.join("client.ready"), "ready").unwrap();
            loop {
                std::thread::sleep(Duration::from_secs(60));
            }
        }

        struct Cleanup {
            client_pid: Option<i32>,
            ls_pid: Option<i32>,
            sidecar_pid: Option<i32>,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                for slot in [&mut self.client_pid, &mut self.ls_pid, &mut self.sidecar_pid] {
                    if let Some(pid) = slot.take() {
                        if pid > 0 {
                            unsafe {
                                libc::kill(pid, libc::SIGKILL);
                            }
                        }
                    }
                }
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let ls_pid_path = dir.path().join("ls.pid");
        let sidecar_pid_path = dir.path().join("sidecar.pid");
        let fake_ls = dir.path().join("fake-ls.sh");
        let script = r#"#!/bin/sh
printf '%s\n' "$$" > "$LS_PID_FILE"
sh -c 'trap "" TERM; printf "%s\n" "$$" > "$1"; exec sleep 60' sh "$SIDECAR_PID_FILE" &
exec python3 -c '
import socket, sys, time
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
port = srv.getsockname()[1]
sys.stdout.write(f"listening on tcp port at {port} for HTTP\n")
sys.stdout.flush()
while True:
    conn, _ = srv.accept()
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = conn.recv(4096)
        if not chunk:
            break
        buf += chunk
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
    conn.close()
'
"#;
        std::fs::write(&fake_ls, script).unwrap();
        std::fs::set_permissions(&fake_ls, std::fs::Permissions::from_mode(0o755)).unwrap();

        let mut client = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "server::tests::sidecars_die_with_the_client",
                "--nocapture",
            ])
            .env("AGY_TEST_SIDECAR_CLIENT_DIR", dir.path())
            .env("LS_PID_FILE", &ls_pid_path)
            .env("SIDECAR_PID_FILE", &sidecar_pid_path)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let client_pid = client.id() as i32;
        let mut cleanup = Cleanup {
            client_pid: Some(client_pid),
            ls_pid: None,
            sidecar_pid: None,
        };

        let _ = wait_for_file(&dir.path().join("client.ready"), Duration::from_secs(10));
        let ls_pid: i32 = wait_for_file(&ls_pid_path, Duration::from_secs(10))
            .parse()
            .unwrap();
        let sidecar_pid: i32 = wait_for_file(&sidecar_pid_path, Duration::from_secs(10))
            .parse()
            .unwrap();
        cleanup.ls_pid = Some(ls_pid);
        cleanup.sidecar_pid = Some(sidecar_pid);
        assert!(!is_gone(ls_pid));
        assert!(!is_gone(sidecar_pid));

        unsafe {
            assert_eq!(libc::kill(client_pid, libc::SIGKILL), 0);
        }
        let _ = client.wait();
        cleanup.client_pid = None;

        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        loop {
            let ls_gone = is_gone(ls_pid);
            let sidecar_gone = is_gone(sidecar_pid);
            if ls_gone {
                cleanup.ls_pid = None;
            }
            if sidecar_gone {
                cleanup.sidecar_pid = None;
            }
            if ls_gone && sidecar_gone {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "ls_gone={ls_gone} sidecar_gone={sidecar_gone} after client SIGKILL"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn server_env_overrides_isolate_home_while_preserving_host_tool_dirs() {
        use std::collections::BTreeMap;
        use std::ffi::OsString;

        let real_home = tempfile::tempdir().unwrap();
        let real_home_path = real_home.path();
        std::fs::write(real_home_path.join(".gitconfig"), "[user]\n\tname = Test\n").unwrap();

        let empty_env = |_: &str| None;
        let non_isolated: BTreeMap<&'static str, OsString> = build_server_env_overrides_with(
            "csrf-tok",
            false,
            None,
            Some(real_home_path),
            false,
            empty_env,
        )
        .into_iter()
        .collect();
        assert_eq!(
            non_isolated.get("ANTIGRAVITY_SERVER_CSRF_TOKEN"),
            Some(&OsString::from("csrf-tok"))
        );
        assert_eq!(
            non_isolated.get("AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP"),
            Some(&OsString::from("1"))
        );
        for key in [
            "HOME",
            "USERPROFILE",
            "XDG_CONFIG_HOME",
            "XDG_DATA_HOME",
            "XDG_STATE_HOME",
            "XDG_CACHE_HOME",
            "APPDATA",
            "LOCALAPPDATA",
            "CARGO_HOME",
            "RUSTUP_HOME",
            "PUB_CACHE",
            "GIT_CONFIG_GLOBAL",
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE",
        ] {
            assert!(
                !non_isolated.contains_key(key),
                "non-isolated env must not override {key}"
            );
        }

        let profile = PathBuf::from("/tmp/agy-test-profile/home");
        let linux_iso: BTreeMap<&'static str, OsString> = build_server_env_overrides_with(
            "csrf-tok",
            true,
            Some(&profile),
            Some(real_home_path),
            false,
            empty_env,
        )
        .into_iter()
        .collect();
        assert_eq!(
            linux_iso.get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE"),
            Some(&OsString::from("1"))
        );
        assert_eq!(linux_iso.get("HOME"), Some(&profile.as_os_str().to_owned()));
        assert_eq!(
            linux_iso.get("XDG_CONFIG_HOME"),
            Some(&real_home_path.join(".config").into_os_string())
        );
        assert_eq!(
            linux_iso.get("XDG_DATA_HOME"),
            Some(&real_home_path.join(".local").join("share").into_os_string())
        );
        assert_eq!(
            linux_iso.get("XDG_STATE_HOME"),
            Some(&real_home_path.join(".local").join("state").into_os_string())
        );
        assert_eq!(
            linux_iso.get("XDG_CACHE_HOME"),
            Some(&real_home_path.join(".cache").into_os_string())
        );
        assert_eq!(
            linux_iso.get("CARGO_HOME"),
            Some(&real_home_path.join(".cargo").into_os_string())
        );
        assert_eq!(
            linux_iso.get("RUSTUP_HOME"),
            Some(&real_home_path.join(".rustup").into_os_string())
        );
        assert_eq!(
            linux_iso.get("PUB_CACHE"),
            Some(&real_home_path.join(".pub-cache").into_os_string())
        );
        assert!(!linux_iso.contains_key("GIT_CONFIG_GLOBAL"));
        assert!(!linux_iso.contains_key("USERPROFILE"));
        assert!(!linux_iso.contains_key("APPDATA"));
        assert!(!linux_iso.contains_key("LOCALAPPDATA"));

        let win_iso: BTreeMap<&'static str, OsString> = build_server_env_overrides_with(
            "csrf-tok",
            true,
            Some(&profile),
            Some(real_home_path),
            true,
            empty_env,
        )
        .into_iter()
        .collect();
        assert_eq!(
            win_iso.get("USERPROFILE"),
            Some(&profile.as_os_str().to_owned())
        );
        assert!(!win_iso.contains_key("APPDATA"));
        assert!(!win_iso.contains_key("LOCALAPPDATA"));
        assert!(!win_iso.contains_key("HOME"));
        assert!(!win_iso.contains_key("XDG_CONFIG_HOME"));
        assert!(!win_iso.contains_key("XDG_DATA_HOME"));
        assert!(!win_iso.contains_key("XDG_STATE_HOME"));
        assert!(!win_iso.contains_key("XDG_CACHE_HOME"));
        assert!(!win_iso.contains_key("PUB_CACHE"));
        assert_eq!(
            win_iso.get("CARGO_HOME"),
            Some(&real_home_path.join(".cargo").into_os_string())
        );
        assert_eq!(
            win_iso.get("RUSTUP_HOME"),
            Some(&real_home_path.join(".rustup").into_os_string())
        );
        assert!(!win_iso.contains_key("GIT_CONFIG_GLOBAL"));

        // Existing user env vars (e.g. custom CARGO_HOME/RUSTUP_HOME/XDG_CONFIG_HOME)
        // must never be clobbered, and GIT_CONFIG_GLOBAL is omitted if ~/.gitconfig is absent.
        let bare_home = tempfile::tempdir().unwrap();
        let custom_env = |key: &str| match key {
            "CARGO_HOME" => Some(OsString::from("/custom/cargo")),
            "RUSTUP_HOME" => Some(OsString::from("/custom/rustup")),
            "XDG_CONFIG_HOME" => Some(OsString::from("/custom/config")),
            _ => None,
        };
        let preserved: BTreeMap<&'static str, OsString> = build_server_env_overrides_with(
            "csrf-tok",
            true,
            Some(&profile),
            Some(bare_home.path()),
            false,
            custom_env,
        )
        .into_iter()
        .collect();
        assert!(!preserved.contains_key("CARGO_HOME"));
        assert!(!preserved.contains_key("RUSTUP_HOME"));
        assert!(!preserved.contains_key("XDG_CONFIG_HOME"));
        assert!(!preserved.contains_key("GIT_CONFIG_GLOBAL"));
        assert_eq!(
            preserved.get("XDG_DATA_HOME"),
            Some(&bare_home.path().join(".local").join("share").into_os_string())
        );
    }

    #[test]
    fn profile_gitconfig_preserves_xdg_and_home_precedence() {
        let git_available = std::process::Command::new("git")
            .arg("--version")
            .output()
            .is_ok_and(|o| o.status.success());
        if !git_available {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let real_home = dir.path().join("real-home");
        let profile_home = dir.path().join("profile-home");
        let xdg_git_dir = real_home.join(".config").join("git");
        std::fs::create_dir_all(&xdg_git_dir).unwrap();
        std::fs::create_dir_all(&profile_home).unwrap();

        std::fs::write(
            xdg_git_dir.join("config"),
            "[credential]\n\thelper = xdg-store\n[user]\n\temail = xdg@example.com\n",
        )
        .unwrap();
        std::fs::write(
            real_home.join(".gitconfig"),
            "[user]\n\tname = Host User\n\temail = home@example.com\n",
        )
        .unwrap();

        let work_dir = dir.path().join("work");
        std::fs::create_dir_all(&work_dir).unwrap();

        let is_windows = cfg!(target_os = "windows");
        sync_profile_gitconfig(&profile_home, &real_home, is_windows, false).unwrap();

        // Use plain `git config --get` (the lookup mode Git commands use, which
        // respects `[include]` directives by default, unlike `--global` without
        // `--includes`) with `GIT_CONFIG_NOSYSTEM=1` so host system config cannot
        // affect the assertions.
        let run_git = |key: &str| -> String {
            let mut cmd = std::process::Command::new("git");
            cmd.current_dir(&work_dir)
                .args(["config", "--get", key])
                .env_remove("GIT_CONFIG_GLOBAL")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env_remove("XDG_CONFIG_HOME")
                .env("HOME", &profile_home);
            if is_windows {
                cmd.env("USERPROFILE", &profile_home);
            } else {
                cmd.env("XDG_CONFIG_HOME", real_home.join(".config"));
            }
            let out = cmd.output().unwrap();
            assert!(
                out.status.success(),
                "git config --get {key} failed: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        // XDG-only setting must stay visible.
        assert_eq!(run_git("credential.helper"), "xdg-store");
        // ~/.gitconfig-only setting must stay visible.
        assert_eq!(run_git("user.name"), "Host User");
        // ~/.gitconfig must take precedence over XDG config.
        assert_eq!(run_git("user.email"), "home@example.com");
    }

    #[test]
    fn profile_gitconfig_preserves_existing_user_config_and_rejects_nonregular_or_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let real_home = dir.path().join("real-home");
        let profile_home = dir.path().join("profile-home");
        std::fs::create_dir_all(real_home.join(".config").join("git")).unwrap();
        std::fs::create_dir_all(&profile_home).unwrap();
        std::fs::write(
            real_home.join(".config").join("git").join("config"),
            "[credential]\n\thelper = xdg-store\n",
        )
        .unwrap();
        std::fs::write(
            real_home.join(".gitconfig"),
            "[user]\n\tname = Host User\n\temail = host@example.com\n",
        )
        .unwrap();

        let profile_gitconfig = profile_home.join(".gitconfig");
        std::fs::write(
            &profile_gitconfig,
            "[user]\n\tname = Profile Custom\n[alias]\n\tst = status\n",
        )
        .unwrap();

        let is_windows = cfg!(target_os = "windows");
        sync_profile_gitconfig(&profile_home, &real_home, is_windows, false).unwrap();
        // Second call must be idempotent without duplicating managed markers.
        sync_profile_gitconfig(&profile_home, &real_home, is_windows, false).unwrap();

        let content = std::fs::read_to_string(&profile_gitconfig).unwrap();
        assert_eq!(content.matches(MANAGED_GITCONFIG_START).count(), 1);
        assert_eq!(content.matches(MANAGED_GITCONFIG_END).count(), 1);
        assert!(content.contains("name = Profile Custom"));
        assert!(content.contains("st = status"));

        let git_available = std::process::Command::new("git")
            .arg("--version")
            .output()
            .is_ok_and(|o| o.status.success());
        if git_available {
            let work_dir = dir.path().join("work");
            std::fs::create_dir_all(&work_dir).unwrap();
            let run_git = |key: &str| -> String {
                let mut cmd = std::process::Command::new("git");
                cmd.current_dir(&work_dir)
                    .args(["config", "--get", key])
                    .env_remove("GIT_CONFIG_GLOBAL")
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env_remove("XDG_CONFIG_HOME")
                    .env("HOME", &profile_home);
                if is_windows {
                    cmd.env("USERPROFILE", &profile_home);
                } else {
                    cmd.env("XDG_CONFIG_HOME", real_home.join(".config"));
                }
                let out = cmd.output().unwrap();
                assert!(out.status.success());
                String::from_utf8_lossy(&out.stdout).trim().to_string()
            };
            // Profile's own settings survive and take precedence over host config.
            assert_eq!(run_git("user.name"), "Profile Custom");
            assert_eq!(run_git("alias.st"), "status");
            // Host settings not overridden by profile remain visible.
            assert_eq!(run_git("user.email"), "host@example.com");
            assert_eq!(run_git("credential.helper"), "xdg-store");
        }

        // Non-regular target (directory) must be rejected without modifying it.
        let non_reg_profile = dir.path().join("nonreg-profile");
        std::fs::create_dir_all(non_reg_profile.join(".gitconfig")).unwrap();
        let err = sync_profile_gitconfig(&non_reg_profile, &real_home, is_windows, false)
            .expect_err("directory .gitconfig must be rejected");
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidInput);
        assert!(non_reg_profile.join(".gitconfig").is_dir());

        // Symlink target must be rejected without modifying the symlink destination.
        let sym_profile = dir.path().join("sym-profile");
        std::fs::create_dir_all(&sym_profile).unwrap();
        let external_target = dir.path().join("external.gitconfig");
        std::fs::write(&external_target, "[user]\n\tname = Untouched Target\n").unwrap();
        let sym_path = sym_profile.join(".gitconfig");
        #[cfg(unix)]
        let sym_created = std::os::unix::fs::symlink(&external_target, &sym_path).is_ok();
        #[cfg(windows)]
        let sym_created = std::os::windows::fs::symlink_file(&external_target, &sym_path).is_ok();
        if sym_created {
            let err = sync_profile_gitconfig(&sym_profile, &real_home, is_windows, false)
                .expect_err("symlink .gitconfig must be rejected");
            assert_eq!(err.kind(), std::io::ErrorKind::InvalidInput);
            assert_eq!(
                std::fs::read_to_string(&external_target).unwrap(),
                "[user]\n\tname = Untouched Target\n"
            );
        }
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn linux_supervisor_isolates_home_and_preserves_real_xdg_env() {
        use std::os::unix::fs::PermissionsExt;
        use tokio::io::AsyncReadExt;

        let dir = tempfile::tempdir().unwrap();
        let profile = dir.path().join("profile-home");
        let real_home = dir.path().join("real-home");
        std::fs::create_dir_all(&real_home).unwrap();
        let script = dir.path().join("print-env.sh");
        std::fs::write(
            &script,
            "#!/bin/sh\nprintf '%s\n%s\n%s\n%s\n%s\n' \"$HOME\" \"$XDG_CONFIG_HOME\" \"$XDG_DATA_HOME\" \"$XDG_STATE_HOME\" \"$XDG_CACHE_HOME\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();

        let (mut child, mut stdout, _stderr, _pid) = linux_supervisor::spawn(
            &script,
            &[],
            "csrf-test",
            true,
            Some(&profile),
            Some(&real_home),
        )
        .unwrap();
        let mut out = String::new();
        tokio::time::timeout(Duration::from_secs(10), stdout.read_to_string(&mut out))
            .await
            .expect("child stdout timed out")
            .unwrap();
        let status = tokio::time::timeout(Duration::from_secs(10), child.wait())
            .await
            .expect("child wait timed out")
            .unwrap();
        assert!(status.success());

        let expected_xdg = |key: &str, fallback: PathBuf| {
            std::env::var_os(key)
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
                .unwrap_or(fallback)
                .to_string_lossy()
                .into_owned()
        };
        let lines: Vec<String> = out.lines().map(str::to_owned).collect();
        assert_eq!(
            lines,
            vec![
                profile.to_string_lossy().into_owned(),
                expected_xdg("XDG_CONFIG_HOME", real_home.join(".config")),
                expected_xdg("XDG_DATA_HOME", real_home.join(".local").join("share")),
                expected_xdg("XDG_STATE_HOME", real_home.join(".local").join("state")),
                expected_xdg("XDG_CACHE_HOME", real_home.join(".cache")),
            ]
        );
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn attach_kill_on_close_job_attaches_child_and_rejects_null_handle() {
        assert!(attach_kill_on_close_job(std::ptr::null_mut(), 0).is_none());

        let temp = tempfile::tempdir().expect("tempdir");
        let marker = temp.path().join("completed.marker");
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let mut cmd = Command::new("cmd.exe");
            cmd.current_dir(temp.path())
                .args([
                    "/C",
                    "ping -n 30 127.0.0.1 >nul && type nul > completed.marker",
                ])
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            let mut child = cmd.spawn().expect("spawn cmd.exe");
            let pid = child.id().expect("child pid");
            let handle = retain_process_handle(&child).expect("retain process handle");
            let raw = std::os::windows::io::AsRawHandle::as_raw_handle(&handle);

            let job = attach_kill_on_close_job(raw, pid)
                .expect("attach_kill_on_close_job should succeed for a fresh child");
            assert!(
                child.try_wait().unwrap().is_none(),
                "child exited before job handle was dropped"
            );
            drop(job);

            let deadline = std::time::Instant::now() + Duration::from_secs(10);
            let mut exited = false;
            while std::time::Instant::now() < deadline {
                if child.try_wait().expect("try_wait").is_some() {
                    exited = true;
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            assert!(
                exited,
                "closing kill-on-close job should terminate child within 10s"
            );
            assert!(
                !marker.exists(),
                "child should be terminated before reaching marker write"
            );
        });
    }
}
