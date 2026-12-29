//! Offline Direct Tool Engine & Smart Bridge-or-Offline Dispatcher (`offline.rs`).
//!
//! Ensures `fs` CLI and `fs mcp serve` remain useful even when the FastShell GUI is closed:
//! - Sanitized read-only connection catalog discovery across macOS (`FastShell.sqlite`,
//!   `DatabaseConnections-v2.json`, `EnvironmentAssignments-v1.json`) and Tauri (`desktop_profiles.json`).
//! - Offline read-only SQLite query & schema inspection (`SQLITE_OPEN_READ_ONLY`).
//! - Offline ad-hoc `FileSQL` analytics over `.csv`, `.tsv`, `.json`, `.jsonl`/`.ndjson`
//!   (with `file_1..file_N`, `t1..tN`, stem aliases, and `'path/to/file'` SQL literal rewriting;
//!   cleanly hookable by `@integrator` to `fastshell-filesql` DuckDB!).
//! - Offline pure-Rust `netdiag` & `redact`.

use crate::audit::{McpAuditEntry, McpAuditLedger};
use crate::bridge::{
    canonicalize_tool_name, redact_json_value, validate_request_policy, McpBridgeClient,
    McpToolRequest, McpToolResponse,
};
use crate::config::{
    discover_app_data_dirs, primary_app_data_dir, McpGatewayConfig, BRIDGE_STATE_FILENAME,
};
use crate::offline_netdiag::run_offline_netdiag;
use crate::policy::{PolicyGuard, PolicyVerdict};
use crate::redactor::ZeroTrustRedactor;
use rusqlite::{
    types::{Value as SqlValue, ValueRef},
    Connection as SqliteConn, OpenFlags,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SanitizedConnectionSummary {
    pub id: String,
    pub name: String,
    pub kind: String,
    #[serde(default)]
    pub engine: String,
    pub address: String,
    #[serde(default)]
    pub group: String,
    #[serde(default)]
    pub env_tier: String,
    pub has_tunnel: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sqlite_path: Option<String>,
}

/// Smart tool router used by both `fs mcp serve` and `fs` CLI:
/// 1. Discovers a live local FastShell GUI `McpBridgeServer` if running and forwards through it
///    (reusing active SSH jump tunnels, K8s port-forwards, and Vault credentials with zero secret exposure).
/// 2. Falls back to offline direct execution when FastShell GUI is closed, while enforcing the
///    exact same `PolicyGuard`, `ZeroTrustRedactor`, and `McpAuditLedger` invariants!
pub async fn dispatch_tool_smart(mut req: McpToolRequest) -> McpToolResponse {
    req.tool = canonicalize_tool_name(&req.tool);

    // Pure offline text redaction needs no bridge hop, though we still audit it locally.
    let app_dir = primary_app_data_dir();
    let cfg = McpGatewayConfig::load_from_dir(&app_dir);
    let ledger = McpAuditLedger::new(app_dir.clone());

    if req.tool == "status" {
        let online_bridge = McpBridgeClient::discover().await;
        let data = if let Some(client) = online_bridge {
            let d = client.discovered();
            serde_json::json!({
                "bridgeOnline": true,
                "mode": "bridge-connected",
                "port": d.state.port,
                "pid": d.state.pid,
                "startedAt": d.state.started_at,
                "hostKind": d.state.host_kind,
                "appDataDir": d.app_data_dir.to_string_lossy(),
                "bridgeFile": d.bridge_file.to_string_lossy(),
                "config": McpGatewayConfig::load_from_dir(&d.app_data_dir),
                "offlineCapabilities": ["connections.list", "sql.query(sqlite)", "sql.schema(sqlite)", "filesql.query", "netdiag", "redact"],
            })
        } else {
            serde_json::json!({
                "bridgeOnline": false,
                "mode": "offline-standalone",
                "appDataDir": app_dir.to_string_lossy(),
                "bridgeFile": app_dir.join(BRIDGE_STATE_FILENAME).to_string_lossy(),
                "config": cfg,
                "offlineCapabilities": ["connections.list", "sql.query(sqlite)", "sql.schema(sqlite)", "filesql.query", "netdiag", "redact"],
            })
        };
        return McpToolResponse {
            ok: true,
            blocked: false,
            error: None,
            data: Some(data),
            redacted: false,
            redaction_count: 0,
            via_bridge: false,
        };
    }

    if req.tool != "redact" {
        if let Some(client) = McpBridgeClient::discover().await {
            if let Ok(resp) = client.invoke(&req).await {
                return resp;
            }
        }
    }

    // Offline fallback path (enforces PolicyGuard + ZeroTrustRedactor + McpAuditLedger identically!)
    let started = Instant::now();
    if let PolicyVerdict::Blocked(reason) = validate_request_policy(&cfg, &req) {
        let entry = McpAuditEntry::new(
            &req.source,
            &req.client_name,
            &req.tool,
            extract_offline_target(&req),
            "",
            started.elapsed().as_millis() as u64,
            "blocked",
            Some(reason.clone()),
            false,
            0,
            &req.tool,
        );
        let _ = ledger.append(&entry);
        return McpToolResponse {
            ok: false,
            blocked: true,
            error: Some(reason),
            data: None,
            redacted: false,
            redaction_count: 0,
            via_bridge: false,
        };
    }

    let exec_res = execute_offline_tool(&req).await;
    match exec_res {
        Ok(mut val) => {
            // Note: for explicit `redact` tool, we ALWAYS run ZeroTrustRedactor regardless of toggle.
            let r_cnt = if req.tool == "redact" {
                val.get("redactionCount")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0) as usize
            } else if cfg.zero_trust_redaction {
                redact_json_value(&mut val)
            } else {
                0
            };
            let entry = McpAuditEntry::new(
                &req.source,
                &req.client_name,
                &req.tool,
                extract_offline_target(&req),
                "",
                started.elapsed().as_millis() as u64,
                "ok",
                None,
                r_cnt > 0,
                r_cnt,
                &format!("{} (offline)", req.tool),
            );
            let _ = ledger.append(&entry);
            McpToolResponse {
                ok: true,
                blocked: false,
                error: None,
                data: Some(val),
                redacted: r_cnt > 0,
                redaction_count: r_cnt,
                via_bridge: false,
            }
        }
        Err(err) => {
            let entry = McpAuditEntry::new(
                &req.source,
                &req.client_name,
                &req.tool,
                extract_offline_target(&req),
                "",
                started.elapsed().as_millis() as u64,
                "error",
                None,
                false,
                0,
                &err,
            );
            let _ = ledger.append(&entry);
            McpToolResponse {
                ok: false,
                blocked: false,
                error: Some(err),
                data: None,
                redacted: false,
                redaction_count: 0,
                via_bridge: false,
            }
        }
    }
}

fn extract_offline_target(req: &McpToolRequest) -> String {
    for k in ["profile", "host", "file", "request"] {
        if let Some(s) = req.params.get(k).and_then(|v| v.as_str()) {
            if !s.trim().is_empty() {
                return s.trim().to_string();
            }
        }
    }
    "-".to_string()
}

async fn execute_offline_tool(req: &McpToolRequest) -> Result<serde_json::Value, String> {
    match req.tool.as_str() {
        "connections.list" => {
            let kind_filter = req
                .params
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let env_filter = req.params.get("env").and_then(|v| v.as_str()).unwrap_or("");
            let items = offline_list_connections(kind_filter, env_filter);
            Ok(serde_json::json!({
                "mode": "offline",
                "count": items.len(),
                "connections": items,
            }))
        }
        "sql.query" => {
            let profile = req
                .params
                .get("profile")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let sql = req.params.get("sql").and_then(|v| v.as_str()).unwrap_or("");
            let limit = req
                .params
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(500) as usize;
            offline_sqlite_query(profile, sql, limit)
        }
        "sql.schema" => {
            let profile = req
                .params
                .get("profile")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let table = req.params.get("table").and_then(|v| v.as_str());
            offline_sqlite_schema(profile, table)
        }
        "filesql.query" => {
            let mut files: Vec<String> = Vec::new();
            if let Some(arr) = req.params.get("files").and_then(|v| v.as_array()) {
                for item in arr {
                    if let Some(s) = item.as_str() {
                        if !s.trim().is_empty() {
                            files.push(s.trim().to_string());
                        }
                    }
                }
            }
            if let Some(single) = req.params.get("file").and_then(|v| v.as_str()) {
                if !single.trim().is_empty() && !files.contains(&single.trim().to_string()) {
                    files.push(single.trim().to_string());
                }
            }
            let sql = req.params.get("sql").and_then(|v| v.as_str()).unwrap_or("");
            let limit = req
                .params
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(1000) as usize;
            execute_offline_filesql(&files, sql, limit)
        }
        "netdiag" => {
            let host = req
                .params
                .get("host")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let port = req
                .params
                .get("port")
                .and_then(|v| v.as_u64())
                .and_then(|p| u16::try_from(p).ok());
            let tls = req
                .params
                .get("tls")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let sni = req.params.get("sni").and_then(|v| v.as_str());
            let report = run_offline_netdiag(host, port, tls, sni).await?;
            serde_json::to_value(report).map_err(|e| e.to_string())
        }
        "redact" => {
            let text = if let Some(file_path) = req
                .params
                .get("file")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                fs::read_to_string(file_path)
                    .map_err(|e| format!("Failed to read '{}': {e}", file_path))?
            } else {
                req.params
                    .get("text")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string()
            };
            let res = ZeroTrustRedactor::redact(&text);
            Ok(serde_json::json!({
                "redactedText": res.text,
                "redacted": res.count > 0,
                "redactionCount": res.count,
            }))
        }
        other => Err(format!(
            "FastShell GUI MCP Bridge is offline. Tool '{other}' requires an active FastShell session (for Vault credentials and SSH/K8s tunnels). Launch FastShell and enable MCP Gateway in Settings."
        )),
    }
}

// ============================================================================
// 1. Offline Sanitized Connection Catalog Discovery
// ============================================================================

pub fn offline_list_connections(kind_filter: &str, env_filter: &str) -> Vec<SanitizedConnectionSummary> {
    let mut seen_ids = HashSet::new();
    let mut out = Vec::new();

    for dir in discover_app_data_dirs() {
        if !dir.is_dir() {
            continue;
        }
        let (conn_tiers, group_tiers) = load_macos_env_assignments(&dir);
        load_from_macos_sqlite(&dir, &conn_tiers, &group_tiers, &mut seen_ids, &mut out);
        load_from_macos_jdbc_json(&dir, &conn_tiers, &group_tiers, &mut seen_ids, &mut out);
        load_from_tauri_profiles_json(&dir, &mut seen_ids, &mut out);
    }

    let kf = kind_filter.trim().to_ascii_lowercase();
    let ef = env_filter.trim().to_ascii_uppercase();
    out.into_iter()
        .filter(|item| {
            let kind_ok = kf.is_empty()
                || item.kind.to_ascii_lowercase() == kf
                || item.engine.to_ascii_lowercase() == kf;
            let env_ok = ef.is_empty() || item.env_tier.to_ascii_uppercase() == ef;
            kind_ok && env_ok
        })
        .map(|mut item| {
            item.sqlite_path = None; // Do not expose internal option field in public JSON
            item.address = ZeroTrustRedactor::redact_str(&item.address);
            item
        })
        .collect()
}

fn load_all_connections_unfiltered() -> Vec<SanitizedConnectionSummary> {
    let mut seen_ids = HashSet::new();
    let mut out = Vec::new();
    for dir in discover_app_data_dirs() {
        if !dir.is_dir() {
            continue;
        }
        let (conn_tiers, group_tiers) = load_macos_env_assignments(&dir);
        load_from_macos_sqlite(&dir, &conn_tiers, &group_tiers, &mut seen_ids, &mut out);
        load_from_macos_jdbc_json(&dir, &conn_tiers, &group_tiers, &mut seen_ids, &mut out);
        load_from_tauri_profiles_json(&dir, &mut seen_ids, &mut out);
    }
    out
}

fn load_macos_env_assignments(dir: &Path) -> (HashMap<String, String>, HashMap<String, String>) {
    let mut conn_tiers = HashMap::new();
    let mut group_tiers = HashMap::new();
    let path = dir.join("EnvironmentAssignments-v1.json");
    let Ok(bytes) = fs::read(&path) else {
        return (conn_tiers, group_tiers);
    };
    let Ok(val) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return (conn_tiers, group_tiers);
    };
    if let Some(obj) = val.get("connectionTiers").and_then(|v| v.as_object()) {
        for (k, v) in obj {
            if let Some(t) = v.as_str() {
                conn_tiers.insert(k.to_ascii_lowercase(), t.to_ascii_uppercase());
            }
        }
    }
    if let Some(obj) = val.get("groupTiers").and_then(|v| v.as_object()) {
        for (k, v) in obj {
            if let Some(t) = v.as_str() {
                group_tiers.insert(k.to_ascii_lowercase(), t.to_ascii_uppercase());
            }
        }
    }
    (conn_tiers, group_tiers)
}

fn load_from_macos_sqlite(
    dir: &Path,
    conn_tiers: &HashMap<String, String>,
    group_tiers: &HashMap<String, String>,
    seen_ids: &mut HashSet<String>,
    out: &mut Vec<SanitizedConnectionSummary>,
) {
    let db_path = dir.join("FastShell.sqlite");
    if !db_path.is_file() {
        return;
    }
    let Ok(conn) = SqliteConn::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return;
    };

    let mut groups: HashMap<String, String> = HashMap::new();
    if let Ok(mut stmt) = conn.prepare("SELECT id, name FROM connection_groups") {
        if let Ok(rows) = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))) {
            for item in rows.flatten() {
                groups.insert(item.0.to_ascii_lowercase(), item.1);
            }
        }
    }

    // SSH profiles
    if let Ok(mut stmt) = conn.prepare(
        "SELECT id, name, host, port, username, jump_profile_id, group_id FROM profiles ORDER BY name",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<String>>(6)?,
            ))
        }) {
            for (id, name, host, port, user, jump_id, group_id) in rows.flatten() {
                let id_norm = id.to_ascii_lowercase();
                if !seen_ids.insert(id_norm.clone()) {
                    continue;
                }
                let gid_norm = group_id.as_deref().unwrap_or("").to_ascii_lowercase();
                let group_name = groups.get(&gid_norm).cloned().unwrap_or_default();
                let env_tier = conn_tiers
                    .get(&id_norm)
                    .or_else(|| group_tiers.get(&gid_norm))
                    .cloned()
                    .unwrap_or_default();
                out.push(SanitizedConnectionSummary {
                    id,
                    name,
                    kind: "ssh".into(),
                    engine: "ssh".into(),
                    address: format!("{user}@{host}:{port}"),
                    group: group_name,
                    env_tier,
                    has_tunnel: jump_id.as_deref().is_some_and(|s| !s.is_empty()),
                    sqlite_path: None,
                });
            }
        }
    }

    // Service profiles (Redis / K8s / ObjectStorage / Kafka / MongoDB / MQTT)
    if let Ok(mut stmt) = conn.prepare(
        "SELECT id, name, kind, host, port, group_id, ssh_profile_id FROM service_profiles ORDER BY name",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, i64>(4)?,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<String>>(6)?,
            ))
        }) {
            for (id, name, raw_kind, host, port, group_id, ssh_id) in rows.flatten() {
                let id_norm = id.to_ascii_lowercase();
                if !seen_ids.insert(id_norm.clone()) {
                    continue;
                }
                let norm_kind = match raw_kind.as_str() {
                    "objectStorage" => "s3",
                    "kubernetes" => "k8s",
                    other => other,
                };
                let gid_norm = group_id.as_deref().unwrap_or("").to_ascii_lowercase();
                let group_name = groups.get(&gid_norm).cloned().unwrap_or_default();
                let env_tier = conn_tiers
                    .get(&id_norm)
                    .or_else(|| group_tiers.get(&gid_norm))
                    .cloned()
                    .unwrap_or_default();
                out.push(SanitizedConnectionSummary {
                    id,
                    name,
                    kind: norm_kind.to_string(),
                    engine: raw_kind,
                    address: if host.is_empty() {
                        "-".into()
                    } else {
                        format!("{host}:{port}")
                    },
                    group: group_name,
                    env_tier,
                    has_tunnel: ssh_id.as_deref().is_some_and(|s| !s.is_empty()),
                    sqlite_path: None,
                });
            }
        }
    };
}

fn load_from_macos_jdbc_json(
    dir: &Path,
    conn_tiers: &HashMap<String, String>,
    group_tiers: &HashMap<String, String>,
    seen_ids: &mut HashSet<String>,
    out: &mut Vec<SanitizedConnectionSummary>,
) {
    let path = dir.join("DatabaseConnections-v2.json");
    let Ok(bytes) = fs::read(&path) else {
        return;
    };
    let Ok(root) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return;
    };
    let Some(records) = root.get("records").and_then(|v| v.as_array()) else {
        return;
    };
    for rec in records {
        let Some(p) = rec.get("profile") else {
            continue;
        };
        let id = p.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if id.is_empty() || !seen_ids.insert(id.to_ascii_lowercase()) {
            continue;
        }
        let name = p.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let engine = p.get("engine").and_then(|v| v.as_str()).unwrap_or("sql").to_string();
        let host = p.get("host").and_then(|v| v.as_str()).unwrap_or("");
        let port = p.get("port").and_then(|v| v.as_u64()).unwrap_or(0);
        let db = p.get("database").and_then(|v| v.as_str()).unwrap_or("");
        let file_path = p
            .get("filePath")
            .or_else(|| p.get("databasePath"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let gid_norm = p
            .get("groupID")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let env_tier = conn_tiers
            .get(&id.to_ascii_lowercase())
            .or_else(|| group_tiers.get(&gid_norm))
            .cloned()
            .unwrap_or_default();
        let has_tunnel = p
            .get("sshProfileID")
            .and_then(|v| v.as_str())
            .is_some_and(|s| !s.is_empty());
        let sqlite_file = if engine.eq_ignore_ascii_case("sqlite") {
            let fp = if !file_path.is_empty() { file_path } else { db };
            (!fp.is_empty()).then(|| fp.to_string())
        } else {
            None
        };
        let address = if let Some(ref fp) = sqlite_file {
            fp.clone()
        } else if !db.is_empty() {
            format!("{host}:{port}/{db}")
        } else {
            format!("{host}:{port}")
        };
        out.push(SanitizedConnectionSummary {
            id,
            name,
            kind: "database".into(),
            engine,
            address,
            group: String::new(),
            env_tier,
            has_tunnel,
            sqlite_path: sqlite_file,
        });
    }
}

fn load_from_tauri_profiles_json(
    dir: &Path,
    seen_ids: &mut HashSet<String>,
    out: &mut Vec<SanitizedConnectionSummary>,
) {
    let groups_path = dir.join("desktop_groups.json");
    let mut group_tiers: HashMap<String, (String, String)> = HashMap::new();
    if let Ok(gbytes) = fs::read(&groups_path) {
        if let Ok(garr) = serde_json::from_slice::<Vec<serde_json::Value>>(&gbytes) {
            for g in garr {
                let gid = g.get("id").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase();
                let gname = g.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let gtier = g
                    .get("envTier")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_uppercase();
                if !gid.is_empty() {
                    group_tiers.insert(gid, (gname, gtier));
                }
            }
        }
    }

    let path = dir.join("desktop_profiles.json");
    let Ok(bytes) = fs::read(&path) else {
        return;
    };
    let Ok(arr) = serde_json::from_slice::<Vec<serde_json::Value>>(&bytes) else {
        return;
    };
    for p in arr {
        let id = p.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if id.is_empty() || !seen_ids.insert(id.to_ascii_lowercase()) {
            continue;
        }
        let name = p.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let kind = p.get("kind").and_then(|v| v.as_str()).unwrap_or("ssh").to_string();
        let engine = p
            .get("engine")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&kind)
            .to_string();
        let host = p.get("host").and_then(|v| v.as_str()).unwrap_or("");
        let port = p.get("port").and_then(|v| v.as_u64()).unwrap_or(0);
        let user = p.get("user").and_then(|v| v.as_str()).unwrap_or("");
        let db = p.get("database").and_then(|v| v.as_str()).unwrap_or("");
        let file_path = p.get("filePath").and_then(|v| v.as_str()).unwrap_or("");
        let gid = p
            .get("groupId")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let (grp_lookup, grp_tier) = group_tiers.get(&gid).cloned().unwrap_or_default();
        let group = p
            .get("group")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or(grp_lookup);
        let opt_tier = p
            .get("options")
            .and_then(|o| o.get("envTier"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_ascii_uppercase();
        let env_tier = if !opt_tier.is_empty() {
            opt_tier
        } else {
            grp_tier
        };
        let has_tunnel = p
            .get("sshTunnelProfileId")
            .and_then(|v| v.as_str())
            .is_some_and(|s| !s.is_empty());
        let sqlite_path = if engine.eq_ignore_ascii_case("sqlite") {
            let fp = if !file_path.is_empty() { file_path } else { db };
            (!fp.is_empty()).then(|| fp.to_string())
        } else {
            None
        };
        let address = if let Some(ref fp) = sqlite_path {
            fp.clone()
        } else if !user.is_empty() && kind == "ssh" {
            format!("{user}@{host}:{port}")
        } else if !db.is_empty() {
            format!("{host}:{port}/{db}")
        } else {
            format!("{host}:{port}")
        };
        out.push(SanitizedConnectionSummary {
            id,
            name,
            kind,
            engine,
            address,
            group,
            env_tier,
            has_tunnel,
            sqlite_path,
        });
    }
}

// ============================================================================
// 2. Offline Read-Only SQLite Inspection
// ============================================================================

fn resolve_offline_sqlite_path(profile_or_path: &str) -> Result<PathBuf, String> {
    let trimmed = profile_or_path.trim();
    if trimmed.is_empty() {
        return Err("SQLite profile name/ID or local database file path is required".into());
    }
    let direct = Path::new(trimmed);
    if direct.is_file() {
        return Ok(direct.to_path_buf());
    }
    for item in load_all_connections_unfiltered() {
        if item.id.eq_ignore_ascii_case(trimmed) || item.name.eq_ignore_ascii_case(trimmed) {
            if let Some(fp) = item.sqlite_path {
                let p = PathBuf::from(&fp);
                if p.is_file() {
                    return Ok(p);
                }
                return Err(format!("Saved SQLite file '{}' does not exist on disk", fp));
            }
            return Err(format!(
                "Profile '{}' ({}) requires FastShell GUI MCP Bridge for remote/tunneled access",
                item.name, item.engine
            ));
        }
    }
    Err(format!(
        "FastShell GUI MCP Bridge is offline and '{}' is not a local SQLite file or saved SQLite profile",
        trimmed
    ))
}

pub fn offline_sqlite_query(
    profile_or_path: &str,
    sql: &str,
    limit: usize,
) -> Result<serde_json::Value, String> {
    PolicyGuard::validate_readonly_sql(sql).into_result()?;
    let db_path = resolve_offline_sqlite_path(profile_or_path)?;
    let conn = SqliteConn::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| format!("Failed to open SQLite database in read-only mode: {e}"))?;
    let _ = conn.execute_batch("PRAGMA query_only = ON;");
    execute_sqlite_select(&conn, sql, limit.clamp(1, 10_000))
}

pub fn offline_sqlite_schema(
    profile_or_path: &str,
    table_filter: Option<&str>,
) -> Result<serde_json::Value, String> {
    let db_path = resolve_offline_sqlite_path(profile_or_path)?;
    let conn = SqliteConn::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| format!("Failed to open SQLite database in read-only mode: {e}"))?;

    let mut stmt = conn
        .prepare(
            "SELECT name, type FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' ORDER BY name",
        )
        .map_err(|e| e.to_string())?;
    let objs: Vec<(String, String)> = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(|e| e.to_string())?
        .flatten()
        .collect();

    let tf = table_filter.map(str::trim).filter(|s| !s.is_empty());
    let mut tables = Vec::new();
    for (name, obj_type) in objs {
        if let Some(target) = tf {
            if !name.eq_ignore_ascii_case(target) {
                continue;
            }
        }
        let mut cols = Vec::new();
        let pragma = format!("PRAGMA table_info({})", quote_ident(&name));
        if let Ok(mut cstmt) = conn.prepare(&pragma) {
            if let Ok(crows) = cstmt.query_map([], |r| {
                Ok(serde_json::json!({
                    "name": r.get::<_, String>(1)?,
                    "type": r.get::<_, String>(2)?,
                    "notNull": r.get::<_, i64>(3)? != 0,
                    "primaryKey": r.get::<_, i64>(5)? != 0,
                }))
            }) {
                cols.extend(crows.flatten());
            }
        }
        tables.push(serde_json::json!({
            "name": name,
            "kind": obj_type,
            "columns": cols,
        }));
    }

    Ok(serde_json::json!({
        "engine": "sqlite",
        "path": db_path.to_string_lossy(),
        "tables": tables,
    }))
}

fn execute_sqlite_select(
    conn: &SqliteConn,
    sql: &str,
    max_rows: usize,
) -> Result<serde_json::Value, String> {
    let started = Instant::now();
    let mut stmt = conn.prepare(sql).map_err(|e| format!("SQL error: {e}"))?;
    let columns: Vec<String> = stmt.column_names().into_iter().map(str::to_owned).collect();
    let col_cnt = columns.len();
    let mut raw_rows = stmt.query([]).map_err(|e| format!("Query failed: {e}"))?;

    let mut rows = Vec::new();
    let mut truncated = false;
    while let Some(r) = raw_rows.next().map_err(|e| e.to_string())? {
        if rows.len() >= max_rows {
            truncated = true;
            break;
        }
        let mut row_vals = Vec::with_capacity(col_cnt);
        for idx in 0..col_cnt {
            let v = match r.get_ref(idx).map_err(|e| e.to_string())? {
                ValueRef::Null => serde_json::Value::Null,
                ValueRef::Integer(n) => serde_json::json!(n),
                ValueRef::Real(f) => serde_json::Number::from_f64(f)
                    .map(serde_json::Value::Number)
                    .unwrap_or(serde_json::Value::Null),
                ValueRef::Text(bytes) => {
                    serde_json::Value::String(String::from_utf8_lossy(bytes).into_owned())
                }
                ValueRef::Blob(bytes) => {
                    serde_json::Value::String(format!("0x{}", hex::encode(bytes)))
                }
            };
            row_vals.push(v);
        }
        rows.push(row_vals);
    }

    Ok(serde_json::json!({
        "columns": columns,
        "rowCount": rows.len(),
        "rows": rows,
        "truncated": truncated,
        "elapsedMs": started.elapsed().as_millis() as u64,
    }))
}

// ============================================================================
// 3. Offline Zero-Import `FileSQL` Engine (Hookable to `fastshell-filesql` DuckDB)
// ============================================================================

/// Executes ad-hoc read-only analytical SQL across local `.csv`, `.tsv`, `.json`, `.jsonl`/`.ndjson` files.
/// Exposes positional views `file_1..file_N`, `t1..tN`, sanitized filename stem tables, AND `'path/to/file'` SQL literal rewriting.
///
/// NOTE FOR `@integrator`: When `fastshell-filesql` (DuckDB engine) is merged into `core/Cargo.toml`,
/// `execute_offline_filesql` can delegate directly to `fastshell_filesql` so `.parquet` (ZSTD/Snappy) & `.xlsx`
/// run on embedded DuckDB with 100% unified behavior!
pub fn execute_offline_filesql(
    files: &[String],
    sql: &str,
    limit: usize,
) -> Result<serde_json::Value, String> {
    PolicyGuard::validate_readonly_sql(sql).into_result()?;
    let started = Instant::now();
    let conn = SqliteConn::open_in_memory().map_err(|e| e.to_string())?;
    let mut used_aliases = HashSet::new();
    let mut path_to_alias: HashMap<String, String> = HashMap::new();
    let mut loaded_tables = Vec::new();

    for (idx, file_path) in files.iter().enumerate() {
        let trimmed = file_path.trim();
        if trimmed.is_empty() {
            continue;
        }
        let stem_alias = derive_alias(trimmed, &mut used_aliases);
        let file_n = format!("file_{}", idx + 1);
        let t_n = format!("t{}", idx + 1);
        used_aliases.insert(file_n.clone());
        used_aliases.insert(t_n.clone());

        let meta = load_data_file_into_sqlite(&conn, trimmed, &stem_alias)?;
        for pos_view in [&file_n, &t_n] {
            if !pos_view.eq_ignore_ascii_case(&stem_alias) {
                let _ = conn.execute_batch(&format!(
                    "CREATE VIEW IF NOT EXISTS {} AS SELECT * FROM {};",
                    quote_ident(pos_view),
                    quote_ident(&stem_alias)
                ));
            }
        }
        path_to_alias.insert(trimmed.to_string(), stem_alias.clone());
        if let Some(fname) = Path::new(trimmed).file_name().and_then(|s| s.to_str()) {
            path_to_alias
                .entry(fname.to_string())
                .or_insert_with(|| stem_alias.clone());
        }
        loaded_tables.push(meta);
    }

    let rewritten_sql = rewrite_file_literals_in_sql(
        sql,
        &conn,
        &mut path_to_alias,
        &mut used_aliases,
        &mut loaded_tables,
    )?;
    let _ = conn.execute_batch("PRAGMA query_only = ON;");
    let mut res = execute_sqlite_select(&conn, &rewritten_sql, limit.clamp(1, 50_000))?;
    if let Some(obj) = res.as_object_mut() {
        obj.insert("tables".into(), serde_json::Value::Array(loaded_tables));
        obj.insert(
            "elapsedMs".into(),
            serde_json::json!(started.elapsed().as_millis() as u64),
        );
    }
    Ok(res)
}

fn quote_ident(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

fn derive_alias(file_path: &str, used: &mut HashSet<String>) -> String {
    let stem = Path::new(file_path)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("dataset");
    let mut base = String::with_capacity(stem.len());
    for ch in stem.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            base.push(ch);
        } else if !base.ends_with('_') {
            base.push('_');
        }
    }
    let trimmed = base.trim_matches('_');
    let mut cand = if trimmed.is_empty() {
        "dataset".to_string()
    } else if trimmed.as_bytes()[0].is_ascii_digit() {
        format!("t_{trimmed}")
    } else {
        trimmed.to_string()
    };
    if !used.insert(cand.to_ascii_lowercase()) {
        let mut seq = 2usize;
        loop {
            let next = format!("{cand}_{seq}");
            if used.insert(next.to_ascii_lowercase()) {
                cand = next;
                break;
            }
            seq += 1;
        }
    }
    cand
}

fn load_data_file_into_sqlite(
    conn: &SqliteConn,
    file_path: &str,
    alias: &str,
) -> Result<serde_json::Value, String> {
    let p = Path::new(file_path);
    let bytes = fs::read(p).map_err(|e| format!("Failed to read '{}': {e}", file_path))?;
    let ext = p
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let sample = String::from_utf8_lossy(&bytes[..bytes.len().min(512)]);
    let fmt = if bytes.starts_with(b"PAR1") || ext == "parquet" || ext == "pq" {
        return Err(format!(
            "Parquet file '{}' requires DuckDB filesql engine or active FastShell bridge",
            file_path
        ));
    } else if ext == "tsv" {
        "tsv"
    } else if ext == "jsonl" || ext == "ndjson" {
        "jsonl"
    } else if ext == "json" || sample.trim_start().starts_with('[') {
        "json"
    } else if sample.trim_start().starts_with('{') {
        "jsonl"
    } else {
        "csv"
    };

    let text = String::from_utf8_lossy(&bytes);
    let (col_names, row_count) = match fmt {
        "tsv" => load_delimited_table(conn, alias, &text, b'\t')?,
        "json" => load_json_table(conn, alias, &text, false)?,
        "jsonl" => load_json_table(conn, alias, &text, true)?,
        _ => load_delimited_table(conn, alias, &text, b',')?,
    };

    Ok(serde_json::json!({
        "alias": alias,
        "filePath": file_path,
        "format": fmt,
        "columns": col_names,
        "rowCount": row_count,
    }))
}

fn load_delimited_table(
    conn: &SqliteConn,
    alias: &str,
    text: &str,
    delim: u8,
) -> Result<(Vec<String>, usize), String> {
    let records = parse_delimited(text, delim);
    let qt = quote_ident(alias);
    if records.is_empty() {
        conn.execute_batch(&format!("CREATE TABLE {qt} (\"empty\" TEXT);"))
            .map_err(|e| e.to_string())?;
        return Ok((vec!["empty".into()], 0));
    }
    let max_cols = records.iter().map(Vec::len).max().unwrap_or(1).max(1);
    let mut headers = Vec::with_capacity(max_cols);
    let mut seen = HashSet::new();
    for idx in 0..max_cols {
        let raw = records[0]
            .get(idx)
            .map(|s| s.trim())
            .filter(|s| !s.is_empty());
        let mut h = raw.map(str::to_owned).unwrap_or_else(|| format!("col_{}", idx + 1));
        if !seen.insert(h.to_ascii_lowercase()) {
            h = format!("{h}_{}", idx + 1);
            seen.insert(h.to_ascii_lowercase());
        }
        headers.push(h);
    }
    let col_defs: Vec<String> = headers.iter().map(|h| quote_ident(h)).collect();
    conn.execute_batch(&format!("CREATE TABLE {qt} ({});", col_defs.join(", ")))
        .map_err(|e| e.to_string())?;

    let placeholders: Vec<&str> = (0..max_cols).map(|_| "?").collect();
    let insert_sql = format!("INSERT INTO {qt} VALUES ({})", placeholders.join(", "));
    conn.execute_batch("BEGIN;")
        .map_err(|e| e.to_string())?;
    let mut cnt = 0usize;
    {
        let mut stmt = conn.prepare(&insert_sql).map_err(|e| e.to_string())?;
        for row in records.iter().skip(1) {
            let vals: Vec<SqlValue> = (0..max_cols)
                .map(|c| row.get(c).map(|s| coerce_cell(s)).unwrap_or(SqlValue::Null))
                .collect();
            stmt.execute(rusqlite::params_from_iter(vals))
                .map_err(|e| e.to_string())?;
            cnt += 1;
        }
    }
    conn.execute_batch("COMMIT;")
        .map_err(|e| e.to_string())?;
    Ok((headers, cnt))
}

fn load_json_table(
    conn: &SqliteConn,
    alias: &str,
    text: &str,
    is_ndjson: bool,
) -> Result<(Vec<String>, usize), String> {
    let items: Vec<serde_json::Value> = if is_ndjson {
        text.lines()
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str::<serde_json::Value>(l).map_err(|e| e.to_string()))
            .collect::<Result<Vec<_>, _>>()?
    } else {
        match serde_json::from_str::<serde_json::Value>(text).map_err(|e| e.to_string())? {
            serde_json::Value::Array(arr) => arr,
            serde_json::Value::Object(mut obj) => {
                if let Some(arr) = obj
                    .remove("rows")
                    .or_else(|| obj.remove("data"))
                    .or_else(|| obj.remove("items"))
                    .and_then(|v| match v {
                        serde_json::Value::Array(a) => Some(a),
                        _ => None,
                    })
                {
                    arr
                } else {
                    vec![serde_json::Value::Object(obj)]
                }
            }
            other => vec![other],
        }
    };

    let qt = quote_ident(alias);
    if items.is_empty() {
        conn.execute_batch(&format!("CREATE TABLE {qt} (\"value\" TEXT);"))
            .map_err(|e| e.to_string())?;
        return Ok((vec!["value".into()], 0));
    }

    let mut cols_ordered = Vec::new();
    let mut cols_seen = BTreeMap::new();
    for item in &items {
        if let serde_json::Value::Object(map) = item {
            for k in map.keys() {
                if !cols_seen.contains_key(k) {
                    let idx = cols_ordered.len();
                    cols_seen.insert(k.clone(), idx);
                    cols_ordered.push(k.clone());
                }
            }
        }
    }
    if cols_ordered.is_empty() {
        cols_ordered.push("value".to_string());
    }

    let col_defs: Vec<String> = cols_ordered.iter().map(|h| quote_ident(h)).collect();
    conn.execute_batch(&format!("CREATE TABLE {qt} ({});", col_defs.join(", ")))
        .map_err(|e| e.to_string())?;

    let placeholders: Vec<&str> = (0..cols_ordered.len()).map(|_| "?").collect();
    let insert_sql = format!("INSERT INTO {qt} VALUES ({})", placeholders.join(", "));
    conn.execute_batch("BEGIN;")
        .map_err(|e| e.to_string())?;
    let mut cnt = 0usize;
    {
        let mut stmt = conn.prepare(&insert_sql).map_err(|e| e.to_string())?;
        for item in &items {
            let vals: Vec<SqlValue> = match item {
                serde_json::Value::Object(map) => cols_ordered
                    .iter()
                    .map(|k| map.get(k).map(json_to_sql_val).unwrap_or(SqlValue::Null))
                    .collect(),
                other => vec![json_to_sql_val(other)],
            };
            stmt.execute(rusqlite::params_from_iter(vals))
                .map_err(|e| e.to_string())?;
            cnt += 1;
        }
    }
    conn.execute_batch("COMMIT;")
        .map_err(|e| e.to_string())?;
    Ok((cols_ordered, cnt))
}

fn parse_delimited(text: &str, delim: u8) -> Vec<Vec<String>> {
    let bytes = text.as_bytes();
    let mut i = if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) { 3 } else { 0 };
    let (mut rows, mut row, mut field, mut in_quotes) = (Vec::new(), Vec::new(), Vec::new(), false);
    while i < bytes.len() {
        let b = bytes[i];
        if in_quotes {
            if b == b'"' {
                if bytes.get(i + 1) == Some(&b'"') {
                    field.push(b'"');
                    i += 2;
                    continue;
                }
                in_quotes = false;
            } else {
                field.push(b);
            }
        } else if b == b'"' && field.is_empty() {
            in_quotes = true;
        } else if b == delim {
            row.push(String::from_utf8_lossy(&field).into_owned());
            field.clear();
        } else if b == b'\n' || b == b'\r' {
            if b == b'\r' && bytes.get(i + 1) == Some(&b'\n') {
                i += 1;
            }
            row.push(String::from_utf8_lossy(&field).into_owned());
            field.clear();
            if !(row.len() == 1 && row[0].is_empty()) {
                rows.push(std::mem::take(&mut row));
            } else {
                row.clear();
            }
        } else {
            field.push(b);
        }
        i += 1;
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(String::from_utf8_lossy(&field).into_owned());
        rows.push(row);
    }
    rows
}

fn coerce_cell(s: &str) -> SqlValue {
    let t = s.trim();
    if t.is_empty() || t.eq_ignore_ascii_case("null") {
        return SqlValue::Null;
    }
    if let Ok(iv) = t.parse::<i64>() {
        return SqlValue::Integer(iv);
    }
    if let Ok(fv) = t.parse::<f64>() {
        if fv.is_finite() {
            return SqlValue::Real(fv);
        }
    }
    SqlValue::Text(s.to_string())
}

fn json_to_sql_val(v: &serde_json::Value) -> SqlValue {
    match v {
        serde_json::Value::Null => SqlValue::Null,
        serde_json::Value::Bool(b) => SqlValue::Integer(i64::from(*b)),
        serde_json::Value::Number(n) => n
            .as_i64()
            .map(SqlValue::Integer)
            .or_else(|| n.as_f64().map(SqlValue::Real))
            .unwrap_or_else(|| SqlValue::Text(n.to_string())),
        serde_json::Value::String(s) => SqlValue::Text(s.clone()),
        other => SqlValue::Text(other.to_string()),
    }
}

fn rewrite_file_literals_in_sql(
    sql: &str,
    conn: &SqliteConn,
    path_to_alias: &mut HashMap<String, String>,
    used_aliases: &mut HashSet<String>,
    tables: &mut Vec<serde_json::Value>,
) -> Result<String, String> {
    let mut out = String::with_capacity(sql.len() + 32);
    let bytes = sql.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\'' {
            i += 1;
            let mut lit = String::new();
            while i < bytes.len() {
                if bytes[i] == b'\'' {
                    if bytes.get(i + 1) == Some(&b'\'') {
                        lit.push('\'');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                if let Some(ch) = sql[i..].chars().next() {
                    lit.push(ch);
                    i += ch.len_utf8();
                } else {
                    break;
                }
            }
            let lower = lit.to_ascii_lowercase();
            let is_data = [".csv", ".tsv", ".json", ".jsonl", ".ndjson", ".parquet", ".pq"]
                .iter()
                .any(|ext| lower.ends_with(ext));
            if is_data && (path_to_alias.contains_key(&lit) || Path::new(&lit).is_file()) {
                let alias = if let Some(existing) = path_to_alias.get(&lit) {
                    existing.clone()
                } else {
                    let a = derive_alias(&lit, used_aliases);
                    let meta = load_data_file_into_sqlite(conn, &lit, &a)?;
                    path_to_alias.insert(lit.clone(), a.clone());
                    tables.push(meta);
                    a
                };
                out.push_str(&quote_ident(&alias));
            } else {
                out.push_str(&format!("'{}'", lit.replace('\'', "''")));
            }
        } else if let Some(ch) = sql[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    Ok(out)
}
