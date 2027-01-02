use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use directories::{BaseDirs, ProjectDirs};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const DEFAULT_IDE_VERSION: &str = "2.39.0";
pub const DEFAULT_APP_DATA_DIR_NAME: &str = "antigravity";
pub const LS_API_SERVER_URL: &str = "https://generativelanguage.googleapis.com";
pub const LS_SERVICE: &str = "exa.language_server_pb.LanguageServerService";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AccountProfile {
    pub id: String,
    pub app_data_dir: String,
    #[serde(default)]
    pub email: String,
    #[serde(default)]
    pub user_name: String,
    #[serde(default)]
    pub plan_name: String,
    #[serde(default)]
    pub is_pro: bool,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub isolated: bool,
    #[serde(default)]
    pub shared_quota_subscription: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ClientSettings {
    #[serde(default)]
    pub language_server_path: Option<String>,
    #[serde(default)]
    pub managed_backends_dir: Option<String>,
    #[serde(default = "default_ui_language")]
    pub ui_language: String,
    #[serde(default = "default_theme_mode")]
    pub theme_mode: String,
    #[serde(default = "default_window_title_bar_style")]
    pub window_title_bar_style: String,
    #[serde(default = "default_seed_color")]
    pub seed_color_argb: u32,
    #[serde(default = "default_true")]
    pub use_dynamic_color: bool,
    #[serde(default)]
    pub active_plugin_theme_id: Option<String>,
    #[serde(default)]
    pub active_workspace_uri: Option<String>,
    #[serde(default)]
    pub recent_workspaces: Vec<String>,
    #[serde(default)]
    pub selected_model: Option<String>,
    #[serde(default = "default_font_scale")]
    pub code_font_size: f64,
    #[serde(default = "default_true")]
    pub show_thinking: bool,
    #[serde(default = "default_true")]
    pub show_tool_steps: bool,
    #[serde(default = "default_true")]
    pub auto_start_server: bool,
    #[serde(default = "default_account_id")]
    pub active_account_id: String,
    #[serde(default)]
    pub accounts: Vec<AccountProfile>,
    #[serde(default = "default_interface_layout")]
    pub interface_layout: String,
    #[serde(default = "default_queued_delivery")]
    pub queued_message_delivery: String,
    #[serde(default = "default_send_key_mode")]
    pub send_key_mode: String,
    #[serde(default)]
    pub prevent_sleep: bool,
    #[serde(default = "default_true")]
    pub notify_task_complete: bool,
    #[serde(default = "default_true")]
    pub notify_permission_prompt: bool,
    #[serde(default)]
    pub notify_sound: bool,
    #[serde(default = "default_execution_mode")]
    pub execution_mode: String,
    #[serde(default = "default_planner_mode")]
    pub planner_mode: String,
    #[serde(default = "default_true")]
    pub kill_on_exit_job: bool,
    #[serde(default)]
    pub alpha_channel_override: bool,
    #[serde(default = "default_conversation_width")]
    pub conversation_width: String,
    #[serde(default = "default_true")]
    pub show_context_window: bool,
    #[serde(default)]
    pub load_remote_images: bool,
    #[serde(default)]
    pub shared_quota_subscription: bool,
    #[serde(default = "default_voice_engine")]
    pub voice_engine: String,
    #[serde(default = "default_voice_model_id")]
    pub voice_model_id: String,
    #[serde(default = "default_voice_language")]
    pub voice_language: String,
    #[serde(default)]
    pub voice_input_device: Option<String>,
    #[serde(default)]
    pub voice_runtime_path: Option<String>,
    #[serde(default = "default_voice_api_url")]
    pub voice_api_url: String,
    #[serde(default = "default_voice_api_model")]
    pub voice_api_model: String,
    #[serde(default)]
    pub voice_api_key: String,
    #[serde(default)]
    pub voice_mode_voice: String,
    #[serde(default = "default_voice_mode_speed")]
    pub voice_mode_speed: f64,
    #[serde(default)]
    pub memrova_enabled: bool,
    #[serde(default = "default_memrova_url")]
    pub memrova_url: String,
    #[serde(default)]
    pub memrova_token: String,
    #[serde(default)]
    pub memrova_device_id: String,
    #[serde(default)]
    pub memrova_project_id: String,
    #[serde(default)]
    pub memrova_project_bindings: BTreeMap<String, String>,
    #[serde(default = "default_true")]
    pub memrova_auto_sync: bool,
    #[serde(default = "default_true")]
    pub memrova_swarm_auto_handoff: bool,
    #[serde(default)]
    pub memrova_cli_path: String,
    #[serde(default)]
    pub memrova_home_path: String,
}

fn default_account_id() -> String {
    "default".to_string()
}

fn default_interface_layout() -> String {
    "engineering".to_string()
}

fn default_queued_delivery() -> String {
    "queue".to_string()
}

fn default_send_key_mode() -> String {
    "enter".to_string()
}

fn default_execution_mode() -> String {
    "local".to_string()
}

fn default_planner_mode() -> String {
    "planning".to_string()
}

fn default_ui_language() -> String {
    "en".to_string()
}

fn default_theme_mode() -> String {
    "system".to_string()
}

fn default_window_title_bar_style() -> String {
    "auto".to_string()
}

fn default_seed_color() -> u32 {
    0xFF1A73E8
}

fn default_true() -> bool {
    true
}

fn default_font_scale() -> f64 {
    13.0
}

fn default_conversation_width() -> String {
    "standard".to_string()
}

fn default_voice_engine() -> String {
    "antigravity".to_string()
}

fn default_voice_model_id() -> String {
    "giga-am-v4-ru-en".to_string()
}

fn default_voice_language() -> String {
    "auto".to_string()
}

fn default_voice_api_url() -> String {
    "https://api.groq.com/openai/v1/audio/transcriptions".to_string()
}

fn default_voice_api_model() -> String {
    "whisper-large-v3-turbo".to_string()
}

fn default_voice_mode_speed() -> f64 {
    1.0
}

fn default_memrova_url() -> String {
    "http://127.0.0.1:4190".to_string()
}

impl Default for ClientSettings {
    fn default() -> Self {
        Self {
            language_server_path: None,
            managed_backends_dir: None,
            ui_language: default_ui_language(),
            theme_mode: default_theme_mode(),
            window_title_bar_style: default_window_title_bar_style(),
            seed_color_argb: default_seed_color(),
            use_dynamic_color: true,
            active_plugin_theme_id: None,
            active_workspace_uri: None,
            recent_workspaces: Vec::new(),
            selected_model: None,
            code_font_size: default_font_scale(),
            show_thinking: true,
            show_tool_steps: true,
            auto_start_server: true,
            active_account_id: default_account_id(),
            accounts: Vec::new(),
            interface_layout: default_interface_layout(),
            queued_message_delivery: default_queued_delivery(),
            send_key_mode: default_send_key_mode(),
            prevent_sleep: false,
            notify_task_complete: true,
            notify_permission_prompt: true,
            notify_sound: false,
            execution_mode: default_execution_mode(),
            planner_mode: default_planner_mode(),
            kill_on_exit_job: true,
            alpha_channel_override: false,
            conversation_width: default_conversation_width(),
            show_context_window: true,
            load_remote_images: false,
            shared_quota_subscription: false,
            voice_engine: default_voice_engine(),
            voice_model_id: default_voice_model_id(),
            voice_language: default_voice_language(),
            voice_input_device: None,
            voice_runtime_path: None,
            voice_api_url: default_voice_api_url(),
            voice_api_model: default_voice_api_model(),
            voice_api_key: String::new(),
            voice_mode_voice: String::new(),
            voice_mode_speed: default_voice_mode_speed(),
            memrova_enabled: false,
            memrova_url: default_memrova_url(),
            memrova_token: String::new(),
            memrova_device_id: String::new(),
            memrova_project_id: String::new(),
            memrova_project_bindings: BTreeMap::new(),
            memrova_auto_sync: true,
            memrova_swarm_auto_handoff: true,
            memrova_cli_path: String::new(),
            memrova_home_path: String::new(),
        }
    }
}

#[cfg(any(target_os = "windows", test))]
enum PreventSleepCommand {
    Set(bool),
    Shutdown,
}

#[cfg(any(target_os = "windows", test))]
struct PreventSleepWorker {
    tx: std::sync::mpsc::Sender<PreventSleepCommand>,
    handle: Option<std::thread::JoinHandle<()>>,
}

#[cfg(any(target_os = "windows", test))]
struct PreventSleepOwner {
    apply: std::sync::Arc<dyn Fn(bool) + Send + Sync>,
    worker: std::sync::Mutex<Option<PreventSleepWorker>>,
}

#[cfg(any(target_os = "windows", test))]
impl PreventSleepOwner {
    fn new(apply: impl Fn(bool) + Send + Sync + 'static) -> Self {
        Self {
            apply: std::sync::Arc::new(apply),
            worker: std::sync::Mutex::new(None),
        }
    }

    fn spawn_worker(&self) -> Option<PreventSleepWorker> {
        let (tx, rx) = std::sync::mpsc::channel::<PreventSleepCommand>();
        let apply = std::sync::Arc::clone(&self.apply);
        match std::thread::Builder::new()
            .name("prevent-sleep".to_string())
            .spawn(move || {
                let mut active = false;
                while let Ok(cmd) = rx.recv() {
                    match cmd {
                        PreventSleepCommand::Set(enabled) => {
                            active = enabled;
                            apply(enabled);
                        }
                        PreventSleepCommand::Shutdown => {
                            if active {
                                active = false;
                                apply(false);
                            }
                            break;
                        }
                    }
                }
                if active {
                    apply(false);
                }
            }) {
            Ok(handle) => Some(PreventSleepWorker {
                tx,
                handle: Some(handle),
            }),
            Err(err) => {
                crate::diag_log::log_line(
                    "WARN",
                    "SLEEP",
                    &format!("failed to spawn prevent-sleep owner thread: {err}"),
                );
                None
            }
        }
    }

    fn set(&self, enabled: bool) {
        let mut guard = crate::lock_or_recover(&self.worker);
        if !enabled && guard.is_none() {
            return;
        }
        if guard.is_none() {
            *guard = self.spawn_worker();
        }
        let Some(worker) = guard.as_ref() else {
            return;
        };
        if let Err(err) = worker.tx.send(PreventSleepCommand::Set(enabled)) {
            if !enabled {
                crate::diag_log::log_line(
                    "WARN",
                    "SLEEP",
                    &format!("prevent-sleep owner thread exited before clear command: {err}"),
                );
                *guard = None;
                return;
            }
            crate::diag_log::log_line(
                "WARN",
                "SLEEP",
                &format!("prevent-sleep owner thread exited before command: {err}; retrying"),
            );
            *guard = self.spawn_worker();
            if let Some(worker) = guard.as_ref() {
                if let Err(retry_err) = worker.tx.send(PreventSleepCommand::Set(enabled)) {
                    crate::diag_log::log_line(
                        "WARN",
                        "SLEEP",
                        &format!("prevent-sleep owner thread retry failed: {retry_err}"),
                    );
                    *guard = None;
                }
            }
        }
    }

    #[cfg(test)]
    fn shutdown(&self) {
        let worker = crate::lock_or_recover(&self.worker).take();
        if let Some(mut worker) = worker {
            let _ = worker.tx.send(PreventSleepCommand::Shutdown);
            if let Some(handle) = worker.handle.take() {
                if handle.thread().id() != std::thread::current().id() {
                    let _ = handle.join();
                }
            }
        }
    }
}

#[cfg(any(target_os = "windows", test))]
impl Drop for PreventSleepOwner {
    fn drop(&mut self) {
        let worker = self.worker.get_mut().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(mut worker) = worker {
            let _ = worker.tx.send(PreventSleepCommand::Shutdown);
            if let Some(handle) = worker.handle.take() {
                if handle.thread().id() != std::thread::current().id() {
                    let _ = handle.join();
                }
            }
        }
    }
}

#[cfg(target_os = "windows")]
fn set_thread_execution_state(enabled: bool) {
    const ES_CONTINUOUS: u32 = 0x8000_0000;
    const ES_SYSTEM_REQUIRED: u32 = 0x0000_0001;
    #[link(name = "kernel32")]
    extern "system" {
        fn SetThreadExecutionState(es_flags: u32) -> u32;
    }
    let flags = if enabled {
        ES_CONTINUOUS | ES_SYSTEM_REQUIRED
    } else {
        ES_CONTINUOUS
    };
    let result = unsafe { SetThreadExecutionState(flags) };
    if result == 0 {
        crate::diag_log::log_line(
            "WARN",
            "SLEEP",
            &format!("SetThreadExecutionState(0x{flags:08x}) failed"),
        );
    }
}

/// Applies or clears OS sleep prevention while Repultion is running.
pub fn apply_prevent_sleep(enabled: bool) {
    #[cfg(target_os = "windows")]
    {
        static OWNER: LazyLock<PreventSleepOwner> =
            LazyLock::new(|| PreventSleepOwner::new(set_thread_execution_state));
        OWNER.set(enabled);
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = enabled;
    }
}

pub fn client_data_dir() -> PathBuf {
    if let Some(proj) = ProjectDirs::from("dev", "gitveu", "AgyClient") {
        return proj.config_dir().to_path_buf();
    }
    BaseDirs::new()
        .map(|b| b.home_dir().join(".agy_client"))
        .unwrap_or_else(|| PathBuf::from(".agy_client"))
}

pub fn resolve_data_dir(override_dir: Option<&Path>) -> PathBuf {
    override_dir
        .filter(|dir| !dir.to_str().is_some_and(|s| s.trim().is_empty()))
        .map(PathBuf::from)
        .unwrap_or_else(client_data_dir)
}

pub fn settings_file_path(override_dir: Option<&Path>) -> PathBuf {
    resolve_data_dir(override_dir).join("client_settings.json")
}

fn invalid_settings(error: impl ToString) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, error.to_string())
}

fn settings_as_document(settings: &ClientSettings) -> io::Result<Map<String, Value>> {
    match serde_json::to_value(settings).map_err(invalid_settings)? {
        Value::Object(document) => Ok(document),
        _ => Err(invalid_settings(
            "client settings must serialize as an object",
        )),
    }
}

fn settings_document(path: &Path) -> io::Result<(Map<String, Value>, ClientSettings)> {
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            // A dangling symlink is an existing entry and should survive a failed read.
            if fs::symlink_metadata(path).is_ok() {
                return Err(error);
            }
            let settings = ClientSettings::default();
            return Ok((settings_as_document(&settings)?, settings));
        }
        Err(error) => return Err(error),
    };
    let document: Map<String, Value> = serde_json::from_str(&raw).map_err(invalid_settings)?;
    let settings = serde_json::from_value(Value::Object(document.clone())).map_err(invalid_settings)?;
    Ok((document, settings))
}

fn acquire_settings_shared_lock(path: &Path) -> io::Result<Option<fs::File>> {
    let lock_path = path.with_extension("lock");
    match OpenOptions::new().read(true).open(&lock_path) {
        Ok(file) => {
            file.lock_shared()?;
            Ok(Some(file))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            let Some(parent) = path.parent() else {
                return Ok(None);
            };
            if !parent.is_dir() {
                return Ok(None);
            }
            match OpenOptions::new()
                .read(true)
                .write(true)
                .create(true)
                .truncate(false)
                .open(&lock_path)
            {
                Ok(file) => {
                    file.lock_shared()?;
                    Ok(Some(file))
                }
                Err(err)
                    if matches!(
                        err.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied
                    ) =>
                {
                    Ok(None)
                }
                Err(err) => Err(err),
            }
        }
        Err(error) => Err(error),
    }
}

pub fn load_settings(override_dir: Option<&Path>) -> io::Result<ClientSettings> {
    let path = settings_file_path(override_dir);
    let _lock = acquire_settings_shared_lock(&path)?;
    settings_document(&path).map(|(_, settings)| settings)
}

/// Loads client settings, moving a corrupt regular file aside to
/// `client_settings.json.corrupt-<unix_secs>` (with `-<n>` suffix on collision)
/// and returning default settings along with the backup path.
/// Symlinks, directories, and non-`InvalidData` I/O errors are left untouched.
pub fn load_settings_recovering(
    override_dir: Option<&Path>,
) -> io::Result<(ClientSettings, Option<PathBuf>)> {
    let initial_err = match load_settings(override_dir) {
        Ok(settings) => return Ok((settings, None)),
        Err(err) if err.kind() == io::ErrorKind::InvalidData => err,
        Err(err) => return Err(err),
    };

    let path = settings_file_path(override_dir);
    let Some(parent) = path.parent() else {
        return Err(initial_err);
    };
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path.with_extension("lock"))?;
    lock.lock()?;

    match fs::symlink_metadata(&path) {
        Ok(meta) if meta.file_type().is_symlink() || !meta.is_file() => return Err(initial_err),
        Err(meta_err) if meta_err.kind() == io::ErrorKind::NotFound => {
            return Ok((ClientSettings::default(), None));
        }
        Err(meta_err) => return Err(meta_err),
        Ok(_) => {}
    }

    match settings_document(&path) {
        Ok((_, settings)) => return Ok((settings, None)),
        Err(recheck_err) if recheck_err.kind() == io::ErrorKind::InvalidData => {}
        Err(recheck_err) => return Err(recheck_err),
    }

    let unix_secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let mut backup_path = parent.join(format!("client_settings.json.corrupt-{unix_secs}"));
    let mut suffix = 1u64;
    while fs::symlink_metadata(&backup_path).is_ok() {
        backup_path = parent.join(format!("client_settings.json.corrupt-{unix_secs}-{suffix}"));
        suffix += 1;
    }
    fs::rename(&path, &backup_path)?;
    if let Err(sync_err) = sync_parent_dir(parent) {
        crate::diag_log::log_line(
            "WARN",
            "CORE",
            &format!("failed to fsync settings dir after corrupt backup: {sync_err}"),
        );
    }
    Ok((ClientSettings::default(), Some(backup_path)))
}

fn is_retryable_persist_error_for_platform(error: &io::Error, is_windows: bool) -> bool {
    error.kind() == io::ErrorKind::PermissionDenied
        || (is_windows && matches!(error.raw_os_error(), Some(32 | 33)))
}

fn persist_with_retry<T>(
    mut value: T,
    path: &Path,
    is_windows: bool,
    mut persist: impl FnMut(T, &Path) -> Result<(), (T, io::Error)>,
    mut sleep: impl FnMut(std::time::Duration),
) -> io::Result<()> {
    for delay_ms in [5, 10, 20, 40, 80] {
        match persist(value, path) {
            Ok(()) => return Ok(()),
            Err((returned, error))
                if is_retryable_persist_error_for_platform(&error, is_windows) =>
            {
                value = returned;
                sleep(std::time::Duration::from_millis(delay_ms));
            }
            Err((_, error)) => return Err(error),
        }
    }
    persist(value, path).map_err(|(_, error)| error)
}

fn persist_settings_file(temporary: tempfile::NamedTempFile, path: &Path) -> io::Result<()> {
    persist_with_retry(
        temporary,
        path,
        cfg!(windows),
        |file, target| {
            file.persist(target)
                .map(|_| ())
                .map_err(|persist_error| (persist_error.file, persist_error.error))
        },
        std::thread::sleep,
    )
}

fn sync_parent_dir(parent: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        fs::File::open(parent)?.sync_all()?;
    }
    #[cfg(not(unix))]
    {
        let _ = parent;
    }
    Ok(())
}

/// Merges edits based on the settings seen by the caller, preserving unrelated
/// changes made by another window and keys from newer versions of the client.
pub fn save_settings(
    override_dir: Option<&Path>,
    before: &ClientSettings,
    after: &ClientSettings,
) -> io::Result<ClientSettings> {
    save_settings_with(
        override_dir,
        before,
        after,
        persist_settings_file,
        sync_parent_dir,
    )
}

fn save_settings_with(
    override_dir: Option<&Path>,
    before: &ClientSettings,
    after: &ClientSettings,
    persist: impl FnOnce(tempfile::NamedTempFile, &Path) -> io::Result<()>,
    sync_parent: impl FnOnce(&Path) -> io::Result<()>,
) -> io::Result<ClientSettings> {
    let path = settings_file_path(override_dir);
    let parent = path
        .parent()
        .ok_or_else(|| invalid_settings("settings path has no parent"))?;
    fs::create_dir_all(parent)?;
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path.with_extension("lock"))?;
    lock.lock()?;
    if path.symlink_metadata().is_ok_and(|metadata| metadata.is_symlink()) {
        return Err(invalid_settings("cannot replace a client settings symlink"));
    }

    let (mut document, mut settings) = settings_document(&path)?;
    let before_value = settings_as_document(before)?;
    let after_value = settings_as_document(after)?;
    let mut changes = after_value
        .iter()
        .filter(|(key, value)| before_value.get(*key) != Some(*value))
        .peekable();
    if changes.peek().is_none() {
        return Ok(settings);
    }

    for (key, value) in changes {
        let merged = match key.as_str() {
            "accounts" => merge_accounts(
                document.get(key),
                before_value
                    .get(key)
                    .and_then(Value::as_array)
                    .ok_or_else(|| invalid_settings("accounts must serialize as an array"))?,
                value
                    .as_array()
                    .ok_or_else(|| invalid_settings("accounts must serialize as an array"))?,
            ),
            "recentWorkspaces" => merge_recent_workspaces(
                &settings.recent_workspaces,
                &before.recent_workspaces,
                &after.recent_workspaces,
            ),
            _ => value.clone(),
        };
        document.insert(key.clone(), merged);
    }

    settings = serde_json::from_value(Value::Object(document.clone())).map_err(invalid_settings)?;
    if settings.active_account_id != "default"
        && !settings.accounts.iter().any(|a| a.id == settings.active_account_id)
    {
        settings.active_account_id = default_account_id();
        document.insert("activeAccountId".into(), Value::String(default_account_id()));
    }

    let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer_pretty(&mut temporary, &document).map_err(invalid_settings)?;
    temporary.write_all(b"\n")?;
    temporary.as_file().sync_all()?;
    persist(temporary, &path)?;
    sync_parent(parent)?;
    Ok(settings)
}

const MAX_RECENT_WORKSPACES: usize = 12;

fn merge_recent_workspaces(disk: &[String], before: &[String], after: &[String]) -> Value {
    let mut kept_after = Vec::with_capacity(after.len());
    for uri in after {
        if (!before.contains(uri) || disk.contains(uri)) && !kept_after.contains(uri) {
            kept_after.push(uri.clone());
        }
    }

    let first_shared_disk_idx = disk.iter().position(|uri| kept_after.contains(uri));
    let mut front_from_disk = Vec::new();
    let mut trailing_from_disk = Vec::new();
    for (idx, uri) in disk.iter().enumerate() {
        if before.contains(uri)
            || kept_after.contains(uri)
            || front_from_disk.contains(uri)
            || trailing_from_disk.contains(uri)
        {
            continue;
        }
        if first_shared_disk_idx.is_some_and(|shared| idx < shared) {
            front_from_disk.push(uri.clone());
        } else {
            trailing_from_disk.push(uri.clone());
        }
    }

    let insert_at = kept_after
        .iter()
        .position(|uri| before.contains(uri))
        .unwrap_or(kept_after.len());

    let mut merged = Vec::with_capacity(
        kept_after.len() + front_from_disk.len() + trailing_from_disk.len(),
    );
    merged.extend_from_slice(&kept_after[..insert_at]);
    merged.extend(front_from_disk);
    merged.extend_from_slice(&kept_after[insert_at..]);
    merged.extend(trailing_from_disk);

    while merged.len() > MAX_RECENT_WORKSPACES {
        if let Some(evict_idx) = merged.iter().rposition(|uri| before.contains(uri)) {
            merged.remove(evict_idx);
        } else {
            merged.pop();
        }
    }

    Value::Array(merged.into_iter().map(Value::String).collect())
}

fn merge_accounts(current: Option<&Value>, before: &[Value], after: &[Value]) -> Value {
    let mut accounts = current.and_then(Value::as_array).cloned().unwrap_or_default();
    accounts.retain(|entry| {
        !before.iter().any(|old| old["id"] == entry["id"])
            || after.iter().any(|next| next["id"] == entry["id"])
    });
    for next in after {
        let old = before.iter().find(|old| old["id"] == next["id"]);
        if old == Some(next) {
            continue;
        }
        if let Some(saved) = accounts.iter_mut().find(|saved| saved["id"] == next["id"]) {
            let saved = saved.as_object_mut().expect("validated account");
            let next = next.as_object().expect("serialized account");
            for (key, value) in next {
                if old.and_then(|entry| entry.get(key)) != Some(value) {
                    saved.insert(key.clone(), value.clone());
                }
            }
        } else if old.is_none() {
            accounts.push(next.clone());
        }
    }

    let before_common_ids: Vec<&Value> = before
        .iter()
        .map(|entry| &entry["id"])
        .filter(|id| after.iter().any(|next| &next["id"] == *id))
        .collect();
    let after_common_ids: Vec<&Value> = after
        .iter()
        .map(|entry| &entry["id"])
        .filter(|id| before.iter().any(|old| &old["id"] == *id))
        .collect();
    if before_common_ids != after_common_ids {
        let mut reordered = Vec::with_capacity(accounts.len());
        for next in after {
            if let Some(pos) = accounts.iter().position(|entry| entry["id"] == next["id"]) {
                reordered.push(accounts.remove(pos));
            }
        }
        reordered.extend(accounts);
        accounts = reordered;
    }

    Value::Array(accounts)
}

/// Returns the directory where AgyClient stores standalone extracted
/// `language_server` binaries (`<root>/<version>/language_server(.exe)`).
pub fn managed_backends_root_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            if !local.trim().is_empty() {
                return PathBuf::from(local).join("AgyClient").join("backends");
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(base) = BaseDirs::new() {
            return base
                .home_dir()
                .join("Library")
                .join("Application Support")
                .join("AgyClient")
                .join("backends");
        }
    }
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
            if !xdg.trim().is_empty() {
                return PathBuf::from(xdg).join("AgyClient").join("backends");
            }
        }
        if let Some(base) = BaseDirs::new() {
            return base
                .home_dir()
                .join(".local")
                .join("share")
                .join("AgyClient")
                .join("backends");
        }
    }
    client_data_dir().join("backends")
}

/// Returns the root directory for local voice runtime binaries and downloaded models.
pub fn voice_root_dir(override_dir: Option<&Path>) -> PathBuf {
    if let Some(dir) = override_dir.filter(|d| !d.to_str().is_some_and(|s| s.trim().is_empty())) {
        return dir.join("voice");
    }
    managed_backends_root_dir()
        .parent()
        .map(|parent| parent.join("voice"))
        .unwrap_or_else(|| client_data_dir().join("voice"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum PrereleaseId {
    Numeric(u64),
    Alpha(String),
}

impl Ord for PrereleaseId {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        match (self, other) {
            (Self::Numeric(a), Self::Numeric(b)) => a.cmp(b),
            (Self::Numeric(_), Self::Alpha(_)) => std::cmp::Ordering::Less,
            (Self::Alpha(_), Self::Numeric(_)) => std::cmp::Ordering::Greater,
            (Self::Alpha(a), Self::Alpha(b)) => a.cmp(b),
        }
    }
}

impl PartialOrd for PrereleaseId {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SemverKey {
    core: Vec<u64>,
    is_stable: bool,
    prerelease: Vec<PrereleaseId>,
}

impl Ord for SemverKey {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        let max_len = self.core.len().max(other.core.len());
        for idx in 0..max_len {
            let a = self.core.get(idx).copied().unwrap_or(0);
            let b = other.core.get(idx).copied().unwrap_or(0);
            match a.cmp(&b) {
                std::cmp::Ordering::Equal => {}
                ord => return ord,
            }
        }
        self.is_stable
            .cmp(&other.is_stable)
            .then_with(|| self.prerelease.cmp(&other.prerelease))
    }
}

impl PartialOrd for SemverKey {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

fn parse_semver_key(raw: &str) -> SemverKey {
    let trimmed = raw.trim().trim_start_matches(['v', 'V']);
    let without_build = trimmed.split('+').next().unwrap_or(trimmed);
    let (core_str, pre_str) = match without_build.split_once('-') {
        Some((core, pre)) => (core, Some(pre)),
        None => (without_build, None),
    };
    let core = core_str
        .split('.')
        .map(|p| p.trim().parse::<u64>().unwrap_or(0))
        .collect();
    let prerelease = pre_str
        .map(|pre| {
            pre.split('.')
                .map(|part| {
                    if !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()) {
                        if let Ok(num) = part.parse::<u64>() {
                            return PrereleaseId::Numeric(num);
                        }
                    }
                    PrereleaseId::Alpha(part.to_string())
                })
                .collect()
        })
        .unwrap_or_default();
    SemverKey {
        core,
        is_stable: pre_str.is_none(),
        prerelease,
    }
}

fn has_executable_permissions(metadata: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        true
    }
}

fn is_executable_binary(path: &Path) -> bool {
    let Ok(metadata) = fs::metadata(path) else {
        return false;
    };
    metadata.is_file() && has_executable_permissions(&metadata)
}

/// Scans `<root>/<version>/language_server(.exe)` and returns the highest SemVer binary.
pub fn discover_managed_language_server(root: &Path) -> Option<PathBuf> {
    static VERSION: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(r"^v?[0-9]+(?:\.[0-9]+)+(?:-[a-zA-Z0-9]+(?:[.-][a-zA-Z0-9]+)*)?$")
            .expect("valid version expression")
    });
    let entries = std::fs::read_dir(root).ok()?;
    #[cfg(target_os = "windows")]
    let bin_name = "language_server.exe";
    #[cfg(not(target_os = "windows"))]
    let bin_name = "language_server";

    let mut best: Option<(SemverKey, PathBuf)> = None;
    for entry in entries.flatten() {
        let dir = entry.path();
        let Ok(dir_meta) = fs::symlink_metadata(&dir) else {
            continue;
        };
        if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
            continue;
        }
        let candidate = dir.join(bin_name);
        let name = entry.file_name();
        let version = name.to_string_lossy();
        if !VERSION.is_match(&version) {
            continue;
        }
        let Ok(metadata) = fs::symlink_metadata(&candidate) else {
            continue;
        };
        if metadata.file_type().is_symlink()
            || !metadata.is_file()
            || metadata.len() == 0
            || !has_executable_permissions(&metadata)
        {
            continue;
        }
        let Ok(marker) = fs::read_to_string(dir.join("version.txt")) else { continue };
        if marker.trim() != version {
            continue;
        }
        match fs::read_to_string(dir.join(".install-size")) {
            Ok(size) if size.trim().parse::<u64>() == Ok(metadata.len()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => continue,
        }
        let key = parse_semver_key(&version);
        match &best {
            Some((best_key, _)) if *best_key >= key => {}
            _ => best = Some((key, candidate)),
        }
    }
    best.map(|(_, path)| path)
}

pub fn resolve_managed_backends_root(custom_dir: Option<&str>) -> PathBuf {
    if let Some(dir) = custom_dir.map(str::trim).filter(|s| !s.is_empty()) {
        return PathBuf::from(dir);
    }
    managed_backends_root_dir()
}

/// Resolves the `language_server` binary path using explicit override,
/// environment variables, AgyClient's own managed backends directory, or
/// standard platform installation locations.
pub fn discover_language_server_binary(explicit: Option<&str>) -> Option<PathBuf> {
    discover_language_server_binary_in(explicit, None)
}

pub fn discover_language_server_binary_in(
    explicit: Option<&str>,
    managed_dir: Option<&str>,
) -> Option<PathBuf> {
    if let Some(p) = explicit.filter(|s| !s.trim().is_empty()) {
        let pb = PathBuf::from(p.trim());
        if is_executable_binary(&pb) {
            return Some(pb);
        }
    }

    for env_key in ["AGY_LANGUAGE_SERVER_BIN", "CODEIUM_LANGUAGE_SERVER_BIN"] {
        if let Ok(val) = std::env::var(env_key) {
            let pb = PathBuf::from(val.trim());
            if is_executable_binary(&pb) {
                return Some(pb);
            }
        }
    }

    let root = resolve_managed_backends_root(managed_dir);
    if let Some(managed) = discover_managed_language_server(&root) {
        return Some(managed);
    }

    platform_default_candidates()
        .into_iter()
        .find(|candidate| is_executable_binary(candidate))
}

fn platform_default_candidates() -> Vec<PathBuf> {
    let mut out = Vec::new();

    #[cfg(target_os = "windows")]
    {
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            out.push(
                PathBuf::from(&local)
                    .join("Programs")
                    .join("Antigravity")
                    .join("resources")
                    .join("bin")
                    .join("language_server.exe"),
            );
            out.push(
                PathBuf::from(&local)
                    .join("Programs")
                    .join("Antigravity Insiders")
                    .join("resources")
                    .join("bin")
                    .join("language_server.exe"),
            );
        }
        if let Ok(pf) = std::env::var("ProgramFiles") {
            out.push(
                PathBuf::from(pf)
                    .join("Antigravity")
                    .join("resources")
                    .join("bin")
                    .join("language_server.exe"),
            );
        }
    }

    #[cfg(target_os = "macos")]
    {
        out.push(PathBuf::from(
            "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
        ));
        if let Some(base) = BaseDirs::new() {
            out.push(
                base.home_dir()
                    .join("Applications/Antigravity.app/Contents/Resources/bin/language_server"),
            );
        }
    }

    #[cfg(target_os = "linux")]
    {
        out.push(PathBuf::from(
            "/usr/lib/antigravity/resources/bin/language_server",
        ));
        out.push(PathBuf::from(
            "/opt/Antigravity/resources/bin/language_server",
        ));
        if let Some(base) = BaseDirs::new() {
            out.push(
                base.home_dir()
                    .join(".local/share/antigravity/resources/bin/language_server"),
            );
        }
    }

    out
}

fn is_reserved_windows_name(name: &str) -> bool {
    let upper = name.to_ascii_uppercase();
    matches!(upper.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        || (upper.len() == 4
            && (upper.starts_with("COM") || upper.starts_with("LPT"))
            && upper
                .as_bytes()
                .get(3)
                .is_some_and(|b| matches!(b, b'1'..=b'9')))
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

pub fn profile_gemini_dir(override_dir: Option<&Path>, profile_id: &str) -> PathBuf {
    let base = resolve_data_dir(override_dir);
    let safe_id: String = profile_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    let needs_disambiguation =
        safe_id.is_empty() || safe_id != profile_id || is_reserved_windows_name(&safe_id);
    let folder = if needs_disambiguation {
        let prefix = if safe_id.is_empty() || is_reserved_windows_name(&safe_id) {
            "profile"
        } else {
            &safe_id
        };
        format!("{prefix}-{:016x}", fnv1a_64(profile_id.as_bytes()))
    } else {
        safe_id
    };
    base.join("profiles").join(folder)
}

fn is_valid_profile_id_for_removal(profile_id: &str) -> bool {
    if profile_id.is_empty()
        || profile_id.trim() != profile_id
        || profile_id == "default"
        || profile_id == "."
        || profile_id == ".."
        || profile_id.contains("..")
        || profile_id.contains('/')
        || profile_id.contains('\\')
        || profile_id.contains(':')
        || profile_id.contains('\0')
    {
        return false;
    }
    let mut components = Path::new(profile_id).components();
    matches!(components.next(), Some(std::path::Component::Normal(_))) && components.next().is_none()
}

const PROFILE_REMOVE_LEASE_WAIT: std::time::Duration = std::time::Duration::from_secs(3);
const PROFILE_REMOVE_LEASE_RETRY: std::time::Duration = std::time::Duration::from_millis(50);

fn wait_for_profile_lease_release(profile_dir: &Path) -> io::Result<()> {
    let lease_path = profile_dir.join(".lease");
    let deadline = std::time::Instant::now() + PROFILE_REMOVE_LEASE_WAIT;
    loop {
        match fs::symlink_metadata(&lease_path) {
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(err),
            Ok(meta) if meta.file_type().is_symlink() || !meta.is_file() => {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "profile lease path must be a regular file",
                ));
            }
            Ok(_) => {}
        }

        let file = match OpenOptions::new().read(true).write(true).open(&lease_path) {
            Ok(file) => file,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(err),
        };
        match file.try_lock() {
            Ok(()) => {
                // Unlock and close before removing the directory (required on Windows and avoids
                // extending flock lifetime across concurrent fork..exec).
                let _ = file.unlock();
                drop(file);
                return Ok(());
            }
            Err(fs::TryLockError::WouldBlock) => {
                drop(file);
                let now = std::time::Instant::now();
                if now >= deadline {
                    return Err(io::Error::new(
                        io::ErrorKind::WouldBlock,
                        "profile directory is in use by a running process",
                    ));
                }
                std::thread::sleep(PROFILE_REMOVE_LEASE_RETRY.min(deadline - now));
            }
            Err(fs::TryLockError::Error(err)) => return Err(err),
        }
    }
}

/// Safely removes `<data_dir>/profiles/<profile_id>` for non-default isolated profiles.
/// Rejects path traversal, separators, empty or `"default"` ids, symlink escapes,
/// and profiles whose `.lease` file is still held by another process.
/// Returns `Ok(true)` if removed or `Ok(false)` if absent.
pub fn remove_profile_dir(override_dir: Option<&Path>, profile_id: &str) -> io::Result<bool> {
    if !is_valid_profile_id_for_removal(profile_id) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("invalid profile id for removal: {profile_id:?}"),
        ));
    }
    let base = resolve_data_dir(override_dir);
    let profiles_root = base.join("profiles");
    let target = profile_gemini_dir(override_dir, profile_id);
    if target == profiles_root || target.parent() != Some(profiles_root.as_path()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "profile directory escapes profiles root",
        ));
    }

    match fs::symlink_metadata(&profiles_root) {
        Ok(meta) if meta.file_type().is_symlink() || !meta.is_dir() => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "profiles root must be a real directory",
            ));
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(err),
        Ok(_) => {}
    }

    match fs::symlink_metadata(&target) {
        Ok(meta) if meta.file_type().is_symlink() => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "refusing to remove symlinked profile directory",
            ));
        }
        Ok(meta) if !meta.is_dir() => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "profile path is not a directory",
            ));
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(err),
        Ok(_) => {}
    }

    let canonical_root = fs::canonicalize(&profiles_root)?;
    let canonical_target = fs::canonicalize(&target)?;
    if canonical_target == canonical_root
        || canonical_target.parent() != Some(canonical_root.as_path())
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "profile directory escapes profiles root",
        ));
    }

    wait_for_profile_lease_release(&canonical_target)?;
    fs::remove_dir_all(&canonical_target)?;
    Ok(true)
}

/// Acquires an exclusive cross-process lease on `<data_dir>/profiles/<id>/.lease`.
/// Returns `Ok(None)` when another process or open handle already holds the lease.
/// Call `File::unlock` before dropping if sibling threads may `fork` concurrently,
/// so an in-flight `fork`..`exec` child cannot extend the `flock` lifetime.
pub fn acquire_profile_lease(data_dir: &Path, profile_id: &str) -> io::Result<Option<fs::File>> {
    let profile_dir = profile_gemini_dir(Some(data_dir), profile_id);
    fs::create_dir_all(&profile_dir)?;
    let lease_path = profile_dir.join(".lease");
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lease_path)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(fs::TryLockError::WouldBlock) => Ok(None),
        Err(fs::TryLockError::Error(err)) => Err(err),
    }
}

const MAX_ASAR_HEADER_BYTES: u64 = 16 * 1024 * 1024;
const MAX_PACKAGE_JSON_BYTES: u64 = 256 * 1024;

fn parse_version_from_asar(asar_path: &Path) -> Option<String> {
    let mut file = File::open(asar_path).ok()?;
    let file_len = file.metadata().ok()?.len();
    if file_len < 16 {
        return None;
    }
    let mut prefix = [0u8; 16];
    file.read_exact(&mut prefix).ok()?;
    let header_total_size = u32::from_le_bytes(prefix[4..8].try_into().ok()?) as u64;
    let json_len = u32::from_le_bytes(prefix[12..16].try_into().ok()?) as u64;
    if json_len == 0
        || json_len > MAX_ASAR_HEADER_BYTES
        || 16u64.checked_add(json_len)? > file_len
        || 8u64.checked_add(header_total_size)? > file_len
    {
        return None;
    }
    let mut header_bytes = vec![0u8; usize::try_from(json_len).ok()?];
    file.read_exact(&mut header_bytes).ok()?;
    let header: Value = serde_json::from_slice(&header_bytes).ok()?;
    let pkg = header.get("files")?.get("package.json")?;
    let offset = pkg
        .get("offset")
        .and_then(|v| v.as_str().and_then(|s| s.parse::<u64>().ok()).or_else(|| v.as_u64()))?;
    let size = pkg.get("size")?.as_u64()?;
    if size == 0 || size > MAX_PACKAGE_JSON_BYTES {
        return None;
    }
    let data_offset = 8u64.checked_add(header_total_size)?.checked_add(offset)?;
    if data_offset.checked_add(size)? > file_len {
        return None;
    }
    file.seek(SeekFrom::Start(data_offset)).ok()?;
    let mut pkg_bytes = vec![0u8; usize::try_from(size).ok()?];
    file.read_exact(&mut pkg_bytes).ok()?;
    let pkg_json: Value = serde_json::from_slice(&pkg_bytes).ok()?;
    let version = pkg_json.get("version")?.as_str()?.trim();
    (!version.is_empty()).then(|| version.to_string())
}

fn parse_version_from_info_plist(plist_path: &Path) -> Option<String> {
    let text = fs::read_to_string(plist_path).ok()?;
    let key = "<key>CFBundleShortVersionString</key>";
    let after_key = &text[text.find(key)? + key.len()..];
    let open = "<string>";
    let after_open = &after_key[after_key.find(open)? + open.len()..];
    let end = after_open.find("</string>")?;
    let version = after_open[..end].trim();
    (!version.is_empty()).then(|| version.to_string())
}

/// Detects the Antigravity version associated with a `language_server` binary
/// (`version.txt`, Electron `app.asar`, unpacked `app/package.json`, or macOS `Info.plist`)
/// so `--override_ide_version` matches the actual binary being launched.
pub fn detect_ide_version_for_binary(binary_path: &Path) -> Option<String> {
    let bin_dir = binary_path.parent()?;

    // 0. AgyClient-managed standalone backend metadata: <dir>/version.txt
    if let Ok(raw) = fs::read_to_string(bin_dir.join("version.txt")) {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }

    if let Some(resources_dir) = bin_dir.parent() {
        // 1. Standard Electron packaged app: <App>/resources/app.asar -> package.json
        if let Some(version) = parse_version_from_asar(&resources_dir.join("app.asar")) {
            return Some(version);
        }

        // 2. Unpacked Electron app: <App>/resources/app/package.json
        if let Ok(raw) = fs::read_to_string(resources_dir.join("app").join("package.json")) {
            if let Ok(json) = serde_json::from_str::<Value>(&raw) {
                if let Some(version) = json.get("version").and_then(Value::as_str) {
                    let trimmed = version.trim();
                    if !trimmed.is_empty() {
                        return Some(trimmed.to_string());
                    }
                }
            }
        }

        // 3. macOS app bundle: Antigravity.app/Contents/Info.plist
        if let Some(contents_dir) = resources_dir.parent() {
            if let Some(version) = parse_version_from_info_plist(&contents_dir.join("Info.plist")) {
                return Some(version);
            }
        }
    }

    None
}

/// Builds the exact base CLI arguments expected by standalone `language_server`.
pub fn build_ls_args(
    ide_version: &str,
    https_port: u16,
    app_data_dir: &str,
    gemini_dir: Option<&str>,
) -> Vec<String> {
    build_ls_args_with_sidecars(ide_version, https_port, app_data_dir, gemini_dir, true)
}

/// Builds standalone `language_server` CLI arguments with configurable sidecar startup.
pub fn build_ls_args_with_sidecars(
    ide_version: &str,
    https_port: u16,
    app_data_dir: &str,
    gemini_dir: Option<&str>,
    enable_sidecars: bool,
) -> Vec<String> {
    let mut args = vec![
        "--standalone".to_string(),
        "--override_ide_name".to_string(),
        "antigravity".to_string(),
        "--subclient_type".to_string(),
        "hub".to_string(),
        "--override_ide_version".to_string(),
        ide_version.to_string(),
        "--override_user_agent_name".to_string(),
        "antigravity".to_string(),
        "--https_server_port".to_string(),
        https_port.to_string(),
        "--app_data_dir".to_string(),
        app_data_dir.to_string(),
        "--api_server_url".to_string(),
        LS_API_SERVER_URL.to_string(),
    ];
    if enable_sidecars {
        args.push("--enable_sidecars".to_string());
    }
    if let Some(dir) = gemini_dir.filter(|s| !s.trim().is_empty()) {
        args.push("--gemini_dir".to_string());
        args.push(dir.to_string());
    }
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_expected_standalone_args() {
        let args = build_ls_args("2.39.0", 0, "antigravity", None);
        assert!(args.contains(&"--standalone".to_string()));
        assert!(args.contains(&"--enable_sidecars".to_string()));
        assert!(!args.iter().any(|arg| arg == "--cloud_code_endpoint"));
        assert!(!args.contains(&"--gemini_dir".to_string()));
        let idx = args
            .iter()
            .position(|a| a == "--https_server_port")
            .unwrap();
        assert_eq!(args[idx + 1], "0");

        let iso = build_ls_args("2.39.0", 0, "antigravity", Some("C:/profiles/p1"));
        let gidx = iso.iter().position(|a| a == "--gemini_dir").unwrap();
        assert_eq!(iso[gidx + 1], "C:/profiles/p1");
    }

    #[test]
    fn build_ls_args_with_sidecars_omits_flag_when_disabled() {
        let disabled = build_ls_args_with_sidecars("2.39.0", 0, "antigravity", None, false);
        assert!(!disabled.contains(&"--enable_sidecars".to_string()));
        assert!(disabled.contains(&"--standalone".to_string()));

        let enabled = build_ls_args_with_sidecars("2.39.0", 0, "antigravity", None, true);
        assert!(enabled.contains(&"--enable_sidecars".to_string()));
    }

    #[test]
    fn detects_ide_version_from_version_txt_asar_package_json_and_plist() {
        let dir = tempfile::tempdir().unwrap();

        // 1. version.txt next to binary takes precedence.
        let managed = dir.path().join("managed").join("2.43.1");
        fs::create_dir_all(&managed).unwrap();
        let managed_bin = managed.join("language_server.exe");
        fs::write(&managed_bin, b"").unwrap();
        fs::write(managed.join("version.txt"), "2.43.1\n").unwrap();
        assert_eq!(
            detect_ide_version_for_binary(&managed_bin).as_deref(),
            Some("2.43.1")
        );

        // 2. Electron app.asar in parent resources dir.
        let electron_res = dir.path().join("electron").join("resources");
        let electron_bin = electron_res.join("bin").join("language_server.exe");
        fs::create_dir_all(electron_bin.parent().unwrap()).unwrap();
        fs::write(&electron_bin, b"").unwrap();
        let pkg = br#"{"name":"antigravity","version":"2.44.0"}"#;
        let header_json = format!(
            r#"{{"files":{{"package.json":{{"size":{},"offset":"0"}}}}}}"#,
            pkg.len()
        );
        let header_bytes = header_json.as_bytes();
        let pad = (4 - (header_bytes.len() % 4)) % 4;
        let string_size = header_bytes.len() as u32;
        let object_size = string_size + pad as u32 + 4;
        let total_size = object_size + 4;
        let mut asar = Vec::new();
        asar.extend_from_slice(&4u32.to_le_bytes());
        asar.extend_from_slice(&total_size.to_le_bytes());
        asar.extend_from_slice(&object_size.to_le_bytes());
        asar.extend_from_slice(&string_size.to_le_bytes());
        asar.extend_from_slice(header_bytes);
        asar.resize(asar.len() + pad, 0);
        asar.extend_from_slice(pkg);
        fs::write(electron_res.join("app.asar"), &asar).unwrap();
        assert_eq!(
            detect_ide_version_for_binary(&electron_bin).as_deref(),
            Some("2.44.0")
        );

        // 3. Unpacked resources/app/package.json.
        let unpacked_res = dir.path().join("unpacked").join("resources");
        let unpacked_bin = unpacked_res.join("bin").join("language_server");
        fs::create_dir_all(unpacked_bin.parent().unwrap()).unwrap();
        fs::create_dir_all(unpacked_res.join("app")).unwrap();
        fs::write(&unpacked_bin, b"").unwrap();
        fs::write(
            unpacked_res.join("app").join("package.json"),
            r#"{"version":"2.42.5"}"#,
        )
        .unwrap();
        assert_eq!(
            detect_ide_version_for_binary(&unpacked_bin).as_deref(),
            Some("2.42.5")
        );

        // 4. macOS Info.plist fallback.
        let mac_contents = dir.path().join("Antigravity.app").join("Contents");
        let mac_bin = mac_contents
            .join("Resources")
            .join("bin")
            .join("language_server");
        fs::create_dir_all(mac_bin.parent().unwrap()).unwrap();
        fs::write(&mac_bin, b"").unwrap();
        fs::write(
            mac_contents.join("Info.plist"),
            "<plist><dict><key>CFBundleShortVersionString</key><string>2.45.1</string></dict></plist>",
        )
        .unwrap();
        assert_eq!(
            detect_ide_version_for_binary(&mac_bin).as_deref(),
            Some("2.45.1")
        );

        // 5. Bare binary without version metadata returns None.
        let bare_bin = dir.path().join("bare").join("language_server");
        fs::create_dir_all(bare_bin.parent().unwrap()).unwrap();
        fs::write(&bare_bin, b"").unwrap();
        assert_eq!(detect_ide_version_for_binary(&bare_bin), None);
    }

    #[test]
    fn round_trips_client_settings() {
        let dir = tempfile::tempdir().unwrap();
        let s = ClientSettings {
            ui_language: "lv".to_string(),
            theme_mode: "dark".to_string(),
            seed_color_argb: 0xFF6750A4,
            recent_workspaces: vec!["file:///d:/code".to_string()],
            ..ClientSettings::default()
        };
        save_settings(Some(dir.path()), &ClientSettings::default(), &s).unwrap();
        let loaded = load_settings(Some(dir.path())).unwrap();
        assert_eq!(loaded.ui_language, "lv");
        assert_eq!(settings_as_document(&loaded).unwrap()["uiLanguage"], "lv");
        assert_eq!(loaded.theme_mode, "dark");
        assert_eq!(loaded.seed_color_argb, 0xFF6750A4);
        assert_eq!(loaded.recent_workspaces, vec!["file:///d:/code"]);
    }

    #[test]
    fn defaults_old_settings_to_manual_remote_images_and_persists_opt_in() {
        let dir = tempfile::tempdir().unwrap();
        let settings_dir = Some(dir.path());
        let path = settings_file_path(settings_dir);
        fs::write(&path, r#"{"themeMode":"dark"}"#).unwrap();

        let before = load_settings(settings_dir).unwrap();
        assert_eq!(before.ui_language, "en");
        assert!(!before.load_remote_images);
        assert!(!ClientSettings::default().load_remote_images);

        let enabled = ClientSettings {
            load_remote_images: true,
            ..before.clone()
        };
        save_settings(settings_dir, &before, &enabled).unwrap();
        let loaded = load_settings(settings_dir).unwrap();
        assert!(loaded.load_remote_images);
        assert_eq!(loaded.theme_mode, "dark");
        assert_eq!(
            settings_as_document(&loaded).unwrap()["loadRemoteImages"],
            true
        );

        save_settings(settings_dir, &enabled, &before).unwrap();
        assert!(!load_settings(settings_dir).unwrap().load_remote_images);
    }

    #[test]
    fn round_trips_and_merges_per_account_shared_quota_subscription() {
        let dir = tempfile::tempdir().unwrap();
        let settings_dir = Some(dir.path());
        let before = ClientSettings {
            accounts: vec![
                AccountProfile {
                    id: "default".into(),
                    app_data_dir: "antigravity".into(),
                    email: "family@example.com".into(),
                    user_name: String::new(),
                    plan_name: String::new(),
                    is_pro: true,
                    label: "Default".into(),
                    isolated: false,
                    shared_quota_subscription: false,
                },
                AccountProfile {
                    id: "acc-2".into(),
                    app_data_dir: "antigravity-acc-2".into(),
                    email: "solo@example.com".into(),
                    user_name: String::new(),
                    plan_name: String::new(),
                    is_pro: true,
                    label: "Solo".into(),
                    isolated: true,
                    shared_quota_subscription: false,
                },
            ],
            ..ClientSettings::default()
        };
        save_settings(settings_dir, &ClientSettings::default(), &before).unwrap();

        let mut after = before.clone();
        after.accounts[0].shared_quota_subscription = true;
        let saved = save_settings(settings_dir, &before, &after).unwrap();
        assert!(saved.accounts[0].shared_quota_subscription);
        assert!(!saved.accounts[1].shared_quota_subscription);

        let reloaded = load_settings(settings_dir).unwrap();
        assert!(reloaded.accounts[0].shared_quota_subscription);
        assert!(!reloaded.accounts[1].shared_quota_subscription);

        let mut turned_off = reloaded.clone();
        turned_off.accounts[0].shared_quota_subscription = false;
        let saved_off = save_settings(settings_dir, &reloaded, &turned_off).unwrap();
        assert!(!saved_off.accounts[0].shared_quota_subscription);
        assert!(!load_settings(settings_dir).unwrap().accounts[0].shared_quota_subscription);
    }

    #[test]
    fn round_trips_and_merges_active_plugin_theme_id() {
        let dir = tempfile::tempdir().unwrap();
        let settings_dir = Some(dir.path());
        fs::write(settings_file_path(settings_dir), r#"{"themeMode":"dark"}"#).unwrap();
        let before = load_settings(settings_dir).unwrap();
        assert_eq!(before.active_plugin_theme_id, None);

        let mut unrelated = before.clone();
        unrelated.code_font_size = 16.0;
        save_settings(settings_dir, &before, &unrelated).unwrap();

        let mut themed = before.clone();
        themed.active_plugin_theme_id = Some("plugin/theme".to_string());
        save_settings(settings_dir, &before, &themed).unwrap();
        let loaded = load_settings(settings_dir).unwrap();
        assert_eq!(
            loaded.active_plugin_theme_id.as_deref(),
            Some("plugin/theme")
        );
        assert_eq!(loaded.theme_mode, "dark");
        assert_eq!(loaded.code_font_size, 16.0);
        assert_eq!(
            settings_as_document(&loaded).unwrap()["activePluginThemeId"],
            "plugin/theme"
        );

        save_settings(settings_dir, &themed, &before).unwrap();
        let cleared = load_settings(settings_dir).unwrap();
        assert_eq!(cleared.active_plugin_theme_id, None);
        assert_eq!(cleared.code_font_size, 16.0);
    }

    #[test]
    fn discovers_highest_managed_backend_version() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(target_os = "windows")]
        let bin = "language_server.exe";
        #[cfg(not(target_os = "windows"))]
        let bin = "language_server";

        for ver in ["2.9.0", "2.41.1", "2.39.0"] {
            let sub = dir.path().join(ver);
            std::fs::create_dir_all(&sub).unwrap();
            let bin_path = sub.join(bin);
            std::fs::write(&bin_path, b"stub").unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&bin_path, std::fs::Permissions::from_mode(0o755))
                    .unwrap();
            }
            std::fs::write(sub.join("version.txt"), ver).unwrap();
        }
        let picked = discover_managed_language_server(dir.path()).unwrap();
        assert!(picked.parent().unwrap().ends_with("2.41.1"));
    }

    #[test]
    fn profile_gemini_dir_prevents_collisions_and_reserved_names() {
        let base = Path::new("C:/tmp/agy");
        assert_eq!(
            profile_gemini_dir(Some(base), "acc_1"),
            base.join("profiles").join("acc_1")
        );
        let slash = profile_gemini_dir(Some(base), "a/b");
        let plain = profile_gemini_dir(Some(base), "ab");
        assert_ne!(slash, plain);
        let trav = profile_gemini_dir(Some(base), "../x");
        assert_ne!(trav, profile_gemini_dir(Some(base), "x"));
        assert!(trav.starts_with(base.join("profiles")));
        let con = profile_gemini_dir(Some(base), "CON");
        let con_name = con.file_name().unwrap().to_string_lossy();
        assert!(con_name.starts_with("profile-"));
    }

    #[test]
    fn round_trips_voice_settings_with_legacy_defaults() {
        let dir = tempfile::tempdir().unwrap();
        let settings_dir = Some(dir.path());
        fs::write(settings_file_path(settings_dir), r#"{"themeMode":"dark"}"#).unwrap();
        let legacy = load_settings(settings_dir).unwrap();
        assert_eq!(legacy.voice_engine, "antigravity");
        assert_eq!(legacy.voice_model_id, "giga-am-v4-ru-en");
        assert_eq!(legacy.voice_language, "auto");
        assert_eq!(legacy.voice_input_device, None);
        assert_eq!(legacy.voice_runtime_path, None);
        assert_eq!(
            legacy.voice_api_url,
            "https://api.groq.com/openai/v1/audio/transcriptions"
        );
        assert_eq!(legacy.voice_api_model, "whisper-large-v3-turbo");
        assert_eq!(legacy.voice_api_key, "");

        let mut next = legacy.clone();
        next.voice_engine = "openai_compatible".to_string();
        next.voice_model_id = "whisper-base".to_string();
        next.voice_language = "ru".to_string();
        next.voice_input_device = Some("mic-1".to_string());
        next.voice_runtime_path = Some("/opt/sherpa-onnx-offline".to_string());
        next.voice_api_url = "http://localhost:8080/v1/audio/transcriptions".to_string();
        next.voice_api_model = "whisper-1".to_string();
        next.voice_api_key = "example-key".to_string();
        save_settings(settings_dir, &legacy, &next).unwrap();

        let reloaded = load_settings(settings_dir).unwrap();
        assert_eq!(reloaded.voice_engine, "openai_compatible");
        assert_eq!(reloaded.voice_model_id, "whisper-base");
        assert_eq!(reloaded.voice_language, "ru");
        assert_eq!(reloaded.voice_input_device.as_deref(), Some("mic-1"));
        assert_eq!(
            reloaded.voice_runtime_path.as_deref(),
            Some("/opt/sherpa-onnx-offline")
        );
        assert_eq!(
            reloaded.voice_api_url,
            "http://localhost:8080/v1/audio/transcriptions"
        );
        assert_eq!(reloaded.voice_api_model, "whisper-1");
        assert_eq!(reloaded.voice_api_key, "example-key");
        assert_eq!(voice_root_dir(settings_dir), dir.path().join("voice"));
    }

    #[test]
    fn round_trips_memrova_settings_with_legacy_defaults() {
        let dir = tempfile::tempdir().unwrap();
        let settings_dir = Some(dir.path());
        fs::write(
            settings_file_path(settings_dir),
            r#"{"themeMode":"dark","uiLanguage":"ru"}"#,
        )
        .unwrap();

        let legacy = load_settings(settings_dir).unwrap();
        assert!(!legacy.memrova_enabled);
        assert_eq!(legacy.memrova_url, "http://127.0.0.1:4190");
        assert_eq!(legacy.memrova_token, "");
        assert!(legacy.memrova_auto_sync);
        assert!(legacy.memrova_swarm_auto_handoff);
        assert!(legacy.memrova_project_bindings.is_empty());

        let mut next = legacy.clone();
        next.memrova_enabled = true;
        next.memrova_url = "https://memrova.example.com".to_string();
        next.memrova_token = "tok_example_43_chars_long_1234567890abcdefg".to_string();
        next.memrova_device_id = "11111111-2222-3333-4444-555555555555".to_string();
        next.memrova_project_id = "repultion".to_string();
        next.memrova_project_bindings
            .insert("file:///d:/repo".to_string(), "repultion".to_string());
        next.memrova_auto_sync = false;
        next.memrova_swarm_auto_handoff = true;
        next.memrova_cli_path = "/opt/memrova/cli.js".to_string();
        next.memrova_home_path = "/home/user/.memrova".to_string();
        save_settings(settings_dir, &legacy, &next).unwrap();

        let reloaded = load_settings(settings_dir).unwrap();
        assert!(reloaded.memrova_enabled);
        assert_eq!(reloaded.memrova_url, "https://memrova.example.com");
        assert_eq!(
            reloaded.memrova_token,
            "tok_example_43_chars_long_1234567890abcdefg"
        );
        assert_eq!(
            reloaded.memrova_device_id,
            "11111111-2222-3333-4444-555555555555"
        );
        assert_eq!(reloaded.memrova_project_id, "repultion");
        assert_eq!(
            reloaded.memrova_project_bindings.get("file:///d:/repo"),
            Some(&"repultion".to_string())
        );
        assert!(!reloaded.memrova_auto_sync);
        assert!(reloaded.memrova_swarm_auto_handoff);
        assert_eq!(reloaded.memrova_cli_path, "/opt/memrova/cli.js");
        assert_eq!(reloaded.memrova_home_path, "/home/user/.memrova");
    }

    #[test]
    fn persist_retries_sharing_violation() {
        let perm_denied = io::Error::from(io::ErrorKind::PermissionDenied);
        let sharing_violation = io::Error::from_raw_os_error(32);
        let lock_violation = io::Error::from_raw_os_error(33);
        let not_found = io::Error::from(io::ErrorKind::NotFound);
        let other_os_error = io::Error::from_raw_os_error(34);

        assert!(is_retryable_persist_error_for_platform(&perm_denied, true));
        assert!(is_retryable_persist_error_for_platform(
            &sharing_violation,
            true
        ));
        assert!(is_retryable_persist_error_for_platform(&lock_violation, true));
        assert!(!is_retryable_persist_error_for_platform(&not_found, true));
        assert!(!is_retryable_persist_error_for_platform(
            &other_os_error,
            true
        ));

        assert!(is_retryable_persist_error_for_platform(&perm_denied, false));
        assert!(!is_retryable_persist_error_for_platform(
            &sharing_violation,
            false
        ));
        assert!(!is_retryable_persist_error_for_platform(
            &lock_violation,
            false
        ));

        let mut attempts = 0usize;
        let mut sleeps = Vec::new();
        let target = Path::new("client_settings.json");
        persist_with_retry(
            (),
            target,
            true,
            |state, _| {
                attempts += 1;
                match attempts {
                    1 => Err((state, io::Error::from_raw_os_error(32))),
                    2 => Err((state, io::Error::from_raw_os_error(33))),
                    _ => Ok(()),
                }
            },
            |delay| sleeps.push(delay.as_millis()),
        )
        .unwrap();
        assert_eq!(attempts, 3);
        assert_eq!(sleeps, vec![5, 10]);
    }

    #[cfg(unix)]
    #[test]
    fn parent_dir_is_synced_after_persist() {
        let dir = tempfile::tempdir().unwrap();
        let before = ClientSettings::default();
        let after = ClientSettings {
            theme_mode: "dark".to_string(),
            ..before.clone()
        };
        let order = std::cell::RefCell::new(Vec::new());
        save_settings_with(
            Some(dir.path()),
            &before,
            &after,
            |temporary, path| {
                order.borrow_mut().push("persist");
                persist_settings_file(temporary, path)
            },
            |parent| {
                order.borrow_mut().push("sync_parent");
                assert_eq!(parent, dir.path());
                sync_parent_dir(parent)
            },
        )
        .unwrap();
        assert_eq!(*order.borrow(), vec!["persist", "sync_parent"]);
        assert_eq!(load_settings(Some(dir.path())).unwrap().theme_mode, "dark");

        let missing = dir.path().join("does-not-exist");
        assert!(sync_parent_dir(&missing).is_err());
    }

    #[test]
    fn prevent_sleep_runs_on_owner_thread() {
        use std::sync::{Arc, Mutex};
        use std::thread;

        let calls: Arc<Mutex<Vec<(thread::ThreadId, bool)>>> = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&calls);
        let owner = PreventSleepOwner::new(move |enabled| {
            recorded.lock().unwrap().push((thread::current().id(), enabled));
        });

        let caller_threads: Vec<thread::ThreadId> = [true, false, true]
            .into_iter()
            .map(|enabled| {
                let owner_ref = &owner;
                thread::scope(|scope| {
                    scope
                        .spawn(move || {
                            let tid = thread::current().id();
                            owner_ref.set(enabled);
                            tid
                        })
                        .join()
                        .unwrap()
                })
            })
            .collect();

        owner.shutdown();
        let log = calls.lock().unwrap();
        let values: Vec<bool> = log.iter().map(|(_, enabled)| *enabled).collect();
        assert_eq!(values, vec![true, false, true, false]);
        let owner_tid = log[0].0;
        assert!(log.iter().all(|(tid, _)| *tid == owner_tid));
        assert!(!caller_threads.contains(&owner_tid));
    }

    #[test]
    fn prevent_sleep_retries_once_when_owner_thread_exits() {
        use std::sync::{mpsc, Arc, Mutex};

        let calls: Arc<Mutex<Vec<bool>>> = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&calls);
        let owner = PreventSleepOwner::new(move |enabled| {
            recorded.lock().unwrap().push(enabled);
        });

        // Install a worker whose receiver is already dropped so the first send fails.
        let (dead_tx, dead_rx) = mpsc::channel();
        drop(dead_rx);
        *crate::lock_or_recover(&owner.worker) = Some(PreventSleepWorker {
            tx: dead_tx,
            handle: None,
        });

        owner.set(true);
        owner.shutdown();
        assert_eq!(*calls.lock().unwrap(), vec![true, false]);
    }

    #[test]
    fn prevent_sleep_does_not_respawn_on_disable_after_exit() {
        use std::sync::{mpsc, Arc, Mutex};

        let calls: Arc<Mutex<Vec<bool>>> = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&calls);
        let owner = PreventSleepOwner::new(move |enabled| {
            recorded.lock().unwrap().push(enabled);
        });

        let (dead_tx, dead_rx) = mpsc::channel();
        drop(dead_rx);
        *crate::lock_or_recover(&owner.worker) = Some(PreventSleepWorker {
            tx: dead_tx,
            handle: None,
        });

        owner.set(false);
        assert!(crate::lock_or_recover(&owner.worker).is_none());
        assert!(calls.lock().unwrap().is_empty());
    }

    #[test]
    fn remove_profile_dir_rejects_traversal() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let outside = root.path().join("outside");
        fs::create_dir_all(&outside).unwrap();
        let sentinel = outside.join("keep.txt");
        fs::write(&sentinel, b"do not delete").unwrap();

        for bad in ["../x", "../../outside", "a/b", r"a\b", "", "   ", ".", "..", "default"] {
            assert!(
                remove_profile_dir(Some(&data), bad).is_err(),
                "expected error for profile id {bad:?}"
            );
        }
        assert!(sentinel.exists());

        let valid = profile_gemini_dir(Some(&data), "acc_2");
        fs::create_dir_all(valid.join("home").join(".gemini")).unwrap();
        fs::write(valid.join("home").join(".gemini").join("token"), b"tok").unwrap();

        #[cfg(unix)]
        {
            let link = data.join("profiles").join("link_out");
            std::os::unix::fs::symlink(&outside, &link).unwrap();
            assert!(remove_profile_dir(Some(&data), "link_out").is_err());
            assert!(sentinel.exists());
        }

        assert!(remove_profile_dir(Some(&data), "acc_2").unwrap());
        assert!(!valid.exists());
        assert!(!remove_profile_dir(Some(&data), "acc_2").unwrap());
        assert!(sentinel.exists());
    }

    #[test]
    fn remove_profile_dir_refuses_leased_profile() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let valid = profile_gemini_dir(Some(&data), "acc_leased");
        let token_dir = valid.join("home").join(".gemini");
        fs::create_dir_all(&token_dir).unwrap();
        let token = token_dir.join("token");
        fs::write(&token, b"tok").unwrap();

        let lease = acquire_profile_lease(&data, "acc_leased")
            .unwrap()
            .expect("lease should be acquired");
        let err = remove_profile_dir(Some(&data), "acc_leased")
            .expect_err("leased profile directory must not be deleted");
        assert_eq!(err.kind(), io::ErrorKind::WouldBlock);
        assert!(valid.exists());
        assert!(token.exists());

        let _ = lease.unlock();
        drop(lease);

        assert!(remove_profile_dir(Some(&data), "acc_leased").unwrap());
        assert!(!valid.exists());
    }
}
