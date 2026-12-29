//! Standard Model Context Protocol (MCP) JSON-RPC 2.0 Server over `stdio` (`mcp_stdio.rs`).
//!
//! - Auto-detects and supports BOTH NDJSON (newline-delimited JSON-RPC 2.0, MCP `2024-11-05`+ stdio standard)
//!   AND `Content-Length: <N>\r\n\r\n<json>` framing on a per-message basis, replying in the client's framing!
//! - Implements `initialize`, `notifications/initialized`, `ping`, `tools/list`, `tools/call`,
//!   `resources/list`, and `resources/read`.

use crate::audit::McpAuditLedger;
use crate::bridge::McpToolRequest;
use crate::config::{primary_app_data_dir, McpGatewayConfig, MCP_SERVER_VERSION};
use crate::offline::dispatch_tool_smart;
use serde_json::{json, Value};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

const DEFAULT_PROTOCOL_VERSION: &str = "2024-11-05";
const SUPPORTED_VERSIONS: &[&str] = &["2024-11-05", "2025-03-26", "2025-06-18"];
const MAX_FRAME_BYTES: usize = 8 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FramingMode {
    Ndjson,
    ContentLength,
}

pub async fn run_stdio_mcp_server() -> Result<(), String> {
    let stdin = BufReader::new(tokio::io::stdin());
    let stdout = tokio::io::stdout();
    serve_mcp_over_streams(stdin, stdout).await
}

pub async fn serve_mcp_over_streams<R, W>(mut reader: R, mut writer: W) -> Result<(), String>
where
    R: AsyncBufRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut client_name = "mcp-stdio-client".to_string();

    while let Some((frame_str, framing)) = read_next_mcp_frame(&mut reader).await? {
        let trimmed = frame_str.trim();
        if trimmed.is_empty() {
            continue;
        }
        let parsed: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                let err_resp = json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": {
                        "code": -32700,
                        "message": format!("Parse error: {e}")
                    }
                });
                write_mcp_frame(&mut writer, &err_resp, framing).await?;
                continue;
            }
        };

        if let Value::Array(batch) = parsed {
            let mut responses = Vec::new();
            for item in batch {
                if let Some(resp) = handle_single_rpc(item, &mut client_name).await {
                    responses.push(resp);
                }
            }
            if !responses.is_empty() {
                write_mcp_frame(&mut writer, &Value::Array(responses), framing).await?;
            }
        } else if let Some(resp) = handle_single_rpc(parsed, &mut client_name).await {
            write_mcp_frame(&mut writer, &resp, framing).await?;
        }
    }
    Ok(())
}

async fn handle_single_rpc(msg: Value, client_name: &mut String) -> Option<Value> {
    let method = msg.get("method").and_then(|m| m.as_str()).unwrap_or("");
    let id_opt = msg.get("id").cloned();
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    // JSON-RPC 2.0 Notification (no `id` field): process silently without sending a response
    if id_opt.is_none() || method.starts_with("notifications/") {
        return None;
    }
    let id = id_opt.unwrap_or(Value::Null);

    match method {
        "initialize" => {
            if let Some(cname) = params
                .get("clientInfo")
                .and_then(|ci| ci.get("name"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                *client_name = cname.trim().to_string();
            }
            let requested_ver = params
                .get("protocolVersion")
                .and_then(|v| v.as_str())
                .unwrap_or(DEFAULT_PROTOCOL_VERSION);
            let negotiated = if SUPPORTED_VERSIONS.contains(&requested_ver) {
                requested_ver
            } else {
                DEFAULT_PROTOCOL_VERSION
            };

            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": negotiated,
                    "capabilities": {
                        "tools": { "listChanged": false },
                        "resources": { "subscribe": false, "listChanged": false }
                    },
                    "serverInfo": {
                        "name": "fastshell-mcp",
                        "version": MCP_SERVER_VERSION
                    },
                    "instructions": "FastShell Zero-Trust All-in-One Ops Gateway. Reuses active SSH jump tunnels, Kubernetes port-forwards, and Vault credentials with zero secret exposure. Read-only SQL/Redis/SSH guardrails and non-backtracking output redaction are enforced automatically."
                }
            }))
        }
        "ping" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {}
        })),
        "tools/list" => {
            let cfg = McpGatewayConfig::load_from_dir(&primary_app_data_dir());
            let tools = build_mcp_tools_manifest(&cfg);
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "tools": tools
                }
            }))
        }
        "tools/call" => {
            let Some(tool_name) = params
                .get("name")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            else {
                return Some(rpc_error(id, -32602, "Missing required 'name' in tools/call params"));
            };
            if !is_known_mcp_tool(tool_name) {
                return Some(rpc_error(
                    id,
                    -32602,
                    &format!("Unknown FastShell MCP tool '{tool_name}'"),
                ));
            }
            let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
            let resp = dispatch_tool_smart(McpToolRequest {
                tool: tool_name.to_string(),
                params: args,
                source: "mcp".to_string(),
                client_name: client_name.clone(),
            })
            .await;

            if resp.ok {
                let text = serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
                    .unwrap_or_else(|_| "{}".to_string());
                Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "content": [
                            {
                                "type": "text",
                                "text": text
                            }
                        ],
                        "isError": false
                    }
                }))
            } else {
                let err_text = resp
                    .error
                    .unwrap_or_else(|| "Tool invocation failed".to_string());
                Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "content": [
                            {
                                "type": "text",
                                "text": err_text
                            }
                        ],
                        "isError": true
                    }
                }))
            }
        }
        "resources/list" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "resources": [
                    {
                        "uri": "fastshell://status",
                        "name": "FastShell MCP Bridge & Security Policy Status",
                        "description": "Live status of the FastShell local authenticated bridge, PROD read-only lock, and capability domains.",
                        "mimeType": "application/json"
                    },
                    {
                        "uri": "fastshell://connections",
                        "name": "FastShell Sanitized Connection Catalog",
                        "description": "Read-only metadata catalog of saved SSH, SQL, Redis, Kubernetes, S3, and API profiles (zero secrets).",
                        "mimeType": "application/json"
                    },
                    {
                        "uri": "fastshell://audit/recent",
                        "name": "FastShell MCP & CLI Audit Ledger",
                        "description": "Recent 50 MCP & CLI tool calls including redaction and policy interception verdicts.",
                        "mimeType": "application/json"
                    }
                ]
            }
        })),
        "resources/read" => {
            let uri = params.get("uri").and_then(|v| v.as_str()).unwrap_or("");
            match read_mcp_resource(uri, client_name).await {
                Ok(text) => Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "contents": [
                            {
                                "uri": uri,
                                "mimeType": "application/json",
                                "text": text
                            }
                        ]
                    }
                })),
                Err(msg) => Some(rpc_error(id, -32602, &msg)),
            }
        }
        _ => Some(rpc_error(
            id,
            -32601,
            &format!("Method not found: '{method}'"),
        )),
    }
}

async fn read_mcp_resource(uri: &str, client_name: &str) -> Result<String, String> {
    match uri {
        "fastshell://status" => {
            let resp = dispatch_tool_smart(McpToolRequest {
                tool: "status".into(),
                params: json!({}),
                source: "mcp".into(),
                client_name: client_name.to_string(),
            })
            .await;
            serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
                .map_err(|e| e.to_string())
        }
        "fastshell://connections" => {
            let resp = dispatch_tool_smart(McpToolRequest {
                tool: "connections.list".into(),
                params: json!({}),
                source: "mcp".into(),
                client_name: client_name.to_string(),
            })
            .await;
            if !resp.ok {
                return Err(resp.error.unwrap_or_else(|| "Failed to list connections".into()));
            }
            serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
                .map_err(|e| e.to_string())
        }
        "fastshell://audit/recent" => {
            let entries = McpAuditLedger::new(primary_app_data_dir()).list_recent(50);
            serde_json::to_string_pretty(&entries).map_err(|e| e.to_string())
        }
        other => Err(format!("Unknown FastShell resource URI '{other}'")),
    }
}

fn rpc_error(id: Value, code: i32, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message
        }
    })
}

fn is_known_mcp_tool(name: &str) -> bool {
    matches!(
        name.trim(),
        "fastshell_status"
            | "fastshell_connections_list"
            | "fastshell_sql_query"
            | "fastshell_sql_schema"
            | "fastshell_filesql_query"
            | "fastshell_redis_inspect"
            | "fastshell_k8s_inspect"
            | "fastshell_s3_ls"
            | "fastshell_ssh_exec"
            | "fastshell_api_run"
            | "fastshell_netdiag"
            | "fastshell_redact"
            | "status"
            | "connections.list"
            | "sql.query"
            | "sql.schema"
            | "filesql.query"
            | "redis.inspect"
            | "k8s.inspect"
            | "s3.ls"
            | "ssh.exec"
            | "api.run"
            | "netdiag"
            | "redact"
    )
}

pub fn build_mcp_tools_manifest(cfg: &McpGatewayConfig) -> Vec<Value> {
    let all = vec![
        json!({
            "name": "fastshell_status",
            "description": "Inspect FastShell local MCP Bridge connectivity, active zero-trust redaction, PROD read-only lock, and capability domains.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        }),
        json!({
            "name": "fastshell_connections_list",
            "description": "List saved FastShell connection profiles (SSH, SQL Databases, Redis, Kubernetes, S3/OSS, API) with sanitized metadata and environment tiers (LOCAL/DEV/STAGING/PROD). Never exposes passwords or private keys.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "kind": { "type": "string", "description": "Optional filter: ssh, database, redis, k8s, s3, api, kafka, mongodb" },
                    "env": { "type": "string", "description": "Optional environment tier filter: LOCAL, DEV, STAGING, PROD" }
                }
            }
        }),
        json!({
            "name": "fastshell_sql_query",
            "description": "Execute a single strictly read-only SQL query (SELECT/WITH/SHOW/EXPLAIN/DESCRIBE) against a saved database profile (or local SQLite path). Automatically reuses active FastShell SSH jump tunnels & Vault credentials; writable CTEs and DML/DDL are blocked.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "profile": { "type": "string", "description": "Connection profile ID, profile name, or local SQLite file path" },
                    "sql": { "type": "string", "description": "Single read-only SQL query" },
                    "limit": { "type": "integer", "description": "Maximum rows to return (default 500)" }
                },
                "required": ["profile", "sql"]
            }
        }),
        json!({
            "name": "fastshell_sql_schema",
            "description": "Inspect database tables, views, and column definitions for a saved database profile or local SQLite database.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "profile": { "type": "string", "description": "Connection profile ID, profile name, or local SQLite file path" },
                    "table": { "type": "string", "description": "Optional table name to inspect columns in detail" }
                },
                "required": ["profile"]
            }
        }),
        json!({
            "name": "fastshell_filesql_query",
            "description": "Run ad-hoc read-only analytical SQL across local CSV, TSV, JSON, NDJSON, or Parquet files without pre-importing. Files are automatically bound as file_1/t1, file_2/t2, and filename stem aliases.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "files": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Local file paths (.csv, .tsv, .json, .jsonl, .parquet)"
                    },
                    "sql": { "type": "string", "description": "Read-only analytical SQL query (e.g. SELECT * FROM file_1 LIMIT 20)" },
                    "limit": { "type": "integer", "description": "Maximum rows to return (default 1000)" }
                },
                "required": ["sql"]
            }
        }),
        json!({
            "name": "fastshell_redis_inspect",
            "description": "Inspect Redis keys in strict read-only non-blocking mode (SCAN by pattern, inspect a specific key's type/TTL/value, or run a whitelisted read-only command).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "profile": { "type": "string", "description": "Redis connection profile ID or name" },
                    "pattern": { "type": "string", "description": "Optional SCAN glob pattern (default '*')" },
                    "key": { "type": "string", "description": "Optional exact Redis key to inspect" },
                    "command": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Optional read-only Redis command argv (e.g. [\"INFO\", \"memory\"])"
                    }
                },
                "required": ["profile"]
            }
        }),
        json!({
            "name": "fastshell_k8s_inspect",
            "description": "Inspect Kubernetes cluster resources (pods, deployments, services, events) or fetch bounded pod logs via a saved Kubernetes profile.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "profile": { "type": "string", "description": "Kubernetes connection profile ID or name" },
                    "resource": {
                        "type": "string",
                        "enum": ["pods", "deployments", "services", "events", "logs"],
                        "description": "Kubernetes resource kind to inspect"
                    },
                    "namespace": { "type": "string", "description": "Namespace (default 'default')" },
                    "name": { "type": "string", "description": "Pod or resource name (required when resource='logs')" },
                    "container": { "type": "string", "description": "Optional container name for pod logs" },
                    "tailLines": { "type": "integer", "description": "Number of log tail lines (default 200)" }
                },
                "required": ["profile", "resource"]
            }
        }),
        json!({
            "name": "fastshell_s3_ls",
            "description": "List S3 / Aliyun OSS / Tencent COS / Cloudflare R2 / MinIO buckets or objects under a prefix.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "profile": { "type": "string", "description": "Object storage connection profile ID or name" },
                    "bucket": { "type": "string", "description": "Optional bucket name (omit to list buckets or use profile default bucket)" },
                    "prefix": { "type": "string", "description": "Optional object key prefix" }
                },
                "required": ["profile"]
            }
        }),
        json!({
            "name": "fastshell_ssh_exec",
            "description": "Execute a non-interactive, strictly whitelisted read-only diagnostic command (literal argv, zero shell injection) on an active FastShell SSH session.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "profile": { "type": "string", "description": "SSH connection profile ID or name" },
                    "argv": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Literal executable and arguments (e.g. [\"df\", \"-h\"] or [\"systemctl\", \"status\", \"nginx\"])"
                    }
                },
                "required": ["profile", "argv"]
            }
        }),
        json!({
            "name": "fastshell_api_run",
            "description": "Execute a saved FastShell API Workbench request by ID or name. Enforces safe read-only HTTP methods (GET/HEAD/OPTIONS) when PROD Read-Only Lock is active.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "request": { "type": "string", "description": "Saved API request ID or name" }
                },
                "required": ["request"]
            }
        }),
        json!({
            "name": "fastshell_netdiag",
            "description": "Run pure-Rust concurrent 8-port TCP connectivity matrix, DNS resolution, and live X.509 TLS certificate chain validity/SAN inspection.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "host": { "type": "string", "description": "Target hostname or IP address" },
                    "port": { "type": "integer", "description": "Optional specific TCP/TLS port" },
                    "tls": { "type": "boolean", "description": "Inspect live TLS handshake and X.509 certificate chain" },
                    "sni": { "type": "string", "description": "Optional TLS SNI server name override" }
                },
                "required": ["host"]
            }
        }),
        json!({
            "name": "fastshell_redact",
            "description": "Sanitize log snippets, stack traces, or configs using FastShell's non-backtracking Zero-Trust Redactor (strips PEM private keys, URI passwords, Bearer tokens, JWTs, sk-/ghp_/AKIA keys, and inline secrets).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "text": { "type": "string", "description": "Raw text to redact" },
                    "file": { "type": "string", "description": "Optional local file path to read and redact" }
                }
            }
        }),
    ];

    all.into_iter()
        .filter(|tool| {
            let name = tool.get("name").and_then(|v| v.as_str()).unwrap_or("");
            cfg.allowed_domains.is_tool_allowed(name)
        })
        .collect()
}

// ============================================================================
// Dual-Mode Framing Codec (NDJSON + `Content-Length` Auto-Detection)
// ============================================================================

async fn read_next_mcp_frame<R: AsyncBufRead + Unpin>(
    reader: &mut R,
) -> Result<Option<(String, FramingMode)>, String> {
    loop {
        let mut line = String::new();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| format!("stdio read error: {e}"))?;
        if n == 0 {
            return Ok(None); // EOF
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        // Check for LSP/MCP `Content-Length: <bytes>` header framing
        if trimmed.len() >= 15 && trimmed.as_bytes()[..15].eq_ignore_ascii_case(b"content-length:") {
            let len_str = trimmed[15..].trim();
            let content_len = len_str
                .parse::<usize>()
                .map_err(|_| format!("Invalid Content-Length header '{trimmed}'"))?;
            if content_len > MAX_FRAME_BYTES {
                return Err("MCP frame exceeds 8 MiB limit".into());
            }
            // Consume remaining headers until empty line `\r\n` or `\n`
            loop {
                let mut hdr_line = String::new();
                let hn = reader
                    .read_line(&mut hdr_line)
                    .await
                    .map_err(|e| format!("stdio header read error: {e}"))?;
                if hn == 0 {
                    return Err("Unexpected EOF inside MCP Content-Length headers".into());
                }
                if hdr_line.trim().is_empty() {
                    break;
                }
            }
            let mut body = vec![0u8; content_len];
            reader
                .read_exact(&mut body)
                .await
                .map_err(|e| format!("stdio Content-Length body read error: {e}"))?;
            let payload =
                String::from_utf8(body).map_err(|_| "Non-UTF8 MCP JSON-RPC payload".to_string())?;
            return Ok(Some((payload, FramingMode::ContentLength)));
        }

        // Otherwise NDJSON line-delimited JSON-RPC 2.0
        if line.len() > MAX_FRAME_BYTES {
            return Err("MCP NDJSON line exceeds 8 MiB limit".into());
        }
        return Ok(Some((trimmed.to_string(), FramingMode::Ndjson)));
    }
}

async fn write_mcp_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    msg: &Value,
    framing: FramingMode,
) -> Result<(), String> {
    let serialized = serde_json::to_vec(msg).map_err(|e| e.to_string())?;
    match framing {
        FramingMode::Ndjson => {
            writer
                .write_all(&serialized)
                .await
                .map_err(|e| e.to_string())?;
            writer.write_all(b"\n").await.map_err(|e| e.to_string())?;
        }
        FramingMode::ContentLength => {
            let hdr = format!("Content-Length: {}\r\n\r\n", serialized.len());
            writer
                .write_all(hdr.as_bytes())
                .await
                .map_err(|e| e.to_string())?;
            writer
                .write_all(&serialized)
                .await
                .map_err(|e| e.to_string())?;
        }
    }
    writer.flush().await.map_err(|e| e.to_string())
}
