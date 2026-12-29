//! Terminal, Multi-Hop SSH, SFTP, Port Forwarding, Docker, Telnet, Serial & Mosh Host.

mod docker_forward;
mod parsers;
mod serial_port;
mod server_ops;
mod sftp_ops;
mod ssh_session;

pub use docker_forward::{list_local_directory, run_local_agent_exec, stat_local_paths};
pub use serial_port::list_serial_ports;

use crate::vault::WorkbenchStore;
use base64::Engine as _;
use fastshell_engine::{
    Engine, EventKind, Problem, SessionId, SshPrompt, MAX_BATCH,
};
use parsers::{default_ssh_agent_path, format_failure, parse_keyboard_prompt_payload};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter};
use tokio::sync::{mpsc, oneshot};

pub const CUSTOM_SESSION_ID_BASE: SessionId = 1_000_000;
pub const MOSH_MISSING_ERROR: &str =
    "MOSH_CLIENT_MISSING: 未检测到本机或 WSL 中的 mosh-client，无法建立 Mosh UDP 会话，请改用 SSH 连接或在 WSL 中安装 mosh。";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalEventPayload {
    pub session_id: u64,
    /// "started" | "output" | "challenge" | "inputReady" | "exited" | "cancelled" | "failed" | "toolProgress"
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data_base64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub challenge: Option<SshChallengePayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_progress: Option<ToolProgressPayload>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshChallengePayload {
    pub id: i32,
    pub hop: u8,
    /// "hostKey" | "password" | "privateKey" | "keyboardInteractive" | "agent"
    pub prompt: String,
    pub host_label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fingerprint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub public_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous_fingerprint: Option<String>,
    #[serde(default)]
    pub instructions: String,
    #[serde(default)]
    pub questions: Vec<KeyboardQuestion>,
    #[serde(default)]
    pub headless: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardQuestion {
    pub prompt: String,
    pub echo: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolProgressPayload {
    pub id: i32,
    pub copied_bytes: u64,
    pub total_bytes: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ForwardRuleInfo {
    pub id: i32,
    /// "local" | "dynamic" | "remote"
    pub kind: String,
    pub listen_port: u16,
    pub target_host: String,
    pub target_port: u16,
    pub connections: u32,
    pub last_error: i32,
    pub stopping: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpEntry {
    pub name: String,
    pub path: String,
    /// "dir" | "file" | "symlink" | "other"
    pub kind: String,
    pub size: Option<u64>,
    pub modified: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub uid: Option<u32>,
    #[serde(default)]
    pub mode: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpDirListing {
    pub canonical_path: String,
    pub entries: Vec<SftpEntry>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteTextSnapshot {
    pub path: String,
    pub digest: String,
    pub content: String,
    pub encoding: String,
    pub line_ending: String,
    pub byte_length: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MountUsageItem {
    pub mountpoint: String,
    pub used_bytes: u64,
    pub total_bytes: u64,
    pub fstype: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerMetricsSnapshot {
    pub cpu_counters: Vec<u64>,
    pub mem_used_bytes: Option<u64>,
    pub mem_total_bytes: Option<u64>,
    pub disk_used_bytes: Option<u64>,
    pub disk_total_bytes: Option<u64>,
    pub uptime_seconds: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preferred_nic: Option<String>,
    pub net_interfaces: Vec<(String, u64, u64)>,
    #[serde(default)]
    pub load_avg: Option<[f64; 3]>,
    #[serde(default)]
    pub swap_used_bytes: Option<u64>,
    #[serde(default)]
    pub swap_total_bytes: Option<u64>,
    #[serde(default)]
    pub mounts: Vec<MountUsageItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteProcessItem {
    pub pid: u32,
    pub user: String,
    pub pcpu: f64,
    pub pmem: f64,
    pub cpu_percent: f64,
    pub mem_percent: f64,
    pub rss_kb: u64,
    pub comm: String,
    pub args: String,
    pub command: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteListeningPortItem {
    pub proto: String,
    pub local_addr: String,
    pub port: u16,
    pub local_port: u16,
    pub pid: Option<u32>,
    pub process: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerContainerItem {
    pub id: String,
    pub name: String,
    pub state: String,
    pub running_for: String,
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerContainerPage {
    pub socket: String,
    pub containers: Vec<DockerContainerItem>,
    pub has_more: bool,
    pub next_offset: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentExecOutput {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFactsSnapshot {
    pub fields: HashMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteFileSliceSnapshot {
    pub path: String,
    pub total_bytes: u64,
    pub start_offset: u64,
    pub end_offset: u64,
    pub mtime: i64,
    pub text: String,
    pub data_base64: String,
    pub is_binary: bool,
}

struct SharedSocks5Entry {
    ssh_session: SessionId,
    forward_id: i32,
    local_port: u16,
    owns_session: bool,
    ref_count: usize,
}

pub struct Socks5ProxyLease {
    mgr: Arc<TerminalManager>,
    profile_id: String,
    pub ssh_session: SessionId,
    pub forward_id: i32,
    pub proxy_addr: String,
}

impl Drop for Socks5ProxyLease {
    fn drop(&mut self) {
        self.mgr.release_ssh_socks5_proxy(&self.profile_id);
    }
}

#[derive(Clone)]
struct HopAutoAuth {
    host_port: String,
    known_host_key: String,
    display_label: String,
    password: Option<String>,
    private_key_path: Option<String>,
    passphrase: Option<String>,
    agent_path: Option<String>,
    tried_auto: bool,
}

struct SessionMeta {
    is_remote: bool,
    profile_id: Option<String>,
    connected: bool,
    hops: Vec<HopAutoAuth>,
    forwards: Vec<ForwardRuleSpec>,
    started_tx: Option<oneshot::Sender<Result<(), String>>>,
    recording: Option<SessionRecording>,
}

enum CustomTerminalMsg {
    Write(Vec<u8>),
    Resize(u16, u16),
    Close,
}

pub struct CustomTerminalHandle {
    tx: Option<mpsc::UnboundedSender<CustomTerminalMsg>>,
    sync_tx: Option<std::sync::mpsc::Sender<Vec<u8>>>,
    cancel_flag: Arc<AtomicBool>,
    recording: Option<SessionRecording>,
}

impl CustomTerminalHandle {
    pub fn write(&self, data: &[u8]) -> Result<(), String> {
        if self.cancel_flag.load(Ordering::Relaxed) {
            return Err("Session is closed".into());
        }
        if let Some(ref tx) = self.tx {
            tx.send(CustomTerminalMsg::Write(data.to_vec()))
                .map_err(|_| "Session is closed".to_string())
        } else if let Some(ref stx) = self.sync_tx {
            stx.send(data.to_vec())
                .map_err(|_| "Session is closed".to_string())
        } else {
            Err("Session is closed".into())
        }
    }

    pub fn resize(&self, rows: u16, cols: u16) -> Result<(), String> {
        if let Some(ref tx) = self.tx {
            let _ = tx.send(CustomTerminalMsg::Resize(rows, cols));
        }
        Ok(())
    }

    pub fn close(&self) {
        self.cancel_flag.store(true, Ordering::SeqCst);
        if let Some(ref tx) = self.tx {
            let _ = tx.send(CustomTerminalMsg::Close);
        }
    }
}

#[derive(Clone)]
struct ForwardRuleSpec {
    id: i32,
    kind: String,
    listen_port: u16,
    target_host: String,
    target_port: u16,
}

struct SessionRecording {
    started_at: Instant,
    cols: u16,
    rows: u16,
    events: Vec<(f64, String)>,
}

pub struct EphemeralTunnel {
    engine: Arc<TerminalManager>,
    pub ssh_session: SessionId,
    pub forward_id: i32,
    pub local_port: u16,
    owns_session: bool,
}

impl Drop for EphemeralTunnel {
    fn drop(&mut self) {
        let _ = self.engine.stop_forward(self.ssh_session, self.forward_id);
        if self.owns_session {
            let _ = self.engine.engine.close(self.ssh_session);
        }
    }
}

pub struct TerminalManager {
    pub engine: Arc<Engine>,
    store: Arc<WorkbenchStore>,
    sessions: Mutex<HashMap<SessionId, SessionMeta>>,
    custom_sessions: Mutex<HashMap<SessionId, CustomTerminalHandle>>,
    socks5_pool: Mutex<HashMap<String, SharedSocks5Entry>>,
    sftp_download_snapshots: Mutex<HashMap<(SessionId, String, String), String>>,
    next_custom_id: AtomicU64,
    tool_waiters: Mutex<HashMap<(SessionId, i32), oneshot::Sender<(i32, Vec<u8>)>>>,
    next_tool_id: AtomicI32,
    next_forward_id: AtomicI32,
    app_handle: Mutex<Option<AppHandle>>,
}

impl TerminalManager {
    pub fn new(store: Arc<WorkbenchStore>) -> Arc<Self> {
        let mgr = Arc::new(Self {
            engine: Arc::new(Engine::default()),
            store,
            sessions: Mutex::new(HashMap::new()),
            custom_sessions: Mutex::new(HashMap::new()),
            socks5_pool: Mutex::new(HashMap::new()),
            sftp_download_snapshots: Mutex::new(HashMap::new()),
            next_custom_id: AtomicU64::new(CUSTOM_SESSION_ID_BASE),
            tool_waiters: Mutex::new(HashMap::new()),
            next_tool_id: AtomicI32::new(1),
            next_forward_id: AtomicI32::new(1),
            app_handle: Mutex::new(None),
        });
        Self::spawn_pump(Arc::clone(&mgr));
        mgr
    }

    pub fn attach_app(&self, handle: AppHandle) {
        *self.app_handle.lock().unwrap_or_else(|e| e.into_inner()) = Some(handle);
    }

    fn emit(&self, payload: TerminalEventPayload) {
        let guard = self.app_handle.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(app) = guard.as_ref() {
            let _ = app.emit("terminal://event", payload);
        }
    }

    fn emit_custom_output(&self, session_id: SessionId, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        {
            let mut custom = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(h) = custom.get_mut(&session_id) {
                if let Some(rec) = h.recording.as_mut() {
                    if rec.events.len() < 50_000 {
                        let elapsed = rec.started_at.elapsed().as_secs_f64();
                        rec.events
                            .push((elapsed, String::from_utf8_lossy(bytes).into_owned()));
                    }
                }
            }
        }
        let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
        let guard = self.app_handle.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(app) = guard.as_ref() {
            let _ = app.emit(
                "term://output",
                serde_json::json!({
                    "sessionId": session_id,
                    "dataBase64": encoded,
                }),
            );
            let _ = app.emit(
                "terminal://event",
                TerminalEventPayload {
                    session_id,
                    kind: "output".into(),
                    data_base64: Some(encoded),
                    challenge: None,
                    exit_code: None,
                    failure: None,
                    tool_progress: None,
                },
            );
        }
    }

    fn emit_custom_closed(&self, session_id: SessionId, error: Option<String>) {
        self.custom_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&session_id);
        let guard = self.app_handle.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(app) = guard.as_ref() {
            let _ = app.emit(
                "term://closed",
                serde_json::json!({
                    "sessionId": session_id,
                    "exitCode": if error.is_some() { 1 } else { 0 },
                    "failure": error,
                }),
            );
            let payload = match error {
                Some(reason) => TerminalEventPayload {
                    session_id,
                    kind: "failed".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: None,
                    failure: Some(reason),
                    tool_progress: None,
                },
                None => TerminalEventPayload {
                    session_id,
                    kind: "exited".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: Some(0),
                    failure: None,
                    tool_progress: None,
                },
            };
            let _ = app.emit("terminal://event", payload);
        }
    }

    fn spawn_pump(mgr: Arc<Self>) {
        std::thread::Builder::new()
            .name("fastshell-desktop-event-pump".into())
            .spawn(move || loop {
                match mgr.engine.wait_batch(MAX_BATCH, Duration::from_millis(45)) {
                    Ok(Some(batch)) => {
                        for ev in batch.events() {
                            mgr.handle_event(ev.session, &ev.kind);
                        }
                    }
                    Ok(None) => {}
                    Err(Problem::Closed) => break,
                    Err(_) => std::thread::sleep(Duration::from_millis(15)),
                }
            })
            .expect("spawn terminal pump");
    }

    fn handle_event(&self, session: SessionId, kind: &EventKind) {
        match kind {
            EventKind::Started => {
                if let Some(meta) = self
                    .sessions
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get_mut(&session)
                {
                    meta.connected = true;
                    if let Some(tx) = meta.started_tx.take() {
                        let _ = tx.send(Ok(()));
                    }
                }
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "started".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: None,
                    failure: None,
                    tool_progress: None,
                });
            }
            EventKind::Output(bytes) => {
                {
                    let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(meta) = sessions.get_mut(&session) {
                        if let Some(rec) = meta.recording.as_mut() {
                            if rec.events.len() < 50_000 {
                                let elapsed = rec.started_at.elapsed().as_secs_f64();
                                rec.events.push((elapsed, String::from_utf8_lossy(bytes).into_owned()));
                            }
                        }
                    }
                }
                let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "output".into(),
                    data_base64: Some(encoded),
                    challenge: None,
                    exit_code: None,
                    failure: None,
                    tool_progress: None,
                });
            }
            EventKind::SshChallenge {
                id,
                hop,
                prompt,
                bytes,
            } => {
                if self.try_auto_answer(session, *id, *hop, *prompt, bytes) {
                    return;
                }
                let challenge = self.decode_challenge(session, *id, *hop, *prompt, bytes);
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "challenge".into(),
                    data_base64: None,
                    challenge: Some(challenge),
                    exit_code: None,
                    failure: None,
                    tool_progress: None,
                });
            }
            EventKind::SshToolResult { id, status, bytes } => {
                let tx = self
                    .tool_waiters
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&(session, *id));
                if let Some(tx) = tx {
                    let _ = tx.send((*status, bytes.clone()));
                }
            }
            EventKind::SshToolProgress {
                id,
                total_known,
                bytes,
            } => {
                let copied = u64::from_be_bytes(bytes[0..8].try_into().unwrap_or([0; 8]));
                let total = if *total_known {
                    Some(u64::from_be_bytes(bytes[8..16].try_into().unwrap_or([0; 8])))
                } else {
                    None
                };
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "toolProgress".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: None,
                    failure: None,
                    tool_progress: Some(ToolProgressPayload {
                        id: *id,
                        copied_bytes: copied,
                        total_bytes: total,
                    }),
                });
            }
            EventKind::InputReady => {
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "inputReady".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: None,
                    failure: None,
                    tool_progress: None,
                });
            }
            EventKind::Exited { code, .. } => {
                self.cleanup_session(session, "Session exited");
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "exited".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: *code,
                    failure: None,
                    tool_progress: None,
                });
            }
            EventKind::Cancelled => {
                self.cleanup_session(session, "Session cancelled");
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "cancelled".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: None,
                    failure: None,
                    tool_progress: None,
                });
            }
            EventKind::Failed(failure) => {
                let reason = format_failure(*failure);
                self.cleanup_session(session, &reason);
                self.emit(TerminalEventPayload {
                    session_id: session,
                    kind: "failed".into(),
                    data_base64: None,
                    challenge: None,
                    exit_code: None,
                    failure: Some(reason),
                    tool_progress: None,
                });
            }
        }
    }

    fn cleanup_session(&self, session: SessionId, reason: &str) {
        if let Some(mut meta) = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&session)
        {
            if let Some(tx) = meta.started_tx.take() {
                let _ = tx.send(Err(reason.to_string()));
            }
        }
        self.socks5_pool
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|_, entry| entry.ssh_session != session);
        self.sftp_download_snapshots
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|(sid, _, _), _| *sid != session);
        let mut waiters = self.tool_waiters.lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<(SessionId, i32)> = waiters
            .keys()
            .filter(|(s, _)| *s == session)
            .copied()
            .collect();
        for k in keys {
            if let Some(tx) = waiters.remove(&k) {
                let _ = tx.send((1, Vec::new()));
            }
        }
    }

    fn try_auto_answer(
        &self,
        session: SessionId,
        challenge_id: i32,
        hop: u8,
        prompt: SshPrompt,
        bytes: &[u8],
    ) -> bool {
        let hop_info = {
            let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let Some(meta) = sessions.get_mut(&session) else {
                return false;
            };
            let Some(h) = meta.hops.get_mut(hop as usize) else {
                return false;
            };
            if prompt == SshPrompt::HostKey {
                Some((h.clone(), false))
            } else if !h.tried_auto {
                h.tried_auto = true;
                Some((h.clone(), true))
            } else {
                None
            }
        };

        let Some((hop_auth, _)) = hop_info else {
            return false;
        };

        match prompt {
            SshPrompt::HostKey => {
                let text = String::from_utf8_lossy(bytes);
                let fingerprint = text.lines().next().unwrap_or("").trim();
                if fingerprint.is_empty() {
                    return false;
                }
                let known = self.store.load_known_hosts();
                let matched = known
                    .get(&hop_auth.known_host_key)
                    .or_else(|| {
                        known
                            .iter()
                            .find(|(k, _)| k.eq_ignore_ascii_case(&hop_auth.known_host_key))
                            .map(|(_, v)| v)
                    })
                    .is_some_and(|pinned| pinned == fingerprint);
                if matched {
                    return self.engine.approve_host(session, challenge_id).is_ok();
                }
                false
            }
            SshPrompt::Password => {
                if let Some(pw) = hop_auth.password.filter(|s| !s.is_empty()) {
                    return self.engine.ssh_password(session, challenge_id, pw).is_ok();
                }
                false
            }
            SshPrompt::PrivateKey => {
                if let Some(path) = hop_auth.private_key_path.filter(|s| !s.is_empty()) {
                    if let Ok(raw_bytes) =
                        crate::ssh_ops_vault::load_private_key_bytes_from_path_or_vault(&path)
                    {
                        let pass = hop_auth.passphrase;
                        if let Ok((key_bytes, pass_bytes)) =
                            crate::ssh_ops_vault::normalize_private_key_for_auth(
                                &raw_bytes,
                                pass.as_deref(),
                            )
                        {
                            return self
                                .engine
                                .ssh_private_key(session, challenge_id, &key_bytes, &pass_bytes)
                                .is_ok();
                        }
                    }
                }
                false
            }
            SshPrompt::Agent => {
                let agent = hop_auth
                    .agent_path
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(default_ssh_agent_path);
                if !agent.is_empty() {
                    return self.engine.ssh_agent(session, challenge_id, agent).is_ok();
                }
                false
            }
            SshPrompt::KeyboardInteractive => false,
        }
    }

    fn decode_challenge(
        &self,
        session: SessionId,
        id: i32,
        hop: u8,
        prompt: SshPrompt,
        bytes: &[u8],
    ) -> SshChallengePayload {
        let (host_label, known_host_key, headless, profile_id) = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(meta) = guard.get(&session) {
                let h_opt = meta.hops.get(hop as usize);
                let lbl = h_opt
                    .map(|h| h.display_label.clone())
                    .unwrap_or_else(|| format!("hop-{}", hop + 1));
                let khk = h_opt
                    .map(|h| h.known_host_key.clone())
                    .unwrap_or_else(|| lbl.clone());
                (lbl, khk, meta.started_tx.is_some(), meta.profile_id.clone())
            } else {
                let fallback = format!("hop-{}", hop + 1);
                (fallback.clone(), fallback, false, None)
            }
        };

        match prompt {
            SshPrompt::HostKey => {
                let text = String::from_utf8_lossy(bytes);
                let mut lines = text.lines();
                let fp = lines.next().unwrap_or("").trim().to_string();
                let pk = lines.next().unwrap_or("").trim().to_string();
                let known = self.store.load_known_hosts();
                let prev = known
                    .get(&known_host_key)
                    .or_else(|| {
                        known
                            .iter()
                            .find(|(k, _)| k.eq_ignore_ascii_case(&known_host_key))
                            .map(|(_, v)| v)
                    })
                    .cloned();
                SshChallengePayload {
                    id,
                    hop,
                    prompt: "hostKey".into(),
                    host_label,
                    fingerprint: Some(fp),
                    public_key: Some(pk),
                    previous_fingerprint: prev,
                    instructions: String::new(),
                    questions: Vec::new(),
                    headless,
                    profile_id,
                }
            }
            SshPrompt::Password => SshChallengePayload {
                id,
                hop,
                prompt: "password".into(),
                host_label,
                fingerprint: None,
                public_key: None,
                previous_fingerprint: None,
                instructions: String::new(),
                questions: Vec::new(),
                headless,
                profile_id,
            },
            SshPrompt::PrivateKey => SshChallengePayload {
                id,
                hop,
                prompt: "privateKey".into(),
                host_label,
                fingerprint: None,
                public_key: None,
                previous_fingerprint: None,
                instructions: String::new(),
                questions: Vec::new(),
                headless,
                profile_id,
            },
            SshPrompt::Agent => SshChallengePayload {
                id,
                hop,
                prompt: "agent".into(),
                host_label,
                fingerprint: None,
                public_key: None,
                previous_fingerprint: None,
                instructions: String::new(),
                questions: Vec::new(),
                headless,
                profile_id,
            },
            SshPrompt::KeyboardInteractive => {
                let (instructions, questions) = parse_keyboard_prompt_payload(bytes);
                SshChallengePayload {
                    id,
                    hop,
                    prompt: "keyboardInteractive".into(),
                    host_label,
                    fingerprint: None,
                    public_key: None,
                    previous_fingerprint: None,
                    instructions,
                    questions,
                    headless,
                    profile_id,
                }
            }
        }
    }
}
