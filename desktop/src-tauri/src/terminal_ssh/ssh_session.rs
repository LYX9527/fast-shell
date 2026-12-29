//! Local PTY, Multi-Hop SSH Routing, Ephemeral Tunnels, SOCKS5 Pool, Challenge Replies & Recording.

use super::parsers::{
    clamp_size, default_ssh_agent_path, format_problem, normalize_ssh_host, parse_ssh_auth,
};
use super::{
    EphemeralTunnel, HopAutoAuth, SessionMeta, SessionRecording, SharedSocks5Entry,
    Socks5ProxyLease, TerminalManager, CUSTOM_SESSION_ID_BASE,
};
use crate::vault::{ConnectionProfile, SecretVault};
use fastshell_engine::{SessionId, SshEndpoint};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::oneshot;

/// Builds a route-scoped `known_hosts` lookup key:
/// - Direct hop (`prior_hops` empty): `"host:port"` (100% backward-compatible with existing `desktop_known_hosts.json`)
/// - Tunneled hop (`prior_hops` non-empty): `"via:hop1:22->hop2:22->10.0.0.10:22"` (isolates private IPs across bastions!)
pub(super) fn build_route_scoped_known_host_key(
    prior_host_ports: &[String],
    target_host_port: &str,
) -> (String, String) {
    let clean_target = target_host_port.trim().to_ascii_lowercase();
    if prior_host_ports.is_empty() {
        (clean_target, target_host_port.to_string())
    } else {
        let chain: Vec<String> = prior_host_ports
            .iter()
            .map(|h| h.trim().to_ascii_lowercase())
            .collect();
        let known_key = format!("via:{}->{clean_target}", chain.join("->"));
        let display = format!("{} (via {})", target_host_port, prior_host_ports.join(" -> "));
        (known_key, display)
    }
}

impl TerminalManager {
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
                    profile_id: None,
                    connected: true,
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

    pub(super) fn build_ssh_route_and_hops(
        &self,
        profile: &ConnectionProfile,
    ) -> Result<(Vec<SshEndpoint>, Vec<HopAutoAuth>), String> {
        const MAX_JUMP_HOPS: usize = 3;
        let mut route = Vec::new();
        let mut auto_hops = Vec::new();

        let append_inline_hop = |hop: &crate::vault::SshHopConfig,
                                 owner_id: &str,
                                 idx: usize,
                                 route: &mut Vec<SshEndpoint>,
                                 auto_hops: &mut Vec<HopAutoAuth>| {
            let norm_host = normalize_ssh_host(&hop.host);
            let port = if hop.port == 0 { 22 } else { hop.port };
            let auth = parse_ssh_auth(&hop.auth_type);
            route.push(SshEndpoint {
                host: norm_host.clone(),
                port,
                user: hop.user.trim().to_string(),
                auth,
            });
            let secret_key = if !hop.secret_id.is_empty() {
                hop.secret_id.clone()
            } else {
                format!("profile:{owner_id}:hop{idx}")
            };
            let pw = SecretVault::get(&format!("{secret_key}:password"))
                .ok()
                .flatten();
            let pp = SecretVault::get(&format!("{secret_key}:passphrase"))
                .ok()
                .flatten();
            let host_port = format!("{norm_host}:{port}");
            let priors: Vec<String> = auto_hops.iter().map(|h| h.host_port.clone()).collect();
            let (known_host_key, display_label) =
                build_route_scoped_known_host_key(&priors, &host_port);
            auto_hops.push(HopAutoAuth {
                host_port,
                known_host_key,
                display_label,
                password: pw,
                private_key_path: (!hop.private_key_path.is_empty())
                    .then(|| hop.private_key_path.clone()),
                passphrase: pp,
                agent_path: (!hop.agent_path.is_empty()).then(|| hop.agent_path.clone()),
                tried_auto: false,
            });
        };

        let append_profile_endpoint = |p: &ConnectionProfile,
                                       route: &mut Vec<SshEndpoint>,
                                       auto_hops: &mut Vec<HopAutoAuth>| {
            let norm_host = normalize_ssh_host(&p.host);
            let port = if p.port == 0 { 22 } else { p.port };
            route.push(SshEndpoint {
                host: norm_host.clone(),
                port,
                user: p.user.trim().to_string(),
                auth: parse_ssh_auth(&p.auth_mode),
            });
            let pw = SecretVault::get(&format!("profile:{}:password", p.id))
                .ok()
                .flatten();
            let pp = SecretVault::get(&format!("profile:{}:passphrase", p.id))
                .ok()
                .flatten();
            let agent_opt = p.options.get("agentPath").cloned().unwrap_or_default();
            let host_port = format!("{norm_host}:{port}");
            let priors: Vec<String> = auto_hops.iter().map(|h| h.host_port.clone()).collect();
            let (known_host_key, display_label) =
                build_route_scoped_known_host_key(&priors, &host_port);
            auto_hops.push(HopAutoAuth {
                host_port,
                known_host_key,
                display_label,
                password: pw,
                private_key_path: (!p.file_path.is_empty()).then(|| p.file_path.clone()),
                passphrase: pp,
                agent_path: (!agent_opt.is_empty()).then_some(agent_opt),
                tried_auto: false,
            });
        };

        if !profile.ssh_hops.is_empty() {
            for (idx, hop) in profile.ssh_hops.iter().take(MAX_JUMP_HOPS).enumerate() {
                append_inline_hop(hop, &profile.id, idx, &mut route, &mut auto_hops);
            }
        } else if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let all_profiles = self.store.load_profiles();
            let mut visited = HashSet::new();
            if !profile.id.is_empty() {
                visited.insert(profile.id.clone());
            }
            let mut jump_chain: Vec<ConnectionProfile> = Vec::new();
            let mut cur_id = profile.ssh_tunnel_profile_id.trim().to_string();
            while !cur_id.is_empty() {
                if !visited.insert(cur_id.clone()) {
                    return Err("SSH jump host chain contains a cycle".into());
                }
                if jump_chain.len() >= MAX_JUMP_HOPS {
                    break;
                }
                let jp = all_profiles
                    .iter()
                    .find(|p| p.id == cur_id && p.kind == "ssh")
                    .ok_or_else(|| format!("SSH jump profile '{cur_id}' not found"))?
                    .clone();
                let next_id = if jp.ssh_hops.is_empty() {
                    jp.ssh_tunnel_profile_id.trim().to_string()
                } else {
                    String::new()
                };
                jump_chain.push(jp);
                cur_id = next_id;
            }
            jump_chain.reverse();
            for jp in &jump_chain {
                if !jp.ssh_hops.is_empty() {
                    for (idx, hop) in jp.ssh_hops.iter().enumerate() {
                        if route.len() >= MAX_JUMP_HOPS {
                            break;
                        }
                        append_inline_hop(hop, &jp.id, idx, &mut route, &mut auto_hops);
                    }
                }
                if route.len() < MAX_JUMP_HOPS {
                    append_profile_endpoint(jp, &mut route, &mut auto_hops);
                }
            }
        }

        append_profile_endpoint(profile, &mut route, &mut auto_hops);
        Ok((route, auto_hops))
    }

    pub(super) fn open_ssh_internal(
        &self,
        profile: &ConnectionProfile,
        rows: u16,
        cols: u16,
        wait_started: bool,
    ) -> Result<(SessionId, Option<oneshot::Receiver<Result<(), String>>>), String> {
        let size = clamp_size(rows, cols);
        let (route, auto_hops) = self.build_ssh_route_and_hops(profile)?;

        let (tx, rx) = if wait_started {
            let (t, r) = oneshot::channel();
            (Some(t), Some(r))
        } else {
            (None, None)
        };

        let route_opts = fastshell_engine::SshRouteOptions {
            proxy_url: profile
                .options
                .get("proxyUrl")
                .cloned()
                .filter(|s| !s.trim().is_empty()),
            agent_forwarding: profile
                .options
                .get("agentForwarding")
                .map(|v| v == "true" || v == "1")
                .unwrap_or(false),
        };
        let sid = self
            .engine
            .open_ssh_route_with_options(route, size, route_opts)
            .map_err(format_problem)?;
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sid,
                SessionMeta {
                    is_remote: true,
                    profile_id: (!profile.id.is_empty()).then(|| profile.id.clone()),
                    connected: false,
                    hops: auto_hops,
                    forwards: Vec::new(),
                    started_tx: tx,
                    recording: None,
                },
            );
        Ok((sid, rx))
    }

    /// Establishes an automatic background SSH `127.0.0.1:0` tunnel for database/service sessions.
    /// Reuses an existing active interactive SSH session for the same `ssh_profile_id` whenever available!
    pub async fn open_ephemeral_tunnel(
        self: &Arc<Self>,
        ssh_profile_id: &str,
        remote_host: &str,
        remote_port: u16,
    ) -> Result<EphemeralTunnel, String> {
        let clean_target_host = normalize_ssh_host(remote_host);
        let target_host = if clean_target_host.is_empty() {
            remote_host.trim().to_string()
        } else {
            clean_target_host
        };

        // 1. Prefer reusing an already-connected interactive SSH session for `ssh_profile_id`
        let existing_sid = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .iter()
                .find(|(_, meta)| {
                    meta.is_remote
                        && meta.connected
                        && meta.profile_id.as_deref() == Some(ssh_profile_id)
                })
                .map(|(&sid, _)| sid)
        };
        if let Some(active_sid) = existing_sid {
            if let Ok(rule) = self.start_forward(
                active_sid,
                "local",
                0,
                target_host.clone(),
                remote_port,
                false,
            ) {
                return Ok(EphemeralTunnel {
                    engine: Arc::clone(self),
                    ssh_session: active_sid,
                    forward_id: rule.id,
                    local_port: rule.listen_port,
                    owns_session: false,
                });
            }
        }

        // 2. Fallback: open a background headless SSH session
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
                    return Err("SSH tunnel handshake timed out (if this bastion requires 2FA or interactive host-key trust, open its SSH terminal tab first)".to_string());
                }
            }
        }

        let rule = self
            .start_forward(sid, "local", 0, target_host, remote_port, false)
            .map_err(|e| {
                let _ = self.engine.close(sid);
                format!("Failed to bind local SSH tunnel port: {e}")
            })?;

        Ok(EphemeralTunnel {
            engine: Arc::clone(self),
            ssh_session: sid,
            forward_id: rule.id,
            local_port: rule.listen_port,
            owns_session: true,
        })
    }

    /// Acquires (or reuses via reference counting) an ephemeral local SOCKS5 dynamic proxy (`127.0.0.1:<port>`)
    /// bridged over the specified SSH profile (`engine.start_dynamic_forward(session, rule_id, false, 0)`).
    pub async fn acquire_ssh_socks5_proxy(
        self: &Arc<Self>,
        ssh_profile_id: &str,
    ) -> Result<(u64, i32, String), String> {
        let pid = ssh_profile_id.trim();
        if pid.is_empty() {
            return Err("SSH profile ID is required for SOCKS5 proxy".into());
        }

        // 1. Check reference-counted SOCKS5 pool first
        {
            let mut pool = self.socks5_pool.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(entry) = pool.get_mut(pid) {
                let alive = self
                    .engine
                    .forward_status(entry.ssh_session, entry.forward_id)
                    .is_ok_and(|st| !st.stopping);
                if alive {
                    entry.ref_count = entry.ref_count.saturating_add(1);
                    let port = entry.local_port;
                    return Ok((
                        entry.ssh_session,
                        entry.forward_id,
                        format!("127.0.0.1:{port}"),
                    ));
                }
                pool.remove(pid);
            }
        }

        // 2. Reuse active interactive SSH session for `pid` if connected
        let existing_sid = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .iter()
                .find(|(_, meta)| {
                    meta.is_remote && meta.connected && meta.profile_id.as_deref() == Some(pid)
                })
                .map(|(&sid, _)| sid)
        };

        let (sid, owns_session) = if let Some(active_sid) = existing_sid {
            (active_sid, false)
        } else {
            let profiles = self.store.load_profiles();
            let ssh_profile = profiles
                .iter()
                .find(|p| p.id == pid && p.kind == "ssh")
                .ok_or_else(|| format!("SSH tunnel profile '{pid}' not found"))?;
            let (new_sid, rx_opt) = self.open_ssh_internal(ssh_profile, 24, 80, true)?;
            if let Some(rx) = rx_opt {
                match tokio::time::timeout(Duration::from_secs(60), rx).await {
                    Ok(Ok(Ok(()))) => {}
                    Ok(Ok(Err(e))) => {
                        let _ = self.engine.close(new_sid);
                        return Err(format!("SSH SOCKS5 tunnel handshake failed: {e}"));
                    }
                    _ => {
                        let _ = self.engine.close(new_sid);
                        return Err("SSH SOCKS5 tunnel handshake timed out (open its SSH terminal tab first if interactive auth is required)".into());
                    }
                }
            }
            (new_sid, true)
        };

        let rule = self
            .start_forward(sid, "dynamic", 0, String::new(), 0, false)
            .map_err(|e| {
                if owns_session {
                    let _ = self.engine.close(sid);
                }
                format!("Failed to start SSH dynamic SOCKS5 forward: {e}")
            })?;

        let port = rule.listen_port;
        let mut pool = self.socks5_pool.lock().unwrap_or_else(|e| e.into_inner());
        pool.insert(
            pid.to_string(),
            SharedSocks5Entry {
                ssh_session: sid,
                forward_id: rule.id,
                local_port: port,
                owns_session,
                ref_count: 1,
            },
        );
        Ok((sid, rule.id, format!("127.0.0.1:{port}")))
    }

    pub async fn acquire_ssh_socks5_lease(
        self: &Arc<Self>,
        ssh_profile_id: &str,
    ) -> Result<Socks5ProxyLease, String> {
        let (ssh_session, forward_id, proxy_addr) =
            self.acquire_ssh_socks5_proxy(ssh_profile_id).await?;
        Ok(Socks5ProxyLease {
            mgr: Arc::clone(self),
            profile_id: ssh_profile_id.trim().to_string(),
            ssh_session,
            forward_id,
            proxy_addr,
        })
    }

    pub fn release_ssh_socks5_proxy(&self, ssh_profile_id: &str) {
        let removed = {
            let mut pool = self.socks5_pool.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(entry) = pool.get_mut(ssh_profile_id.trim()) {
                if entry.ref_count > 1 {
                    entry.ref_count -= 1;
                    None
                } else {
                    pool.remove(ssh_profile_id.trim())
                }
            } else {
                None
            }
        };
        if let Some(entry) = removed {
            let _ = self.stop_forward(entry.ssh_session, entry.forward_id);
            if entry.owns_session {
                let _ = self.engine.close(entry.ssh_session);
            }
        }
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
                        let known_key = self
                            .sessions
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .get(&session)
                            .and_then(|m| m.hops.get(hop as usize))
                            .map(|h| h.known_host_key.clone());
                        if let Some(khk) = known_key {
                            let _ = self.store.record_known_host(&khk, &fp);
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
                let raw_bytes = if let Some(path) = key_path.filter(|s| !s.is_empty()) {
                    crate::ssh_ops_vault::load_private_key_bytes_from_path_or_vault(&path)?
                } else {
                    secret.unwrap_or_default().into_bytes()
                };
                let (key_bytes, pass_bytes) =
                    crate::ssh_ops_vault::normalize_private_key_for_auth(
                        &raw_bytes,
                        passphrase.as_deref(),
                    )?;
                self.engine
                    .ssh_private_key(session, challenge_id, &key_bytes, &pass_bytes)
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
        if session >= CUSTOM_SESSION_ID_BASE {
            let guard = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let handle = guard
                .get(&session)
                .ok_or_else(|| "Session not found".to_string())?;
            return handle.write(data);
        }
        self.engine.write(session, data).map_err(format_problem)
    }

    pub fn broadcast_write(&self, sessions: &[SessionId], data: &[u8]) -> Result<usize, String> {
        let mut delivered = 0;
        let mut engine_session_ids = Vec::new();
        {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let custom_guard = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            for &sid in sessions {
                if sid >= CUSTOM_SESSION_ID_BASE {
                    if let Some(ch) = custom_guard.get(&sid) {
                        if ch.write(data).is_ok() {
                            delivered += 1;
                        }
                    }
                } else if guard.contains_key(&sid) {
                    engine_session_ids.push(sid);
                }
            }
        }
        for sid in engine_session_ids {
            if self.engine.write(sid, data).is_ok() {
                delivered += 1;
            }
        }
        Ok(delivered)
    }

    pub fn resize(&self, session: SessionId, rows: u16, cols: u16) -> Result<(), String> {
        if session >= CUSTOM_SESSION_ID_BASE {
            let guard = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(handle) = guard.get(&session) {
                return handle.resize(rows.clamp(2, 512), cols.clamp(10, 512));
            }
            return Ok(());
        }
        self.engine
            .resize(session, clamp_size(rows, cols))
            .map_err(format_problem)
    }

    pub fn close(&self, session: SessionId) -> Result<(), String> {
        if session >= CUSTOM_SESSION_ID_BASE {
            if let Some(handle) = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&session)
            {
                handle.close();
            }
            return Ok(());
        }
        self.engine.close(session).map_err(format_problem)
    }

    pub fn start_recording(&self, session: SessionId, rows: u16, cols: u16) -> Result<(), String> {
        if session >= CUSTOM_SESSION_ID_BASE {
            let mut custom = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let h = custom
                .get_mut(&session)
                .ok_or_else(|| "Terminal session not found".to_string())?;
            h.recording = Some(SessionRecording {
                started_at: Instant::now(),
                cols,
                rows,
                events: Vec::new(),
            });
            return Ok(());
        }
        let mut sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let meta = sessions
            .get_mut(&session)
            .ok_or_else(|| "Terminal session not found".to_string())?;
        meta.recording = Some(SessionRecording {
            started_at: Instant::now(),
            cols,
            rows,
            events: Vec::new(),
        });
        Ok(())
    }

    pub fn stop_recording(&self, session: SessionId) -> Result<String, String> {
        let rec = if session >= CUSTOM_SESSION_ID_BASE {
            let mut custom = self
                .custom_sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let h = custom
                .get_mut(&session)
                .ok_or_else(|| "Terminal session not found".to_string())?;
            h.recording
                .take()
                .ok_or_else(|| "No active recording on this session".to_string())?
        } else {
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
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn route_scoped_known_host_keys_isolate_private_ips_behind_jump_hosts() {
        let (direct_key, direct_lbl) = build_route_scoped_known_host_key(&[], "10.0.0.10:22");
        assert_eq!(direct_key, "10.0.0.10:22");
        assert_eq!(direct_lbl, "10.0.0.10:22");

        let (via_a_key, via_a_lbl) = build_route_scoped_known_host_key(
            &["bastion-a.corp:22".to_string()],
            "10.0.0.10:22",
        );
        let (via_b_key, _) = build_route_scoped_known_host_key(
            &["bastion-b.corp:22".to_string()],
            "10.0.0.10:22",
        );
        assert_eq!(via_a_key, "via:bastion-a.corp:22->10.0.0.10:22");
        assert_eq!(via_a_lbl, "10.0.0.10:22 (via bastion-a.corp:22)");
        assert_ne!(via_a_key, via_b_key);
        assert_ne!(via_a_key, direct_key);
    }
}
