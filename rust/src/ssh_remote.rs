use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::{Child, Command};
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::connect::ConnectClient;
use crate::diag_log::{log_line, redact_line};
use crate::error::{CoreError, CoreResult};
use crate::lock_or_recover;

pub const REMOTING_SERVICE: &str = "exa.remoting.RemotingService";
const DEFAULT_UPDATER_RELEASES_URL: &str =
    "https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/releases";
const PUBLIC_ARTIFACT_BASE_URL: &str = "https://storage.googleapis.com/antigravity-public";
const REMOTE_INSTALL_ROOT: &str = ".antigravity-hub-server";
const REMOTE_LS_WORKSPACE_ID: &str = "agy-hub-ssh";
/// Matches `discoveryFileNameFor("agy-hub-ssh")` = `ls_${sha256("agy-hub-ssh")[0..16]}.json`.
const REMOTE_DISCOVERY_FILENAME: &str = "ls_14b5b8b4e06bc747.json";
const DEFAULT_FALLBACK_VERSION: &str = "2.43.0";
const SSH_BOOTSTRAP_TIMEOUT: Duration = Duration::from_secs(240);
const RELEASES_LOOKUP_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SshRemoteDescriptor {
    pub remote_multi_hop: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub name: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub description: String,
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(skip_serializing_if = "String::is_empty", default)]
    pub identity_file: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedSshTarget {
    pub normalized_hop: String,
    pub destination: String,
    pub port: Option<u16>,
    pub display_name: String,
    pub remote_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct RemoteDiscovery {
    pid: u32,
    https_port: u16,
    http_port: u16,
    csrf_token: String,
    ls_version: String,
}

#[derive(Debug, Clone)]
struct LinuxArtifacts {
    version: String,
    url_x64: String,
    url_arm64: String,
}

struct ConnectedSshSession {
    descriptor: SshRemoteDescriptor,
    client: ConnectClient,
    bridge_task: JoinHandle<()>,
    ssh_task: JoinHandle<()>,
    ssh_pid: Option<u32>,
    shutdown_tx: Option<tokio::sync::oneshot::Sender<()>>,
}

impl ConnectedSshSession {
    fn terminate(mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        self.bridge_task.abort();
        self.ssh_task.abort();
        if let Some(pid) = self.ssh_pid {
            kill_pid_best_effort(pid);
        }
    }
}

#[derive(Default)]
pub struct SshRemoteManager {
    sessions: Arc<Mutex<HashMap<String, ConnectedSshSession>>>,
    saved: Mutex<HashMap<String, SshRemoteDescriptor>>,
    storage_path: Mutex<Option<PathBuf>>,
}

impl SshRemoteManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn configure_storage(&self, data_dir: Option<&std::path::Path>) {
        let next_path = data_dir.map(|d| d.join("ssh_remotes.json"));
        *lock_or_recover(&self.storage_path) = next_path.clone();
        let Some(path) = next_path else {
            return;
        };
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return;
        };
        let Ok(list) = serde_json::from_str::<Vec<SshRemoteDescriptor>>(&raw) else {
            log_line(
                "WARN",
                "SSH_REMOTE",
                &format!("ignoring malformed {}", path.display()),
            );
            return;
        };
        let mut guard = lock_or_recover(&self.saved);
        for desc in list {
            if !desc.remote_multi_hop.trim().is_empty() {
                guard.insert(desc.remote_multi_hop.clone(), desc);
            }
        }
    }

    fn persist_saved_best_effort(&self) {
        let Some(path) = lock_or_recover(&self.storage_path).clone() else {
            return;
        };
        let items: Vec<SshRemoteDescriptor> = lock_or_recover(&self.saved)
            .values()
            .cloned()
            .collect();
        let Ok(json) = serde_json::to_string_pretty(&items) else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension(format!("json.tmp.{}", Uuid::new_v4().simple()));
        if std::fs::write(&tmp, json.as_bytes()).is_ok()
            && std::fs::rename(&tmp, &path).is_err()
        {
            let _ = std::fs::copy(&tmp, &path);
            let _ = std::fs::remove_file(&tmp);
        }
    }

    pub fn client_for(&self, remote_id: &str) -> Option<ConnectClient> {
        lock_or_recover(&self.sessions)
            .get(remote_id)
            .map(|s| s.client.clone())
    }

    pub fn has_remote(&self, remote_id: &str) -> bool {
        lock_or_recover(&self.sessions).contains_key(remote_id)
    }

    pub fn list_connected_json(&self) -> Value {
        let guard = lock_or_recover(&self.sessions);
        let mut map = serde_json::Map::new();
        for (id, sess) in guard.iter() {
            if let Ok(val) = serde_json::to_value(&sess.descriptor) {
                map.insert(id.clone(), val);
            }
        }
        json!({ "remotes": map })
    }

    pub fn list_saved_json(&self) -> Value {
        let guard = lock_or_recover(&self.saved);
        let list: Vec<Value> = guard
            .values()
            .filter_map(|d| serde_json::to_value(d).ok())
            .collect();
        json!({ "remotes": list })
    }

    pub fn save_remote_from_body(&self, body: &Value) {
        let Some(desc_val) = body.get("descriptor") else {
            return;
        };
        if let Ok(mut desc) = serde_json::from_value::<SshRemoteDescriptor>(desc_val.clone()) {
            let trimmed_hop = desc.remote_multi_hop.trim().to_string();
            if !trimmed_hop.is_empty() {
                let clear_identity = body
                    .get("clearIdentityFile")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                desc.remote_multi_hop = trimmed_hop.clone();
                desc.identity_file = desc.identity_file.trim().to_string();
                {
                    let mut saved = lock_or_recover(&self.saved);
                    if desc.identity_file.is_empty() && !clear_identity {
                        if let Some(prev) = saved.get(&trimmed_hop) {
                            let prev_key = prev.identity_file.trim();
                            if !prev_key.is_empty() {
                                desc.identity_file = prev_key.to_string();
                            }
                        }
                    }
                    saved.insert(trimmed_hop, desc);
                }
                self.persist_saved_best_effort();
            }
        }
    }

    pub fn disconnect(&self, remote_id: &str) -> bool {
        let removed = lock_or_recover(&self.sessions).remove(remote_id);
        if let Some(sess) = removed {
            log_line(
                "INFO",
                "SSH_REMOTE",
                &format!(
                    "disconnecting remoteId={remote_id} hop={}",
                    sess.descriptor.remote_multi_hop
                ),
            );
            sess.terminate();
            true
        } else {
            false
        }
    }

    pub fn disconnect_all(&self) {
        let drained: Vec<(String, ConnectedSshSession)> =
            lock_or_recover(&self.sessions).drain().collect();
        for (id, sess) in drained {
            log_line("INFO", "SSH_REMOTE", &format!("shutdown remoteId={id}"));
            sess.terminate();
        }
    }

    pub fn resolve_effective_identity_file(
        &self,
        normalized_hop: &str,
        raw_identity_file: Option<&str>,
        clear_identity_file: bool,
    ) -> Option<String> {
        if let Some(explicit) = raw_identity_file.map(str::trim).filter(|s| !s.is_empty()) {
            return Some(explicit.to_owned());
        }
        if clear_identity_file {
            return None;
        }
        lock_or_recover(&self.saved)
            .get(normalized_hop)
            .map(|d| d.identity_file.trim().to_string())
            .filter(|s| !s.is_empty())
    }

    pub async fn connect_remote(
        &self,
        raw_multi_hop: &str,
        raw_identity_file: Option<&str>,
        clear_identity_file: bool,
    ) -> CoreResult<String> {
        let target = parse_ssh_target(raw_multi_hop)?;

        if self.has_remote(&target.remote_id) {
            return Ok(target.remote_id);
        }

        let effective_identity_raw = self.resolve_effective_identity_file(
            &target.normalized_hop,
            raw_identity_file,
            clear_identity_file,
        );
        let identity_path = validate_ssh_identity_file(effective_identity_raw.as_deref())?;

        let socks_port = allocate_loopback_port().await?;
        let artifacts = resolve_linux_artifacts().await;
        let marker = format!(
            "{}{}",
            Uuid::new_v4().simple(),
            Uuid::new_v4().simple()
        );
        let csrf_token = Uuid::new_v4().to_string();
        let script = build_bootstrap_script(&marker, &csrf_token, &artifacts);

        let ssh_bin = resolve_ssh_binary();
        let mut cmd = Command::new(&ssh_bin);
        apply_no_window(&mut cmd);
        cmd.arg("-T")
            .arg("-D")
            .arg(format!("127.0.0.1:{socks_port}"))
            .arg("-o")
            .arg("ExitOnForwardFailure=yes")
            .arg("-o")
            .arg("BatchMode=yes")
            .arg("-o")
            .arg("ConnectTimeout=15")
            .arg("-o")
            .arg("ServerAliveInterval=15")
            .arg("-o")
            .arg("ServerAliveCountMax=3");
        if let Some(ref key_path) = identity_path {
            cmd.arg("-i")
                .arg(key_path)
                .arg("-o")
                .arg("IdentitiesOnly=yes");
        }
        if let Some(port) = target.port {
            cmd.arg("-p").arg(port.to_string());
        }
        cmd.arg("--")
            .arg(&target.destination)
            .arg("sh")
            .arg("-s")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        log_line(
            "INFO",
            "SSH_REMOTE",
            &format!(
                "spawning ssh tunnel dest={} port={:?} key_set={} socks=127.0.0.1:{socks_port}",
                target.destination,
                target.port,
                identity_path.is_some()
            ),
        );

        let mut child = cmd.spawn().map_err(|e| {
            CoreError::Transport(format!(
                "Failed to launch ssh ({}): {e}",
                ssh_bin.display()
            ))
        })?;
        let ssh_pid = child.id();

        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| CoreError::Transport("ssh stdin unavailable".to_string()))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| CoreError::Transport("ssh stdout unavailable".to_string()))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| CoreError::Transport("ssh stderr unavailable".to_string()))?;

        // Write bootstrap script to remote `sh -s` and keep stdin open so the session stays alive.
        if let Err(err) = stdin.write_all(script.as_bytes()).await {
            let _ = child.kill().await;
            return Err(CoreError::Transport(format!(
                "Failed to send SSH bootstrap script: {err}"
            )));
        }
        let _ = stdin.flush().await;

        let stderr_buf = Arc::new(Mutex::new(String::new()));
        let stderr_capture = Arc::clone(&stderr_buf);
        let stderr_task = tokio::spawn(async move {
            let mut reader = BufReader::new(stderr);
            let mut line = String::new();
            while let Ok(n) = reader.read_line(&mut line).await {
                if n == 0 {
                    break;
                }
                let cleaned = redact_line(line.trim());
                if !cleaned.is_empty() {
                    let mut guard = lock_or_recover(&stderr_capture);
                    if guard.len() < 4096 {
                        if !guard.is_empty() {
                            guard.push('\n');
                        }
                        guard.push_str(&cleaned);
                    }
                }
                line.clear();
            }
        });

        let mut stdout_reader = BufReader::new(stdout);
        let discovery = match tokio::time::timeout(
            SSH_BOOTSTRAP_TIMEOUT,
            read_until_ready(&mut stdout_reader, &marker, &mut child, &stderr_buf),
        )
        .await
        {
            Ok(Ok(disc)) => disc,
            Ok(Err(err)) => {
                stderr_task.abort();
                let _ = child.kill().await;
                return Err(err);
            }
            Err(_) => {
                stderr_task.abort();
                let _ = child.kill().await;
                let stderr_text = lock_or_recover(&stderr_buf).trim().to_string();
                let detail = if stderr_text.is_empty() {
                    "Timed out waiting for remote language_server over SSH.".to_string()
                } else {
                    format!("Timed out waiting for remote language_server over SSH: {stderr_text}")
                };
                return Err(CoreError::Transport(detail));
            }
        };

        let (remote_port, use_https) = if discovery.https_port > 0 {
            (discovery.https_port, true)
        } else {
            (discovery.http_port, false)
        };

        let (bridge_port, bridge_task) = spawn_socks5_bridge(socks_port, remote_port).await?;
        let client = ConnectClient::new_with_scheme(bridge_port, use_https, discovery.csrf_token)?;

        log_line(
            "INFO",
            "SSH_REMOTE",
            &format!(
                "connected remoteId={} host={} remote_port={} https={} ls_version={} pid={} bridge=127.0.0.1:{}",
                target.remote_id,
                target.destination,
                remote_port,
                use_https,
                discovery.ls_version,
                discovery.pid,
                bridge_port
            ),
        );

        let (shutdown_tx, mut shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let sessions_for_watch = Arc::clone(&self.sessions);
        let remote_id_for_watch = target.remote_id.clone();
        let ssh_task = tokio::spawn(async move {
            // Keep stdin alive until shutdown or remote exit, and drain stdout heartbeats.
            let _stdin_guard = stdin;
            let mut line = String::new();
            loop {
                tokio::select! {
                    _ = &mut shutdown_rx => {
                        let _ = child.kill().await;
                        let _ = child.wait().await;
                        break;
                    }
                    res = stdout_reader.read_line(&mut line) => {
                        match res {
                            Ok(0) | Err(_) => {
                                let _ = child.wait().await;
                                break;
                            }
                            Ok(_) => {
                                line.clear();
                            }
                        }
                    }
                }
            }
            stderr_task.abort();
            let removed = lock_or_recover(&sessions_for_watch).remove(&remote_id_for_watch);
            if let Some(sess) = removed {
                sess.bridge_task.abort();
                log_line(
                    "INFO",
                    "SSH_REMOTE",
                    &format!("ssh tunnel closed remoteId={remote_id_for_watch}"),
                );
            }
        });

        let descriptor = SshRemoteDescriptor {
            remote_multi_hop: target.normalized_hop,
            name: target.display_name,
            description: format!("SSH · LS {}", discovery.ls_version),
            kind: "ssh".to_string(),
            identity_file: identity_path
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default(),
        };

        let session = ConnectedSshSession {
            descriptor,
            client,
            bridge_task,
            ssh_task,
            ssh_pid,
            shutdown_tx: Some(shutdown_tx),
        };
        let old = lock_or_recover(&self.sessions).insert(target.remote_id.clone(), session);
        if let Some(prev) = old {
            prev.terminate();
        }
        Ok(target.remote_id)
    }
}

/// Parses `remote/<encoded_remote_id>/<inner_service>` routed by `ServerSession.resolveServiceForRpc`.
pub fn parse_remote_service_route(service: &str) -> Option<(String, String)> {
    let rest = service.strip_prefix("remote/")?;
    let (encoded_id, inner_service) = rest.split_once('/')?;
    if encoded_id.is_empty() || inner_service.is_empty() {
        return None;
    }
    let remote_id = percent_decode(encoded_id);
    Some((remote_id, inner_service.to_string()))
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

/// Validates an optional path to an SSH private key (`-i`) file, rejecting
/// control characters, flag-like leading `-`, and missing or non-file paths.
pub fn validate_ssh_identity_file(raw: Option<&str>) -> CoreResult<Option<PathBuf>> {
    let Some(raw) = raw else {
        return Ok(None);
    };
    if raw.bytes().any(|b| b <= 0x1f || b == 0x7f) {
        return Err(CoreError::InvalidInput(
            "Invalid SSH key path: control characters are not allowed.".to_string(),
        ));
    }
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.starts_with('-') {
        return Err(CoreError::InvalidInput(
            "Invalid SSH key path: path cannot start with '-'.".to_string(),
        ));
    }
    let expanded = if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        let home = std::env::var_os("USERPROFILE")
            .or_else(|| std::env::var_os("HOME"))
            .map(PathBuf::from);
        match home {
            Some(base) => base.join(rest),
            None => PathBuf::from(trimmed),
        }
    } else {
        PathBuf::from(trimmed)
    };
    let meta = std::fs::metadata(&expanded).map_err(|_| {
        CoreError::InvalidInput(format!(
            "SSH key file not found: {}",
            expanded.display()
        ))
    })?;
    if !meta.is_file() {
        return Err(CoreError::InvalidInput(format!(
            "SSH key path is not a file: {}",
            expanded.display()
        )));
    }
    Ok(Some(expanded))
}

pub fn parse_ssh_target(raw: &str) -> CoreResult<ParsedSshTarget> {
    if raw.bytes().any(|b| b <= 0x1f || b == 0x7f) {
        return Err(CoreError::InvalidInput(
            "Invalid SSH host: control characters are not allowed.".to_string(),
        ));
    }
    let mut trimmed = raw.trim();
    if let Some(rest) = trimmed
        .strip_prefix("ssh://")
        .or_else(|| trimmed.strip_prefix("SSH://"))
    {
        trimmed = rest.trim();
    }
    if trimmed.is_empty() || trimmed.starts_with('-') || trimmed.contains('/') {
        return Err(CoreError::InvalidInput(
            "Invalid SSH host. Use an alias from ~/.ssh/config or user@host[:port].".to_string(),
        ));
    }

    let (user_prefix, host_and_port) = match trimmed.split_once('@') {
        Some((user, rest)) => {
            if user.is_empty()
                || user.starts_with('-')
                || !user
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
            {
                return Err(CoreError::InvalidInput(
                    "Invalid SSH username.".to_string(),
                ));
            }
            (Some(user), rest)
        }
        None => (None, trimmed),
    };

    if host_and_port.is_empty() || host_and_port.starts_with('-') {
        return Err(CoreError::InvalidInput(
            "Invalid SSH hostname.".to_string(),
        ));
    }

    let (host, port) = if let Some(bracketed) = host_and_port.strip_prefix('[') {
        let (addr, after) = bracketed.split_once(']').ok_or_else(|| {
            CoreError::InvalidInput("Invalid bracketed IPv6 SSH host.".to_string())
        })?;
        if addr.is_empty()
            || !addr
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || b == b':' || b == b'.')
        {
            return Err(CoreError::InvalidInput(
                "Invalid IPv6 SSH host.".to_string(),
            ));
        }
        let port = if after.is_empty() {
            None
        } else if let Some(port_str) = after.strip_prefix(':') {
            let p = port_str
                .parse::<u16>()
                .ok()
                .filter(|&p| p > 0)
                .ok_or_else(|| CoreError::InvalidInput("Invalid SSH port.".to_string()))?;
            Some(p)
        } else {
            return Err(CoreError::InvalidInput(
                "Invalid SSH host format.".to_string(),
            ));
        };
        (addr, port)
    } else if let Some((h, port_str)) = host_and_port.rsplit_once(':') {
        let p = port_str
            .parse::<u16>()
            .ok()
            .filter(|&p| p > 0)
            .ok_or_else(|| CoreError::InvalidInput("Invalid SSH port.".to_string()))?;
        (h, Some(p))
    } else {
        (host_and_port, None)
    };

    if host.is_empty()
        || host.starts_with('-')
        || !host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b':'))
    {
        return Err(CoreError::InvalidInput(
            "Invalid SSH hostname.".to_string(),
        ));
    }

    let destination = match user_prefix {
        Some(user) => format!("{user}@{host}"),
        None => host.to_string(),
    };
    let normalized_hop = format!("ssh://{trimmed}");
    let remote_id = format!("ssh_{:016x}", fnv1a_64(normalized_hop.as_bytes()));

    Ok(ParsedSshTarget {
        normalized_hop,
        destination,
        port,
        display_name: trimmed.to_string(),
        remote_id,
    })
}

async fn allocate_loopback_port() -> CoreResult<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|e| CoreError::Transport(format!("bind loopback port: {e}")))?;
    let port = listener
        .local_addr()
        .map_err(|e| CoreError::Transport(format!("local_addr: {e}")))?
        .port();
    drop(listener);
    Ok(port)
}

async fn resolve_linux_artifacts() -> LinuxArtifacts {
    let fallback = LinuxArtifacts {
        version: DEFAULT_FALLBACK_VERSION.to_string(),
        url_x64: String::new(),
        url_arm64: String::new(),
    };
    let Ok(http) = reqwest::Client::builder()
        .timeout(RELEASES_LOOKUP_TIMEOUT)
        .build()
    else {
        return fallback;
    };
    let Ok(resp) = http.get(DEFAULT_UPDATER_RELEASES_URL).send().await else {
        return fallback;
    };
    if !resp.status().is_success() {
        return fallback;
    }
    let Ok(releases) = resp.json::<Value>().await else {
        return fallback;
    };
    let Some(arr) = releases.as_array() else {
        return fallback;
    };
    for item in arr {
        let version = item
            .get("version")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or_default();
        let exec_id = item
            .get("execution_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or_default();
        if is_safe_version_token(version) && is_safe_version_token(exec_id) {
            let dir = format!("{PUBLIC_ARTIFACT_BASE_URL}/antigravity-hub/{version}-{exec_id}");
            return LinuxArtifacts {
                version: version.to_string(),
                url_x64: format!("{dir}/unsigned/language_server-linux-x64"),
                url_arm64: format!("{dir}/unsigned/language_server-linux-arm64"),
            };
        }
    }
    fallback
}

fn is_safe_version_token(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= 128
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
}

fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn build_bootstrap_script(marker: &str, csrf_token: &str, artifacts: &LinuxArtifacts) -> String {
    format!(
        r#"#!/bin/sh
set +aCefmvx
agy_main() {{
  agy_marker={marker}
  agy_version={version}
  agy_url_x64={url_x64}
  agy_url_arm64={url_arm64}
  agy_tok={csrf}
  agy_root="$HOME/{root}"
  agy_daemon="$HOME/.gemini/antigravity/daemon"
  agy_disc="$agy_daemon/{disc}"
  agy_datadir="$agy_root/data"
  agy_log="$agy_datadir/ls-$agy_version.log"

  printf '\n'
  umask 077

  agy_emit() {{
    agy_p=$(printf '%s' "$2" | tr '\r\n' '  ')
    printf '%s %s %s\n' "$agy_marker" "$1" "$agy_p"
  }}
  agy_fail() {{
    agy_emit ERROR "$1"
    exit 1
  }}

  agy_os=$(uname -s 2>/dev/null)
  [ "$agy_os" = Linux ] || agy_fail "Unsupported remote OS: $agy_os (Linux required)"
  case "$(uname -m 2>/dev/null)" in
    x86_64|amd64) agy_arch=x64; agy_url="$agy_url_x64" ;;
    aarch64|arm64) agy_arch=arm64; agy_url="$agy_url_arm64" ;;
    *) agy_fail "Unsupported remote architecture: $(uname -m 2>/dev/null)" ;;
  esac

  agy_read_live_disc() {{
    [ -r "$agy_disc" ] || return 1
    agy_json=$(tr -d '\r\n' <"$agy_disc" 2>/dev/null)
    [ -n "$agy_json" ] || return 1
    agy_pid=$(printf '%s' "$agy_json" | sed -n 's/.*"pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')
    [ -n "$agy_pid" ] || return 1
    kill -0 "$agy_pid" 2>/dev/null || return 1
    if [ -r "/proc/$agy_pid/cmdline" ]; then
      grep -qa language_server "/proc/$agy_pid/cmdline" 2>/dev/null || return 1
    fi
    agy_live_ver=$(printf '%s' "$agy_json" | sed -n 's/.*"lsVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    return 0
  }}

  agy_old_pid=
  agy_old_json=
  if agy_read_live_disc; then
    if [ -z "$agy_url" ] || [ -z "$agy_live_ver" ] || [ "$agy_live_ver" = "$agy_version" ]; then
      agy_emit READY "$agy_json"
      while kill -0 "$agy_pid" 2>/dev/null; do
        sleep 5
        printf '\n' 2>/dev/null || exit 0
      done
      exit 0
    fi
    agy_old_pid="$agy_pid"
    agy_old_json="$agy_json"
  fi

  mkdir -p "$agy_root/bin" "$agy_datadir" "$agy_daemon" 2>/dev/null ||
    agy_fail "Cannot create $agy_root on remote host"

  agy_bin="$agy_root/bin/$agy_version-$agy_arch/language_server"
  if [ ! -x "$agy_bin" ]; then
    agy_existing=
    for agy_cand in "$agy_root"/bin/*-"$agy_arch"/language_server; do
      if [ -x "$agy_cand" ]; then
        agy_existing="$agy_cand"
      fi
    done
    if [ -n "$agy_url" ]; then
      mkdir -p "$agy_root/bin/$agy_version-$agy_arch" 2>/dev/null ||
        agy_fail "Cannot create binary directory on remote host"
      agy_tmp="$agy_root/bin/$agy_version-$agy_arch/.partial.$$"
      agy_emit STATUS downloading
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --max-time 180 -o "$agy_tmp" "$agy_url" 2>/dev/null
        agy_dl_rc=$?
      elif command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O "$agy_tmp" "$agy_url" 2>/dev/null
        agy_dl_rc=$?
      else
        agy_dl_rc=127
      fi
      if [ "$agy_dl_rc" -eq 0 ] && [ -s "$agy_tmp" ]; then
        chmod 755 "$agy_tmp" 2>/dev/null && mv -f "$agy_tmp" "$agy_bin" 2>/dev/null ||
          agy_fail "Failed to install remote language_server binary"
      else
        rm -f "$agy_tmp" 2>/dev/null
        if [ -n "$agy_old_pid" ] && kill -0 "$agy_old_pid" 2>/dev/null; then
          agy_emit READY "$agy_old_json"
          while kill -0 "$agy_old_pid" 2>/dev/null; do
            sleep 5
            printf '\n' 2>/dev/null || exit 0
          done
          exit 0
        fi
        if [ -n "$agy_existing" ]; then
          agy_bin="$agy_existing"
        else
          agy_fail "Failed to download remote language_server (exit $agy_dl_rc)"
        fi
      fi
    elif [ -n "$agy_existing" ]; then
      agy_bin="$agy_existing"
    else
      agy_fail "Remote language_server binary not installed and release download URL unavailable"
    fi
  fi

  if [ -n "$agy_old_pid" ] && kill -0 "$agy_old_pid" 2>/dev/null; then
    kill "$agy_old_pid" 2>/dev/null || true
    agy_stop_wait=0
    while [ "$agy_stop_wait" -lt 10 ] && kill -0 "$agy_old_pid" 2>/dev/null; do
      sleep 1
      agy_stop_wait=$((agy_stop_wait + 1))
    done
  fi

  rm -f "$agy_disc" 2>/dev/null
  agy_emit STATUS starting
  if grep -qa ANTIGRAVITY_SERVER_CSRF_TOKEN "$agy_bin" 2>/dev/null; then
    AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 \
    ANTIGRAVITY_SERVER_CSRF_TOKEN="$agy_tok" \
    nohup "$agy_bin" \
      --standalone \
      --override_ide_name antigravity \
      --subclient_type hub \
      --override_ide_version "$agy_version" \
      --override_user_agent_name antigravity \
      --https_server_port 0 \
      --http_server_port 0 \
      --app_data_dir antigravity \
      --api_server_url https://generativelanguage.googleapis.com \
      --enable_sidecars \
      --persistent_mode \
      --workspace_id {wsid} \
      </dev/null >>"$agy_log" 2>&1 &
  else
    AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 \
    nohup "$agy_bin" \
      --standalone \
      --override_ide_name antigravity \
      --subclient_type hub \
      --override_ide_version "$agy_version" \
      --override_user_agent_name antigravity \
      --https_server_port 0 \
      --http_server_port 0 \
      --csrf_token "$agy_tok" \
      --app_data_dir antigravity \
      --api_server_url https://generativelanguage.googleapis.com \
      --enable_sidecars \
      --persistent_mode \
      --workspace_id {wsid} \
      </dev/null >>"$agy_log" 2>&1 &
  fi
  agy_started_pid=$!

  agy_waited=0
  while [ "$agy_waited" -lt 45 ]; do
    if agy_read_live_disc; then
      agy_emit READY "$agy_json"
      while kill -0 "$agy_pid" 2>/dev/null; do
        sleep 5
        printf '\n' 2>/dev/null || exit 0
      done
      exit 0
    fi
    if ! kill -0 "$agy_started_pid" 2>/dev/null; then
      agy_tail=$(tail -n 5 "$agy_log" 2>/dev/null | tr '\r\n' '  ')
      agy_fail "Remote language_server exited early: $agy_tail"
    fi
    sleep 1
    agy_waited=$((agy_waited + 1))
  done
  agy_fail "Timed out waiting for remote language_server discovery file"
}}
agy_main
"#,
        marker = sh_quote(marker),
        version = sh_quote(&artifacts.version),
        url_x64 = sh_quote(&artifacts.url_x64),
        url_arm64 = sh_quote(&artifacts.url_arm64),
        csrf = sh_quote(csrf_token),
        root = REMOTE_INSTALL_ROOT,
        disc = REMOTE_DISCOVERY_FILENAME,
        wsid = REMOTE_LS_WORKSPACE_ID,
    )
}

async fn read_until_ready(
    reader: &mut BufReader<tokio::process::ChildStdout>,
    marker: &str,
    child: &mut Child,
    stderr_buf: &Mutex<String>,
) -> CoreResult<RemoteDiscovery> {
    let prefix = format!("{marker} ");
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| CoreError::Transport(format!("SSH stdout read failed: {e}")))?;
        if n == 0 {
            let status = child.wait().await.ok();
            // Give stderr reader a brief moment to finish collecting the last line.
            tokio::time::sleep(Duration::from_millis(80)).await;
            let stderr_text = lock_or_recover(stderr_buf).trim().to_string();
            let msg = if !stderr_text.is_empty() {
                format!("SSH connection failed: {stderr_text}")
            } else if let Some(st) = status {
                format!("SSH process exited before remote server was ready ({st}).")
            } else {
                "SSH stream closed before remote server was ready.".to_string()
            };
            return Err(CoreError::Transport(msg));
        }

        let Some(at) = line.find(&prefix) else {
            continue;
        };
        let rest = line[at + prefix.len()..].trim_end_matches(['\r', '\n']);
        let (event, payload) = match rest.split_once(' ') {
            Some((ev, p)) => (ev, p.trim()),
            None => (rest, ""),
        };
        match event {
            "STATUS" => {
                log_line("INFO", "SSH_REMOTE", &format!("remote status: {payload}"));
            }
            "ERROR" => {
                let msg = if payload.is_empty() {
                    "Remote SSH bootstrap failed.".to_string()
                } else {
                    payload.to_string()
                };
                return Err(CoreError::Transport(msg));
            }
            "READY" => {
                return parse_ready_payload(payload);
            }
            _ => {}
        }
    }
}

fn parse_ready_payload(payload: &str) -> CoreResult<RemoteDiscovery> {
    let parsed: Value = serde_json::from_str(payload).map_err(|_| {
        CoreError::Transport("Remote server discovery payload is not valid JSON.".to_string())
    })?;
    let pid = parsed
        .get("pid")
        .and_then(Value::as_u64)
        .and_then(|v| u32::try_from(v).ok())
        .filter(|&v| v > 0)
        .ok_or_else(|| CoreError::Transport("Remote discovery missing valid pid.".to_string()))?;
    let https_port = parsed
        .get("httpsPort")
        .and_then(Value::as_u64)
        .and_then(|v| u16::try_from(v).ok())
        .unwrap_or(0);
    let http_port = parsed
        .get("httpPort")
        .and_then(Value::as_u64)
        .and_then(|v| u16::try_from(v).ok())
        .unwrap_or(0);
    if https_port == 0 && http_port == 0 {
        return Err(CoreError::Transport(
            "Remote discovery missing valid server port.".to_string(),
        ));
    }
    let csrf_token = parsed
        .get("csrfToken")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            CoreError::Transport("Remote discovery missing csrfToken.".to_string())
        })?
        .to_string();
    let ls_version = parsed
        .get("lsVersion")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("unknown")
        .to_string();
    Ok(RemoteDiscovery {
        pid,
        https_port,
        http_port,
        csrf_token,
        ls_version,
    })
}

async fn spawn_socks5_bridge(socks_port: u16, target_port: u16) -> CoreResult<(u16, JoinHandle<()>)> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .map_err(|e| CoreError::Transport(format!("bind SSH bridge listener: {e}")))?;
    let bridge_port = listener
        .local_addr()
        .map_err(|e| CoreError::Transport(format!("SSH bridge local_addr: {e}")))?
        .port();

    let handle = tokio::spawn(async move {
        loop {
            let Ok((local, _)) = listener.accept().await else {
                break;
            };
            tokio::spawn(async move {
                let _ = relay_via_socks5(local, socks_port, target_port).await;
            });
        }
    });
    Ok((bridge_port, handle))
}

async fn relay_via_socks5(
    mut local: TcpStream,
    socks_port: u16,
    target_port: u16,
) -> std::io::Result<()> {
    let mut socks = TcpStream::connect(("127.0.0.1", socks_port)).await?;
    let _ = local.set_nodelay(true);
    let _ = socks.set_nodelay(true);

    // SOCKS5 greeting: version 5, 1 method, no authentication (0x00).
    socks.write_all(&[0x05, 0x01, 0x00]).await?;
    let mut method_resp = [0u8; 2];
    socks.read_exact(&mut method_resp).await?;
    if method_resp != [0x05, 0x00] {
        return Err(std::io::Error::other("SOCKS5 auth negotiation failed"));
    }

    // SOCKS5 CONNECT to IPv4 127.0.0.1:<target_port>.
    let [hi, lo] = target_port.to_be_bytes();
    socks
        .write_all(&[0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, hi, lo])
        .await?;
    let mut reply = [0u8; 4];
    socks.read_exact(&mut reply).await?;
    if reply[0] != 0x05 || reply[1] != 0x00 {
        return Err(std::io::Error::other(format!(
            "SOCKS5 CONNECT failed with reply code {}",
            reply[1]
        )));
    }
    match reply[3] {
        0x01 => {
            let mut skip = [0u8; 6];
            socks.read_exact(&mut skip).await?;
        }
        0x03 => {
            let mut len = [0u8; 1];
            socks.read_exact(&mut len).await?;
            let mut skip = vec![0u8; usize::from(len[0]) + 2];
            socks.read_exact(&mut skip).await?;
        }
        0x04 => {
            let mut skip = [0u8; 18];
            socks.read_exact(&mut skip).await?;
        }
        _ => {
            return Err(std::io::Error::other("SOCKS5 unknown address type"));
        }
    }

    let _ = tokio::io::copy_bidirectional(&mut local, &mut socks).await;
    Ok(())
}

fn resolve_ssh_binary() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        let sys_ssh = PathBuf::from(r"C:\Windows\System32\OpenSSH\ssh.exe");
        if sys_ssh.is_file() {
            return sys_ssh;
        }
        PathBuf::from("ssh.exe")
    }
    #[cfg(not(target_os = "windows"))]
    {
        PathBuf::from("ssh")
    }
}

fn apply_no_window(cmd: &mut Command) {
    #[cfg(target_os = "windows")]
    {
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = cmd;
    }
}

fn kill_pid_best_effort(pid: u32) {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let _ = std::process::Command::new("taskkill")
            .args(["/PID", &pid.to_string(), "/T", "/F"])
            .creation_flags(0x0800_0000)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    }
    #[cfg(unix)]
    {
        if let Ok(p) = i32::try_from(pid) {
            if p > 0 {
                unsafe {
                    libc::kill(p, libc::SIGTERM);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_ssh_identity_file_and_persists_saved_remotes() {
        let dir = std::env::temp_dir().join(format!(
            "repultion_ssh_key_test_{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let key_path = dir.join("id_ed25519");
        std::fs::write(&key_path, b"dummy-key").unwrap();

        assert_eq!(validate_ssh_identity_file(None).unwrap(), None);
        assert_eq!(validate_ssh_identity_file(Some("   ")).unwrap(), None);
        assert_eq!(
            validate_ssh_identity_file(Some(key_path.to_str().unwrap())).unwrap(),
            Some(key_path.clone())
        );

        for bad in ["-oProxyCommand=calc", "key\nwhoami", dir.to_str().unwrap()] {
            assert!(
                validate_ssh_identity_file(Some(bad)).is_err(),
                "must reject {bad:?}"
            );
        }
        let missing = dir.join("does_not_exist");
        assert!(validate_ssh_identity_file(Some(missing.to_str().unwrap())).is_err());

        let mgr1 = SshRemoteManager::new();
        mgr1.configure_storage(Some(&dir));
        mgr1.save_remote_from_body(&json!({
            "descriptor": {
                "remoteMultiHop": "ssh://ubuntu@10.0.0.5:2222",
                "name": "prod-box",
                "type": "ssh",
                "identityFile": key_path.to_str().unwrap(),
            }
        }));

        let mgr2 = SshRemoteManager::new();
        mgr2.configure_storage(Some(&dir));
        let listed = mgr2.list_saved_json();
        let arr = listed["remotes"].as_array().unwrap();
        assert_eq!(arr.len(), 1);
        assert_eq!(arr[0]["remoteMultiHop"], "ssh://ubuntu@10.0.0.5:2222");
        assert_eq!(arr[0]["identityFile"], key_path.to_str().unwrap());

        // Re-saving the same host without specifying identityFile preserves
        // the previously saved key; passing clearIdentityFile: true clears it.
        mgr2.save_remote_from_body(&json!({
            "descriptor": {
                "remoteMultiHop": "ssh://ubuntu@10.0.0.5:2222",
                "name": "prod-box",
                "type": "ssh",
            }
        }));
        assert_eq!(
            mgr2.list_saved_json()["remotes"][0]["identityFile"],
            key_path.to_str().unwrap()
        );

        // ConnectRemote fallback resolves saved key unless clear_identity_file is true.
        assert_eq!(
            mgr2.resolve_effective_identity_file("ssh://ubuntu@10.0.0.5:2222", None, false)
                .as_deref(),
            key_path.to_str()
        );
        assert_eq!(
            mgr2.resolve_effective_identity_file("ssh://ubuntu@10.0.0.5:2222", None, true),
            None
        );

        mgr2.save_remote_from_body(&json!({
            "clearIdentityFile": true,
            "descriptor": {
                "remoteMultiHop": "ssh://ubuntu@10.0.0.5:2222",
                "name": "prod-box",
                "type": "ssh",
            }
        }));
        assert!(mgr2.list_saved_json()["remotes"][0].get("identityFile").is_none());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_ssh_targets_and_rejects_flag_injection() {
        let alias = parse_ssh_target("ssh://vps").unwrap();
        assert_eq!(alias.destination, "vps");
        assert_eq!(alias.port, None);
        assert_eq!(alias.normalized_hop, "ssh://vps");
        assert!(alias.remote_id.starts_with("ssh_"));

        let user_port = parse_ssh_target("ssh://ubuntu@10.0.0.5:2222").unwrap();
        assert_eq!(user_port.destination, "ubuntu@10.0.0.5");
        assert_eq!(user_port.port, Some(2222));

        let ipv6 = parse_ssh_target("ssh://root@[::1]:2200").unwrap();
        assert_eq!(ipv6.destination, "root@::1");
        assert_eq!(ipv6.port, Some(2200));

        for bad in [
            "",
            "ssh://-oProxyCommand=calc",
            "ssh://user@-host",
            "ssh://host/path",
            "ssh://host:0",
            "ssh://host:99999",
            "ssh://host\nwhoami",
        ] {
            assert!(parse_ssh_target(bad).is_err(), "must reject {bad:?}");
        }
    }

    #[test]
    fn parses_remote_service_route_and_decodes_id() {
        assert_eq!(
            parse_remote_service_route(
                "remote/ssh_0123456789abcdef/exa.language_server_pb.LanguageServerService"
            ),
            Some((
                "ssh_0123456789abcdef".to_string(),
                "exa.language_server_pb.LanguageServerService".to_string(),
            ))
        );
        assert_eq!(
            parse_remote_service_route("remote/id%3A1/exa.language_server_pb.LanguageServerService"),
            Some((
                "id:1".to_string(),
                "exa.language_server_pb.LanguageServerService".to_string(),
            ))
        );
        assert_eq!(
            parse_remote_service_route("exa.language_server_pb.LanguageServerService"),
            None
        );
    }

    #[test]
    fn parses_ready_discovery_json() {
        let disc = parse_ready_payload(
            r#"{"pid":4212,"httpsPort":45123,"httpPort":45124,"csrfToken":"secret-tok","lsVersion":"2.43.0"}"#,
        )
        .unwrap();
        assert_eq!(disc.pid, 4212);
        assert_eq!(disc.https_port, 45123);
        assert_eq!(disc.http_port, 45124);
        assert_eq!(disc.csrf_token, "secret-tok");
        assert_eq!(disc.ls_version, "2.43.0");

        assert!(parse_ready_payload("{}").is_err());
        assert!(parse_ready_payload("not-json").is_err());
    }

    #[test]
    fn bootstrap_script_forces_file_token_storage_and_upgrades_stale_version() {
        let artifacts = LinuxArtifacts {
            version: "2.43.1".to_string(),
            url_x64: "https://example.com/ls-x64".to_string(),
            url_arm64: "https://example.com/ls-arm64".to_string(),
        };
        let script = build_bootstrap_script("__AGY__", "tok-123", &artifacts);
        assert!(script.contains("AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1"));
        assert!(script.contains("agy_live_ver"));
        assert!(script.contains("kill \"$agy_old_pid\""));
    }

    #[tokio::test]
    async fn socks5_bridge_relays_traffic_end_to_end() {
        // Fake target echo server.
        let target_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let target_port = target_listener.local_addr().unwrap().port();
        let target_task = tokio::spawn(async move {
            let (mut sock, _) = target_listener.accept().await.unwrap();
            let mut buf = [0u8; 5];
            sock.read_exact(&mut buf).await.unwrap();
            assert_eq!(&buf, b"hello");
            sock.write_all(b"world").await.unwrap();
        });

        // Minimal SOCKS5 server forwarding to requested IPv4+port.
        let socks_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let socks_port = socks_listener.local_addr().unwrap().port();
        let socks_task = tokio::spawn(async move {
            let (mut client, _) = socks_listener.accept().await.unwrap();
            let mut greet = [0u8; 3];
            client.read_exact(&mut greet).await.unwrap();
            assert_eq!(greet, [0x05, 0x01, 0x00]);
            client.write_all(&[0x05, 0x00]).await.unwrap();

            let mut req = [0u8; 10];
            client.read_exact(&mut req).await.unwrap();
            assert_eq!(&req[0..4], &[0x05, 0x01, 0x00, 0x01]);
            let dst_port = u16::from_be_bytes([req[8], req[9]]);
            let mut upstream = TcpStream::connect(("127.0.0.1", dst_port)).await.unwrap();
            client
                .write_all(&[0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0])
                .await
                .unwrap();
            let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
        });

        let (bridge_port, bridge_task) = spawn_socks5_bridge(socks_port, target_port).await.unwrap();
        let mut conn = TcpStream::connect(("127.0.0.1", bridge_port)).await.unwrap();
        conn.write_all(b"hello").await.unwrap();
        let mut resp = [0u8; 5];
        conn.read_exact(&mut resp).await.unwrap();
        assert_eq!(&resp, b"world");
        drop(conn);

        bridge_task.abort();
        let _ = target_task.await;
        let _ = socks_task.await;
    }
}
