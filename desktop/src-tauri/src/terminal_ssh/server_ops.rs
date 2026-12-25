//! Remote Server Operations: Authorized Key Deploy, Process/Port Inspector, Systemd, Crontab, Firewall & Metrics.

use super::parsers::normalize_ssh_host;
use super::{
    MountUsageItem, RemoteListeningPortItem, RemoteProcessItem, ServerMetricsSnapshot,
    TerminalManager,
};
use crate::vault::ConnectionProfile;
use base64::Engine as _;
use fastshell_engine::SessionId;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

impl TerminalManager {
    pub async fn deploy_public_key(
        self: &Arc<Self>,
        session_id: Option<SessionId>,
        profile_id: Option<String>,
        public_key: String,
    ) -> Result<String, String> {
        let single_line = public_key
            .lines()
            .map(str::trim)
            .find(|l| !l.is_empty() && !l.starts_with('#'))
            .ok_or_else(|| "Public key cannot be empty".to_string())?
            .to_string();

        if let Some(sid) = session_id {
            let raw = self
                .run_ssh_tool(sid, 19, String::new(), single_line, None)
                .await?;
            return Ok(String::from_utf8_lossy(&raw).trim().to_string());
        }

        let pid = profile_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "Either sessionId or profileId is required".to_string())?;

        // 1. Check if an active connected SSH session already exists for this profile
        let active_sid = {
            let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .iter()
                .find(|(_, meta)| {
                    meta.is_remote
                        && meta.connected
                        && meta.profile_id.as_deref() == Some(pid.as_str())
                })
                .map(|(&sid, _)| sid)
        };
        if let Some(sid) = active_sid {
            let raw = self
                .run_ssh_tool(sid, 19, String::new(), single_line, None)
                .await?;
            return Ok(String::from_utf8_lossy(&raw).trim().to_string());
        }

        // 2. Automatically open an ephemeral headless SSH session, deploy key, and close
        let profiles = self.store.load_profiles();
        let ssh_profile = profiles
            .iter()
            .find(|p| p.id == pid && p.kind == "ssh")
            .ok_or_else(|| format!("SSH profile '{pid}' not found"))?;

        let (temp_sid, rx_opt) = self.open_ssh_internal(ssh_profile, 24, 80, true)?;
        if let Some(rx) = rx_opt {
            match tokio::time::timeout(Duration::from_secs(60), rx).await {
                Ok(Ok(Ok(()))) => {}
                Ok(Ok(Err(e))) => {
                    let _ = self.engine.close(temp_sid);
                    return Err(format!("SSH connection failed: {e}"));
                }
                _ => {
                    let _ = self.engine.close(temp_sid);
                    return Err("SSH connection timed out while deploying public key".into());
                }
            }
        }
        let deploy_res = self
            .run_ssh_tool(temp_sid, 19, String::new(), single_line, None)
            .await;
        let _ = self.engine.close(temp_sid);
        let raw = deploy_res?;
        Ok(String::from_utf8_lossy(&raw).trim().to_string())
    }

    pub async fn server_processes(
        &self,
        session: SessionId,
        sort_by: Option<String>,
    ) -> Result<Vec<RemoteProcessItem>, String> {
        let sort_key = match sort_by
            .as_deref()
            .map(|s| s.trim().to_ascii_lowercase())
            .as_deref()
        {
            Some("mem" | "memory" | "rss" | "pmem") => "mem",
            _ => "cpu",
        };
        let raw = self
            .run_ssh_tool(session, 20, "ps".into(), sort_key.into(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let mut out = Vec::new();
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let parts: Vec<&str> = trimmed.splitn(7, '\t').collect();
            if parts.len() < 7 {
                continue;
            }
            let Ok(pid) = parts[0].trim().parse::<u32>() else {
                continue;
            };
            let pcpu = parts[2].trim().parse::<f64>().unwrap_or(0.0);
            let pmem = parts[3].trim().parse::<f64>().unwrap_or(0.0);
            let comm = parts[5].to_string();
            let args = parts[6].to_string();
            let command = if args.trim().is_empty() {
                comm.clone()
            } else {
                args.clone()
            };
            out.push(RemoteProcessItem {
                pid,
                user: parts[1].to_string(),
                pcpu,
                pmem,
                cpu_percent: pcpu,
                mem_percent: pmem,
                rss_kb: parts[4].trim().parse::<u64>().unwrap_or(0),
                comm,
                args,
                command,
            });
        }
        Ok(out)
    }

    pub async fn server_ports(
        &self,
        session: SessionId,
    ) -> Result<Vec<RemoteListeningPortItem>, String> {
        let raw = self
            .run_ssh_tool(session, 20, "ports".into(), String::new(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let mut out = Vec::new();
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let parts: Vec<&str> = trimmed.splitn(5, '\t').collect();
            if parts.len() < 5 {
                continue;
            }
            let Ok(port) = parts[2].trim().parse::<u16>() else {
                continue;
            };
            let pid = parts[3].trim().parse::<u32>().ok();
            out.push(RemoteListeningPortItem {
                proto: parts[0].to_string(),
                local_addr: parts[1].to_string(),
                port,
                local_port: port,
                pid,
                process: parts[4].to_string(),
            });
        }
        Ok(out)
    }

    pub async fn server_kill(
        &self,
        session: SessionId,
        pid: u32,
        signal: String,
    ) -> Result<(), String> {
        if pid <= 1 {
            return Err("Refusing to send signal to PID <= 1".into());
        }
        let norm_sig = match signal.trim().to_ascii_uppercase().as_str() {
            "" | "TERM" | "SIGTERM" | "15" => "TERM",
            "KILL" | "SIGKILL" | "9" => "KILL",
            other => {
                return Err(format!(
                    "Unsupported signal '{other}' (supported: TERM, KILL)"
                ))
            }
        };
        self.run_ssh_tool(
            session,
            20,
            "kill".into(),
            format!("{norm_sig}:{pid}"),
            None,
        )
        .await
        .map(|_| ())
    }

    pub async fn systemd_ops(
        &self,
        session: SessionId,
        action: String,
        unit: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let act = action.trim();
        let unit_clean = unit.unwrap_or_default().trim().to_string();
        let other = if act.eq_ignore_ascii_case("list") {
            "list".to_string()
        } else if act.starts_with("journal:") || act.starts_with("ctl:") {
            act.to_string()
        } else if act.eq_ignore_ascii_case("journal") || act.eq_ignore_ascii_case("logs") {
            if unit_clean.is_empty() {
                return Err("Systemd unit name is required for journal logs".into());
            }
            format!("journal:{unit_clean}")
        } else if matches!(
            act.to_ascii_lowercase().as_str(),
            "start" | "stop" | "restart" | "reload" | "enable" | "disable"
        ) {
            if unit_clean.is_empty() {
                return Err(format!("Systemd unit name is required for '{act}'"));
            }
            format!("ctl:{}:{unit_clean}", act.to_ascii_lowercase())
        } else {
            return Err(format!("Unsupported systemd action: {act}"));
        };

        let raw = self
            .run_ssh_tool(session, 25, String::new(), other.clone(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        if other == "list" {
            let body = text.strip_prefix("fastshell-systemd-v1\n").unwrap_or(&text);
            let mut services = Vec::new();
            for line in body.lines() {
                let parts: Vec<&str> = line.splitn(5, '\t').collect();
                if parts.len() >= 5 {
                    services.push(serde_json::json!({
                        "unit": parts[0],
                        "load": parts[1],
                        "active": parts[2],
                        "sub": parts[3],
                        "description": parts[4],
                    }));
                }
            }
            Ok(serde_json::json!({ "services": services }))
        } else if other.starts_with("journal:") {
            let logs = text
                .strip_prefix("fastshell-journal-v1\n")
                .unwrap_or(&text)
                .to_string();
            Ok(serde_json::json!({
                "unit": other.strip_prefix("journal:").unwrap_or(&unit_clean),
                "logs": logs,
            }))
        } else {
            let msg = text
                .strip_prefix("fastshell-systemd-ctl-v1\n")
                .unwrap_or(&text)
                .trim();
            if msg == "ok" {
                Ok(serde_json::json!({ "ok": true, "message": "ok" }))
            } else {
                Err(msg.to_string())
            }
        }
    }

    pub async fn crontab_ops(
        &self,
        session: SessionId,
        action: String,
        content: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let act = action.trim().to_ascii_lowercase();
        if act == "list" || act.is_empty() {
            let raw = self
                .run_ssh_tool(session, 26, String::new(), "list".into(), None)
                .await?;
            let text = String::from_utf8_lossy(&raw);
            let body = text.strip_prefix("fastshell-cron-v1\n").unwrap_or(&text);
            let (user_part, sys_part) = body
                .split_once("\n# SYSTEM_CRONTAB\n")
                .unwrap_or((body, ""));
            let user_cron = user_part
                .strip_prefix("# USER_CRONTAB\n")
                .unwrap_or(user_part)
                .trim_end_matches('\n')
                .to_string();
            let sys_cron = sys_part.trim_end_matches('\n').to_string();
            Ok(serde_json::json!({
                "userCrontab": user_cron,
                "systemCrontab": sys_cron,
                "raw": body,
            }))
        } else if act == "set" || act == "save" {
            let body_txt = content.unwrap_or_default();
            let b64 = base64::engine::general_purpose::STANDARD.encode(body_txt.as_bytes());
            let raw = self
                .run_ssh_tool(session, 26, String::new(), format!("set:{b64}"), None)
                .await?;
            let text = String::from_utf8_lossy(&raw);
            let status = text
                .strip_prefix("fastshell-cron-set-v1\n")
                .unwrap_or(&text)
                .trim();
            if status == "ok" {
                Ok(serde_json::json!({ "ok": true }))
            } else {
                Err(format!("Crontab update failed: {status}"))
            }
        } else {
            Err(format!("Unsupported crontab action '{action}' (expected 'list' or 'set')"))
        }
    }

    pub async fn firewall_matrix(&self, session: SessionId) -> Result<serde_json::Value, String> {
        let raw = self
            .run_ssh_tool(session, 27, String::new(), "matrix".into(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let body = text.strip_prefix("fastshell-fw-v1\n").unwrap_or(&text);
        let after_eng = body.strip_prefix("# ENGINE\n").unwrap_or(body);
        let (eng_line, rest) = after_eng.split_once("\n# RULES\n").unwrap_or((after_eng, ""));
        let (rules_body, ports_body) = rest.split_once("# PORTS\n").unwrap_or((rest, ""));

        let mut eng_parts = eng_line.split('\t');
        let fw_engine = eng_parts.next().unwrap_or("none").trim().to_string();
        let fw_status = eng_parts.next().unwrap_or("inactive").trim().to_string();
        let rules_lower = rules_body.to_ascii_lowercase();
        let fw_enforcing = fw_status == "active";

        let mut ports = Vec::new();
        for line in ports_body.lines() {
            let cols: Vec<&str> = line.splitn(5, '\t').collect();
            if cols.len() < 5 {
                continue;
            }
            let Ok(port) = cols[2].trim().parse::<u16>() else {
                continue;
            };
            let proto = cols[0].trim();
            let addr = cols[1].trim();
            let pid = cols[3].trim().parse::<u32>().ok();
            let process = cols[4].trim();
            let is_loopback = addr == "127.0.0.1"
                || addr == "::1"
                || addr.starts_with("127.")
                || addr == "localhost";

            let base_proto = if proto.starts_with("udp") { "udp" } else { "tcp" };
            let port_str = port.to_string();
            let matched_rule = rules_body
                .lines()
                .find(|rl| {
                    let r = rl.to_ascii_lowercase();
                    r.contains(&format!("{port_str}/{base_proto}"))
                        || r.contains(&format!("--dport {port_str}"))
                        || r.contains(&format!(" {port_str} "))
                        || r.starts_with(&format!("{port_str} "))
                })
                .map(|s| s.trim().to_string())
                .unwrap_or_default();

            let exposure = if is_loopback {
                "loopback"
            } else if !fw_enforcing {
                "publicUnfiltered"
            } else if !matched_rule.is_empty() {
                let rl = matched_rule.to_ascii_lowercase();
                if rl.contains("deny") || rl.contains("drop") || rl.contains("reject") {
                    "firewallBlocked"
                } else {
                    "publicAllowed"
                }
            } else if rules_lower.contains(&format!("{port_str}/{base_proto}")) {
                "publicAllowed"
            } else {
                "firewallBlocked"
            };

            ports.push(serde_json::json!({
                "proto": proto,
                "localAddr": addr,
                "localPort": port,
                "port": port,
                "pid": pid,
                "process": process,
                "isLoopback": is_loopback,
                "firewallRule": matched_rule,
                "exposure": exposure,
            }));
        }

        Ok(serde_json::json!({
            "engine": fw_engine,
            "status": fw_status,
            "rulesText": rules_body.trim_end_matches('\n'),
            "ports": ports,
        }))
    }

    pub async fn remote_net_diag(
        &self,
        session: SessionId,
        selector: String,
    ) -> Result<String, String> {
        let raw = self
            .run_ssh_tool(session, 28, String::new(), selector, None)
            .await?;
        Ok(String::from_utf8_lossy(&raw).into_owned())
    }

    pub async fn probe_tcp_latency(
        self: &Arc<Self>,
        profile: Option<&ConnectionProfile>,
        host: Option<String>,
        port: Option<u16>,
        timeout_ms: Option<u64>,
    ) -> Result<serde_json::Value, String> {
        let tmo = Duration::from_millis(timeout_ms.unwrap_or(5000).clamp(250, 20_000));
        let (target_host, target_port, tunnel_pid) = if let Some(p) = profile {
            let h = host
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| p.host.trim().to_string());
            let def_p = match p.kind.as_str() {
                "ssh" | "mosh" => 22,
                "telnet" => 23,
                "redis" => 6379,
                "kafka" => 9092,
                "mqtt" => 1883,
                "mongodb" | "mongo" => 27017,
                "rdp" => 3389,
                "vnc" => 5900,
                "k8s" => 6443,
                "grpc" => 50051,
                "s3" | "api" => 443,
                "vectordb" => crate::vectordb_api_host::default_vdb_port(&p.engine),
                "database" => match p.engine.as_str() {
                    "postgres" => 5432,
                    "sqlserver" => 1433,
                    "oracle" => 1521,
                    "clickhouse" => 8123,
                    "dm" => 5236,
                    "kingbase" => 54321,
                    "sqlite" => 0,
                    _ => 3306,
                },
                _ => 22,
            };
            let pt = port.filter(|&x| x > 0).unwrap_or(if p.port > 0 { p.port } else { def_p });
            if p.kind == "database" && p.engine == "sqlite" {
                let exists = Path::new(p.file_path.trim()).is_file();
                return Ok(serde_json::json!({
                    "ok": exists,
                    "latencyMs": 0.1,
                    "remoteAddr": p.file_path,
                    "error": if exists { serde_json::Value::Null } else { serde_json::Value::String("SQLite file not found".into()) },
                }));
            }
            let tid = if p.kind != "ssh" && !p.ssh_tunnel_profile_id.trim().is_empty() {
                Some(p.ssh_tunnel_profile_id.trim().to_string())
            } else {
                None
            };
            (h, pt, tid)
        } else {
            let h = host
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "Target host is required for TCP latency probe".to_string())?;
            let pt = port.filter(|&x| x > 0).unwrap_or(22);
            (h, pt, None)
        };

        let clean_host = normalize_ssh_host(&target_host);
        if let Some(tid) = tunnel_pid {
            // If an active SSH session exists for `tid`, run bastion-vantage op=28 `tcp:<h>:<p>` directly!
            let active_sid = {
                let guard = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
                guard
                    .iter()
                    .find(|(_, m)| m.is_remote && m.connected && m.profile_id.as_deref() == Some(tid.as_str()))
                    .map(|(&sid, _)| sid)
            };
            if let Some(sid) = active_sid {
                let sel = if clean_host.contains(':') {
                    format!("tcp:[{clean_host}]:{target_port}")
                } else {
                    format!("tcp:{clean_host}:{target_port}")
                };
                if let Ok(out) = self.remote_net_diag(sid, sel).await {
                    let line = out
                        .strip_prefix("fastshell-net-tcp-v1\n")
                        .unwrap_or(&out)
                        .lines()
                        .next()
                        .unwrap_or("");
                    let cols: Vec<&str> = line.splitn(3, '\t').collect();
                    if cols.len() >= 3 {
                        let ok = cols[0] == "ok";
                        let ms = cols[1].parse::<f64>().unwrap_or(0.0);
                        return Ok(serde_json::json!({
                            "ok": ok,
                            "latencyMs": ms,
                            "remoteAddr": if ok { cols[2] } else { "" },
                            "tunneled": true,
                            "error": if ok { serde_json::Value::Null } else { serde_json::Value::String(cols[2].to_string()) },
                        }));
                    }
                }
            }
            // Otherwise probe end-to-end through an ephemeral SSH tunnel
            let started = Instant::now();
            match self.open_ephemeral_tunnel(&tid, &clean_host, target_port).await {
                Ok(tun) => {
                    let lp = tun.local_port;
                    let res = tokio::time::timeout(tmo, tokio::net::TcpStream::connect(("127.0.0.1", lp))).await;
                    let ms = started.elapsed().as_secs_f64() * 1000.0;
                    return match res {
                        Ok(Ok(_)) => Ok(serde_json::json!({
                            "ok": true,
                            "latencyMs": (ms * 100.0).round() / 100.0,
                            "remoteAddr": format!("{clean_host}:{target_port} (via SSH)"),
                            "tunneled": true,
                            "error": serde_json::Value::Null,
                        })),
                        Ok(Err(e)) => Ok(serde_json::json!({
                            "ok": false,
                            "latencyMs": (ms * 100.0).round() / 100.0,
                            "remoteAddr": "",
                            "tunneled": true,
                            "error": e.to_string(),
                        })),
                        Err(_) => Ok(serde_json::json!({
                            "ok": false,
                            "latencyMs": (ms * 100.0).round() / 100.0,
                            "remoteAddr": "",
                            "tunneled": true,
                            "error": "Connection timed out",
                        })),
                    };
                }
                Err(e) => {
                    return Ok(serde_json::json!({
                        "ok": false,
                        "latencyMs": 0.0,
                        "remoteAddr": "",
                        "tunneled": true,
                        "error": e,
                    }));
                }
            }
        }

        let started = Instant::now();
        match tokio::time::timeout(tmo, tokio::net::TcpStream::connect((clean_host.as_str(), target_port))).await {
            Ok(Ok(stream)) => {
                let ms = started.elapsed().as_secs_f64() * 1000.0;
                let peer = stream
                    .peer_addr()
                    .map(|a| a.to_string())
                    .unwrap_or_else(|_| format!("{clean_host}:{target_port}"));
                Ok(serde_json::json!({
                    "ok": true,
                    "latencyMs": (ms * 100.0).round() / 100.0,
                    "remoteAddr": peer,
                    "tunneled": false,
                    "error": serde_json::Value::Null,
                }))
            }
            Ok(Err(e)) => {
                let ms = started.elapsed().as_secs_f64() * 1000.0;
                Ok(serde_json::json!({
                    "ok": false,
                    "latencyMs": (ms * 100.0).round() / 100.0,
                    "remoteAddr": "",
                    "tunneled": false,
                    "error": e.to_string(),
                }))
            }
            Err(_) => {
                let ms = started.elapsed().as_secs_f64() * 1000.0;
                Ok(serde_json::json!({
                    "ok": false,
                    "latencyMs": (ms * 100.0).round() / 100.0,
                    "remoteAddr": "",
                    "tunneled": false,
                    "error": "Connection timed out",
                }))
            }
        }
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
            preferred_nic: None,
            net_interfaces: Vec::new(),
            load_avg: None,
            swap_used_bytes: None,
            swap_total_bytes: None,
            mounts: Vec::new(),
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
                    // Engine metrics.rs emits /proc/meminfo kB (KiB); convert to true bytes!
                    snap.mem_used_bytes = parts[1].parse::<u64>().ok().map(|k| k.saturating_mul(1024));
                    snap.mem_total_bytes = parts[2].parse::<u64>().ok().map(|k| k.saturating_mul(1024));
                }
                Some("disk") if parts.len() >= 3 => {
                    // Engine metrics.rs emits `df -Pk /` 1024-byte blocks (KiB); convert to true bytes!
                    snap.disk_used_bytes = parts[1].parse::<u64>().ok().map(|k| k.saturating_mul(1024));
                    snap.disk_total_bytes = parts[2].parse::<u64>().ok().map(|k| k.saturating_mul(1024));
                }
                Some("uptime") if parts.len() >= 2 => {
                    snap.uptime_seconds = Some(parts[1].to_string());
                }
                Some("load") if parts.len() >= 4 => {
                    if let (Ok(l1), Ok(l5), Ok(l15)) = (
                        parts[1].parse::<f64>(),
                        parts[2].parse::<f64>(),
                        parts[3].parse::<f64>(),
                    ) {
                        snap.load_avg = Some([l1, l5, l15]);
                    }
                }
                Some("swap") if parts.len() >= 3 => {
                    snap.swap_used_bytes =
                        parts[1].parse::<u64>().ok().map(|k| k.saturating_mul(1024));
                    snap.swap_total_bytes =
                        parts[2].parse::<u64>().ok().map(|k| k.saturating_mul(1024));
                }
                Some("mount") if parts.len() >= 5 => {
                    if let (Ok(used_kb), Ok(total_kb)) =
                        (parts[2].parse::<u64>(), parts[3].parse::<u64>())
                    {
                        snap.mounts.push(MountUsageItem {
                            mountpoint: parts[1].to_string(),
                            used_bytes: used_kb.saturating_mul(1024),
                            total_bytes: total_kb.saturating_mul(1024),
                            fstype: parts[4].to_string(),
                        });
                    }
                }
                Some("nic") if parts.len() >= 2 => {
                    let iface = parts[1].trim();
                    if !iface.is_empty() {
                        snap.preferred_nic = Some(iface.to_string());
                    }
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
}
