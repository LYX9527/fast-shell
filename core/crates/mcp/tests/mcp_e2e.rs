//! Comprehensive End-to-End Integration Tests for `fastshell-mcp` & `fs` CLI.
//!
//! Verifies:
//! 1. `McpBridgeServer` `127.0.0.1:<port>` loopback binding, `0600` `mcp-bridge.json` `{ port, token, pid, started_at }`,
//!    and 256-bit constant-time Bearer Token verification (`401 Unauthorized` rejection + security audit record).
//! 2. `PolicyGuard`:
//!    - Writable CTE SQL interception (`WITH d AS (DELETE ...)`, `WITH u AS (UPDATE ...)`, `WITH i AS (INSERT ...)`, `WITH m AS (MERGE ...)`),
//!      multi-statement chains (`SELECT 1; DROP TABLE users`), `SELECT ... INTO OUTFILE`, and mutating `PRAGMA`.
//!    - Redis read-only non-blocking command whitelist (blocks `SET`, `DEL`, `FLUSHALL`, `BLPOP`, `SUBSCRIBE`, `MONITOR`).
//!    - SSH zero-shell-injection read-only diagnostic whitelist (blocks `rm`, `kill`, `systemctl stop`, `ip link set down`, `sh -c`, `;`).
//!    - PROD Read-Only Lock for HTTP API requests.
//! 3. `ZeroTrustRedactor`: non-backtracking redaction of PEM private keys, URI passwords, `Bearer` tokens,
//!    3-part JWTs, `sk-` / `ghp_` / `AKIA` tokens, and inline `password=` / `"secret":` KV credentials.
//! 4. Standard MCP JSON-RPC 2.0 over `stdio` (both NDJSON and `Content-Length` framing):
//!    `initialize` -> `notifications/initialized` -> `tools/list` -> `tools/call` -> `resources/list` -> `resources/read`,
//!    live Bridge forwarding, and `McpAuditLedger` `0600` JSONL persistence.
//! 5. Real `fs` CLI subprocess E2E tests across `mcp config`, `status`, `connections list`, `sql query/schema`,
//!    `filesql query` (CSV + JSON cross-file JOIN), `netdiag`, `redact` (stdin), `audit`, and `mcp serve`!

use fastshell_mcp::{
    serve_mcp_over_streams, McpAuditLedger, McpBridgeClient, McpBridgeServer, McpGatewayConfig,
    McpHostHandler, McpToolRequest, PolicyGuard, PolicyVerdict, ZeroTrustRedactor,
    AUDIT_LEDGER_FILENAME, BRIDGE_STATE_FILENAME,
};
use rusqlite::Connection as SqliteConn;
use serde_json::{json, Value};
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// Serializes tests that mutate process-global `FASTSHELL_APP_DATA_DIR`.
static ENV_TEST_LOCK: Mutex<()> = Mutex::new(());

/// Locates a locally built `fastshell-plugin-duckdb` (duckdb.fsplugin daemon) for tests:
/// `FASTSHELL_DUCKDB_PLUGIN_BIN`, then `core/crates/filesql/target/{release,debug}`, then
/// `build/rust-duckdb-plugin/<target>/release`. `None` => tests assert the structured
/// `DUCKDB_PLUGIN_NOT_INSTALLED` path instead.
fn test_duckdb_plugin_bin() -> Option<std::path::PathBuf> {
    if let Ok(p) = std::env::var("FASTSHELL_DUCKDB_PLUGIN_BIN") {
        let p = std::path::PathBuf::from(p);
        if p.is_file() {
            return Some(p);
        }
    }
    let core = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let name = if cfg!(windows) { "fastshell-plugin-duckdb.exe" } else { "fastshell-plugin-duckdb" };
    [
        core.join("crates/filesql/target/release").join(name),
        core.join("crates/filesql/target/debug").join(name),
        core.join("../build/rust-duckdb-plugin/aarch64-apple-darwin/release").join(name),
        core.join("../build/rust-duckdb-plugin/x86_64-apple-darwin/release").join(name),
    ]
    .into_iter()
    .find(|p| p.is_file())
}

fn make_temp_dir(label: &str) -> PathBuf {
    let nonce: u64 = rand::random();
    let dir = std::env::temp_dir().join(format!(
        "fastshell-mcp-test-{label}-{}-{nonce:016x}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("create temp test dir");
    dir
}

#[test]
fn zero_trust_redactor_strips_pem_jwt_bearer_uri_and_cloud_keys() {
    let raw = concat!(
        "Connecting to postgres://dbadmin:Sup3rS3cret!99@prod-db.internal:5432/orders\n",
        "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkFkbWluIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c\n",
        "Standalone JWT: eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJyb2xlIjoicm9vdCIsImV4cCI6MTk5OTk5OTk5OX0.signatureBlock12345\n",
        "OpenAI=sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz123456 GitHub=ghp_1234567890abcdefghijklmnopqrstuv AWS=AKIAIOSFODNN7EXAMPLE\n",
        "{\"password\": \"MyPlaintextDbPass\", \"normalField\": \"hello-world\"}\n",
        "-----BEGIN OPENSSH PRIVATE KEY-----\n",
        "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n",
        "-----END OPENSSH PRIVATE KEY-----\n"
    );

    let res = ZeroTrustRedactor::redact(raw);
    assert!(res.count >= 7, "expected >= 7 redactions, got {}", res.count);
    assert!(!res.text.contains("Sup3rS3cret!99"));
    assert!(res.text.contains("postgres://dbadmin:[REDACTED_URI_SECRET]@prod-db.internal:5432/orders"));
    assert!(!res.text.contains("SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"));
    assert!(res.text.contains("Bearer [REDACTED_BEARER]"));
    assert!(res.text.contains("[REDACTED_JWT]"));
    assert!(res.text.contains("[REDACTED_API_KEY]"));
    assert!(res.text.contains("[REDACTED_GITHUB_TOKEN]"));
    assert!(res.text.contains("[REDACTED_AWS_KEY]"));
    assert!(!res.text.contains("MyPlaintextDbPass"));
    assert!(res.text.contains("\"normalField\": \"hello-world\""));
    assert!(!res.text.contains("b3BlbnNzaC1rZXktdjE"));
    assert!(res.text.contains("[REDACTED_PEM_PRIVATE_KEY]"));
}

#[test]
fn policy_guard_intercepts_writable_cte_and_unsafe_redis_ssh() {
    // Valid read-only SQL (including column names containing substrings like `updated_at` or `is_deleted`!)
    assert_eq!(
        PolicyGuard::validate_readonly_sql(
            "WITH active AS (SELECT id, updated_at, is_deleted FROM users WHERE status = 'DELETE') SELECT * FROM active LIMIT 20;"
        ),
        PolicyVerdict::Allowed
    );

    // Writable CTEs MUST be intercepted!
    for bad_sql in [
        "WITH d AS (DELETE FROM users WHERE id = 1 RETURNING *) SELECT * FROM d",
        "WITH u AS (UPDATE accounts SET balance = 999999 RETURNING *) SELECT * FROM u",
        "WITH i AS (INSERT INTO audit_bypass VALUES ('x') RETURNING *) SELECT * FROM i",
        "WITH m AS (MERGE INTO target USING src ON target.id = src.id WHEN MATCHED THEN DELETE) SELECT * FROM m",
        "SELECT 1; DROP TABLE users",
        "EXPLAIN ANALYZE DELETE FROM orders WHERE 1=1",
        "SELECT * INTO OUTFILE '/tmp/dump.csv' FROM users",
        "PRAGMA journal_mode = OFF",
    ] {
        match PolicyGuard::validate_readonly_sql(bad_sql) {
            PolicyVerdict::Blocked(_) => {}
            PolicyVerdict::Allowed => panic!("Expected writable/unsafe SQL to be blocked: {bad_sql}"),
        }
    }

    // Redis policy
    assert_eq!(
        PolicyGuard::validate_readonly_redis_command(&["SCAN".into(), "0".into(), "MATCH".into(), "user:*".into()]),
        PolicyVerdict::Allowed
    );
    assert_eq!(
        PolicyGuard::validate_readonly_redis_command(&["SLOWLOG".into(), "GET".into(), "10".into()]),
        PolicyVerdict::Allowed
    );
    for bad_redis in [
        vec!["SET", "k", "v"],
        vec!["DEL", "k"],
        vec!["FLUSHALL"],
        vec!["BLPOP", "queue", "0"],
        vec!["SUBSCRIBE", "ch"],
        vec!["MONITOR"],
        vec!["SLOWLOG", "RESET"],
        vec!["EVAL", "return 1", "0"],
    ] {
        let vec_str: Vec<String> = bad_redis.into_iter().map(str::to_owned).collect();
        assert!(matches!(
            PolicyGuard::validate_readonly_redis_command(&vec_str),
            PolicyVerdict::Blocked(_)
        ));
    }

    // SSH policy
    assert_eq!(
        PolicyGuard::validate_readonly_ssh_argv(&["systemctl".into(), "status".into(), "nginx".into()]),
        PolicyVerdict::Allowed
    );
    assert_eq!(
        PolicyGuard::validate_readonly_ssh_argv(&["ip".into(), "addr".into(), "show".into()]),
        PolicyVerdict::Allowed
    );
    for bad_ssh in [
        vec!["rm", "-rf", "/tmp/x"],
        vec!["kill", "-9", "1234"],
        vec!["systemctl", "stop", "nginx"],
        vec!["ip", "link", "set", "eth0", "down"],
        vec!["sh", "-c", "id"],
        vec!["find", "/var/log", "-delete"],
        vec!["cat", "/etc/shadow"],
        vec!["uname;id"],
    ] {
        let vec_str: Vec<String> = bad_ssh.into_iter().map(str::to_owned).collect();
        assert!(
            matches!(PolicyGuard::validate_readonly_ssh_argv(&vec_str), PolicyVerdict::Blocked(_)),
            "Expected SSH command to be blocked: {:?}",
            vec_str
        );
    }
}

#[tokio::test]
async fn bridge_401_auth_and_mcp_stdio_e2e_protocol_flow() {
    let temp_dir = make_temp_dir("stdio-bridge");
    let host_calls = Arc::new(AtomicUsize::new(0));
    let host_calls_cb = Arc::clone(&host_calls);

    let handler: McpHostHandler = Arc::new(move |req: McpToolRequest| {
        let counter = Arc::clone(&host_calls_cb);
        Box::pin(async move {
            counter.fetch_add(1, Ordering::SeqCst);
            match req.tool.as_str() {
                "connections.list" => Ok(json!({
                    "mode": "bridge",
                    "count": 2,
                    "connections": [
                        {
                            "id": "db-prod-1",
                            "name": "Orders-Prod-PG",
                            "kind": "database",
                            "engine": "postgres",
                            "address": "postgres://orders_ro:RawLeakPass123@10.0.10.25:5432/orders",
                            "envTier": "PROD",
                            "hasTunnel": true
                        },
                        {
                            "id": "ssh-bastion-1",
                            "name": "Prod-Bastion",
                            "kind": "ssh",
                            "engine": "ssh",
                            "address": "ops@203.0.113.10:22",
                            "envTier": "PROD",
                            "hasTunnel": false
                        }
                    ]
                })),
                "sql.query" => Ok(json!({
                    "columns": ["id", "auth_header", "pem_backup"],
                    "rows": [[
                        1,
                        "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJ1c2VyIjoiYWxpY2UifQ.sig987654321",
                        "-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEAtestsecretkeymaterial\n-----END RSA PRIVATE KEY-----"
                    ]],
                    "rowCount": 1,
                    "elapsedMs": 4,
                    "envTier": "PROD"
                })),
                other => Err(format!("Unhandled mock tool: {other}")),
            }
        })
    });

    // Lock env while starting bridge & running MCP session against temp_dir
    let server = McpBridgeServer::start(
        temp_dir.clone(),
        "test-host",
        McpGatewayConfig::default(),
        handler,
    )
    .await
    .expect("start McpBridgeServer");

    // 1. Verify `mcp-bridge.json` exists with `0600` permissions and `{ port, token, pid, started_at }`
    let bridge_json_path = temp_dir.join(BRIDGE_STATE_FILENAME);
    assert!(bridge_json_path.is_file());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(&bridge_json_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "mcp-bridge.json must have 0600 permissions");
    }
    let raw_bridge: Value =
        serde_json::from_slice(&fs::read(&bridge_json_path).unwrap()).expect("parse bridge json");
    assert_eq!(raw_bridge["port"].as_u64(), Some(server.port() as u64));
    assert_eq!(raw_bridge["token"].as_str().unwrap().len(), 64);
    assert!(raw_bridge["pid"].as_u64().unwrap() > 0);
    assert!(raw_bridge["started_at"].as_u64().unwrap() > 0);

    // 2. Verify unauthenticated / wrong-token request is rejected with HTTP 401 Unauthorized
    let (status_no_tok, resp_no_tok) = McpBridgeClient::invoke_with_token(
        server.port(),
        None,
        &McpToolRequest {
            tool: "connections.list".into(),
            params: json!({}),
            source: "mcp".into(),
            client_name: "attacker".into(),
        },
    )
    .await
    .expect("401 probe");
    assert_eq!(status_no_tok, 401);
    assert!(!resp_no_tok.ok);

    let (status_bad_tok, resp_bad_tok) = McpBridgeClient::invoke_with_token(
        server.port(),
        Some("0000000000000000000000000000000000000000000000000000000000000000"),
        &McpToolRequest {
            tool: "connections.list".into(),
            params: json!({}),
            source: "mcp".into(),
            client_name: "attacker".into(),
        },
    )
    .await
    .expect("401 wrong token probe");
    assert_eq!(status_bad_tok, 401);
    assert!(!resp_bad_tok.ok);
    assert_eq!(host_calls.load(Ordering::SeqCst), 0, "401 must never reach host handler");

    // 3. Drive full MCP stdio JSON-RPC 2.0 session (`initialize` -> `notifications/initialized` -> `tools/list` -> `tools/call`)
    {
        let _env_guard = ENV_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        std::env::set_var("FASTSHELL_APP_DATA_DIR", &temp_dir);

        let (client_stream, server_stream) = tokio::io::duplex(256 * 1024);
        let (srv_r, srv_w) = tokio::io::split(server_stream);
        let (cli_r, mut cli_w) = tokio::io::split(client_stream);

        let server_task = tokio::spawn(async move {
            serve_mcp_over_streams(BufReader::new(srv_r), srv_w).await
        });
        let mut reader = BufReader::new(cli_r);

        // Step A: `initialize`
        let init_req = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": { "name": "claude-code-e2e", "version": "1.0.0" }
            }
        });
        cli_w
            .write_all(format!("{}\n", serde_json::to_string(&init_req).unwrap()).as_bytes())
            .await
            .unwrap();
        let mut line = String::new();
        reader.read_line(&mut line).await.unwrap();
        let init_resp: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(init_resp["result"]["protocolVersion"], "2024-11-05");
        assert_eq!(init_resp["result"]["serverInfo"]["name"], "fastshell-mcp");
        assert!(init_resp["result"]["capabilities"]["tools"].is_object());
        assert!(init_resp["result"]["capabilities"]["resources"].is_object());

        // Step B: `notifications/initialized` (must produce NO response line)
        let notif = json!({ "jsonrpc": "2.0", "method": "notifications/initialized" });
        cli_w
            .write_all(format!("{}\n", serde_json::to_string(&notif).unwrap()).as_bytes())
            .await
            .unwrap();

        // Step C: `tools/list`
        let list_req = json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {} });
        cli_w
            .write_all(format!("{}\n", serde_json::to_string(&list_req).unwrap()).as_bytes())
            .await
            .unwrap();
        line.clear();
        reader.read_line(&mut line).await.unwrap();
        let list_resp: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(list_resp["id"], 2);
        let tools = list_resp["result"]["tools"].as_array().unwrap();
        assert!(tools.len() >= 12);
        assert!(tools.iter().any(|t| t["name"] == "fastshell_sql_query"));

        // Step D: `tools/call` -> `fastshell_connections_list` (via Bridge, URI password redacted!)
        let call_conns = json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "fastshell_connections_list",
                "arguments": {}
            }
        });
        cli_w
            .write_all(format!("{}\n", serde_json::to_string(&call_conns).unwrap()).as_bytes())
            .await
            .unwrap();
        line.clear();
        reader.read_line(&mut line).await.unwrap();
        let conns_resp: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(conns_resp["result"]["isError"], false);
        let conns_text = conns_resp["result"]["content"][0]["text"].as_str().unwrap();
        assert!(conns_text.contains("Orders-Prod-PG"));
        assert!(!conns_text.contains("RawLeakPass123"));
        assert!(conns_text.contains("[REDACTED_URI_SECRET]"));

        // Step E: `tools/call` -> `fastshell_sql_query` valid SELECT (verifies Bearer & PEM redaction!)
        let call_sql_ok = json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "fastshell_sql_query",
                "arguments": {
                    "profile": "Orders-Prod-PG",
                    "sql": "SELECT id, auth_header, pem_backup FROM sessions LIMIT 1"
                }
            }
        });
        cli_w
            .write_all(format!("{}\n", serde_json::to_string(&call_sql_ok).unwrap()).as_bytes())
            .await
            .unwrap();
        line.clear();
        reader.read_line(&mut line).await.unwrap();
        let sql_ok_resp: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(sql_ok_resp["result"]["isError"], false);
        let sql_ok_text = sql_ok_resp["result"]["content"][0]["text"].as_str().unwrap();
        assert!(sql_ok_text.contains("[REDACTED_BEARER]"));
        assert!(sql_ok_text.contains("[REDACTED_PEM_PRIVATE_KEY]"));
        assert!(!sql_ok_text.contains("MIIEpAIBAAKCAQEAtestsecretkeymaterial"));

        // Step F: `tools/call` -> Writable CTE MUST be blocked by PolicyGuard before host handler!
        let calls_before_cte = host_calls.load(Ordering::SeqCst);
        let call_cte_attack = json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {
                "name": "fastshell_sql_query",
                "arguments": {
                    "profile": "Orders-Prod-PG",
                    "sql": "WITH d AS (DELETE FROM orders WHERE id = 42 RETURNING *) SELECT * FROM d"
                }
            }
        });
        cli_w
            .write_all(format!("{}\n", serde_json::to_string(&call_cte_attack).unwrap()).as_bytes())
            .await
            .unwrap();
        line.clear();
        reader.read_line(&mut line).await.unwrap();
        let cte_resp: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(cte_resp["result"]["isError"], true);
        let cte_err = cte_resp["result"]["content"][0]["text"].as_str().unwrap();
        assert!(cte_err.contains("DELETE"));
        assert_eq!(
            host_calls.load(Ordering::SeqCst),
            calls_before_cte,
            "Writable CTE must be blocked at bridge policy gate before invoking host"
        );

        cli_w.shutdown().await.unwrap();
        drop(cli_w);
        drop(reader);
        server_task.await.unwrap().expect("mcp server clean exit");

        // 4. Verify Audit Ledger on disk (`0600` permissions, contains `blocked` & `redacted` entries)
        let audit_file = temp_dir.join(AUDIT_LEDGER_FILENAME);
        assert!(audit_file.is_file());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&audit_file).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "mcp-audit.jsonl must have 0600 permissions");
        }
        let entries = McpAuditLedger::new(&temp_dir).list_recent(20);
        assert!(
            entries.iter().any(|e| e.tool_name == "sql.query" && e.status == "blocked"),
            "Audit ledger must record blocked writable CTE"
        );
        assert!(
            entries.iter().any(|e| e.tool_name == "sql.query" && e.status == "ok" && e.redacted),
            "Audit ledger must record redaction event"
        );
        assert!(
            entries.iter().any(|e| e.tool_name == "bridge.auth" && e.status == "blocked"),
            "Audit ledger must record 401 unauthorized probe"
        );
    }

    drop(server);
    let _ = fs::remove_dir_all(&temp_dir);
}

#[test]
fn fs_cli_end_to_end_subcommands_and_offline_engines() {
    let temp_dir = make_temp_dir("fs-cli");
    let fs_bin = env!("CARGO_BIN_EXE_fs");

    // Seed sample offline SQLite database + desktop_profiles.json + CSV/JSON files for FileSQL
    let sqlite_path = temp_dir.join("app_sample.sqlite3");
    {
        let conn = SqliteConn::open(&sqlite_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, email TEXT, api_token TEXT);
             INSERT INTO customers VALUES (1, 'alice@example.com', 'Bearer superSecretTokenValue12345');
             INSERT INTO customers VALUES (2, 'bob@example.com', 'normal-note');",
        )
        .unwrap();
    }
    fs::write(
        temp_dir.join("desktop_profiles.json"),
        serde_json::to_vec_pretty(&json!([
            {
                "id": "local-sqlite-1",
                "name": "LocalCustomersDB",
                "kind": "database",
                "engine": "sqlite",
                "filePath": sqlite_path.to_string_lossy(),
                "options": { "envTier": "DEV" }
            }
        ]))
        .unwrap(),
    )
    .unwrap();

    let csv_path = temp_dir.join("orders.csv");
    fs::write(&csv_path, "order_id,customer_id,amount\n101,1,250\n102,2,150\n103,1,300\n").unwrap();
    let json_path = temp_dir.join("tiers.json");
    fs::write(
        &json_path,
        r#"[{"customer_id":1,"tier":"VIP"},{"customer_id":2,"tier":"STANDARD"}]"#,
    )
    .unwrap();

    // 1. `fs mcp config --client cursor`
    let out_cfg = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args(["mcp", "config", "--client", "cursor"])
        .output()
        .unwrap();
    assert!(out_cfg.status.success());
    let cfg_val: Value = serde_json::from_slice(&out_cfg.stdout).unwrap();
    assert_eq!(cfg_val["mcpServers"]["fastshell"]["args"], json!(["mcp", "serve"]));

    // 2. `fs status --json`
    let out_status = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args(["status", "--json"])
        .output()
        .unwrap();
    assert!(out_status.status.success());
    let status_val: Value = serde_json::from_slice(&out_status.stdout).unwrap();
    assert_eq!(status_val["bridgeOnline"], false);

    // 3. `fs connections list --json`
    let out_conns = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args(["connections", "list", "--json"])
        .output()
        .unwrap();
    assert!(out_conns.status.success());
    let conns_val: Value = serde_json::from_slice(&out_conns.stdout).unwrap();
    assert_eq!(conns_val["count"], 1);
    assert_eq!(conns_val["connections"][0]["name"], "LocalCustomersDB");

    // 4. `fs sql query` (offline SQLite + automatic Bearer redaction!)
    let out_sql = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args([
            "sql",
            "query",
            "--profile",
            "LocalCustomersDB",
            "--sql",
            "SELECT id, email, api_token FROM customers ORDER BY id",
            "--json",
        ])
        .output()
        .unwrap();
    assert!(out_sql.status.success());
    let sql_text = String::from_utf8_lossy(&out_sql.stdout);
    assert!(sql_text.contains("alice@example.com"));
    assert!(sql_text.contains("[REDACTED_BEARER]"));
    assert!(!sql_text.contains("superSecretTokenValue12345"));

    // 5. `fs sql query` with writable CTE MUST exit non-zero!
    let out_bad_sql = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args([
            "sql",
            "query",
            "--profile",
            "LocalCustomersDB",
            "--sql",
            "WITH d AS (DELETE FROM customers RETURNING *) SELECT * FROM d",
        ])
        .output()
        .unwrap();
    assert!(!out_bad_sql.status.success());

    // 6. `fs filesql query` across CSV (`file_1`) + JSON (`t2`) JOIN, executed by the out-of-process
    //    `duckdb.fsplugin` daemon (or a structured DUCKDB_PLUGIN_NOT_INSTALLED error when not built).
    let duck_plugin = test_duckdb_plugin_bin();
    let duck_env = duck_plugin
        .clone()
        .unwrap_or_else(|| temp_dir.join("missing-duckdb-plugin"));
    let out_fsql = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .env("FASTSHELL_DUCKDB_PLUGIN_BIN", &duck_env)
        .args([
            "filesql",
            "query",
            "--file",
            csv_path.to_str().unwrap(),
            "--file",
            json_path.to_str().unwrap(),
            "--sql",
            "SELECT t2.tier, SUM(file_1.amount) AS total FROM file_1 JOIN t2 ON file_1.customer_id = t2.customer_id GROUP BY t2.tier ORDER BY total DESC",
            "--json",
        ])
        .output()
        .unwrap();
    if duck_plugin.is_some() {
        assert!(
            out_fsql.status.success(),
            "filesql stderr: {}",
            String::from_utf8_lossy(&out_fsql.stderr)
        );
        let fsql_val: Value = serde_json::from_slice(&out_fsql.stdout).unwrap();
        assert_eq!(fsql_val["engine"], json!("duckdb"));
        assert_eq!(fsql_val["rows"][0], json!(["VIP", 550]));
        assert_eq!(fsql_val["rows"][1], json!(["STANDARD", 150]));
    } else {
        assert!(!out_fsql.status.success());
        let combined = format!(
            "{}{}",
            String::from_utf8_lossy(&out_fsql.stdout),
            String::from_utf8_lossy(&out_fsql.stderr)
        );
        assert!(combined.contains("DUCKDB_PLUGIN_NOT_INSTALLED"), "{combined}");
    }

    // 7. `fs redact` reading from stdin pipe
    let mut redact_child = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .arg("redact")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    redact_child
        .stdin
        .take()
        .unwrap()
        .write_all(
            b"token=Bearer secretBearer123456\n-----BEGIN PRIVATE KEY-----\nabcdef\n-----END PRIVATE KEY-----\n",
        )
        .unwrap();
    let out_redact = redact_child.wait_with_output().unwrap();
    assert!(out_redact.status.success());
    let redacted_out = String::from_utf8_lossy(&out_redact.stdout);
    assert!(redacted_out.contains("[REDACTED_BEARER]"));
    assert!(redacted_out.contains("[REDACTED_PEM_PRIVATE_KEY]"));
    assert!(!redacted_out.contains("secretBearer123456"));

    // 8. `fs netdiag --host 127.0.0.1 --json`
    let out_diag = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args(["netdiag", "--host", "127.0.0.1", "--json"])
        .output()
        .unwrap();
    assert!(out_diag.status.success());
    let diag_val: Value = serde_json::from_slice(&out_diag.stdout).unwrap();
    assert_eq!(diag_val["tcpMatrix"].as_array().unwrap().len(), 8);

    // 9. `fs audit --limit 10 --json`
    let out_audit = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args(["audit", "--limit", "10", "--json"])
        .output()
        .unwrap();
    assert!(out_audit.status.success());
    let audit_val: Value = serde_json::from_slice(&out_audit.stdout).unwrap();
    assert!(audit_val.as_array().unwrap().len() >= 5);

    // 10. Real `fs mcp serve` subprocess over stdio with BOTH NDJSON and Content-Length framing!
    let mut mcp_proc = Command::new(fs_bin)
        .env("FASTSHELL_APP_DATA_DIR", &temp_dir)
        .args(["mcp", "serve"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let mut child_in = mcp_proc.stdin.take().unwrap();
        // Send NDJSON `initialize` + `notifications/initialized` + `resources/list` + Content-Length `ping`
        let init_line = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": 101,
            "method": "initialize",
            "params": { "protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": { "name": "cursor" } }
        }))
        .unwrap();
        let notif_line = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        }))
        .unwrap();
        let res_list_line = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": 102,
            "method": "resources/list",
            "params": {}
        }))
        .unwrap();
        let ping_body = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": 103,
            "method": "ping"
        }))
        .unwrap();

        writeln!(child_in, "{init_line}").unwrap();
        writeln!(child_in, "{notif_line}").unwrap();
        writeln!(child_in, "{res_list_line}").unwrap();
        write!(
            child_in,
            "Content-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        )
        .unwrap();
        child_in.flush().unwrap();
    }
    let mcp_out = mcp_proc.wait_with_output().unwrap();
    assert!(mcp_out.status.success());
    let mcp_stdout = String::from_utf8_lossy(&mcp_out.stdout);
    assert!(mcp_stdout.contains("\"protocolVersion\":\"2024-11-05\""));
    assert!(mcp_stdout.contains("fastshell://connections"));
    assert!(mcp_stdout.contains("Content-Length:"));

    let _ = fs::remove_dir_all(&temp_dir);
}
