use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use base64::Engine as _;
use fastshell_engine::{
    Engine, EventKind, Failure, Problem, SessionId, Size, SshAuth, SshEndpoint, SshPrompt, SshTool,
    MAX_BATCH,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter};
use tokio::sync::oneshot;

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
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpDirListing {
    pub canonical_path: String,
    pub entries: Vec<SftpEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteTextSnapshot {
    pub path: String,
    pub digest: String,
    pub content: String,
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
    pub net_interfaces: Vec<(String, u64, u64)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFactsSnapshot {
    pub fields: HashMap<String, String>,
}

#[derive(Clone)]
struct HopAutoAuth {
    host_port: String,
    password: Option<String>,
    private_key_path: Option<String>,
    passphrase: Option<String>,
    agent_path: Option<String>,
    tried_auto: bool,
}

struct SessionMeta {
    is_remote: bool,
    hops: Vec<HopAutoAuth>,
    forwards: Vec<ForwardRuleSpec>,
    started_tx: Option<oneshot::Sender<Result<(), String>>>,
    recording: Option<SessionRecording>,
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
}

impl Drop for EphemeralTunnel {
    fn drop(&mut self) {
        let _ = self.engine.engine.stop_forward(self.ssh_session, self.forward_id);
        let _ = self.engine.engine.close(self.ssh_session);
    }
}

pub struct TerminalManager {
    pub engine: Arc<Engine>,
    store: Arc<WorkbenchStore>,
    sessions: Mutex<HashMap<SessionId, SessionMeta>>,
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
                if let Some(pinned) = known.get(&hop_auth.host_port) {
                    if pinned == fingerprint {
                        return self.engine.approve_host(session, challenge_id).is_ok();
                    }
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
                    if let Ok(key_bytes) = fs::read(&path) {
                        let pass = hop_auth.passphrase.unwrap_or_default();
                        return self
                            .engine
                            .ssh_private_key(session, challenge_id, &key_bytes, pass.as_bytes())
                            .is_ok();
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
        let host_label = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&session)
            .and_then(|m| m.hops.get(hop as usize))
            .map(|h| h.host_port.clone())
            .unwrap_or_else(|| format!("hop-{}", hop + 1));

        match prompt {
            SshPrompt::HostKey => {
                let text = String::from_utf8_lossy(bytes);
                let mut lines = text.lines();
                let fp = lines.next().unwrap_or("").trim().to_string();
                let pk = lines.next().unwrap_or("").trim().to_string();
                let prev = self.store.load_known_hosts().get(&host_label).cloned();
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
                }
            }
        }
    }

    pub fn open_local(&self, rows: u16, cols: u16, shell: Option<String>) -> Result<SessionId, String> {
        let size = clamp_size(rows, cols);
        let sid = match shell.filter(|s| !s.trim().is_empty()) {
            Some(sh) => self
                .engine
                .open_local_with_shell(size, sh)
                .map_err(format_problem)?,
            None => self.engine.open_local(size).map_err(format_problem)?,
        };
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sid,
                SessionMeta {
                    is_remote: false,
                    hops: Vec::new(),
                    forwards: Vec::new(),
                    started_tx: None,
                    recording: None,
                },
            );
        Ok(sid)
    }

    pub fn open_ssh_profile(&self, profile: &ConnectionProfile, rows: u16, cols: u16) -> Result<SessionId, String> {
        let (sid, _rx) = self.open_ssh_internal(profile, rows, cols, false)?;
        Ok(sid)
    }

    fn open_ssh_internal(
        &self,
        profile: &ConnectionProfile,
        rows: u16,
        cols: u16,
        wait_started: bool,
    ) -> Result<(SessionId, Option<oneshot::Receiver<Result<(), String>>>), String> {
        let size = clamp_size(rows, cols);
        let mut route = Vec::new();
        let mut auto_hops = Vec::new();

        for (idx, hop) in profile.ssh_hops.iter().take(2).enumerate() {
            let auth = parse_ssh_auth(&hop.auth_type);
            route.push(SshEndpoint {
                host: hop.host.clone(),
                port: if hop.port == 0 { 22 } else { hop.port },
                user: hop.user.clone(),
                auth,
            });
            let secret_key = if !hop.secret_id.is_empty() {
                hop.secret_id.clone()
            } else {
                format!("profile:{}:hop{idx}", profile.id)
            };
            let pw = SecretVault::get(&format!("{secret_key}:password")).ok().flatten();
            let pp = SecretVault::get(&format!("{secret_key}:passphrase")).ok().flatten();
            auto_hops.push(HopAutoAuth {
                host_port: format!("{}:{}", hop.host, if hop.port == 0 { 22 } else { hop.port }),
                password: pw,
                private_key_path: (!hop.private_key_path.is_empty()).then(|| hop.private_key_path.clone()),
                passphrase: pp,
                agent_path: (!hop.agent_path.is_empty()).then(|| hop.agent_path.clone()),
                tried_auto: false,
            });
        }

        let target_port = if profile.port == 0 { 22 } else { profile.port };
        route.push(SshEndpoint {
            host: profile.host.clone(),
            port: target_port,
            user: profile.user.clone(),
            auth: parse_ssh_auth(&profile.auth_mode),
        });
        let pw = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten();
        let pp = SecretVault::get(&format!("profile:{}:passphrase", profile.id))
            .ok()
            .flatten();
        let agent_opt = profile.options.get("agentPath").cloned().unwrap_or_default();
        auto_hops.push(HopAutoAuth {
            host_port: format!("{}:{}", profile.host, target_port),
            password: pw,
            private_key_path: (!profile.file_path.is_empty()).then(|| profile.file_path.clone()),
            passphrase: pp,
            agent_path: (!agent_opt.is_empty()).then_some(agent_opt),
            tried_auto: false,
        });

        let (tx, rx) = if wait_started {
            let (t, r) = oneshot::channel();
            (Some(t), Some(r))
        } else {
            (None, None)
        };

        let sid = self.engine.open_ssh_route(route, size).map_err(format_problem)?;
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sid,
                SessionMeta {
                    is_remote: true,
                    hops: auto_hops,
                    forwards: Vec::new(),
                    started_tx: tx,
                    recording: None,
                },
            );
        Ok((sid, rx))
    }

    /// Establishes an automatic background SSH `127.0.0.1:0` tunnel for database/service sessions.
    pub async fn open_ephemeral_tunnel(
        self: &Arc<Self>,
        ssh_profile_id: &str,
        remote_host: &str,
        remote_port: u16,
    ) -> Result<EphemeralTunnel, String> {
        let profiles = self.store.load_profiles();
        let ssh_profile = profiles
            .iter()
            .find(|p| p.id == ssh_profile_id && p.kind == "ssh")
            .ok_or_else(|| format!("SSH tunnel profile '{ssh_profile_id}' not found"))?;

        let (sid, rx_opt) = self.open_ssh_internal(ssh_profile, 24, 80, true)?;
        if let Some(rx) = rx_opt {
            match tokio::time::timeout(Duration::from_secs(60), rx).await {
                Ok(Ok(Ok(()))) => {}
                Ok(Ok(Err(e))) => {
                    let _ = self.engine.close(sid);
                    return Err(format!("SSH tunnel handshake failed: {e}"));
                }
                _ => {
                    let _ = self.engine.close(sid);
                    return Err("SSH tunnel handshake timed out".to_string());
                }
            }
        }

        let fwd_id = self.next_forward_id.fetch_add(1, Ordering::Relaxed);
        let local_port = self
            .engine
            .start_forward(sid, fwd_id, false, 0, remote_host.to_string(), remote_port)
            .map_err(|p| {
                let _ = self.engine.close(sid);
                format!("Failed to bind local SSH tunnel port: {}", format_problem(p))
            })?;

        Ok(EphemeralTunnel {
            engine: Arc::clone(self),
            ssh_session: sid,
            forward_id: fwd_id,
            local_port,
        })
    }

    pub fn reply_challenge(
        &self,
        session: SessionId,
        challenge_id: i32,
        hop: u8,
        prompt: &str,
        secret: Option<String>,
        key_path: Option<String>,
        passphrase: Option<String>,
        responses: Option<Vec<String>>,
        remember_host: bool,
        fingerprint: Option<String>,
    ) -> Result<(), String> {
        match prompt {
            "hostKey" => {
                if remember_host {
                    if let Some(fp) = fingerprint.filter(|s| !s.is_empty()) {
                        let host_port = self
                            .sessions
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .get(&session)
                            .and_then(|m| m.hops.get(hop as usize))
                            .map(|h| h.host_port.clone());
                        if let Some(hp) = host_port {
                            let _ = self.store.record_known_host(&hp, &fp);
                        }
                    }
                }
                self.engine
                    .approve_host(session, challenge_id)
                    .map_err(format_problem)
            }
            "password" => self
                .engine
                .ssh_password(session, challenge_id, secret.unwrap_or_default())
                .map_err(format_problem),
            "privateKey" => {
                let key_bytes = if let Some(path) = key_path.filter(|s| !s.is_empty()) {
                    fs::read(path).map_err(|e| format!("Cannot read private key file: {e}"))?
                } else {
                    secret.unwrap_or_default().into_bytes()
                };
                let pass = passphrase.unwrap_or_default();
                self.engine
                    .ssh_private_key(session, challenge_id, &key_bytes, pass.as_bytes())
                    .map_err(format_problem)
            }
            "agent" => {
                let path = secret
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(default_ssh_agent_path);
                self.engine
                    .ssh_agent(session, challenge_id, path)
                    .map_err(format_problem)
            }
            "keyboardInteractive" => {
                let mut wire = Vec::new();
                for ans in responses.unwrap_or_default() {
                    let b = ans.as_bytes();
                    if b.len() > 4096 {
                        return Err("Response too long".to_string());
                    }
                    wire.extend_from_slice(&(b.len() as u16).to_be_bytes());
                    wire.extend_from_slice(b);
                }
                self.engine
                    .ssh_keyboard_response(session, challenge_id, &wire)
                    .map_err(format_problem)
            }
            _ => Err(format!("Unknown SSH challenge prompt: {prompt}")),
        }
    }

    pub fn write(&self, session: SessionId, data: &[u8]) -> Result<(), String> {
        self.engine.write(session, data).map_err(format_problem)
    }

    pub fn broadcast_write(&self, sessions: &[SessionId], data: &[u8]) -> Result<usize, String> {
        let remote_ids: Vec<SessionId> = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            sessions
                .iter()
                .copied()
                .filter(|sid| guard.get(sid).is_some_and(|m| m.is_remote))
                .collect()
        };
        let mut delivered = 0;
        for sid in remote_ids {
            if self.engine.write(sid, data).is_ok() {
                delivered += 1;
            }
        }
        Ok(delivered)
    }

    pub fn resize(&self, session: SessionId, rows: u16, cols: u16) -> Result<(), String> {
        self.engine
            .resize(session, clamp_size(rows, cols))
            .map_err(format_problem)
    }

    pub fn close(&self, session: SessionId) -> Result<(), String> {
        self.engine.close(session).map_err(format_problem)
    }

    pub fn start_recording(&self, session: SessionId, rows: u16, cols: u16) -> Result<(), String> {
        let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let meta = sessions
            .get_mut(&session)
            .ok_or_else(|| "Terminal session not found".to_string())?;
        if !meta.is_remote {
            return Err("Terminal tools are available only for remote terminal sessions".to_string());
        }
        meta.recording = Some(SessionRecording {
            started_at: Instant::now(),
            cols,
            rows,
            events: Vec::new(),
        });
        Ok(())
    }

    pub fn stop_recording(&self, session: SessionId) -> Result<String, String> {
        let rec = {
            let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let meta = sessions
                .get_mut(&session)
                .ok_or_else(|| "Terminal session not found".to_string())?;
            meta.recording
                .take()
                .ok_or_else(|| "No active recording on this session".to_string())?
        };
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let mut out = serde_json::json!({
            "version": 2,
            "width": rec.cols,
            "height": rec.rows,
            "timestamp": ts,
        })
        .to_string();
        out.push('\n');
        for (t, chunk) in rec.events {
            let line = serde_json::json!([t, "o", chunk]).to_string();
            out.push_str(&line);
            out.push('\n');
        }
        Ok(out)
    }

    pub fn start_forward(
        &self,
        session: SessionId,
        kind: &str,
        local_port: u16,
        target_host: String,
        target_port: u16,
    ) -> Result<ForwardRuleInfo, String> {
        let id = self.next_forward_id.fetch_add(1, Ordering::Relaxed);
        let bound_port = match kind {
            "local" => self
                .engine
                .start_forward(session, id, false, local_port, target_host.clone(), target_port)
                .map_err(format_problem)?,
            "dynamic" => self
                .engine
                .start_dynamic_forward(session, id, false, local_port)
                .map_err(format_problem)?,
            "remote" => {
                self.engine
                    .start_remote_forward(session, id, false, local_port, target_port)
                    .map_err(format_problem)?;
                local_port
            }
            _ => return Err(format!("Unsupported forward kind: {kind}")),
        };
        if let Some(meta) = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&session)
        {
            meta.forwards.push(ForwardRuleSpec {
                id,
                kind: kind.to_string(),
                listen_port: bound_port,
                target_host: target_host.clone(),
                target_port,
            });
        }
        Ok(ForwardRuleInfo {
            id,
            kind: kind.to_string(),
            listen_port: bound_port,
            target_host,
            target_port,
            connections: 0,
            last_error: 0,
            stopping: false,
        })
    }

    pub fn stop_forward(&self, session: SessionId, forward_id: i32) -> Result<(), String> {
        self.engine
            .stop_forward(session, forward_id)
            .map_err(format_problem)?;
        if let Some(meta) = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&session)
        {
            meta.forwards.retain(|f| f.id != forward_id);
        }
        Ok(())
    }

    pub fn list_forwards(&self, session: SessionId) -> Vec<ForwardRuleInfo> {
        let specs = self
            .sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&session)
            .map(|m| m.forwards.clone())
            .unwrap_or_default();
        let mut out = Vec::with_capacity(specs.len());
        for sp in specs {
            if let Ok(st) = self.engine.forward_status(session, sp.id) {
                out.push(ForwardRuleInfo {
                    id: sp.id,
                    kind: sp.kind,
                    listen_port: if st.listening_port != 0 {
                        st.listening_port
                    } else {
                        sp.listen_port
                    },
                    target_host: sp.target_host,
                    target_port: sp.target_port,
                    connections: st.connections,
                    last_error: st.last_error,
                    stopping: st.stopping,
                });
            }
        }
        out
    }

    async fn run_ssh_tool(
        &self,
        session: SessionId,
        operation: i32,
        path: String,
        other: String,
        file: Option<fs::File>,
    ) -> Result<Vec<u8>, String> {
        let id = self.next_tool_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.tool_waiters
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert((session, id), tx);
        if let Err(prob) = self.engine.ssh_tool(
            session,
            SshTool {
                id,
                operation,
                path,
                other,
                file,
            },
        ) {
            self.tool_waiters
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&(session, id));
            return Err(format_problem(prob));
        }
        let (status, bytes) = rx.await.map_err(|_| "SSH tool channel dropped".to_string())?;
        if status != 0 {
            return Err(format_sftp_status(status));
        }
        Ok(bytes)
    }

    pub async fn sftp_list_dir(&self, session: SessionId, path: String) -> Result<SftpDirListing, String> {
        let raw = self.run_ssh_tool(session, 1, path, String::new(), None).await?;
        let text = String::from_utf8_lossy(&raw);
        let mut lines = text.split('\n');
        let canonical = lines.next().unwrap_or("/").trim().to_string();
        let mut entries = Vec::new();
        for line in lines {
            if line.is_empty() {
                continue;
            }
            let parts: Vec<&str> = line.split('\t').collect();
            if parts.len() < 3 {
                continue;
            }
            let kind = match parts[0] {
                "d" => "dir",
                "f" => "file",
                "l" => "symlink",
                _ => "other",
            };
            let size = parts[1].parse::<u64>().ok();
            let (modified, name) = if parts.len() >= 5 {
                (parts[2].parse::<u64>().ok(), parts[4])
            } else if parts.len() == 4 {
                (parts[2].parse::<u64>().ok(), parts[3])
            } else {
                (None, parts[2])
            };
            let full_path = if canonical == "/" {
                format!("/{name}")
            } else {
                format!("{canonical}/{name}")
            };
            entries.push(SftpEntry {
                name: name.to_string(),
                path: full_path,
                kind: kind.to_string(),
                size,
                modified,
            });
        }
        entries.sort_by(|a, b| {
            let a_dir = a.kind == "dir";
            let b_dir = b.kind == "dir";
            b_dir.cmp(&a_dir).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        Ok(SftpDirListing {
            canonical_path: canonical,
            entries,
        })
    }

    pub async fn sftp_read_text(&self, session: SessionId, remote_path: String) -> Result<RemoteTextSnapshot, String> {
        let tmp_path = std::env::temp_dir().join(format!("fastshell-edit-{}.tmp", rand_nonce()));
        let file = fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .read(true)
            .write(true)
            .open(&tmp_path)
            .map_err(|e| e.to_string())?;
        let res = self
            .run_ssh_tool(session, 4, remote_path.clone(), "snapshot-v1".into(), Some(file))
            .await;
        let _ = fs::remove_file(&tmp_path);
        let raw = res?;
        // snapshot-v1 returns "<64-hex-sha256>\n<file-bytes>"
        if raw.len() < 65 || raw[64] != b'\n' {
            return Err("Malformed remote file snapshot".to_string());
        }
        let digest = String::from_utf8_lossy(&raw[..64]).into_owned();
        let content = std::str::from_utf8(&raw[65..])
            .map_err(|_| "Remote file is binary or non-UTF-8 and cannot be opened in text editor".to_string())?
            .to_string();
        Ok(RemoteTextSnapshot {
            path: remote_path,
            digest,
            content,
        })
    }

    pub async fn sftp_save_text(
        &self,
        session: SessionId,
        remote_path: String,
        expected_digest: String,
        content: String,
    ) -> Result<String, String> {
        let tmp_path = std::env::temp_dir().join(format!("fastshell-save-{}.tmp", rand_nonce()));
        {
            let mut f = fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .open(&tmp_path)
                .map_err(|e| e.to_string())?;
            f.write_all(content.as_bytes()).map_err(|e| e.to_string())?;
            f.flush().map_err(|e| e.to_string())?;
        }
        let file = fs::File::open(&tmp_path).map_err(|e| e.to_string())?;
        let res = self
            .run_ssh_tool(session, 11, remote_path, expected_digest, Some(file))
            .await;
        let _ = fs::remove_file(&tmp_path);
        res?;
        use sha2::{Digest, Sha256};
        let new_digest = Sha256::digest(content.as_bytes());
        let mut hex = String::with_capacity(64);
        for b in new_digest {
            hex.push_str(&format!("{b:02x}"));
        }
        Ok(hex)
    }

    pub async fn sftp_mkdir(&self, session: SessionId, remote_path: String) -> Result<(), String> {
        self.run_ssh_tool(session, 2, remote_path, String::new(), None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_rename(&self, session: SessionId, from_path: String, to_path: String) -> Result<(), String> {
        self.run_ssh_tool(session, 3, from_path, to_path, None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_delete(&self, session: SessionId, remote_path: String) -> Result<(), String> {
        self.run_ssh_tool(session, 6, remote_path, String::new(), None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_download(
        &self,
        session: SessionId,
        remote_path: String,
        local_path: String,
    ) -> Result<(), String> {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .read(true)
            .write(true)
            .open(&local_path)
            .map_err(|e| e.to_string())?;
        let _ = file.seek(SeekFrom::Start(0));
        self.run_ssh_tool(session, 4, remote_path, String::new(), Some(file))
            .await
            .map(|_| ())
    }

    pub async fn sftp_upload(
        &self,
        session: SessionId,
        local_path: String,
        remote_path: String,
    ) -> Result<(), String> {
        let mut file = fs::File::open(&local_path).map_err(|e| e.to_string())?;
        let mut probe = [0u8; 1];
        let _ = file.read(&mut probe);
        let _ = file.seek(SeekFrom::Start(0));
        self.run_ssh_tool(session, 5, remote_path, "pipeline-v1".into(), Some(file))
            .await
            .map(|_| ())
    }

    pub async fn probe_metrics(&self, session: SessionId) -> Result<ServerMetricsSnapshot, String> {
        let raw = self
            .run_ssh_tool(session, 0, String::new(), String::new(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let mut snap = ServerMetricsSnapshot {
            cpu_counters: Vec::new(),
            mem_used_bytes: None,
            mem_total_bytes: None,
            disk_used_bytes: None,
            disk_total_bytes: None,
            uptime_seconds: None,
            net_interfaces: Vec::new(),
        };
        for line in text.lines() {
            let parts: Vec<&str> = line.split('\t').collect();
            match parts.first().copied() {
                Some("cpu") => {
                    snap.cpu_counters = parts[1..]
                        .iter()
                        .filter_map(|v| v.parse::<u64>().ok())
                        .collect();
                }
                Some("mem") if parts.len() >= 3 => {
                    snap.mem_used_bytes = parts[1].parse::<u64>().ok();
                    snap.mem_total_bytes = parts[2].parse::<u64>().ok();
                }
                Some("disk") if parts.len() >= 3 => {
                    snap.disk_used_bytes = parts[1].parse::<u64>().ok();
                    snap.disk_total_bytes = parts[2].parse::<u64>().ok();
                }
                Some("uptime") if parts.len() >= 2 => {
                    snap.uptime_seconds = Some(parts[1].to_string());
                }
                Some("net") if parts.len() >= 4 => {
                    if let (Ok(rx), Ok(tx)) = (parts[2].parse::<u64>(), parts[3].parse::<u64>()) {
                        snap.net_interfaces.push((parts[1].to_string(), rx, tx));
                    }
                }
                _ => {}
            }
        }
        Ok(snap)
    }

    pub async fn probe_facts(&self, session: SessionId) -> Result<ServerFactsSnapshot, String> {
        let raw = self
            .run_ssh_tool(session, 8, String::new(), String::new(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let mut fields = HashMap::new();
        for line in text.lines() {
            if let Some((k, v)) = line.split_once('\t') {
                fields.insert(k.to_string(), v.to_string());
            }
        }
        Ok(ServerFactsSnapshot { fields })
    }
}

pub fn list_local_directory(dir_path: Option<String>) -> Result<SftpDirListing, String> {
    let target = dir_path
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var("USERPROFILE")
                .or_else(|_| std::env::var("HOME"))
                .map(PathBuf::from)
                .unwrap_or_else(|_| PathBuf::from("."))
        });

    let canonical = fs::canonicalize(&target).unwrap_or_else(|_| target.clone());
    let mut entries = Vec::new();
    for item in fs::read_dir(&canonical).map_err(|e| e.to_string())? {
        let Ok(item) = item else { continue };
        let name = item.file_name().to_string_lossy().into_owned();
        let full = item.path();
        let meta = fs::symlink_metadata(&full);
        let (kind, size, modified) = match meta {
            Ok(m) => {
                let k = if m.file_type().is_symlink() {
                    "symlink"
                } else if m.is_dir() {
                    "dir"
                } else if m.is_file() {
                    "file"
                } else {
                    "other"
                };
                let sz = m.is_file().then(|| m.len());
                let mtime = m
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs());
                (k, sz, mtime)
            }
            Err(_) => ("other", None, None),
        };
        entries.push(SftpEntry {
            name,
            path: full.to_string_lossy().into_owned(),
            kind: kind.to_string(),
            size,
            modified,
        });
    }
    entries.sort_by(|a, b| {
        let a_dir = a.kind == "dir";
        let b_dir = b.kind == "dir";
        b_dir
            .cmp(&a_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok(SftpDirListing {
        canonical_path: normalize_win_verbatim_prefix(&canonical),
        entries,
    })
}

fn normalize_win_verbatim_prefix(path: &Path) -> String {
    let raw = path.to_string_lossy().into_owned();
    raw.strip_prefix(r"\\?\").map(str::to_owned).unwrap_or(raw)
}

fn clamp_size(rows: u16, cols: u16) -> Size {
    Size {
        rows: rows.clamp(2, 512),
        cols: cols.clamp(10, 512),
        pixel_width: 0,
        pixel_height: 0,
    }
}

fn parse_ssh_auth(mode: &str) -> SshAuth {
    match mode {
        "privateKey" => SshAuth::PrivateKey,
        "agent" => SshAuth::Agent,
        "keyboardInteractive" => SshAuth::KeyboardInteractive,
        _ => SshAuth::Password,
    }
}

fn default_ssh_agent_path() -> String {
    #[cfg(windows)]
    {
        std::env::var("SSH_AUTH_SOCK").unwrap_or_else(|_| r"\\.\pipe\openssh-ssh-agent".to_string())
    }
    #[cfg(not(windows))]
    {
        std::env::var("SSH_AUTH_SOCK").unwrap_or_default()
    }
}

fn parse_keyboard_prompt_payload(mut bytes: &[u8]) -> (String, Vec<KeyboardQuestion>) {
    let read_u16_str = |buf: &mut &[u8]| -> Option<String> {
        if buf.len() < 2 {
            return None;
        }
        let len = u16::from_be_bytes([buf[0], buf[1]]) as usize;
        *buf = &buf[2..];
        if buf.len() < len {
            return None;
        }
        let s = String::from_utf8_lossy(&buf[..len]).into_owned();
        *buf = &buf[len..];
        Some(s)
    };
    let _name = read_u16_str(&mut bytes).unwrap_or_default();
    let instructions = read_u16_str(&mut bytes).unwrap_or_default();
    let mut questions = Vec::new();
    if !bytes.is_empty() {
        let count = bytes[0] as usize;
        bytes = &bytes[1..];
        for _ in 0..count {
            if bytes.is_empty() {
                break;
            }
            let echo = bytes[0] != 0;
            bytes = &bytes[1..];
            if let Some(prompt) = read_u16_str(&mut bytes) {
                questions.push(KeyboardQuestion { prompt, echo });
            }
        }
    }
    (instructions, questions)
}

fn format_problem(p: Problem) -> String {
    match p {
        Problem::Invalid => "Invalid terminal parameter".into(),
        Problem::Closed => "Session is closed".into(),
        Problem::NotFound => "Session not found".into(),
        Problem::Limit => "Maximum concurrent sessions reached".into(),
        Problem::WouldBlock => "Terminal input buffer is full".into(),
        Problem::Busy => "Channel is busy".into(),
        Problem::System => "Operating system error".into(),
        Problem::Unavailable => "Feature unavailable on this session".into(),
        Problem::SshKey(k) => format!("SSH private key error: {k:?}"),
    }
}

fn format_failure(f: Failure) -> String {
    match f {
        Failure::Start => "Failed to launch terminal process".into(),
        Failure::Read | Failure::Write | Failure::Resize => "Terminal I/O error".into(),
        Failure::OutputStalled | Failure::DrainTimedOut => "Terminal stream timed out".into(),
        Failure::Internal => "Internal engine error".into(),
        Failure::SshConnect => "Unable to connect to SSH server".into(),
        Failure::SshHostRejected => "Host key verification rejected".into(),
        Failure::SshPromptExpired => "Authentication prompt timed out".into(),
        Failure::SshAuthRejected => "SSH authentication failed".into(),
        Failure::SshShellRejected => "Remote shell request was rejected".into(),
        Failure::SshTransportLost => "SSH connection lost".into(),
        Failure::SshHostChanged => "WARNING: Remote SSH host key has changed!".into(),
        Failure::SshAlgorithm => "Unsupported SSH host key or cipher algorithm".into(),
        Failure::SshKey(k) => format!("SSH key error: {k:?}"),
        Failure::SshAgentUnavailable => "SSH Agent is unavailable or refused signing".into(),
        Failure::MoshBootstrap | Failure::MoshClient => "Mosh bootstrap failed".into(),
    }
}

fn format_sftp_status(code: i32) -> String {
    match code {
        1 => "SFTP subsystem unavailable".into(),
        2 => "Remote SFTP operation timed out".into(),
        3 => "Permission denied on remote server".into(),
        4 => "Destination path already exists".into(),
        5 => "Invalid SFTP path or response".into(),
        6 => "Remote file or directory does not exist".into(),
        7 => "Local file I/O error".into(),
        8 => "Operation refused by remote SFTP server".into(),
        9 => "Operation cancelled".into(),
        10 => "Remote file was modified concurrently (conflict detected)".into(),
        11 => "Source file changed during transfer".into(),
        _ => format!("SFTP operation failed (code {code})"),
    }
}

fn rand_nonce() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}
