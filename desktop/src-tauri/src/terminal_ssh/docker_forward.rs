//! SSH Port Forwarding, Tool Multiplexer, Remote Docker Management, Agent Exec & Local FS Helpers.

use super::parsers::{
    clamp_size, format_problem, format_sftp_status, normalize_win_verbatim_prefix,
};
use super::{
    AgentExecOutput, DockerContainerItem, DockerContainerPage, ForwardRuleInfo, ForwardRuleSpec,
    ServerFactsSnapshot, SessionMeta, SftpDirListing, SftpEntry, TerminalManager,
};
use fastshell_engine::{Problem, SessionId, SshTool};
use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};
use tokio::sync::oneshot;

impl TerminalManager {
    pub fn start_forward(
        &self,
        session: SessionId,
        kind: &str,
        local_port: u16,
        target_host: String,
        target_port: u16,
        ipv6: bool,
    ) -> Result<ForwardRuleInfo, String> {
        let id = self.next_forward_id.fetch_add(1, Ordering::Relaxed);
        let bound_port = match kind {
            "local" => self
                .engine
                .start_forward(session, id, ipv6, local_port, target_host.clone(), target_port)
                .map_err(format_problem)?,
            "dynamic" => self
                .engine
                .start_dynamic_forward(session, id, ipv6, local_port)
                .map_err(format_problem)?,
            "remote" => {
                // remote forward: `target_port` is remote listen port, `local_port` is local destination port
                self.engine
                    .start_remote_forward(session, id, ipv6, target_port, local_port)
                    .map_err(format_problem)?;
                target_port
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

    pub(super) async fn run_ssh_tool(
        &self,
        session: SessionId,
        operation: i32,
        path: String,
        other: String,
        mut file: Option<fs::File>,
    ) -> Result<Vec<u8>, String> {
        let should_wait_lane = !matches!(operation, 0 | 8);
        let deadline = Instant::now() + Duration::from_secs(30);

        let id = loop {
            let candidate_id = self.next_tool_id.fetch_add(1, Ordering::Relaxed);
            let (tx, rx) = oneshot::channel();
            self.tool_waiters
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert((session, candidate_id), tx);

            let file_for_attempt = match file.as_ref() {
                Some(f) => match f.try_clone() {
                    Ok(cloned) => Some(cloned),
                    Err(e) => {
                        self.tool_waiters
                            .lock()
                            .unwrap_or_else(|err| err.into_inner())
                            .remove(&(session, candidate_id));
                        return Err(format!("Local file handle error: {e}"));
                    }
                },
                None => None,
            };

            match self.engine.ssh_tool(
                session,
                SshTool {
                    id: candidate_id,
                    operation,
                    path: path.clone(),
                    other: other.clone(),
                    file: file_for_attempt,
                },
            ) {
                Ok(()) => {
                    // Release our caller handle immediately so only the engine owns an open OS handle.
                    // On Windows, this guarantees zero open handles remain once rx.await resolves.
                    drop(file.take());
                    let (status, bytes) = rx
                        .await
                        .map_err(|_| "SSH tool channel dropped".to_string())?;
                    if status != 0 {
                        return Err(format_sftp_status(status));
                    }
                    return Ok(bytes);
                }
                Err(Problem::Busy | Problem::Limit)
                    if should_wait_lane && Instant::now() < deadline =>
                {
                    self.tool_waiters
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&(session, candidate_id));
                    drop(rx);
                    tokio::time::sleep(Duration::from_millis(65)).await;
                }
                Err(prob) => {
                    self.tool_waiters
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&(session, candidate_id));
                    return Err(format_problem(prob));
                }
            }
        };
        #[allow(unreachable_code)]
        Err(format!("Unreachable tool state {id}"))
    }

    pub fn cancel_active_tools(&self, session: SessionId) -> usize {
        let ids: Vec<i32> = self
            .tool_waiters
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .keys()
            .filter_map(|&(sid, tid)| (sid == session).then_some(tid))
            .collect();
        let mut cancelled = 0;
        for tid in ids {
            if self.engine.cancel_ssh_tool(session, tid).is_ok() {
                cancelled += 1;
            }
        }
        cancelled
    }

    pub async fn docker_probe(&self, session: SessionId) -> Result<Option<String>, String> {
        for attempt in 0..4 {
            match self
                .run_ssh_tool(session, 12, String::new(), String::new(), None)
                .await
            {
                Ok(raw) => {
                    let s = String::from_utf8_lossy(&raw).trim().to_string();
                    if s == "system" || s == "rootless" {
                        return Ok(Some(s));
                    }
                    return Ok(None);
                }
                Err(e) if attempt < 3 && e.contains("busy") => {
                    tokio::time::sleep(Duration::from_millis(350)).await;
                }
                Err(_) => return Ok(None),
            }
        }
        Ok(None)
    }

    pub async fn docker_list(
        &self,
        session: SessionId,
        socket: String,
        offset: usize,
    ) -> Result<DockerContainerPage, String> {
        let aligned = (offset / 20) * 20;
        let raw = self
            .run_ssh_tool(session, 13, aligned.to_string(), socket.clone(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let mut rows = Vec::new();
        let mut saw_end = false;
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if trimmed == "FASTSHELL_DOCKER_END" {
                saw_end = true;
                break;
            }
            if let Ok(arr) = serde_json::from_str::<Vec<String>>(trimmed) {
                if arr.len() >= 5 {
                    rows.push(DockerContainerItem {
                        id: arr[0].clone(),
                        name: arr[1].clone(),
                        state: arr[2].clone(),
                        running_for: arr[3].clone(),
                        status: arr[4].clone(),
                    });
                }
            }
        }
        if !saw_end && rows.is_empty() {
            return Err("Docker container list did not complete cleanly".into());
        }
        // When offset > 0, docker.rs emits 1 overlap row + up to 20 items + 1 lookahead row
        if aligned > 0 && !rows.is_empty() {
            rows.remove(0);
        }
        let has_more = rows.len() > 20;
        if has_more {
            rows.truncate(20);
        }
        Ok(DockerContainerPage {
            socket,
            containers: rows,
            has_more,
            next_offset: aligned + 20,
        })
    }

    pub async fn docker_inspect(
        &self,
        session: SessionId,
        socket: String,
        container_id: String,
    ) -> Result<serde_json::Value, String> {
        let raw = self
            .run_ssh_tool(session, 14, container_id, socket, None)
            .await?;
        serde_json::from_slice(&raw).map_err(|e| format!("Invalid Docker inspect JSON: {e}"))
    }

    pub async fn docker_action(
        &self,
        session: SessionId,
        socket: String,
        container_id: String,
        action: &str,
    ) -> Result<String, String> {
        let op = match action {
            "start" => 15,
            "stop" => 16,
            "restart" => 21,
            _ => return Err(format!("Unsupported Docker action: {action}")),
        };
        let raw = self
            .run_ssh_tool(session, op, container_id, socket, None)
            .await?;
        Ok(String::from_utf8_lossy(&raw).trim().to_string())
    }

    pub async fn docker_stats(
        &self,
        session: SessionId,
        socket: String,
    ) -> Result<serde_json::Value, String> {
        let raw = self
            .run_ssh_tool(session, 22, String::new(), socket, None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let mut by_id = serde_json::Map::new();
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };
            let id = val
                .get("ID")
                .or_else(|| val.get("Container"))
                .or_else(|| val.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            let name = val
                .get("Name")
                .or_else(|| val.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .trim_start_matches('/');
            let cpu_percent = val
                .get("CPUPerc")
                .or_else(|| val.get("cpuPercent"))
                .and_then(|v| v.as_str())
                .unwrap_or("0.00%");
            let mem_usage = val
                .get("MemUsage")
                .or_else(|| val.get("memUsage"))
                .and_then(|v| v.as_str())
                .unwrap_or("0B / 0B");
            let mem_percent = val
                .get("MemPerc")
                .or_else(|| val.get("memPercent"))
                .and_then(|v| v.as_str())
                .unwrap_or("0.00%");
            let stat_obj = serde_json::json!({
                "id": id,
                "name": name,
                "cpuPercent": cpu_percent,
                "memUsage": mem_usage,
                "memPercent": mem_percent,
                "netIo": val.get("NetIO").and_then(|v| v.as_str()).unwrap_or(""),
                "blockIo": val.get("BlockIO").and_then(|v| v.as_str()).unwrap_or(""),
                "pids": val.get("PIDs").and_then(|v| v.as_str()).unwrap_or(""),
            });
            if !id.is_empty() {
                by_id.insert(id.to_string(), stat_obj.clone());
            }
            if !name.is_empty() && !by_id.contains_key(name) {
                by_id.insert(name.to_string(), stat_obj);
            }
        }
        Ok(serde_json::Value::Object(by_id))
    }

    pub fn open_docker_stream(
        &self,
        parent_session: SessionId,
        container_id: String,
        socket: String,
        interactive: bool,
        rows: u16,
        cols: u16,
    ) -> Result<SessionId, String> {
        let sid = self
            .engine
            .open_docker(
                parent_session,
                clamp_size(rows, cols),
                interactive,
                &container_id,
                &socket,
            )
            .map_err(format_problem)?;
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sid,
                SessionMeta {
                    is_remote: true,
                    profile_id: None,
                    connected: false,
                    hops: Vec::new(),
                    forwards: Vec::new(),
                    started_tx: None,
                    recording: None,
                },
            );
        Ok(sid)
    }

    pub async fn ssh_agent_exec(
        &self,
        session: SessionId,
        argv: Vec<String>,
    ) -> Result<AgentExecOutput, String> {
        if argv.is_empty() {
            return Err("Command argv cannot be empty".into());
        }
        let json_argv = serde_json::to_string(&argv).map_err(|e| e.to_string())?;
        let raw = self
            .run_ssh_tool(session, 17, json_argv, "user-approved".into(), None)
            .await?;
        if raw.len() < 7 {
            return Err("Malformed agent_exec response frame".into());
        }
        let exit_code = i32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]);
        let flags = raw[4];
        let stdout_len = u16::from_be_bytes([raw[5], raw[6]]) as usize;
        let payload = &raw[7..];
        let split_at = stdout_len.min(payload.len());
        let stdout = String::from_utf8_lossy(&payload[..split_at]).into_owned();
        let stderr = String::from_utf8_lossy(&payload[split_at..]).into_owned();
        Ok(AgentExecOutput {
            exit_code,
            stdout,
            stderr,
            truncated: flags != 0,
        })
    }

    pub async fn ssh_agent_exec_for_profile(
        &self,
        profile: &crate::vault::ConnectionProfile,
        argv: Vec<String>,
    ) -> Result<AgentExecOutput, String> {
        let existing_sid = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .iter()
                .find(|(_, meta)| {
                    meta.is_remote
                        && meta.connected
                        && meta.profile_id.as_deref() == Some(profile.id.as_str())
                })
                .map(|(&sid, _)| sid)
        };
        if let Some(sid) = existing_sid {
            return self.ssh_agent_exec(sid, argv).await;
        }

        let (sid, rx_opt) = self.open_ssh_internal(profile, 24, 80, true)?;
        if let Some(rx) = rx_opt {
            match tokio::time::timeout(Duration::from_secs(45), rx).await {
                Ok(Ok(Ok(()))) => {}
                Ok(Ok(Err(e))) => {
                    let _ = self.engine.close(sid);
                    return Err(format!("SSH handshake failed: {e}"));
                }
                _ => {
                    let _ = self.engine.close(sid);
                    return Err(format!(
                        "SSH session '{}' requires interactive 2FA or host-key approval; open its terminal tab in FastShell first",
                        profile.name
                    ));
                }
            }
        }
        let res = self.ssh_agent_exec(sid, argv).await;
        let _ = self.engine.close(sid);
        res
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
        let (kind, size, modified, mode) = match meta {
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
                #[cfg(unix)]
                let md = {
                    use std::os::unix::fs::PermissionsExt as _;
                    Some(format!("{:04o}", m.permissions().mode() & 0o7777))
                };
                #[cfg(not(unix))]
                let md: Option<String> = None;
                (k, sz, mtime, md)
            }
            Err(_) => ("other", None, None, None),
        };
        entries.push(SftpEntry {
            name,
            path: full.to_string_lossy().into_owned(),
            kind: kind.to_string(),
            size,
            modified,
            uid: None,
            mode,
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
        next_cursor: None,
    })
}

pub fn stat_local_paths(paths: Vec<String>) -> Vec<SftpEntry> {
    let mut out = Vec::with_capacity(paths.len());
    for raw in paths {
        let p = PathBuf::from(&raw);
        let Ok(m) = fs::symlink_metadata(&p) else {
            continue;
        };
        let kind = if m.file_type().is_symlink() {
            "symlink"
        } else if m.is_dir() {
            "dir"
        } else if m.is_file() {
            "file"
        } else {
            "other"
        };
        let name = p
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| raw.clone());
        let modified = m
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs());
        #[cfg(unix)]
        let mode = {
            use std::os::unix::fs::PermissionsExt as _;
            Some(format!("{:04o}", m.permissions().mode() & 0o7777))
        };
        #[cfg(not(unix))]
        let mode: Option<String> = None;
        out.push(SftpEntry {
            name,
            path: normalize_win_verbatim_prefix(&p),
            kind: kind.into(),
            size: m.is_file().then(|| m.len()),
            modified,
            uid: None,
            mode,
        });
    }
    out
}

pub async fn run_local_agent_exec(argv: Vec<String>) -> Result<AgentExecOutput, String> {
    if argv.is_empty() {
        return Err("Command argv cannot be empty".into());
    }
    let home = std::env::var("USERPROFILE")
        .or_else(|_| std::env::var("HOME"))
        .unwrap_or_else(|_| ".".into());
    let mut cmd = tokio::process::Command::new(&argv[0]);
    if argv.len() > 1 {
        cmd.args(&argv[1..]);
    }
    cmd.current_dir(home)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    crate::proc_util::configure_background_tokio_command(&mut cmd);

    let out = tokio::time::timeout(Duration::from_secs(60), cmd.output())
        .await
        .map_err(|_| "Local diagnostic command timed out after 60s".to_string())?
        .map_err(|e| format!("Failed to start '{}': {e}", argv[0]))?;
    let cap = 8192usize;
    let truncated = out.stdout.len() > cap || out.stderr.len() > cap;
    let stdout = String::from_utf8_lossy(&out.stdout[..out.stdout.len().min(cap)]).into_owned();
    let stderr = String::from_utf8_lossy(&out.stderr[..out.stderr.len().min(cap)]).into_owned();
    Ok(AgentExecOutput {
        exit_code: out.status.code().unwrap_or(-1),
        stdout,
        stderr,
        truncated,
    })
}

