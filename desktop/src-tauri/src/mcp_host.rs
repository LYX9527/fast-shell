//! Windows / Cross-Platform Tauri Host for `fastshell-mcp` (`desktop/src-tauri/src/mcp_host.rs`).
//!
//! Shares the exact `core/crates/mcp` (`fastshell-mcp`) Rust kernel with the macOS native Swift client:
//! - Runs `McpBridgeServer` on `127.0.0.1:<port>` writing `0600` `<app_data_dir>/mcp-bridge.json`
//! - Routes authenticated, policy-validated MCP & `fs` CLI calls directly to `AppState`
//!   (Connections, SQL `DatabaseHost`, `FileSQL`, Redis `ServicesHost`, `K8sHost`, `s3_oss_host`,
//!   SSH `agent_exec`, API Workbench, and `NetDiag`)
//! - Exposes Tauri IPC commands for `McpGatewaySettingsSection.tsx`.

use crate::file_sql_host::{
    FederatedSessionRegistry, DEFAULT_FEDERATED_SESSION_KEY, DEFAULT_PREVIEW_MAX_ROWS,
};
use crate::vault::{ConnectionGroup, ConnectionProfile};
use crate::vectordb_api_host::{execute_api_request_with_k8s, ApiExecutionRequest};
use crate::AppState;
use fastshell_mcp::{
    generate_mcp_client_config, resolve_fs_binary_path, run_offline_netdiag, BoxHostFuture,
    McpAuditEntry, McpAuditLedger, McpBridgeServer, McpBridgeStatus, McpGatewayConfig,
    McpHostHandler, McpToolRequest, BRIDGE_STATE_FILENAME,
};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::Instant;
use tauri::{AppHandle, Manager, State};
use tokio::sync::Mutex as AsyncMutex;

pub struct McpGatewayHost {
    app_data_dir: PathBuf,
    app_handle: OnceLock<AppHandle>,
    server: AsyncMutex<Option<McpBridgeServer>>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct McpUiStatusPayload {
    #[serde(flatten)]
    pub bridge: McpBridgeStatus,
    pub fs_binary_path: String,
}

impl McpGatewayHost {
    pub fn new(app_data_dir: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            app_data_dir,
            app_handle: OnceLock::new(),
            server: AsyncMutex::new(None),
        })
    }

    pub fn attach_app(&self, handle: AppHandle) {
        let _ = self.app_handle.set(handle);
    }

    pub async fn start_if_enabled(self: &Arc<Self>) {
        let cfg = McpGatewayConfig::load_from_dir(&self.app_data_dir);
        if cfg.enabled {
            let _ = self.ensure_started(cfg).await;
        }
    }

    async fn ensure_started(&self, cfg: McpGatewayConfig) -> Result<(), String> {
        let mut guard = self.server.lock().await;
        if let Some(ref srv) = *guard {
            srv.update_config(cfg)?;
            return Ok(());
        }
        let app_handle = self
            .app_handle
            .get()
            .cloned()
            .ok_or_else(|| "Tauri AppHandle not attached to McpGatewayHost".to_string())?;
        let dir_for_cfg = self.app_data_dir.clone();
        let handler: McpHostHandler = Arc::new(move |req: McpToolRequest| -> BoxHostFuture {
            let app = app_handle.clone();
            let app_dir = dir_for_cfg.clone();
            Box::pin(async move { route_tauri_mcp_tool(&app, &app_dir, req).await })
        });
        let started = McpBridgeServer::start(
            self.app_data_dir.clone(),
            "tauri-desktop",
            cfg,
            handler,
        )
        .await?;
        *guard = Some(started);
        Ok(())
    }

    pub async fn apply_config(&self, next: McpGatewayConfig) -> Result<McpUiStatusPayload, String> {
        next.save_to_dir(&self.app_data_dir)?;
        if next.enabled {
            self.ensure_started(next).await?;
        } else {
            let mut guard = self.server.lock().await;
            if let Some(mut srv) = guard.take() {
                srv.stop();
            }
        }
        Ok(self.status_payload().await)
    }

    pub async fn status_payload(&self) -> McpUiStatusPayload {
        let guard = self.server.lock().await;
        let bridge = if let Some(ref srv) = *guard {
            srv.status()
        } else {
            McpBridgeStatus {
                running: false,
                port: None,
                pid: None,
                started_at: None,
                host_kind: None,
                app_data_dir: self.app_data_dir.to_string_lossy().into_owned(),
                bridge_file: self
                    .app_data_dir
                    .join(BRIDGE_STATE_FILENAME)
                    .to_string_lossy()
                    .into_owned(),
                config: McpGatewayConfig::load_from_dir(&self.app_data_dir),
            }
        };
        McpUiStatusPayload {
            bridge,
            fs_binary_path: resolve_fs_binary_path(None),
        }
    }

    pub fn list_audit(&self, limit: usize) -> Vec<McpAuditEntry> {
        McpAuditLedger::new(&self.app_data_dir).list_recent(limit.clamp(1, 500))
    }

    pub fn clear_audit(&self) -> Result<(), String> {
        McpAuditLedger::new(&self.app_data_dir).clear()
    }
}

// ============================================================================
// Tauri IPC Commands for `McpGatewaySettingsSection.tsx`
// ============================================================================

#[tauri::command]
pub async fn mcp_gateway_status(state: State<'_, AppState>) -> Result<McpUiStatusPayload, String> {
    Ok(state.mcp.status_payload().await)
}

#[tauri::command]
pub async fn mcp_gateway_set_config(
    state: State<'_, AppState>,
    config: McpGatewayConfig,
) -> Result<McpUiStatusPayload, String> {
    state.mcp.apply_config(config).await
}

#[tauri::command]
pub fn mcp_gateway_client_config(client: String) -> Result<String, String> {
    let bin_path = resolve_fs_binary_path(None);
    let snippet = generate_mcp_client_config(&client, Some(&bin_path));
    serde_json::to_string_pretty(&snippet).map_err(|e| e.to_string())
}

#[tauri::command]
pub fn mcp_gateway_audit_list(
    state: State<'_, AppState>,
    limit: Option<usize>,
) -> Result<Vec<McpAuditEntry>, String> {
    Ok(state.mcp.list_audit(limit.unwrap_or(80)))
}

#[tauri::command]
pub fn mcp_gateway_audit_clear(state: State<'_, AppState>) -> Result<(), String> {
    state.mcp.clear_audit()
}

// ============================================================================
// Live Domain Tool Router into `AppState`
// ============================================================================

async fn route_tauri_mcp_tool(
    app: &AppHandle,
    app_data_dir: &PathBuf,
    req: McpToolRequest,
) -> Result<Value, String> {
    let state = app.state::<AppState>();
    let deps: &AppState = &state;
    let cfg = McpGatewayConfig::load_from_dir(app_data_dir);
    match req.tool.as_str() {
        "connections.list" => Ok(route_connections_list(deps, &req.params)),
        "sql.query" => route_sql_query(deps, &req.params).await,
        "sql.schema" => route_sql_schema(deps, &req.params).await,
        "filesql.query" => route_filesql_query(deps, &req.params).await,
        "redis.inspect" => route_redis_inspect(deps, &req.params).await,
        "k8s.inspect" => route_k8s_inspect(deps, &req.params).await,
        "s3.ls" => route_s3_ls(deps, &req.params).await,
        "ssh.exec" => route_ssh_exec(deps, &req.params).await,
        "api.run" => route_api_run(deps, &cfg, &req.params).await,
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
        other => Err(format!("Unsupported MCP tool '{other}' on desktop host")),
    }
}

fn build_group_tier_map(groups: &[ConnectionGroup]) -> HashMap<String, (String, String)> {
    groups
        .iter()
        .map(|g| {
            (
                g.id.to_ascii_lowercase(),
                (g.name.clone(), g.env_tier.to_ascii_uppercase()),
            )
        })
        .collect()
}

fn resolve_profile_tier(
    p: &ConnectionProfile,
    group_map: &HashMap<String, (String, String)>,
) -> (String, String) {
    let gid = p
        .group_id
        .as_deref()
        .unwrap_or("")
        .to_ascii_lowercase();
    let (grp_name, grp_tier) = group_map.get(&gid).cloned().unwrap_or_default();
    let eff_group = if !p.group.is_empty() {
        p.group.clone()
    } else {
        grp_name
    };
    let opt_tier = p
        .options
        .get("envTier")
        .map(|s| s.trim().to_ascii_uppercase())
        .unwrap_or_default();
    let eff_tier = if !opt_tier.is_empty() {
        opt_tier
    } else {
        grp_tier
    };
    (eff_group, eff_tier)
}

fn find_profile_by_id_or_name(
    deps: &AppState,
    token: &str,
    expected_kinds: &[&str],
) -> Result<(ConnectionProfile, String), String> {
    let key = token.trim();
    if key.is_empty() {
        return Err("Connection profile ID or name is required".into());
    }
    let profiles = deps.store.load_profiles();
    let groups = deps.store.load_groups();
    let group_map = build_group_tier_map(&groups);

    let matched = profiles
        .into_iter()
        .find(|p| {
            let kind_ok = expected_kinds.is_empty()
                || expected_kinds
                    .iter()
                    .any(|k| p.kind.eq_ignore_ascii_case(k) || p.engine.eq_ignore_ascii_case(k));
            kind_ok && (p.id.eq_ignore_ascii_case(key) || p.name.eq_ignore_ascii_case(key))
        })
        .ok_or_else(|| format!("Connection profile '{key}' not found"))?;
    let (_, tier) = resolve_profile_tier(&matched, &group_map);
    Ok((matched, tier))
}

fn route_connections_list(deps: &AppState, params: &Value) -> Value {
    let kind_filter = params
        .get("kind")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let env_filter = params
        .get("env")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_uppercase();

    let profiles = deps.store.load_profiles();
    let groups = deps.store.load_groups();
    let group_map = build_group_tier_map(&groups);

    let mut items = Vec::new();
    for p in &profiles {
        let (grp, tier) = resolve_profile_tier(p, &group_map);
        let norm_kind = match p.kind.as_str() {
            "kubernetes" => "k8s",
            "objectStorage" => "s3",
            other => other,
        };
        let eng = if p.engine.is_empty() {
            norm_kind
        } else {
            p.engine.as_str()
        };
        if !kind_filter.is_empty()
            && !norm_kind.eq_ignore_ascii_case(&kind_filter)
            && !eng.eq_ignore_ascii_case(&kind_filter)
        {
            continue;
        }
        if !env_filter.is_empty() && !tier.eq_ignore_ascii_case(&env_filter) {
            continue;
        }
        let address = if eng.eq_ignore_ascii_case("sqlite") && !p.file_path.is_empty() {
            p.file_path.clone()
        } else if norm_kind == "ssh" && !p.user.is_empty() {
            format!("{}@{}:{}", p.user, p.host, p.port)
        } else if !p.database.is_empty() {
            format!("{}:{}/{}", p.host, p.port, p.database)
        } else {
            format!("{}:{}", p.host, p.port)
        };
        items.push(json!({
            "id": p.id,
            "name": p.name,
            "kind": norm_kind,
            "engine": eng,
            "address": address,
            "group": grp,
            "envTier": tier,
            "hasTunnel": !p.ssh_tunnel_profile_id.is_empty(),
        }));
    }

    for req in deps.store.load_api_requests() {
        if !kind_filter.is_empty() && kind_filter != "api" {
            continue;
        }
        if !env_filter.is_empty() {
            continue;
        }
        items.push(json!({
            "id": req.id,
            "name": req.name,
            "kind": "api",
            "engine": req.method.to_ascii_uppercase(),
            "address": req.url,
            "group": req.group,
            "envTier": "",
            "hasTunnel": false,
        }));
    }

    json!({
        "mode": "tauri-desktop-bridge",
        "count": items.len(),
        "connections": items,
    })
}

async fn route_sql_query(deps: &AppState, params: &Value) -> Result<Value, String> {
    let profile_arg = params
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let sql = params.get("sql").and_then(|v| v.as_str()).unwrap_or("");
    let limit = params
        .get("limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(500)
        .clamp(1, 5_000) as usize;
    let (profile, env_tier) = find_profile_by_id_or_name(deps, profile_arg, &["database"])?;

    let started = Instant::now();
    let summary = deps
        .db
        .connect_with_k8s(
            &profile,
            None,
            &deps.terminal,
            Some(&deps.k8s),
            Some(&deps.store),
        )
        .await?;
    let res = deps
        .db
        .execute_sql(summary.session_id, sql.to_string())
        .await;
    let _ = deps.db.disconnect(summary.session_id).await;
    let qr = res?;
    let elapsed_ms = started.elapsed().as_millis() as u64;
    let total = qr.rows.len();
    let more = qr.more;
    let rows: Vec<Value> = qr
        .rows
        .into_iter()
        .take(limit)
        .map(|r| serde_json::to_value(r).unwrap_or(Value::Null))
        .collect();

    Ok(json!({
        "profile": profile.name,
        "engine": profile.engine,
        "envTier": env_tier,
        "columns": qr.columns,
        "rowCount": rows.len(),
        "rows": rows,
        "truncated": more || total > limit,
        "elapsedMs": elapsed_ms,
    }))
}

async fn route_sql_schema(deps: &AppState, params: &Value) -> Result<Value, String> {
    let profile_arg = params
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let table_filter = params
        .get("table")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let (profile, env_tier) = find_profile_by_id_or_name(deps, profile_arg, &["database"])?;

    let summary = deps
        .db
        .connect_with_k8s(
            &profile,
            None,
            &deps.terminal,
            Some(&deps.k8s),
            Some(&deps.store),
        )
        .await?;
    let objs_res = deps.db.list_objects(summary.session_id).await;
    let mut tables_out = Vec::new();
    if let Ok(objs) = objs_res {
        for obj in objs {
            if !table_filter.is_empty() && !obj.name.eq_ignore_ascii_case(table_filter) {
                continue;
            }
            let mut item = serde_json::to_value(&obj).unwrap_or_else(|_| json!({ "name": obj.name }));
            if !table_filter.is_empty() {
                if let Ok(cols) = deps.db.get_columns(summary.session_id, obj.handle).await {
                    if let Some(map) = item.as_object_mut() {
                        map.insert(
                            "columns".into(),
                            serde_json::to_value(cols).unwrap_or(Value::Null),
                        );
                    }
                }
            }
            tables_out.push(item);
        }
    } else if let Err(e) = objs_res {
        let _ = deps.db.disconnect(summary.session_id).await;
        return Err(e);
    }
    let _ = deps.db.disconnect(summary.session_id).await;

    Ok(json!({
        "profile": profile.name,
        "engine": profile.engine,
        "envTier": env_tier,
        "tableCount": tables_out.len(),
        "tables": tables_out,
    }))
}

async fn route_filesql_query(_deps: &AppState, params: &Value) -> Result<Value, String> {
    let mut files: Vec<String> = params
        .get("files")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();
    if let Some(single) = params
        .get("file")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if !files.contains(&single.to_string()) {
            files.push(single.to_string());
        }
    }
    let sql = params
        .get("sql")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    fastshell_mcp::PolicyGuard::validate_readonly_sql(&sql).into_result()?;
    let limit = params
        .get("limit")
        .and_then(|v| v.as_u64())
        .map(|n| n as usize);

    tokio::task::spawn_blocking(move || {
        if !files.is_empty() {
            fastshell_mcp::execute_offline_filesql(&files, &sql, limit.unwrap_or(1_000))
        } else {
            let sess_arc = FederatedSessionRegistry::global()
                .get_or_create(DEFAULT_FEDERATED_SESSION_KEY)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB federated session lock poisoned".to_string())?;
            let res = sess.query(&sql, Some(limit.unwrap_or(DEFAULT_PREVIEW_MAX_ROWS)))?;
            let row_count = res.rows.len();
            let mut val = serde_json::to_value(res).map_err(|e| e.to_string())?;
            if let Some(obj) = val.as_object_mut() {
                obj.insert("engine".into(), json!("duckdb"));
                obj.insert("rowCount".into(), json!(row_count));
            }
            Ok(val)
        }
    })
    .await
    .map_err(|e| format!("FileSQL DuckDB worker failed: {e}"))?
}

async fn route_redis_inspect(deps: &AppState, params: &Value) -> Result<Value, String> {
    let profile_arg = params
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let (profile, env_tier) = find_profile_by_id_or_name(deps, profile_arg, &["redis"])?;
    let sid = deps
        .services
        .redis_connect_with_k8s(
            &profile,
            &deps.terminal,
            Some(&deps.k8s),
            Some(&deps.store),
        )
        .await?;

    let out = if let Some(key) = params
        .get("key")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
    {
        deps.services
            .redis_get_key(sid, key.to_string(), None)
            .await
            .and_then(|detail| serde_json::to_value(detail).map_err(|e| e.to_string()))
    } else if let Some(cmd_val) = params.get("command").filter(|v| !v.is_null()) {
        let cmd_line = match cmd_val {
            Value::Array(arr) => arr
                .iter()
                .filter_map(|x| x.as_str())
                .collect::<Vec<_>>()
                .join(" "),
            Value::String(s) => s.clone(),
            _ => String::new(),
        };
        if !cmd_line.trim().is_empty() {
            deps.services
                .redis_raw_command(sid, cmd_line)
                .await
                .map(|reply| json!({ "profile": profile.name, "envTier": env_tier, "reply": reply }))
        } else {
            deps.services
                .redis_scan(sid, "0".into(), "*".into(), 100)
                .await
                .and_then(|p| serde_json::to_value(p).map_err(|e| e.to_string()))
        }
    } else {
        let pat = params
            .get("pattern")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("*");
        deps.services
            .redis_scan(sid, "0".into(), pat.to_string(), 100)
            .await
            .and_then(|p| serde_json::to_value(p).map_err(|e| e.to_string()))
    };
    let _ = deps.services.redis_disconnect(sid).await;
    let mut val = out?;
    if let Some(obj) = val.as_object_mut() {
        obj.insert("envTier".into(), json!(env_tier));
        obj.insert("profile".into(), json!(profile.name));
    }
    Ok(val)
}

async fn route_k8s_inspect(deps: &AppState, params: &Value) -> Result<Value, String> {
    let profile_arg = params
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let resource = params
        .get("resource")
        .and_then(|v| v.as_str())
        .unwrap_or("pods")
        .trim()
        .to_ascii_lowercase();
    let namespace = params
        .get("namespace")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("default")
        .to_string();
    let (profile, env_tier) =
        find_profile_by_id_or_name(deps, profile_arg, &["k8s", "kubernetes"])?;

    if resource == "logs" || resource == "log" {
        let pod = params
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| "Parameter 'name' (Pod name) is required for resource='logs'".to_string())?;
        let container = params
            .get("container")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(str::to_owned);
        let tail = params
            .get("tailLines")
            .and_then(|v| v.as_u64())
            .map(|n| n as u32)
            .or(Some(200));
        let logs = deps
            .k8s
            .pod_logs(&deps.store, &deps.terminal, &profile.id, &namespace, pod, container, tail)
            .await?;
        return Ok(json!({
            "profile": profile.name,
            "envTier": env_tier,
            "namespace": namespace,
            "pod": pod,
            "logs": logs,
        }));
    }

    let items = deps
        .k8s
        .list_resources(
            &deps.store,
            &deps.terminal,
            &profile.id,
            &resource,
            Some(namespace.clone()),
        )
        .await?;
    Ok(json!({
        "profile": profile.name,
        "envTier": env_tier,
        "namespace": namespace,
        "resource": resource,
        "items": items,
    }))
}

async fn route_s3_ls(deps: &AppState, params: &Value) -> Result<Value, String> {
    let profile_arg = params
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let (profile, env_tier) =
        find_profile_by_id_or_name(deps, profile_arg, &["s3", "objectStorage", "oss"])?;
    let req_bucket = params
        .get("bucket")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let default_bucket = profile
        .options
        .get("s3Bucket")
        .or_else(|| profile.options.get("defaultBucket"))
        .map(String::as_str)
        .unwrap_or("")
        .trim();
    let bucket = if !req_bucket.is_empty() {
        req_bucket
    } else {
        default_bucket
    };
    let prefix = params
        .get("prefix")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned);

    if bucket.is_empty() && prefix.is_none() {
        let buckets =
            crate::s3_oss_host::list_buckets(&deps.store, &deps.terminal, &deps.k8s, &profile.id)
                .await?;
        return Ok(json!({
            "profile": profile.name,
            "envTier": env_tier,
            "buckets": buckets,
        }));
    }
    let target_bucket = if !bucket.is_empty() {
        bucket.to_string()
    } else {
        crate::s3_oss_host::list_buckets(&deps.store, &deps.terminal, &deps.k8s, &profile.id)
            .await?
            .into_iter()
            .next()
            .map(|b| b.name)
            .ok_or_else(|| "No bucket specified and account returned zero buckets".to_string())?
    };
    let listed = crate::s3_oss_host::list_objects(
        &deps.store,
        &deps.terminal,
        &deps.k8s,
        &profile.id,
        &target_bucket,
        prefix,
        None,
    )
    .await?;
    let mut val = serde_json::to_value(listed).map_err(|e| e.to_string())?;
    if let Some(obj) = val.as_object_mut() {
        obj.insert("profile".into(), json!(profile.name));
        obj.insert("envTier".into(), json!(env_tier));
        obj.insert("bucket".into(), json!(target_bucket));
    }
    Ok(val)
}

async fn route_ssh_exec(deps: &AppState, params: &Value) -> Result<Value, String> {
    let profile_arg = params
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let argv: Vec<String> = params
        .get("argv")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();
    let (profile, env_tier) = find_profile_by_id_or_name(deps, profile_arg, &["ssh"])?;
    let out = deps
        .terminal
        .ssh_agent_exec_for_profile(&profile, argv)
        .await?;
    Ok(json!({
        "profile": profile.name,
        "envTier": env_tier,
        "exitCode": out.exit_code,
        "stdout": out.stdout,
        "stderr": out.stderr,
        "truncated": out.truncated,
    }))
}

async fn route_api_run(
    deps: &AppState,
    cfg: &McpGatewayConfig,
    params: &Value,
) -> Result<Value, String> {
    let req_token = params
        .get("request")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if req_token.is_empty() {
        return Err("Saved API request ID or name is required".into());
    }
    let saved = deps
        .store
        .load_api_requests()
        .into_iter()
        .find(|r| r.id.eq_ignore_ascii_case(req_token) || r.name.eq_ignore_ascii_case(req_token))
        .ok_or_else(|| format!("Saved API request '{req_token}' not found"))?;

    let is_prod = saved.group.to_ascii_uppercase().contains("PROD");
    if cfg.prod_read_only_lock && is_prod {
        let m = saved.method.trim().to_ascii_uppercase();
        if !matches!(m.as_str(), "GET" | "HEAD" | "OPTIONS") {
            return Err(format!(
                "PROD Read-Only Lock: HTTP method '{m}' is blocked on PROD API request '{}'",
                saved.name
            ));
        }
    }

    let exec_req = ApiExecutionRequest {
        request_id: Some(saved.id.clone()),
        method: saved.method.clone(),
        url: saved.url.clone(),
        headers: saved.headers.clone(),
        body: saved.body.clone(),
        ca_pem: String::new(),
        timeout_ms: Some(30_000),
        expected_status: saved.expected_status,
        expected_contains: saved.expected_contains.clone(),
        follows_redirects: Some(true),
        multipart_fields: Vec::new(),
        multipart_files: Vec::new(),
        insecure_skip_verify: false,
        ssh_tunnel_profile_id: None,
        k8s_tunnel_profile_id: None,
        k8s_tunnel_spec: None,
        cookie_session_id: None,
    };
    let resp = execute_api_request_with_k8s(
        exec_req,
        Some(Arc::clone(&deps.terminal)),
        Some(Arc::clone(&deps.k8s)),
        Some(Arc::clone(&deps.store)),
    )
    .await?;

    Ok(json!({
        "request": saved.name,
        "method": saved.method.to_ascii_uppercase(),
        "status": resp.status,
        "statusText": resp.status_text,
        "elapsedMs": resp.elapsed_ms,
        "headers": resp.headers,
        "body": resp.body,
        "envTier": if is_prod { "PROD" } else { "" },
    }))
}
