//! Wave 2 Tauri IPC Commands (`tier2_commands.rs`):
//! - Multi-window `open_detached_window`, Tombstone/Sync Status, Migration Preview/Commit,
//!   SSH/SFTP Deep Ops (`op 23..=28`) + TCP Latency Probe, and Database `Op 38..=42` + Tx Guard + `FileSQL`.

use crate::file_sql_host::{
    execute_federated_op, execute_filesql_query, export_sftp_for_filesql, DesktopFederatedOp,
    FileSqlQueryResult,
};
use crate::migration_preview::{commit_migration_preview as commit_mig, detect_and_preview_migration as preview_mig};
use crate::terminal_ssh::RemoteTextSnapshot;
use crate::vault::{CommandSnippet, SavedWorkspaceLayout};
use crate::{apply_native_window_theme_one, find_profile, AppState, FlexibleSessionId};
use base64::Engine as _;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, State, WebviewUrl, WebviewWindowBuilder};

static DETACHED_WIN_SEQ: AtomicU64 = AtomicU64::new(1);

#[tauri::command]
pub fn open_detached_window(app: AppHandle, state: State<'_, AppState>, tab_payload_json: Option<String>) -> Result<String, String> {
    let ts = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
    let seq = DETACHED_WIN_SEQ.fetch_add(1, Ordering::Relaxed);
    let label = format!("window-{ts}-{seq}");
    let url = match tab_payload_json.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(json) => WebviewUrl::App(PathBuf::from(format!("index.html?detached={}", base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(json.as_bytes())))),
        None => WebviewUrl::App(PathBuf::from("index.html")),
    };
    let win = WebviewWindowBuilder::new(&app, &label, url)
        .title("FastShell")
        .decorations(false)
        .shadow(true)
        .min_inner_size(720.0, 520.0)
        .inner_size(1280.0, 820.0)
        .build()
        .map_err(|e| format!("Failed to open detached window: {e}"))?;
    apply_native_window_theme_one(&win, &state.store.load_settings().theme);
    Ok(label)
}

#[tauri::command]
pub fn record_sync_tombstone(state: State<'_, AppState>, id: String, kind: String) -> Result<(), String> {
    state.store.record_tombstone(&id, &kind).map(|_| ())
}

#[tauri::command]
pub fn get_sync_status(state: State<'_, AppState>) -> Result<serde_json::Value, String> {
    let st = state.store.get_sync_status();
    let last_synced = st.last_push_at.max(st.last_pull_at).map(|s| s * 1000);
    let configured = st.last_provider.as_deref().is_some_and(|p| !p.is_empty());
    let status_str = if st.last_error.as_deref().is_some_and(|e| !e.is_empty()) { "error" } else if last_synced.is_some() { "ok" } else { "idle" };
    let mut val = serde_json::to_value(&st).map_err(|e| e.to_string())?;
    if let Some(obj) = val.as_object_mut() {
        obj.insert("configured".into(), serde_json::Value::Bool(configured));
        obj.insert("provider".into(), serde_json::json!(st.last_provider));
        obj.insert("lastSyncedAt".into(), serde_json::json!(last_synced));
        obj.insert("pendingTombstones".into(), serde_json::json!(st.tombstone_count));
        obj.insert("status".into(), serde_json::json!(status_str));
    }
    Ok(val)
}

#[tauri::command]
pub fn delete_command_snippet(state: State<'_, AppState>, id: String) -> Result<Vec<CommandSnippet>, String> {
    state.store.delete_snippet(&id)
}

#[tauri::command]
pub fn delete_saved_workspace(state: State<'_, AppState>, id: String) -> Result<Vec<SavedWorkspaceLayout>, String> {
    state.store.delete_workspace(&id)
}

#[tauri::command]
pub fn detect_and_preview_migration(state: State<'_, AppState>, paths: Vec<String>) -> Result<serde_json::Value, String> {
    preview_mig(&state.store, paths)
}

#[tauri::command]
pub fn commit_migration_preview(
    state: State<'_, AppState>,
    preview_token: String,
    selected_profile_ids: Vec<String>,
    destination_group_id: Option<String>,
    save_passwords: Option<bool>,
) -> Result<serde_json::Value, String> {
    commit_mig(
        &state.store,
        preview_token,
        selected_profile_ids,
        destination_group_id,
        save_passwords.unwrap_or(true),
    )
}

#[tauri::command]
pub async fn sftp_read_text_file(state: State<'_, AppState>, session_id: u64, remote_path: String) -> Result<RemoteTextSnapshot, String> {
    state.terminal.sftp_read_text(session_id, remote_path).await
}

#[tauri::command]
pub async fn ssh_probe_cwd(state: State<'_, AppState>, session_id: u64) -> Result<Option<String>, String> {
    state.terminal.probe_cwd(session_id).await.map(Some)
}

#[tauri::command]
pub async fn sftp_stat_and_slice(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
    mode: Option<String>,
    offset: Option<u64>,
    max_bytes: Option<usize>,
) -> Result<serde_json::Value, String> {
    let norm_mode = match mode.as_deref().map(str::trim).unwrap_or("tail") {
        "range" | "slice" | "head" => Some("slice".to_string()),
        other => Some(other.to_string()),
    };
    let eff_off = if mode.as_deref().map(str::trim) == Some("head") { Some(0) } else { offset };
    let snap = state.terminal.sftp_stat_and_slice(session_id, remote_path, norm_mode, eff_off, max_bytes).await?;
    Ok(serde_json::json!({
        "totalSize": snap.total_bytes, "offset": snap.start_offset, "nextOffset": snap.end_offset,
        "text": snap.text, "truncated": snap.end_offset < snap.total_bytes, "path": snap.path,
        "totalBytes": snap.total_bytes, "startOffset": snap.start_offset, "endOffset": snap.end_offset,
        "mtime": snap.mtime, "dataBase64": snap.data_base64, "isBinary": snap.is_binary,
    }))
}

#[tauri::command]
pub async fn ssh_systemd_ops(state: State<'_, AppState>, session_id: u64, action: String, unit: Option<String>) -> Result<serde_json::Value, String> {
    let mut val = state.terminal.systemd_ops(session_id, action, unit).await?;
    if let Some(svcs) = val.get("services").and_then(|v| v.as_array()).cloned() {
        let units: Vec<serde_json::Value> = svcs.iter().map(|s| serde_json::json!({
            "unit": s.get("unit").and_then(|x| x.as_str()).unwrap_or(""),
            "loadState": s.get("load").and_then(|x| x.as_str()).unwrap_or(""),
            "activeState": s.get("active").and_then(|x| x.as_str()).unwrap_or(""),
            "subState": s.get("sub").and_then(|x| x.as_str()).unwrap_or(""),
            "description": s.get("description").and_then(|x| x.as_str()).unwrap_or(""),
        })).collect();
        if let Some(obj) = val.as_object_mut() { obj.insert("units".into(), serde_json::Value::Array(units)); }
    } else if let Some(msg) = val.get("message").and_then(|v| v.as_str()).map(str::to_owned) {
        if let Some(obj) = val.as_object_mut() { obj.insert("output".into(), serde_json::Value::String(msg)); }
    }
    Ok(val)
}

#[tauri::command]
pub async fn ssh_crontab_ops(state: State<'_, AppState>, session_id: u64, action: String, content: Option<String>) -> Result<serde_json::Value, String> {
    let norm_act = if action.trim().eq_ignore_ascii_case("get") { "list".to_string() } else { action };
    let is_set = matches!(norm_act.trim().to_ascii_lowercase().as_str(), "set" | "save");
    let saved_txt = content.clone().unwrap_or_default();
    let mut val = state.terminal.crontab_ops(session_id, norm_act, content).await?;
    if let Some(obj) = val.as_object_mut() {
        let txt = obj.get("userCrontab").and_then(|v| v.as_str()).map(str::to_owned).unwrap_or(saved_txt);
        obj.insert("content".into(), serde_json::Value::String(txt));
        obj.insert("updated".into(), serde_json::Value::Bool(is_set));
    }
    Ok(val)
}

#[tauri::command]
pub async fn ssh_firewall_matrix(state: State<'_, AppState>, session_id: u64) -> Result<serde_json::Value, String> {
    let mut val = state.terminal.firewall_matrix(session_id).await?;
    let active = val.get("status").and_then(|v| v.as_str()) == Some("active");
    let raw_rules = val.get("rulesText").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let rules: Vec<serde_json::Value> = raw_rules.lines().map(str::trim).filter(|l| !l.is_empty()).map(|l| {
        let low = l.to_ascii_lowercase();
        let act = if low.contains("drop") || low.contains("deny") || low.contains("reject") { "DENY" } else { "ALLOW" };
        let proto = if low.contains("udp") { "udp" } else if low.contains("tcp") { "tcp" } else { "all" };
        serde_json::json!({ "chainOrZone": "INPUT", "protocol": proto, "portSpec": l, "source": "0.0.0.0/0", "action": act, "raw": l })
    }).collect();
    let port_matrix: Vec<serde_json::Value> = val.get("ports").and_then(|v| v.as_array()).map(|arr| arr.iter().map(|p| {
        let is_loop = p.get("isLoopback").and_then(|b| b.as_bool()).unwrap_or(false);
        let fw_exp = match p.get("exposure").and_then(|s| s.as_str()).unwrap_or("") {
            "publicUnfiltered" | "publicAllowed" => "open",
            "loopback" => "restricted",
            "firewallBlocked" => "blocked",
            _ => "unknown",
        };
        serde_json::json!({
            "proto": p.get("proto").and_then(|s| s.as_str()).unwrap_or("tcp"),
            "localAddr": p.get("localAddr").and_then(|s| s.as_str()).unwrap_or(""),
            "localPort": p.get("localPort").and_then(|n| n.as_u64()).unwrap_or(0),
            "pid": p.get("pid").cloned().unwrap_or(serde_json::Value::Null),
            "process": p.get("process").cloned().unwrap_or(serde_json::Value::Null),
            "publicBind": !is_loop,
            "firewallExposure": fw_exp,
            "matchedRule": p.get("firewallRule").and_then(|s| s.as_str()).filter(|s| !s.is_empty()),
        })
    }).collect()).unwrap_or_default();
    if let Some(obj) = val.as_object_mut() {
        obj.insert("active".into(), serde_json::Value::Bool(active));
        obj.insert("rawSummary".into(), serde_json::Value::String(raw_rules));
        obj.insert("rules".into(), serde_json::Value::Array(rules));
        obj.insert("portMatrix".into(), serde_json::Value::Array(port_matrix));
    }
    Ok(val)
}

#[tauri::command]
pub async fn probe_tcp_latency(
    state: State<'_, AppState>,
    profile_ids: Option<Vec<String>>,
    profile_id: Option<String>,
    host: Option<String>,
    port: Option<u16>,
    timeout_ms: Option<u64>,
) -> Result<serde_json::Value, String> {
    let profiles = state.store.load_profiles();
    if let Some(ids) = profile_ids {
        let mut futs = Vec::with_capacity(ids.len());
        for pid in ids {
            let tm = std::sync::Arc::clone(&state.terminal);
            let prof_opt = profiles.iter().find(|p| p.id == pid).cloned();
            futs.push(async move {
                match prof_opt {
                    Some(p) => match tm.probe_tcp_latency(Some(&p), None, None, timeout_ms).await {
                        Ok(v) => serde_json::json!({
                            "profileId": pid, "reachable": v.get("ok").and_then(|b| b.as_bool()).unwrap_or(false),
                            "latencyMs": v.get("latencyMs").cloned().unwrap_or(serde_json::Value::Null),
                            "error": v.get("error").cloned().unwrap_or(serde_json::Value::Null),
                        }),
                        Err(e) => serde_json::json!({ "profileId": pid, "reachable": false, "latencyMs": null, "error": e }),
                    },
                    None => serde_json::json!({ "profileId": pid, "reachable": false, "latencyMs": null, "error": "Profile not found" }),
                }
            });
        }
        return Ok(serde_json::Value::Array(futures_util::future::join_all(futs).await));
    }
    let prof_opt = profile_id.as_deref().and_then(|pid| profiles.iter().find(|p| p.id == pid));
    let v = state.terminal.probe_tcp_latency(prof_opt, host, port, timeout_ms).await?;
    let ok = v.get("ok").and_then(|b| b.as_bool()).unwrap_or(false);
    Ok(serde_json::json!({
        "profileId": profile_id.unwrap_or_default(), "reachable": ok, "ok": ok,
        "latencyMs": v.get("latencyMs").cloned().unwrap_or(serde_json::Value::Null),
        "error": v.get("error").cloned().unwrap_or(serde_json::Value::Null),
    }))
}

async fn acquire_db_session(state: &AppState, session_id: Option<FlexibleSessionId>, profile_id: Option<String>) -> Result<(u64, bool), String> {
    if let Some(sid) = session_id { return Ok((sid.into_u64()?, false)); }
    let pid = profile_id.filter(|s| !s.trim().is_empty()).ok_or("Either sessionId or profileId is required")?;
    if let Some(existing) = state.db.find_session_by_profile(&pid).await { return Ok((existing, false)); }
    let prof = find_profile(state, &pid)?;
    let sum = state.db.connect_with_k8s(&prof, None, &state.terminal, Some(&state.k8s), Some(&state.store)).await?;
    Ok((sum.session_id, true))
}

#[tauri::command]
pub async fn db_has_active_transaction(state: State<'_, AppState>, profile_id: Option<String>, session_id: Option<FlexibleSessionId>) -> Result<bool, String> {
    let sid = match session_id { Some(s) => Some(s.into_u64()?), None => None };
    Ok(state.db.has_active_transaction(sid, profile_id.as_deref()).await)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn db_fetch_full_lob(
    state: State<'_, AppState>, profile_id: Option<String>, session_id: Option<FlexibleSessionId>,
    database: Option<String>, schema: Option<String>, table: String, column: String,
    pk_columns: Vec<String>, pk_values: Vec<serde_json::Value>,
) -> Result<serde_json::Value, String> {
    let (sid, owns) = acquire_db_session(&state, session_id, profile_id).await?;
    let res = state.db.fetch_full_lob(sid, database, schema, table, column, pk_columns, pk_values).await;
    if owns { let _ = state.db.disconnect(sid).await; }
    let mut val = res?;
    let is_bin = val.get("encoding").and_then(|v| v.as_str()) == Some("base64");
    let data = val.get("data").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let mime = val.get("mime").and_then(|v| v.as_str()).unwrap_or("text/plain").to_string();
    if let Some(obj) = val.as_object_mut() {
        obj.insert("kind".into(), serde_json::json!(if is_bin { "binary" } else { "text" }));
        obj.insert("text".into(), if is_bin { serde_json::Value::Null } else { serde_json::Value::String(data.clone()) });
        obj.insert("base64".into(), if is_bin { serde_json::Value::String(data) } else { serde_json::Value::Null });
        obj.insert("mimeType".into(), serde_json::Value::String(mime));
    }
    Ok(val)
}

#[tauri::command]
pub async fn db_list_extended_objects(
    state: State<'_, AppState>, profile_id: Option<String>, session_id: Option<FlexibleSessionId>,
    database: Option<String>, schema: Option<String>, kind: Option<String>, refresh_mat_view: Option<String>,
) -> Result<serde_json::Value, String> {
    let (sid, owns) = acquire_db_session(&state, session_id, profile_id).await?;
    let res = state.db.list_extended_objects(sid, database, schema, kind, refresh_mat_view).await;
    if owns { let _ = state.db.disconnect(sid).await; }
    let arr = res?.get("objects").and_then(|v| v.as_array()).cloned().unwrap_or_default();
    let mapped: Vec<serde_json::Value> = arr.into_iter().map(|mut item| {
        if let Some(obj) = item.as_object_mut() {
            if !obj.contains_key("returnOrTarget") {
                let d = obj.get("detail").and_then(|v| v.as_str()).unwrap_or("").to_string();
                obj.insert("returnOrTarget".into(), serde_json::Value::String(d));
            }
        }
        item
    }).collect();
    Ok(serde_json::Value::Array(mapped))
}

fn map_explain_nodes(nodes: &[serde_json::Value]) -> Vec<serde_json::Value> {
    nodes.iter().map(|n| serde_json::json!({
        "id": n.get("id").and_then(|v| v.as_str()).unwrap_or("0"),
        "nodeType": n.get("nodeType").or_else(|| n.get("operation")).and_then(|v| v.as_str()).unwrap_or("Step"),
        "relation": n.get("relation").or_else(|| n.get("objectName")).and_then(|v| v.as_str()),
        "indexName": n.get("indexName").or_else(|| n.get("scanType")).and_then(|v| v.as_str()),
        "cost": n.get("cost").and_then(|v| v.as_f64()),
        "rows": n.get("rows").and_then(|v| v.as_i64()),
        "isFullScan": n.get("isFullScan").or_else(|| n.get("isHotspot")).and_then(|v| v.as_bool()).unwrap_or(false),
        "extra": n.get("extra").or_else(|| n.get("suggestion")).and_then(|v| v.as_str()),
        "children": n.get("children").and_then(|c| c.as_array()).map(|a| map_explain_nodes(a)).unwrap_or_default(),
    })).collect()
}

#[tauri::command]
pub async fn db_explain_query(state: State<'_, AppState>, profile_id: Option<String>, session_id: Option<FlexibleSessionId>, database: Option<String>, sql: String) -> Result<serde_json::Value, String> {
    let (sid, owns) = acquire_db_session(&state, session_id, profile_id).await?;
    let res = state.db.explain_query(sid, database, sql).await;
    if owns { let _ = state.db.disconnect(sid).await; }
    let mut val = res?;
    let engine = val.get("dialect").or_else(|| val.get("engine")).and_then(|v| v.as_str()).unwrap_or("sql").to_string();
    let root_nodes = val.get("nodes").and_then(|v| v.as_array()).map(|a| map_explain_nodes(a)).unwrap_or_default();
    if let Some(obj) = val.as_object_mut() {
        obj.insert("engine".into(), serde_json::Value::String(engine));
        obj.insert("rootNodes".into(), serde_json::Value::Array(root_nodes));
    }
    Ok(val)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn db_dump_database(
    state: State<'_, AppState>, profile_id: Option<String>, session_id: Option<FlexibleSessionId>,
    database: Option<String>, schema: Option<String>, tables: Option<Vec<String>>,
    include_drop: bool, include_data: bool, output_path: String,
) -> Result<serde_json::Value, String> {
    let started = Instant::now();
    let (sid, owns) = acquire_db_session(&state, session_id, profile_id).await?;
    let res = state.db.dump_database(sid, database, schema, tables, include_drop, include_data, output_path).await;
    if owns { let _ = state.db.disconnect(sid).await; }
    let mut val = res?;
    let tbls = val.get("tablesDumped").or_else(|| val.get("tablesExported")).and_then(|v| v.as_u64()).unwrap_or(0);
    let rows = val.get("rowsDumped").or_else(|| val.get("rowsExported")).and_then(|v| v.as_u64()).unwrap_or(0);
    if let Some(obj) = val.as_object_mut() {
        obj.insert("tablesExported".into(), serde_json::json!(tbls));
        obj.insert("rowsExported".into(), serde_json::json!(rows));
        obj.insert("durationMs".into(), serde_json::json!(started.elapsed().as_millis() as u64));
    }
    Ok(val)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn db_diff_schemas(
    state: State<'_, AppState>, session_id: Option<FlexibleSessionId>, source_profile_id: Option<String>,
    source_database: Option<String>, source_schema: Option<String>, target_profile_id: Option<String>,
    target_conn: Option<serde_json::Value>, target_database: Option<String>, target_schema: Option<String>,
) -> Result<serde_json::Value, String> {
    let sid = match session_id { Some(s) => Some(s.into_u64()?), None => None };
    let profiles = state.store.load_profiles();
    let src_p = source_profile_id.as_deref().and_then(|id| profiles.iter().find(|p| p.id == id));
    let tgt_p = target_profile_id.as_deref().and_then(|id| profiles.iter().find(|p| p.id == id));
    let src_lbl = format!("{}/{}", src_p.map(|p| p.name.as_str()).unwrap_or("source"), source_database.as_deref().unwrap_or(""));
    let tgt_lbl = format!("{}/{}", tgt_p.map(|p| p.name.as_str()).unwrap_or("target"), target_database.as_deref().unwrap_or(""));
    let mut val = state.db.diff_schemas(sid, src_p, source_database, source_schema, tgt_p, target_conn, target_database, target_schema, &state.terminal).await?;

    let only_src = val.get("onlyInSource").and_then(|v| v.as_array()).cloned().unwrap_or_default();
    let only_tgt = val.get("onlyInTarget").and_then(|v| v.as_array()).cloned().unwrap_or_default();
    let mod_tbls = val.get("modifiedTables").and_then(|v| v.as_array()).cloned().unwrap_or_default();
    let mut tables = Vec::new();
    for tn in only_src.iter().filter_map(|s| s.as_str()) {
        tables.push(serde_json::json!({ "tableName": tn, "status": "onlyInSource", "columnDiffs": ["Present only in source"], "indexDiffs": [], "forwardDdl": "", "rollbackDdl": "" }));
    }
    for tn in only_tgt.iter().filter_map(|s| s.as_str()) {
        tables.push(serde_json::json!({ "tableName": tn, "status": "onlyInTarget", "columnDiffs": ["Present only in target"], "indexDiffs": [], "forwardDdl": "", "rollbackDdl": "" }));
    }
    for m in &mod_tbls {
        let mut cdiffs = Vec::new();
        for ac in m.get("addedColumns").and_then(|v| v.as_array()).into_iter().flatten() { cdiffs.push(format!("+ column {}", ac.get("name").and_then(|x| x.as_str()).unwrap_or(""))); }
        for rc in m.get("removedColumns").and_then(|v| v.as_array()).into_iter().flatten() { cdiffs.push(format!("- column {}", rc.get("name").and_then(|x| x.as_str()).unwrap_or(""))); }
        for mc in m.get("modifiedColumns").and_then(|v| v.as_array()).into_iter().flatten() {
            cdiffs.push(format!("~ column {}: {} -> {}", mc.get("name").and_then(|x| x.as_str()).unwrap_or(""), mc.get("targetType").and_then(|x| x.as_str()).unwrap_or(""), mc.get("sourceType").and_then(|x| x.as_str()).unwrap_or("")));
        }
        let mut idiffs = Vec::new();
        for ai in m.get("addedIndexes").and_then(|v| v.as_array()).into_iter().flatten() { idiffs.push(format!("+ index {}", ai.get("name").and_then(|x| x.as_str()).unwrap_or(""))); }
        for ri in m.get("removedIndexes").and_then(|v| v.as_array()).into_iter().flatten() { idiffs.push(format!("- index {}", ri.get("name").and_then(|x| x.as_str()).unwrap_or(""))); }
        tables.push(serde_json::json!({ "tableName": m.get("table").and_then(|v| v.as_str()).unwrap_or(""), "status": "modified", "columnDiffs": cdiffs, "indexDiffs": idiffs, "forwardDdl": "", "rollbackDdl": "" }));
    }
    let summary = format!("{} only in source, {} only in target, {} modified", only_src.len(), only_tgt.len(), mod_tbls.len());
    if let Some(obj) = val.as_object_mut() {
        obj.insert("sourceLabel".into(), serde_json::Value::String(src_lbl));
        obj.insert("targetLabel".into(), serde_json::Value::String(tgt_lbl));
        obj.insert("summary".into(), serde_json::Value::String(summary));
        obj.insert("tables".into(), serde_json::Value::Array(tables));
    }
    Ok(val)
}

#[tauri::command]
pub async fn filesql_query(file_paths: Vec<String>, sql: String, limit: Option<usize>) -> Result<FileSqlQueryResult, String> {
    tokio::task::spawn_blocking(move || execute_filesql_query(file_paths, sql, limit))
        .await
        .map_err(|e| format!("FileSQL worker error: {e}"))?
}

#[tauri::command]
pub async fn filesql_export_sftp_and_open(state: State<'_, AppState>, ssh_session_id: u64, remote_path: String) -> Result<String, String> {
    export_sftp_for_filesql(&state.terminal, ssh_session_id, remote_path).await
}

#[tauri::command]
pub async fn filesql_federated_op(
    state: State<'_, AppState>,
    req: DesktopFederatedOp,
) -> Result<serde_json::Value, String> {
    execute_federated_op(&state.store, &state.terminal, &state.k8s, req).await
}
