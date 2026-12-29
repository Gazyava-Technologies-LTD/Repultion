#![allow(clippy::missing_safety_doc)]

pub mod region_fix;
pub mod clipboard;
pub mod config;
pub mod connect;
pub mod diag_log;
pub mod error;
pub mod server;
pub mod service;
pub mod sound;
pub mod ssh_remote;
pub mod voice;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Mutex, MutexGuard};

#[cfg(not(test))]
use once_cell::sync::OnceCell;
use serde::{Deserialize, Serialize};

use crate::config::ClientSettings;
use crate::service::{AgyService, InitOptions, StartServerOptions};

#[cfg(not(test))]
static SERVICE: OnceCell<AgyService> = OnceCell::new();

#[cfg(test)]
use std::collections::HashMap;
#[cfg(test)]
use std::sync::Arc;
#[cfg(test)]
use std::thread::ThreadId;

#[cfg(test)]
type TestServiceEntry = (Arc<AgyService>, tempfile::TempDir);

#[cfg(test)]
static TEST_SERVICES: once_cell::sync::Lazy<Mutex<HashMap<ThreadId, TestServiceEntry>>> =
    once_cell::sync::Lazy::new(|| Mutex::new(HashMap::new()));

#[cfg(test)]
struct TestServiceGuard;

#[cfg(test)]
impl Drop for TestServiceGuard {
    fn drop(&mut self) {
        let removed = TEST_SERVICES
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&std::thread::current().id());
        // Drop outside the map lock and outside Windows DLL_THREAD_DETACH / TLS teardown
        // so Tokio runtime worker threads can join without deadlocking on the loader lock.
        drop(removed);
    }
}

#[derive(Serialize)]
struct FfiResponse<T: Serialize> {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    data: Option<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn ok_json<T: Serialize>(data: T) -> *mut c_char {
    let resp = FfiResponse {
        ok: true,
        data: Some(data),
        error: None,
    };
    to_c_string(serde_json::to_string(&resp).unwrap_or_else(|_| r#"{"ok":true}"#.to_string()))
}

fn err_json(msg: impl ToString) -> *mut c_char {
    let resp: FfiResponse<()> = FfiResponse {
        ok: false,
        data: None,
        error: Some(msg.to_string()),
    };
    to_c_string(
        serde_json::to_string(&resp)
            .unwrap_or_else(|_| r#"{"ok":false,"error":"serialization error"}"#.to_string()),
    )
}

fn to_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => CString::new(r#"{"ok":false,"error":"response contains NUL byte"}"#)
            .expect("static valid cstring")
            .into_raw(),
    }
}

unsafe fn read_c_str(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    CStr::from_ptr(ptr).to_string_lossy().into_owned()
}

#[cfg(not(test))]
fn get_service() -> Result<&'static AgyService, String> {
    SERVICE
        .get_or_try_init(AgyService::new)
        .map_err(|e| e.to_string())
}

#[cfg(test)]
fn get_service() -> Result<Arc<AgyService>, String> {
    let tid = std::thread::current().id();
    let mut map = TEST_SERVICES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some((service, _)) = map.get(&tid) {
        return Ok(Arc::clone(service));
    }
    let dir = tempfile::tempdir().map_err(|error| error.to_string())?;
    let service = Arc::new(AgyService::new_with_data_dir(dir.path().to_path_buf()));
    map.insert(tid, (Arc::clone(&service), dir));
    Ok(service)
}

#[cfg(not(test))]
fn existing_service() -> Option<&'static AgyService> {
    SERVICE.get()
}

#[cfg(test)]
fn existing_service() -> Option<Arc<AgyService>> {
    let tid = std::thread::current().id();
    TEST_SERVICES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(&tid)
        .map(|(service, _)| Arc::clone(service))
}

fn current_data_dir() -> Option<std::path::PathBuf> {
    existing_service().and_then(|s| s.data_dir())
}

fn ffi_boundary<T>(
    fn_name: &'static str,
    on_panic: impl FnOnce(String) -> T,
    body: impl FnOnce() -> T,
) -> T {
    let _call_guard = diag_log::FfiCallGuard::enter(fn_name);
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(value) => value,
        Err(payload) => {
            let detail = if let Some(s) = payload.downcast_ref::<&str>() {
                (*s).to_string()
            } else if let Some(s) = payload.downcast_ref::<String>() {
                s.clone()
            } else {
                // A custom panic payload can panic again when dropped.
                std::mem::forget(payload);
                "<non-string panic>".to_string()
            };
            diag_log::log_line("ERROR", "PANIC", &format!("in {fn_name}: {detail}"));
            on_panic(format!("internal error in {fn_name}"))
        }
    }
}

#[track_caller]
fn lock_or_recover<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => {
            diag_log::log_line(
                "ERROR",
                "LOCK",
                &format!(
                    "recovering poisoned mutex at {}",
                    std::panic::Location::caller()
                ),
            );
            poisoned.into_inner()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_free_string(ptr: *mut c_char) {
    ffi_boundary("agy_core_free_string", |_| (), || {
        if !ptr.is_null() {
            drop(CString::from_raw(ptr));
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_init(options_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_init", err_json, || {
        let raw = read_c_str(options_json);
        let opts: InitOptions = if raw.trim().is_empty() {
            InitOptions::default()
        } else {
            match serde_json::from_str(&raw) {
                Ok(v) => v,
                Err(e) => return err_json(format!("invalid init options: {e}")),
            }
        };
        match get_service().and_then(|s| s.init(opts).map_err(|e| e.to_string())) {
            Ok(settings) => {
                diag_log::start_watchdog(|| {
                    existing_service()
                        .map(|service| service.diagnostic_snapshot())
                        .unwrap_or_else(|| "service: uninitialized".to_string())
                });
                ok_json(settings)
            }
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_discover_binary() -> *mut c_char {
    ffi_boundary("agy_core_discover_binary", err_json, || match get_service() {
        Ok(s) => ok_json(s.discover_binary()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_start_server_async(options_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_start_server_async", err_json, || {
        let raw = read_c_str(options_json);
        let opts: StartServerOptions = if raw.trim().is_empty() {
            StartServerOptions::default()
        } else {
            match serde_json::from_str(&raw) {
                Ok(v) => v,
                Err(e) => return err_json(format!("invalid start options: {e}")),
            }
        };
        match get_service() {
            Ok(s) => {
                s.start_server_async(opts);
                ok_json(true)
            }
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_rpc_async(
    request_id: *const c_char,
    service: *const c_char,
    method: *const c_char,
    body_json: *const c_char,
) -> *mut c_char {
    ffi_boundary("agy_core_rpc_async", err_json, || {
        let rid = read_c_str(request_id);
        let svc = read_c_str(service);
        let m = read_c_str(method);
        let body = read_c_str(body_json);
        match get_service().and_then(|s| s.rpc_async(rid, svc, m, body).map_err(|e| e.to_string()))
        {
            Ok(()) => ok_json(true),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_cancel_rpc(request_id: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_cancel_rpc", err_json, || {
        let request_id = read_c_str(request_id);
        match get_service() {
            Ok(service) => ok_json(service.cancel_rpc(&request_id)),
            Err(error) => err_json(error),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_stop_server_async() -> *mut c_char {
    ffi_boundary("agy_core_stop_server_async", err_json, || {
        match get_service() {
            Ok(s) => ok_json(s.stop_server_async()),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_server_status() -> *mut c_char {
    ffi_boundary("agy_core_server_status", err_json, || match get_service() {
        Ok(s) => ok_json(s.get_status()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub extern "C" fn agy_core_server_logs() -> *mut c_char {
    ffi_boundary("agy_core_server_logs", err_json, || match get_service() {
        Ok(s) => ok_json(s.get_logs()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub extern "C" fn agy_core_get_client_settings() -> *mut c_char {
    ffi_boundary("agy_core_get_client_settings", err_json, || {
        match get_service().and_then(|s| s.read_settings().map_err(|e| e.to_string())) {
            Ok(settings) => ok_json(settings),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_save_client_settings(settings_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_save_client_settings", err_json, || {
        let raw = read_c_str(settings_json);
        let next: ClientSettings = match serde_json::from_str(&raw) {
            Ok(next) => next,
            Err(e) => return err_json(format!("invalid settings json: {e}")),
        };
        match get_service().and_then(|s| s.save_settings(None, next).map_err(|e| e.to_string())) {
            Ok(saved) => ok_json(saved),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_save_client_settings_changes(edit_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_save_client_settings_changes", err_json, || {
        #[derive(Deserialize)]
        struct Edit {
            before: ClientSettings,
            after: ClientSettings,
        }
        let edit = match serde_json::from_str::<Edit>(&read_c_str(edit_json)) {
            Ok(edit) => edit,
            Err(e) => return err_json(format!("invalid settings edit: {e}")),
        };
        match get_service().and_then(|s| {
            s.save_settings(Some(edit.before), edit.after)
                .map_err(|e| e.to_string())
        }) {
            Ok(saved) => ok_json(saved),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_stream_start(
    stream_id: *const c_char,
    service: *const c_char,
    method: *const c_char,
    body_json: *const c_char,
) -> *mut c_char {
    ffi_boundary("agy_core_stream_start", err_json, || {
        let id = read_c_str(stream_id);
        let svc = read_c_str(service);
        let m = read_c_str(method);
        let body = read_c_str(body_json);
        match get_service().and_then(|s| {
            s.start_stream(id, svc, m, body)
                .map_err(|e| e.to_string())
        }) {
            Ok(()) => ok_json(true),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_stream_stop(stream_id: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_stream_stop", err_json, || {
        let id = read_c_str(stream_id);
        match get_service() {
            Ok(s) => {
                s.stop_stream(&id);
                ok_json(true)
            }
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_poll_events() -> *mut c_char {
    ffi_boundary("agy_core_poll_events", err_json, || match get_service() {
        Ok(s) => ok_json(s.poll_events()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub extern "C" fn agy_core_has_pending_events() -> u8 {
    u8::from(existing_service().is_some_and(|service| service.has_pending_events()))
}

#[no_mangle]
pub extern "C" fn agy_core_set_event_wakeup(callback: Option<extern "C" fn()>) {
    if let Err(payload) = catch_unwind(|| {
        if callback.is_some() {
            if let Ok(service) = get_service() {
                service.set_event_wakeup(callback);
            }
        } else if let Some(service) = existing_service() {
            service.set_event_wakeup(None);
        }
    }) {
        std::mem::forget(payload);
    }
}

#[no_mangle]
pub extern "C" fn agy_core_read_clipboard_media() -> *mut c_char {
    ffi_boundary("agy_core_read_clipboard_media", err_json, || {
        ok_json(crate::clipboard::read_clipboard_media())
    })
}

#[no_mangle]
pub extern "C" fn agy_core_get_alpha_gate_state() -> *mut c_char {
    ffi_boundary("agy_core_get_alpha_gate_state", err_json, || {
        match get_service() {
            Ok(s) => ok_json(s.get_alpha_gate_status()),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_log_line(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_log_line", err_json, || {
        #[derive(Deserialize)]
        struct LogPayload {
            #[serde(default = "default_info_level")]
            level: String,
            #[serde(default = "default_dart_tag")]
            tag: String,
            #[serde(default)]
            message: String,
        }
        fn default_info_level() -> String {
            "INFO".to_string()
        }
        fn default_dart_tag() -> String {
            "DART".to_string()
        }
        let raw = read_c_str(payload_json);
        match serde_json::from_str::<LogPayload>(&raw) {
            Ok(p) => {
                diag_log::log_line(&p.level, &p.tag, &p.message);
                ok_json(true)
            }
            Err(e) => err_json(format!("invalid log payload: {e}")),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_ui_heartbeat(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_ui_heartbeat", err_json, || {
        #[derive(Deserialize)]
        struct HeartbeatPayload {
            #[serde(default)]
            breadcrumb: String,
            #[serde(default)]
            paused: bool,
        }
        let raw = read_c_str(payload_json);
        let parsed: HeartbeatPayload = serde_json::from_str(&raw).unwrap_or(HeartbeatPayload {
            breadcrumb: String::new(),
            paused: false,
        });
        diag_log::record_heartbeat(&parsed.breadcrumb, parsed.paused);
        ok_json(true)
    })
}

#[no_mangle]
pub extern "C" fn agy_core_log_path() -> *mut c_char {
    ffi_boundary("agy_core_log_path", err_json, || {
        let path = diag_log::current_log_path()
            .unwrap_or_else(|| diag_log::default_log_path(None));
        ok_json(path.to_string_lossy().to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_pool_start_worker_async(
    options_json: *const c_char,
) -> *mut c_char {
    ffi_boundary("agy_core_pool_start_worker_async", err_json, || {
        let raw = read_c_str(options_json);
        let opts: StartServerOptions = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid pool worker options: {e}")),
        };
        match get_service().and_then(|s| s.pool_start_worker_async(opts).map_err(|e| e.to_string()))
        {
            Ok(status) => ok_json(status),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_pool_stop_worker(profile_id: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_pool_stop_worker", err_json, || {
        let pid = read_c_str(profile_id);
        match get_service() {
            Ok(s) => ok_json(s.pool_stop_worker(&pid)),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_pool_stop_all() -> *mut c_char {
    ffi_boundary("agy_core_pool_stop_all", err_json, || match get_service() {
        Ok(s) => {
            drop(s.pool_stop_all());
            ok_json(true)
        }
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub extern "C" fn agy_core_pool_statuses() -> *mut c_char {
    ffi_boundary("agy_core_pool_statuses", err_json, || match get_service() {
        Ok(s) => ok_json(s.pool_statuses()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_pool_rpc_async(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_pool_rpc_async", err_json, || {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct PoolRpcPayload {
            request_id: String,
            profile_id: String,
            service: String,
            method: String,
            #[serde(default)]
            body: Option<Box<serde_json::value::RawValue>>,
        }
        let raw = read_c_str(payload_json);
        let req: PoolRpcPayload = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid pool rpc payload: {e}")),
        };
        let body_str = match req.body {
            Some(raw) if raw.get().trim() != "null" => Box::<str>::from(raw).into_string(),
            _ => "{}".to_string(),
        };
        match get_service().and_then(|s| {
            s.pool_rpc_async(req.request_id, req.profile_id, req.service, req.method, body_str)
                .map_err(|e| e.to_string())
        }) {
            Ok(()) => ok_json(true),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_pool_stream_start(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_pool_stream_start", err_json, || {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct PoolStreamPayload {
            stream_id: String,
            profile_id: String,
            service: String,
            method: String,
            #[serde(default)]
            body: Option<Box<serde_json::value::RawValue>>,
        }
        let raw = read_c_str(payload_json);
        let req: PoolStreamPayload = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid pool stream payload: {e}")),
        };
        let body_str = match req.body {
            Some(raw) if raw.get().trim() != "null" => Box::<str>::from(raw).into_string(),
            _ => "{}".to_string(),
        };
        match get_service().and_then(|s| {
            s.pool_start_stream(req.stream_id, req.profile_id, req.service, req.method, body_str)
                .map_err(|e| e.to_string())
        }) {
            Ok(()) => ok_json(true),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_voice_status() -> *mut c_char {
    ffi_boundary("agy_core_voice_status", err_json, || match get_service() {
        Ok(s) => ok_json(s.voice_status()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_voice_start(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_voice_start", err_json, || {
        #[derive(Deserialize, Default)]
        #[serde(rename_all = "camelCase")]
        struct StartVoicePayload {
            #[serde(default)]
            target_key: String,
        }
        let raw = read_c_str(payload_json);
        let payload: StartVoicePayload = if raw.trim().is_empty() {
            StartVoicePayload::default()
        } else {
            match serde_json::from_str(&raw) {
                Ok(v) => v,
                Err(e) => return err_json(format!("invalid voice start payload: {e}")),
            }
        };
        match get_service().and_then(|s| {
            s.voice_start_recording(payload.target_key)
                .map_err(|e| e.to_string())
        }) {
            Ok(state) => ok_json(state),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_voice_stop() -> *mut c_char {
    ffi_boundary("agy_core_voice_stop", err_json, || {
        match get_service().and_then(|s| s.voice_stop_and_transcribe().map_err(|e| e.to_string())) {
            Ok(state) => ok_json(state),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_voice_cancel() -> *mut c_char {
    ffi_boundary("agy_core_voice_cancel", err_json, || match get_service() {
        Ok(s) => ok_json(s.voice_cancel()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_voice_install_local(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_voice_install_local", err_json, || {
        #[derive(Deserialize, Default)]
        #[serde(rename_all = "camelCase")]
        struct InstallPayload {
            #[serde(default)]
            model_id: Option<String>,
        }
        let raw = read_c_str(payload_json);
        let payload: InstallPayload = if raw.trim().is_empty() {
            InstallPayload::default()
        } else {
            match serde_json::from_str(&raw) {
                Ok(v) => v,
                Err(e) => return err_json(format!("invalid voice install payload: {e}")),
            }
        };
        match get_service()
            .and_then(|s| s.voice_install_local(payload.model_id).map_err(|e| e.to_string()))
        {
            Ok(state) => ok_json(state),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_voice_delete_model(model_id: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_voice_delete_model", err_json, || {
        let id = read_c_str(model_id);
        match get_service().and_then(|s| s.voice_delete_model(&id).map_err(|e| e.to_string())) {
            Ok(deleted) => ok_json(deleted),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_voice_mode_status() -> *mut c_char {
    ffi_boundary("agy_core_voice_mode_status", err_json, || match get_service() {
        Ok(s) => ok_json(s.voice_mode_status()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_voice_mode_start(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_voice_mode_start", err_json, || {
        let raw = read_c_str(payload_json);
        let req: voice::VoiceModeStartRequest = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid voice mode start payload: {e}")),
        };
        match get_service().and_then(|s| s.voice_mode_start(req).map_err(|e| e.to_string())) {
            Ok(state) => ok_json(state),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_voice_mode_stop() -> *mut c_char {
    ffi_boundary("agy_core_voice_mode_stop", err_json, || match get_service() {
        Ok(s) => ok_json(s.voice_mode_stop()),
        Err(e) => err_json(e),
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_voice_mode_set_muted(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_voice_mode_set_muted", err_json, || {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct MutePayload {
            muted: bool,
        }
        let raw = read_c_str(payload_json);
        let payload: MutePayload = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid voice mode mute payload: {e}")),
        };
        match get_service() {
            Ok(s) => ok_json(s.voice_mode_set_muted(payload.muted)),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_voice_mode_set_speed(payload_json: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_voice_mode_set_speed", err_json, || {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct SpeedPayload {
            speed: f64,
        }
        let raw = read_c_str(payload_json);
        let payload: SpeedPayload = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return err_json(format!("invalid voice mode speed payload: {e}")),
        };
        match get_service()
            .and_then(|s| s.voice_mode_set_speed(payload.speed).map_err(|e| e.to_string()))
        {
            Ok(state) => ok_json(state),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_play_notification_sound(
    kind: *const c_char,
    volume: f64,
) -> *mut c_char {
    ffi_boundary("agy_core_play_notification_sound", err_json, || {
        let k = read_c_str(kind);
        match get_service() {
            Ok(s) => ok_json(s.play_notification_sound(k.trim(), volume)),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn agy_core_remove_profile_dir(profile_id: *const c_char) -> *mut c_char {
    ffi_boundary("agy_core_remove_profile_dir", err_json, || {
        let id = read_c_str(profile_id);
        if let Err(e) = get_service() {
            return err_json(e);
        }
        let data_dir = current_data_dir();
        match crate::config::remove_profile_dir(data_dir.as_deref(), &id) {
            Ok(removed) => ok_json(removed),
            Err(e) => err_json(e),
        }
    })
}

#[no_mangle]
pub extern "C" fn agy_core_shutdown() -> *mut c_char {
    ffi_boundary("agy_core_shutdown", err_json, || {
        if let Some(s) = existing_service() {
            s.shutdown();
        }
        ok_json(true)
    })
}

#[cfg(test)]
pub(crate) mod test_alloc {
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::Cell;

    thread_local! {
        static LIVE_BYTES: Cell<isize> = const { Cell::new(0) };
        static ALLOC_BYTES: Cell<usize> = const { Cell::new(0) };
    }

    struct CountingAlloc;

    unsafe impl GlobalAlloc for CountingAlloc {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            let ptr = System.alloc(layout);
            if !ptr.is_null() {
                let _ = LIVE_BYTES.try_with(|c| c.set(c.get().wrapping_add(layout.size() as isize)));
                let _ = ALLOC_BYTES.try_with(|c| c.set(c.get().wrapping_add(layout.size())));
            }
            ptr
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            let _ = LIVE_BYTES.try_with(|c| c.set(c.get().wrapping_sub(layout.size() as isize)));
            System.dealloc(ptr, layout);
        }

        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
            let new_ptr = System.realloc(ptr, layout, new_size);
            if !new_ptr.is_null() {
                let delta = new_size as isize - layout.size() as isize;
                let _ = LIVE_BYTES.try_with(|c| c.set(c.get().wrapping_add(delta)));
                let charged = if new_ptr != ptr {
                    new_size
                } else {
                    new_size.saturating_sub(layout.size())
                };
                let _ = ALLOC_BYTES.try_with(|c| c.set(c.get().wrapping_add(charged)));
            }
            new_ptr
        }
    }

    #[global_allocator]
    static GLOBAL: CountingAlloc = CountingAlloc;

    pub(crate) fn live_bytes() -> isize {
        LIVE_BYTES.with(Cell::get)
    }

    pub(crate) fn total_alloc_bytes() -> usize {
        ALLOC_BYTES.with(Cell::get)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    #[test]
    fn to_c_string_does_not_copy_twice() {
        let mut payload = String::from(r#"{"ok":true,"data":""#);
        payload.push_str(&"x".repeat(4000));
        payload.push_str(r#""}"#);
        let expected = payload.clone();
        // Reserve exact room for the trailing NUL so CString::new reuses the buffer in place.
        let mut s = String::with_capacity(payload.len() + 1);
        s.push_str(&payload);
        assert_eq!(s.capacity(), s.len() + 1);
        let orig_ptr = s.as_ptr() as usize;
        let alloc_before = crate::test_alloc::total_alloc_bytes();
        let before = crate::test_alloc::live_bytes();
        let ptr = to_c_string(s);
        let after = crate::test_alloc::live_bytes();
        let alloc_after = crate::test_alloc::total_alloc_bytes();
        let ptr_addr = ptr as usize;
        let roundtrip = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        assert_eq!(roundtrip, expected);
        // CString::new(String) reuses the buffer without allocating a replacement copy.
        assert_eq!(
            ptr_addr, orig_ptr,
            "to_c_string reallocated/copied instead of reusing the String buffer"
        );
        assert_eq!(
            alloc_after, alloc_before,
            "to_c_string allocated {} bytes for {}-byte string",
            alloc_after.wrapping_sub(alloc_before),
            expected.len()
        );
        assert_eq!(
            after - before,
            0,
            "to_c_string grew live heap by {} bytes",
            after - before
        );

        let ptr = to_c_string("hello\0world".to_string());
        let resp = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let val: Value = serde_json::from_str(&resp)
            .unwrap_or_else(|e| panic!("expected err_json for interior NUL, got {resp:?}: {e}"));
        assert_eq!(val["ok"], false, "expected ok=false for interior NUL, got {resp}");
        assert!(
            val["error"].as_str().is_some_and(|e| !e.is_empty()),
            "expected non-empty error for interior NUL, got {resp}"
        );
    }

    #[test]
    fn ffi_boundary_returns_json_on_panic() {
        let ptr = ffi_boundary("agy_core_test", err_json, || panic!("test panic"));
        let response = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        assert_eq!(
            serde_json::from_str::<Value>(&response).unwrap(),
            json!({"ok": false, "error": "internal error in agy_core_test"})
        );
    }

    #[test]
    fn ffi_cancel_rpc_returns_false_for_an_unknown_request() {
        let request = CString::new("unknown").unwrap();
        let ptr = unsafe { agy_core_cancel_rpc(request.as_ptr()) };
        let response = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        assert_eq!(
            serde_json::from_str::<Value>(&response).unwrap(),
            json!({"ok": true, "data": false})
        );
    }

    #[test]
    fn ffi_async_stop_returns_stopped_status() {
        let _guard = TestServiceGuard;
        let ptr = agy_core_stop_server_async();
        let response = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        assert_eq!(
            serde_json::from_str::<Value>(&response).unwrap(),
            json!({"ok": true, "data": crate::server::ServerStatus::default()})
        );
    }

    #[test]
    fn ffi_voice_status_cancel_stop_and_delete_validation() {
        let _guard = TestServiceGuard;
        crate::voice::TEST_STATUS_PROBE.set(Some(|_, _| {
            (
                None,
                vec![crate::voice::audio::VoiceInputDevice {
                    id: "test-mic".to_owned(),
                    name: "Test microphone".to_owned(),
                    is_default: true,
                }],
            )
        }));
        let ptr = agy_core_voice_status();
        let status_json = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let status_val: Value = serde_json::from_str(&status_json).unwrap();
        assert_eq!(status_val["ok"], true);
        assert_eq!(status_val["data"]["state"]["phase"], "idle");
        assert_eq!(status_val["data"]["devices"][0]["id"], "test-mic");
        assert!(status_val["data"]["models"].is_array());

        let ptr = agy_core_voice_cancel();
        let cancel_json = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let cancel_val: Value = serde_json::from_str(&cancel_json).unwrap();
        assert_eq!(cancel_val["ok"], true);
        assert_eq!(cancel_val["data"]["phase"], "idle");

        let ptr = agy_core_voice_stop();
        let stop_json = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let stop_val: Value = serde_json::from_str(&stop_json).unwrap();
        assert_eq!(stop_val["ok"], true);
        assert_eq!(stop_val["data"]["phase"], "idle");

        let bad_model = CString::new("../bad").unwrap();
        let ptr = unsafe { agy_core_voice_delete_model(bad_model.as_ptr()) };
        let del_json = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let del_val: Value = serde_json::from_str(&del_json).unwrap();
        assert_eq!(del_val["ok"], false);
        crate::voice::TEST_STATUS_PROBE.set(None);
    }

    #[test]
    fn ffi_remove_profile_dir_validates_and_removes() {
        let _guard = TestServiceGuard;
        let bad_id = CString::new("../x").unwrap();
        let ptr = unsafe { agy_core_remove_profile_dir(bad_id.as_ptr()) };
        let resp = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let val: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(val["ok"], false);

        let data_dir = current_data_dir().expect("test service data dir");
        let profile_dir = crate::config::profile_gemini_dir(Some(&data_dir), "acc_ffi");
        std::fs::create_dir_all(profile_dir.join("home")).unwrap();

        let ok_id = CString::new("acc_ffi").unwrap();
        let ptr = unsafe { agy_core_remove_profile_dir(ok_id.as_ptr()) };
        let resp = unsafe { read_c_str(ptr) };
        unsafe { agy_core_free_string(ptr) };
        let val: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(val, json!({"ok": true, "data": true}));
        assert!(!profile_dir.exists());
    }

    #[test]
    fn ffi_set_event_wakeup_registers_before_init_and_none_skips_service_init() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        static WAKEUPS: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wakeup() {
            WAKEUPS.fetch_add(1, Ordering::Relaxed);
        }

        std::thread::spawn(|| {
            assert!(existing_service().is_none());
            agy_core_set_event_wakeup(None);
            assert!(existing_service().is_none());

            agy_core_set_event_wakeup(Some(wakeup));
            assert!(existing_service().is_some());

            let ptr = agy_core_stop_server_async();
            unsafe { agy_core_free_string(ptr) };
            assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);

            agy_core_set_event_wakeup(None);
            let ptr = agy_core_poll_events();
            unsafe { agy_core_free_string(ptr) };
            let ptr = agy_core_stop_server_async();
            unsafe { agy_core_free_string(ptr) };
            assert_eq!(WAKEUPS.load(Ordering::Relaxed), 1);
        })
        .join()
        .unwrap();
    }
}
