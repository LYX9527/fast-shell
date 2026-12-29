//! `fastshell-plugin-duckdb --daemon`: NDJSON stdin/stdout RPC host for the out-of-process
//! DuckDB federated SQL engine (`duckdb.fsplugin`, protocol `1`).
//!
//! Wire format (one JSON object per line, UTF-8, `\n` terminated):
//!
//! Request:  `{"requestId": 1, "op": "ping" | "session_open" | "session_call" | "session_close"
//!             | "one_shot_query" | "shutdown", "sessionId": "...", "payload": {...}}`
//! Response: `{"requestId": 1, "ok": true, "data": <json>}` or
//!           `{"requestId": 1, "ok": false, "error": "...", "code": "..."}`
//!
//! For `session_call`, `payload` is a [`crate::SessionRpcRequest`] object (`{"op":"mountFile",...}`)
//! and `data` is the full inner session envelope (`{"ok":..,"data":..,"error":..}`) produced by
//! [`FederatedDuckSession::handle_rpc_json`], embedded verbatim (no double encoding).
//!
//! Lifecycle: the daemon exits gracefully (dropping every DuckDB session, deleting scratch spill
//! directories, and returning 100% of its memory to the OS) when
//! - the parent closes `stdin` (EOF, including parent crash), or
//! - the last open session is closed via `session_close`, or
//! - it sits idle with zero open sessions for `FASTSHELL_DUCKDB_IDLE_SECS` (default 600s), or
//! - it receives `{"op":"shutdown"}`.

use crate::session::FederatedDuckSession;
use serde::Deserialize;
use serde_json::value::RawValue;
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Write};
use std::sync::mpsc;
use std::time::Duration;

/// Plugin wire protocol version (`manifest.json` `"protocol"`).
pub const DUCKDB_PLUGIN_PROTOCOL: u32 = 1;
pub const DUCKDB_PLUGIN_ID: &str = "duckdb";
const DEFAULT_IDLE_SECS: u64 = 600;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DaemonRequest<'a> {
    #[serde(default)]
    request_id: u64,
    op: String,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default, borrow)]
    payload: Option<&'a RawValue>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OneShotPayload {
    #[serde(default)]
    files: Vec<String>,
    sql: String,
    #[serde(default)]
    max_rows: Option<usize>,
}

enum Outcome {
    Continue,
    Exit,
}

fn ok_line(request_id: u64, data_raw: &str) -> String {
    format!("{{\"requestId\":{request_id},\"ok\":true,\"data\":{data_raw}}}")
}

fn err_line(request_id: u64, code: &str, msg: &str) -> String {
    serde_json::json!({
        "requestId": request_id,
        "ok": false,
        "code": code,
        "error": msg,
    })
    .to_string()
}

/// Strips raw CR/LF from a JSON document so it can never break NDJSON framing.
/// (In valid JSON, raw newlines can only appear as insignificant whitespace.)
fn single_line(s: String) -> String {
    if s.contains(['\n', '\r']) {
        s.replace(['\n', '\r'], " ")
    } else {
        s
    }
}

struct DaemonState {
    sessions: HashMap<String, FederatedDuckSession>,
    next_auto_id: u64,
}

impl DaemonState {
    fn handle_line(&mut self, line: &str) -> (String, Outcome) {
        let req: DaemonRequest<'_> = match serde_json::from_str(line) {
            Ok(r) => r,
            Err(e) => {
                return (
                    err_line(0, "BAD_REQUEST", &format!("Invalid daemon request JSON: {e}")),
                    Outcome::Continue,
                )
            }
        };
        let rid = req.request_id;
        match req.op.as_str() {
            "ping" => {
                let data = serde_json::json!({
                    "id": DUCKDB_PLUGIN_ID,
                    "protocol": DUCKDB_PLUGIN_PROTOCOL,
                    "engine": "duckdb",
                    "pluginVersion": env!("CARGO_PKG_VERSION"),
                    "pid": std::process::id(),
                    "sessions": self.sessions.len(),
                });
                (ok_line(rid, &data.to_string()), Outcome::Continue)
            }
            "session_open" => {
                let sid = req
                    .session_id
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| {
                        self.next_auto_id += 1;
                        format!("auto-{}", self.next_auto_id)
                    });
                if !self.sessions.contains_key(&sid) {
                    match FederatedDuckSession::new() {
                        Ok(sess) => {
                            self.sessions.insert(sid.clone(), sess);
                        }
                        Err(e) => return (err_line(rid, "ENGINE_INIT", &e), Outcome::Continue),
                    }
                }
                let data = serde_json::json!({ "sessionId": sid, "sessions": self.sessions.len() });
                (ok_line(rid, &data.to_string()), Outcome::Continue)
            }
            "session_call" => {
                let Some(sid) = req.session_id.as_deref().map(str::trim) else {
                    return (
                        err_line(rid, "BAD_REQUEST", "session_call requires sessionId"),
                        Outcome::Continue,
                    );
                };
                let Some(payload) = req.payload else {
                    return (
                        err_line(rid, "BAD_REQUEST", "session_call requires payload"),
                        Outcome::Continue,
                    );
                };
                let Some(sess) = self.sessions.get_mut(sid) else {
                    return (
                        err_line(
                            rid,
                            "UNKNOWN_SESSION",
                            &format!("DuckDB plugin session `{sid}` is not open"),
                        ),
                        Outcome::Continue,
                    );
                };
                let envelope = single_line(sess.handle_rpc_json(payload.get()));
                (ok_line(rid, &envelope), Outcome::Continue)
            }
            "session_close" => {
                let closed = req
                    .session_id
                    .as_deref()
                    .map(str::trim)
                    .and_then(|sid| self.sessions.remove(sid))
                    .is_some();
                let remaining = self.sessions.len();
                let data = serde_json::json!({ "closed": closed, "remaining": remaining });
                let outcome = if closed && remaining == 0 {
                    Outcome::Exit
                } else {
                    Outcome::Continue
                };
                (ok_line(rid, &data.to_string()), outcome)
            }
            "one_shot_query" => {
                let Some(payload) = req.payload else {
                    return (
                        err_line(rid, "BAD_REQUEST", "one_shot_query requires payload"),
                        Outcome::Continue,
                    );
                };
                let parsed: OneShotPayload = match serde_json::from_str(payload.get()) {
                    Ok(p) => p,
                    Err(e) => {
                        return (
                            err_line(rid, "BAD_REQUEST", &format!("Invalid one_shot_query payload: {e}")),
                            Outcome::Continue,
                        )
                    }
                };
                let result = (|| -> Result<String, String> {
                    let mut sess = FederatedDuckSession::new()?;
                    if !parsed.files.is_empty() {
                        sess.sync_local_files(&parsed.files)?;
                    }
                    let res = sess.query(&parsed.sql, parsed.max_rows)?;
                    serde_json::to_string(&res).map_err(|e| e.to_string())
                })();
                match result {
                    Ok(raw) => (ok_line(rid, &single_line(raw)), Outcome::Continue),
                    Err(e) => (err_line(rid, "QUERY_FAILED", &e), Outcome::Continue),
                }
            }
            "shutdown" => (ok_line(rid, "{\"shutdown\":true}"), Outcome::Exit),
            other => (
                err_line(rid, "UNKNOWN_OP", &format!("Unknown daemon op `{other}`")),
                Outcome::Continue,
            ),
        }
    }
}

fn idle_timeout() -> Duration {
    let secs = std::env::var("FASTSHELL_DUCKDB_IDLE_SECS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(DEFAULT_IDLE_SECS);
    Duration::from_secs(secs)
}

/// Runs the NDJSON daemon loop on the process `stdin`/`stdout` until EOF / idle / last-session close.
pub fn run_daemon() -> io::Result<()> {
    let (tx, rx) = mpsc::sync_channel::<io::Result<String>>(1);
    // Reader thread: lets the main loop apply an idle timeout while blocking on stdin.
    std::thread::Builder::new()
        .name("duckdb-plugin-stdin".into())
        .spawn(move || {
            let stdin = io::stdin();
            let mut reader = BufReader::with_capacity(1 << 20, stdin.lock());
            loop {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) => break,
                    Ok(_) => {
                        if tx.send(Ok(line)).is_err() {
                            break;
                        }
                    }
                    Err(e) => {
                        let _ = tx.send(Err(e));
                        break;
                    }
                }
            }
        })?;

    let stdout = io::stdout();
    let mut out = io::BufWriter::with_capacity(1 << 20, stdout.lock());
    let mut state = DaemonState {
        sessions: HashMap::new(),
        next_auto_id: 0,
    };
    let idle = idle_timeout();

    loop {
        let next = if state.sessions.is_empty() {
            match rx.recv_timeout(idle) {
                Ok(v) => v,
                Err(mpsc::RecvTimeoutError::Timeout) => break,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        } else {
            match rx.recv() {
                Ok(v) => v,
                Err(_) => break,
            }
        };
        let line = match next {
            Ok(l) => l,
            Err(_) => break,
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let (resp, outcome) = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            state.handle_line(trimmed)
        })) {
            Ok(v) => v,
            Err(_) => (
                err_line(
                    serde_json::from_str::<serde_json::Value>(trimmed)
                        .ok()
                        .and_then(|v| v.get("requestId").and_then(|r| r.as_u64()))
                        .unwrap_or(0),
                    "ENGINE_PANIC",
                    "DuckDB plugin recovered from an internal panic",
                ),
                Outcome::Continue,
            ),
        };
        out.write_all(resp.as_bytes())?;
        out.write_all(b"\n")?;
        out.flush()?;
        if matches!(outcome, Outcome::Exit) {
            break;
        }
    }
    drop(state);
    Ok(())
}
