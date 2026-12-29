//! Local Authenticated Bridge Server (`McpBridgeServer`) & Auto-Discovery Client (`McpBridgeClient`).
//!
//! - Listens strictly on `127.0.0.1:0` (random OS-assigned loopback port, never `0.0.0.0`).
//! - Persists `{ port, token, pid, started_at }` atomically with `0600` permissions to `<app_data_dir>/mcp-bridge.json`.
//! - Authenticates every HTTP request via 256-bit random Bearer Token checked in constant time (`subtle::ConstantTimeEq` over SHA-256 digests).
//! - Rejects unauthenticated/invalid tokens with `HTTP 401 Unauthorized` and records the security event in `McpAuditLedger`.
//! - Enforces `PolicyGuard` pre-execution and `ZeroTrustRedactor` post-execution before returning any payload.

use crate::audit::{now_epoch_secs, McpAuditEntry, McpAuditLedger};
use crate::config::{
    discover_app_data_dirs, write_secure_file_0600, McpGatewayConfig, BRIDGE_STATE_FILENAME,
    MCP_SERVER_VERSION,
};
use crate::policy::{PolicyGuard, PolicyVerdict};
use crate::redactor::ZeroTrustRedactor;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::future::Future;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

const MAX_HTTP_REQUEST_BYTES: usize = 4 * 1024 * 1024;
const MAX_HTTP_RESPONSE_BYTES: usize = 16 * 1024 * 1024;

pub type BoxHostFuture = Pin<Box<dyn Future<Output = Result<serde_json::Value, String>> + Send>>;
pub type McpHostHandler = Arc<dyn Fn(McpToolRequest) -> BoxHostFuture + Send + Sync>;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct McpBridgeStateFile {
    pub port: u16,
    pub token: String,
    pub pid: u32,
    #[serde(alias = "startedAt")]
    pub started_at: u64,
    #[serde(default, alias = "hostKind")]
    pub host_kind: String,
    #[serde(default)]
    pub version: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpBridgeStatus {
    pub running: bool,
    pub port: Option<u16>,
    pub pid: Option<u32>,
    pub started_at: Option<u64>,
    pub host_kind: Option<String>,
    pub app_data_dir: String,
    pub bridge_file: String,
    pub config: McpGatewayConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpToolRequest {
    pub tool: String,
    #[serde(default)]
    pub params: serde_json::Value,
    #[serde(default = "default_source")]
    pub source: String,
    #[serde(default = "default_client_name")]
    pub client_name: String,
}

fn default_source() -> String {
    "mcp".to_string()
}

fn default_client_name() -> String {
    "mcp-client".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpToolResponse {
    pub ok: bool,
    #[serde(default)]
    pub blocked: bool,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub data: Option<serde_json::Value>,
    #[serde(default)]
    pub redacted: bool,
    #[serde(default)]
    pub redaction_count: usize,
    #[serde(default)]
    pub via_bridge: bool,
}

pub struct McpBridgeServer {
    app_data_dir: PathBuf,
    bridge_file_path: PathBuf,
    state_file: McpBridgeStateFile,
    config: Arc<RwLock<McpGatewayConfig>>,
    ledger: Arc<McpAuditLedger>,
    shutdown_tx: Option<watch::Sender<bool>>,
}

impl McpBridgeServer {
    /// Starts the local authenticated loopback bridge server on `127.0.0.1:0`.
    pub async fn start(
        app_data_dir: PathBuf,
        host_kind: impl Into<String>,
        initial_config: McpGatewayConfig,
        handler: McpHostHandler,
    ) -> Result<Self, String> {
        fs::create_dir_all(&app_data_dir)
            .map_err(|e| format!("Failed to create app data dir {}: {e}", app_data_dir.display()))?;

        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| format!("Failed to bind MCP loopback bridge on 127.0.0.1:0: {e}"))?;
        let bound_addr: SocketAddr = listener
            .local_addr()
            .map_err(|e| format!("Failed to read bound loopback address: {e}"))?;
        if !bound_addr.ip().is_loopback() {
            return Err("Security invariant violation: MCP bridge must bind strictly to loopback".into());
        }

        let token_bytes: [u8; 32] = rand::random();
        let token_hex = hex::encode(token_bytes);
        let pid = std::process::id();
        let started_at = now_epoch_secs();
        let state_file = McpBridgeStateFile {
            port: bound_addr.port(),
            token: token_hex.clone(),
            pid,
            started_at,
            host_kind: host_kind.into(),
            version: MCP_SERVER_VERSION.to_string(),
        };

        let bridge_file_path = app_data_dir.join(BRIDGE_STATE_FILENAME);
        let state_bytes = serde_json::to_vec_pretty(&state_file).map_err(|e| e.to_string())?;
        write_secure_file_0600(&bridge_file_path, &state_bytes)?;

        let config = Arc::new(RwLock::new(initial_config));
        let ledger = Arc::new(McpAuditLedger::new(app_data_dir.clone()));
        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

        let cfg_clone = Arc::clone(&config);
        let ledger_clone = Arc::clone(&ledger);
        let state_meta = state_file.clone();

        tokio::spawn(async move {
            loop {
                tokio::select! {
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    accept_res = listener.accept() => {
                        let Ok((stream, peer)) = accept_res else {
                            continue;
                        };
                        if !peer.ip().is_loopback() {
                            continue;
                        }
                        let handler_c = Arc::clone(&handler);
                        let cfg_c = Arc::clone(&cfg_clone);
                        let ledger_c = Arc::clone(&ledger_clone);
                        let meta_c = state_meta.clone();
                        tokio::spawn(async move {
                            let _ = handle_bridge_http_conn(stream, meta_c, cfg_c, ledger_c, handler_c).await;
                        });
                    }
                }
            }
        });

        Ok(Self {
            app_data_dir,
            bridge_file_path,
            state_file,
            config,
            ledger,
            shutdown_tx: Some(shutdown_tx),
        })
    }

    pub fn port(&self) -> u16 {
        self.state_file.port
    }

    pub fn token(&self) -> &str {
        &self.state_file.token
    }

    pub fn state_file(&self) -> &McpBridgeStateFile {
        &self.state_file
    }

    pub fn app_data_dir(&self) -> &Path {
        &self.app_data_dir
    }

    pub fn ledger(&self) -> &Arc<McpAuditLedger> {
        &self.ledger
    }

    pub fn update_config(&self, next: McpGatewayConfig) -> Result<(), String> {
        next.save_to_dir(&self.app_data_dir)?;
        *self.config.write().unwrap_or_else(|e| e.into_inner()) = next;
        Ok(())
    }

    pub fn current_config(&self) -> McpGatewayConfig {
        self.config.read().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn status(&self) -> McpBridgeStatus {
        McpBridgeStatus {
            running: true,
            port: Some(self.state_file.port),
            pid: Some(self.state_file.pid),
            started_at: Some(self.state_file.started_at),
            host_kind: Some(self.state_file.host_kind.clone()),
            app_data_dir: self.app_data_dir.to_string_lossy().into_owned(),
            bridge_file: self.bridge_file_path.to_string_lossy().into_owned(),
            config: self.current_config(),
        }
    }

    pub fn stop(&mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(true);
        }
        cleanup_own_bridge_file(&self.bridge_file_path, self.state_file.pid, self.state_file.port);
    }
}

impl Drop for McpBridgeServer {
    fn drop(&mut self) {
        self.stop();
    }
}

fn cleanup_own_bridge_file(path: &Path, expected_pid: u32, expected_port: u16) {
    if let Ok(bytes) = fs::read(path) {
        if let Ok(cur) = serde_json::from_slice::<McpBridgeStateFile>(&bytes) {
            if cur.pid == expected_pid && cur.port == expected_port {
                let _ = fs::remove_file(path);
            }
        }
    }
}

/// Constant-time 256-bit Bearer token verification using SHA-256 digests + `subtle::ConstantTimeEq`.
pub fn verify_bearer_token_constant_time(supplied_header: Option<&str>, expected_token: &str) -> bool {
    let Some(hdr) = supplied_header else {
        return false;
    };
    let trimmed = hdr.trim();
    if trimmed.len() < 8 || !trimmed.as_bytes()[..7].eq_ignore_ascii_case(b"bearer ") {
        return false;
    }
    let candidate = trimmed[7..].trim();
    let cand_hash = Sha256::digest(candidate.as_bytes());
    let exp_hash = Sha256::digest(expected_token.as_bytes());
    let len_eq = (candidate.len() as u64).ct_eq(&(expected_token.len() as u64));
    let hash_eq = cand_hash.as_slice().ct_eq(exp_hash.as_slice());
    bool::from(len_eq & hash_eq)
}

async fn handle_bridge_http_conn(
    mut stream: TcpStream,
    meta: McpBridgeStateFile,
    config: Arc<RwLock<McpGatewayConfig>>,
    ledger: Arc<McpAuditLedger>,
    handler: McpHostHandler,
) -> Result<(), String> {
    let req = tokio::time::timeout(Duration::from_secs(15), read_http_request(&mut stream))
        .await
        .map_err(|_| "HTTP read timeout".to_string())??;

    if !verify_bearer_token_constant_time(req.auth_header.as_deref(), &meta.token) {
        let entry = McpAuditEntry::new(
            "bridge",
            "unauthenticated-peer",
            "bridge.auth",
            format!("127.0.0.1:{}", meta.port),
            "",
            0,
            "blocked",
            Some("401 Unauthorized: missing or invalid 256-bit Bearer token".into()),
            false,
            0,
            &format!("{} {}", req.method, req.path),
        );
        let _ = ledger.append(&entry);
        let body = serde_json::to_vec(&McpToolResponse {
            ok: false,
            blocked: true,
            error: Some("401 Unauthorized: invalid or missing FastShell MCP Bridge bearer token".into()),
            data: None,
            redacted: false,
            redaction_count: 0,
            via_bridge: true,
        })
        .unwrap_or_default();
        return write_http_response(&mut stream, 401, "Unauthorized", &body).await;
    }

    if req.method == "GET" && req.path == "/v1/health" {
        let cfg = config.read().unwrap_or_else(|e| e.into_inner()).clone();
        let body = serde_json::to_vec(&serde_json::json!({
            "ok": true,
            "port": meta.port,
            "pid": meta.pid,
            "started_at": meta.started_at,
            "hostKind": meta.host_kind,
            "version": meta.version,
            "config": cfg,
        }))
        .unwrap_or_default();
        return write_http_response(&mut stream, 200, "OK", &body).await;
    }

    if req.method != "POST" || req.path != "/v1/invoke" {
        let body = br#"{"ok":false,"error":"Not Found"}"#;
        return write_http_response(&mut stream, 404, "Not Found", body).await;
    }

    let tool_req: McpToolRequest = match serde_json::from_slice(&req.body) {
        Ok(r) => r,
        Err(e) => {
            let body = serde_json::to_vec(&McpToolResponse {
                ok: false,
                blocked: false,
                error: Some(format!("Malformed JSON request: {e}")),
                data: None,
                redacted: false,
                redaction_count: 0,
                via_bridge: true,
            })
            .unwrap_or_default();
            return write_http_response(&mut stream, 400, "Bad Request", &body).await;
        }
    };

    let cfg_snapshot = config.read().unwrap_or_else(|e| e.into_inner()).clone();
    let resp = execute_with_guard_and_audit(&cfg_snapshot, &ledger, tool_req, handler).await;
    let status_code = if resp.blocked { 403 } else if resp.ok { 200 } else { 500 };
    let reason_phrase = match status_code {
        200 => "OK",
        403 => "Forbidden",
        _ => "Internal Server Error",
    };
    let body = serde_json::to_vec(&resp).unwrap_or_default();
    write_http_response(&mut stream, status_code, reason_phrase, &body).await
}

/// Shared execution wrapper enforcing `PolicyGuard`, `ZeroTrustRedactor`, and `McpAuditLedger`.
pub async fn execute_with_guard_and_audit(
    cfg: &McpGatewayConfig,
    ledger: &McpAuditLedger,
    mut req: McpToolRequest,
    handler: McpHostHandler,
) -> McpToolResponse {
    req.tool = canonicalize_tool_name(&req.tool);
    let started = Instant::now();
    let target_profile = extract_target_label(&req);
    let summary_hint = extract_request_summary(&req);
    let req_env_tier = req
        .params
        .get("envTier")
        .or_else(|| req.params.get("env"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    if let PolicyVerdict::Blocked(reason) = validate_request_policy(cfg, &req) {
        let elapsed = started.elapsed().as_millis() as u64;
        let entry = McpAuditEntry::new(
            &req.source,
            &req.client_name,
            &req.tool,
            &target_profile,
            &req_env_tier,
            elapsed,
            "blocked",
            Some(reason.clone()),
            false,
            0,
            &summary_hint,
        );
        let _ = ledger.append(&entry);
        return McpToolResponse {
            ok: false,
            blocked: true,
            error: Some(reason),
            data: None,
            redacted: false,
            redaction_count: 0,
            via_bridge: true,
        };
    }

    match handler(req.clone()).await {
        Ok(mut value) => {
            let resolved_tier = value
                .get("envTier")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&req_env_tier)
                .to_string();
            let redaction_count = if cfg.zero_trust_redaction {
                redact_json_value(&mut value)
            } else {
                0
            };
            let redacted = redaction_count > 0;
            let elapsed = started.elapsed().as_millis() as u64;
            let entry = McpAuditEntry::new(
                &req.source,
                &req.client_name,
                &req.tool,
                &target_profile,
                &resolved_tier,
                elapsed,
                "ok",
                None,
                redacted,
                redaction_count,
                &summary_hint,
            );
            let _ = ledger.append(&entry);
            McpToolResponse {
                ok: true,
                blocked: false,
                error: None,
                data: Some(value),
                redacted,
                redaction_count,
                via_bridge: true,
            }
        }
        Err(err_msg) => {
            let is_policy_block = err_msg.starts_with("Policy denied:")
                || err_msg.starts_with("PROD Read-Only Lock:");
            let (clean_err, r_cnt) = if cfg.zero_trust_redaction {
                let res = ZeroTrustRedactor::redact(&err_msg);
                (res.text, res.count)
            } else {
                (err_msg, 0)
            };
            let elapsed = started.elapsed().as_millis() as u64;
            let entry = McpAuditEntry::new(
                &req.source,
                &req.client_name,
                &req.tool,
                &target_profile,
                &req_env_tier,
                elapsed,
                if is_policy_block { "blocked" } else { "error" },
                if is_policy_block {
                    Some(clean_err.clone())
                } else {
                    None
                },
                r_cnt > 0,
                r_cnt,
                &format!("{summary_hint} -> {clean_err}"),
            );
            let _ = ledger.append(&entry);
            McpToolResponse {
                ok: false,
                blocked: is_policy_block,
                error: Some(clean_err),
                data: None,
                redacted: r_cnt > 0,
                redaction_count: r_cnt,
                via_bridge: true,
            }
        }
    }
}

pub fn canonicalize_tool_name(raw: &str) -> String {
    match raw.trim() {
        "fastshell_status" | "status" => "status".into(),
        "fastshell_connections_list" | "connections.list" => "connections.list".into(),
        "fastshell_sql_query" | "sql.query" => "sql.query".into(),
        "fastshell_sql_schema" | "sql.schema" => "sql.schema".into(),
        "fastshell_filesql_query" | "filesql.query" => "filesql.query".into(),
        "fastshell_redis_inspect" | "redis.inspect" => "redis.inspect".into(),
        "fastshell_k8s_inspect" | "k8s.inspect" => "k8s.inspect".into(),
        "fastshell_s3_ls" | "s3.ls" => "s3.ls".into(),
        "fastshell_ssh_exec" | "ssh.exec" => "ssh.exec".into(),
        "fastshell_api_run" | "api.run" => "api.run".into(),
        "fastshell_netdiag" | "netdiag" => "netdiag".into(),
        "fastshell_redact" | "redact" => "redact".into(),
        other => other.to_string(),
    }
}

pub fn validate_request_policy(cfg: &McpGatewayConfig, req: &McpToolRequest) -> PolicyVerdict {
    if let PolicyVerdict::Blocked(r) = PolicyGuard::check_domain(cfg, &req.tool) {
        return PolicyVerdict::Blocked(r);
    }
    match req.tool.as_str() {
        "sql.query" | "filesql.query" => {
            let sql = req
                .params
                .get("sql")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            PolicyGuard::validate_readonly_sql(sql)
        }
        "redis.inspect" => {
            if let Some(cmd_val) = req.params.get("command") {
                let args: Vec<String> = match cmd_val {
                    serde_json::Value::Array(arr) => arr
                        .iter()
                        .filter_map(|x| x.as_str().map(str::to_owned))
                        .collect(),
                    serde_json::Value::String(s) if !s.trim().is_empty() => {
                        s.split_whitespace().map(str::to_owned).collect()
                    }
                    _ => Vec::new(),
                };
                if !args.is_empty() {
                    return PolicyGuard::validate_readonly_redis_command(&args);
                }
            }
            PolicyVerdict::Allowed
        }
        "ssh.exec" => {
            let argv: Vec<String> = match req.params.get("argv") {
                Some(serde_json::Value::Array(arr)) => arr
                    .iter()
                    .filter_map(|x| x.as_str().map(str::to_owned))
                    .collect(),
                Some(serde_json::Value::String(s)) if !s.trim().is_empty() => {
                    // Reject shell metacharacters directly before splitting
                    if s.contains([';', '|', '&', '`', '>', '<', '\n', '\r']) || s.contains("$(") {
                        return PolicyVerdict::Blocked(
                            "Policy denied: shell operators/pipelines are prohibited in SSH command".into(),
                        );
                    }
                    s.split_whitespace().map(str::to_owned).collect()
                }
                _ => Vec::new(),
            };
            PolicyGuard::validate_readonly_ssh_argv(&argv)
        }
        "k8s.inspect" => {
            let resource = req
                .params
                .get("resource")
                .and_then(|v| v.as_str())
                .unwrap_or("pods")
                .trim()
                .to_ascii_lowercase();
            if !matches!(
                resource.as_str(),
                "pods" | "pod" | "deployments" | "deployment" | "deploy" | "services" | "service" | "svc" | "events" | "event" | "logs" | "log" | "namespaces" | "ns"
            ) {
                return PolicyVerdict::Blocked(format!(
                    "Policy denied: Kubernetes resource '{resource}' is not in the read-only inspection whitelist (pods/deployments/services/events/logs)"
                ));
            }
            PolicyVerdict::Allowed
        }
        "api.run" => {
            let method = req
                .params
                .get("method")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let tier = req
                .params
                .get("envTier")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if !method.is_empty() && !tier.is_empty() {
                return PolicyGuard::check_prod_api_method(cfg, tier, method);
            }
            PolicyVerdict::Allowed
        }
        _ => PolicyVerdict::Allowed,
    }
}

pub fn redact_json_value(value: &mut serde_json::Value) -> usize {
    match value {
        serde_json::Value::String(s) => {
            let res = ZeroTrustRedactor::redact(s);
            if res.count > 0 {
                *s = res.text;
            }
            res.count
        }
        serde_json::Value::Array(arr) => arr.iter_mut().map(redact_json_value).sum(),
        serde_json::Value::Object(map) => {
            let mut total = 0usize;
            for (k, v) in map.iter_mut() {
                let kl = k.to_ascii_lowercase();
                if matches!(
                    kl.as_str(),
                    "password"
                        | "secret"
                        | "privatekey"
                        | "private_key"
                        | "secretaccesskey"
                        | "secret_access_key"
                        | "bearertoken"
                        | "bearer_token"
                        | "clientsecret"
                        | "client_secret"
                        | "passphrase"
                ) {
                    if let serde_json::Value::String(s) = v {
                        if !s.is_empty() && !s.starts_with("[REDACTED") {
                            *s = "[REDACTED_SECRET]".to_string();
                            total += 1;
                            continue;
                        }
                    }
                }
                total += redact_json_value(v);
            }
            total
        }
        _ => 0,
    }
}

fn extract_target_label(req: &McpToolRequest) -> String {
    for key in ["profile", "request", "host", "file"] {
        if let Some(s) = req.params.get(key).and_then(|v| v.as_str()) {
            if !s.trim().is_empty() {
                return s.trim().to_string();
            }
        }
    }
    if let Some(arr) = req.params.get("files").and_then(|v| v.as_array()) {
        let joined: Vec<&str> = arr.iter().filter_map(|v| v.as_str()).take(2).collect();
        if !joined.is_empty() {
            return joined.join(", ");
        }
    }
    "-".to_string()
}

fn extract_request_summary(req: &McpToolRequest) -> String {
    if let Some(sql) = req.params.get("sql").and_then(|v| v.as_str()) {
        return sql.replace('\n', " ");
    }
    if let Some(argv) = req.params.get("argv").and_then(|v| v.as_array()) {
        let words: Vec<&str> = argv.iter().filter_map(|v| v.as_str()).collect();
        if !words.is_empty() {
            return words.join(" ");
        }
    }
    if let Some(res) = req.params.get("resource").and_then(|v| v.as_str()) {
        let ns = req
            .params
            .get("namespace")
            .and_then(|v| v.as_str())
            .unwrap_or("default");
        return format!("k8s {res} (-n {ns})");
    }
    if let Some(key) = req.params.get("key").and_then(|v| v.as_str()) {
        if !key.is_empty() {
            return format!("key={key}");
        }
    }
    if let Some(pat) = req.params.get("pattern").and_then(|v| v.as_str()) {
        if !pat.is_empty() {
            return format!("SCAN {pat}");
        }
    }
    req.tool.clone()
}

// ============================================================================
// Auto-Discovery Loopback Client (`McpBridgeClient`)
// ============================================================================

#[derive(Debug, Clone)]
pub struct DiscoveredBridge {
    pub app_data_dir: PathBuf,
    pub bridge_file: PathBuf,
    pub state: McpBridgeStateFile,
}

pub struct McpBridgeClient {
    discovered: DiscoveredBridge,
}

impl McpBridgeClient {
    pub fn from_state(app_data_dir: PathBuf, state: McpBridgeStateFile) -> Self {
        let bridge_file = app_data_dir.join(BRIDGE_STATE_FILENAME);
        Self {
            discovered: DiscoveredBridge {
                app_data_dir,
                bridge_file,
                state,
            },
        }
    }

    /// Scans candidate FastShell app data directories across macOS/Win/Linux for a live `mcp-bridge.json`.
    pub async fn discover() -> Option<Self> {
        for dir in discover_app_data_dirs() {
            let bridge_file = dir.join(BRIDGE_STATE_FILENAME);
            let Ok(bytes) = fs::read(&bridge_file) else {
                continue;
            };
            let Ok(state) = serde_json::from_slice::<McpBridgeStateFile>(&bytes) else {
                continue;
            };
            if state.port == 0 || state.token.len() < 32 || !is_pid_likely_alive(state.pid) {
                continue;
            }
            let client = Self {
                discovered: DiscoveredBridge {
                    app_data_dir: dir,
                    bridge_file,
                    state,
                },
            };
            if client.health().await.is_ok() {
                return Some(client);
            }
        }
        None
    }

    pub fn discovered(&self) -> &DiscoveredBridge {
        &self.discovered
    }

    pub async fn health(&self) -> Result<serde_json::Value, String> {
        let raw = self
            .send_raw_http("GET", "/v1/health", &[], Duration::from_millis(1200))
            .await?;
        if raw.status_code != 200 {
            return Err(format!("Bridge health check returned HTTP {}", raw.status_code));
        }
        serde_json::from_slice(&raw.body).map_err(|e| format!("Invalid bridge health JSON: {e}"))
    }

    pub async fn invoke(&self, req: &McpToolRequest) -> Result<McpToolResponse, String> {
        let payload = serde_json::to_vec(req).map_err(|e| e.to_string())?;
        let raw = self
            .send_raw_http("POST", "/v1/invoke", &payload, Duration::from_secs(60))
            .await?;
        serde_json::from_slice::<McpToolResponse>(&raw.body).map_err(|e| {
            format!(
                "Invalid bridge response (HTTP {}): {e}",
                raw.status_code
            )
        })
    }

    /// Low-level request with custom token for 401 rejection verification in integration tests.
    pub async fn invoke_with_token(
        port: u16,
        bearer_token: Option<&str>,
        req: &McpToolRequest,
    ) -> Result<(u16, McpToolResponse), String> {
        let payload = serde_json::to_vec(req).map_err(|e| e.to_string())?;
        let raw = send_http_loopback(
            port,
            "POST",
            "/v1/invoke",
            bearer_token,
            &payload,
            Duration::from_secs(10),
        )
        .await?;
        let parsed = serde_json::from_slice::<McpToolResponse>(&raw.body)
            .map_err(|e| format!("Invalid JSON response: {e}"))?;
        Ok((raw.status_code, parsed))
    }

    async fn send_raw_http(
        &self,
        method: &str,
        path: &str,
        body: &[u8],
        timeout_dur: Duration,
    ) -> Result<ParsedHttpResponse, String> {
        send_http_loopback(
            self.discovered.state.port,
            method,
            path,
            Some(&self.discovered.state.token),
            body,
            timeout_dur,
        )
        .await
    }
}

fn is_pid_likely_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    #[cfg(unix)]
    {
        // SAFETY: kill(pid, 0) performs no signal delivery; only probes process existence.
        let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
        if rc == 0 {
            return true;
        }
        let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        err == libc::EPERM
    }
    #[cfg(not(unix))]
    {
        true
    }
}

// ============================================================================
// Minimal Zero-Dependency Loopback HTTP/1.1 Wire Codec
// ============================================================================

struct ParsedHttpRequest {
    method: String,
    path: String,
    auth_header: Option<String>,
    body: Vec<u8>,
}

struct ParsedHttpResponse {
    status_code: u16,
    body: Vec<u8>,
}

async fn read_http_request(stream: &mut TcpStream) -> Result<ParsedHttpRequest, String> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        let n = stream
            .read(&mut chunk)
            .await
            .map_err(|e| format!("Socket read error: {e}"))?;
        if n == 0 {
            return Err("Peer closed connection before HTTP headers completed".into());
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(pos) = find_double_crlf(&buf) {
            break pos;
        }
        if buf.len() > 65_536 {
            return Err("HTTP request headers exceed 64 KiB".into());
        }
    };

    let hdr_text = std::str::from_utf8(&buf[..header_end])
        .map_err(|_| "Non-UTF8 HTTP request header".to_string())?;
    let mut lines = hdr_text.split("\r\n");
    let req_line = lines.next().ok_or("Empty HTTP request line")?;
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_uppercase();
    let path = parts.next().unwrap_or("/").to_string();

    let mut content_len = 0usize;
    let mut auth_header = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let k_trim = k.trim();
            if k_trim.eq_ignore_ascii_case("content-length") {
                content_len = v
                    .trim()
                    .parse::<usize>()
                    .map_err(|_| "Invalid Content-Length".to_string())?;
            } else if k_trim.eq_ignore_ascii_case("authorization") {
                auth_header = Some(v.trim().to_string());
            }
        }
    }

    if content_len > MAX_HTTP_REQUEST_BYTES {
        return Err("HTTP request body exceeds 4 MiB safety limit".into());
    }

    let body_offset = header_end + 4;
    let mut body = Vec::with_capacity(content_len);
    if buf.len() > body_offset {
        let already = (buf.len() - body_offset).min(content_len);
        body.extend_from_slice(&buf[body_offset..body_offset + already]);
    }
    while body.len() < content_len {
        let n = stream
            .read(&mut chunk)
            .await
            .map_err(|e| format!("Socket body read error: {e}"))?;
        if n == 0 {
            return Err("Unexpected EOF while reading HTTP request body".into());
        }
        let need = (content_len - body.len()).min(n);
        body.extend_from_slice(&chunk[..need]);
    }

    Ok(ParsedHttpRequest {
        method,
        path,
        auth_header,
        body,
    })
}

async fn write_http_response(
    stream: &mut TcpStream,
    status_code: u16,
    reason: &str,
    body: &[u8],
) -> Result<(), String> {
    let header = format!(
        "HTTP/1.1 {status_code} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream
        .write_all(header.as_bytes())
        .await
        .map_err(|e| e.to_string())?;
    stream.write_all(body).await.map_err(|e| e.to_string())?;
    let _ = stream.shutdown().await;
    Ok(())
}

async fn send_http_loopback(
    port: u16,
    method: &str,
    path: &str,
    bearer_token: Option<&str>,
    body: &[u8],
    timeout_dur: Duration,
) -> Result<ParsedHttpResponse, String> {
    tokio::time::timeout(timeout_dur, async move {
        let mut stream = TcpStream::connect(("127.0.0.1", port))
            .await
            .map_err(|e| format!("Failed to connect to FastShell MCP Bridge 127.0.0.1:{port}: {e}"))?;
        let auth_line = match bearer_token {
            Some(tok) => format!("Authorization: Bearer {tok}\r\n"),
            None => String::new(),
        };
        let req_hdr = format!(
            "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n{auth_line}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        stream
            .write_all(req_hdr.as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        if !body.is_empty() {
            stream.write_all(body).await.map_err(|e| e.to_string())?;
        }

        let mut buf = Vec::with_capacity(4096);
        let mut chunk = [0u8; 8192];
        loop {
            let n = stream.read(&mut chunk).await.map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            buf.extend_from_slice(&chunk[..n]);
            if buf.len() > MAX_HTTP_RESPONSE_BYTES {
                return Err("Bridge HTTP response exceeds 16 MiB safety limit".into());
            }
        }
        let hdr_end = find_double_crlf(&buf).ok_or("Malformed HTTP response from bridge")?;
        let hdr_str = std::str::from_utf8(&buf[..hdr_end])
            .map_err(|_| "Non-UTF8 HTTP response headers".to_string())?;
        let status_line = hdr_str.lines().next().unwrap_or("");
        let status_code = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<u16>().ok())
            .ok_or_else(|| format!("Invalid HTTP status line '{status_line}'"))?;
        let resp_body = buf[hdr_end + 4..].to_vec();
        Ok(ParsedHttpResponse {
            status_code,
            body: resp_body,
        })
    })
    .await
    .map_err(|_| "Timed out waiting for FastShell MCP Bridge response".to_string())?
}

fn find_double_crlf(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}
