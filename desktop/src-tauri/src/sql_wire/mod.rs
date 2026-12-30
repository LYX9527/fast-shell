//! Pure-Rust binary framing client for `fastshell-plugin-sql` (`DataPluginWire` v4, wire header version 3).
//! Multiplexes dedicated `browse_lane` and `query_lane` sessions over one persistent plugin broker per engine.

mod engine_ops;

use crate::plugin_manager::resolve_plugin_binary;
use crate::proc_util::configure_background_tokio_command;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{oneshot, Mutex};

pub const WIRE_VERSION: u8 = 3;
pub const HEADER_SIZE: usize = 10;
pub const MAX_REPLY_FRAME: usize = 52 * 1024 * 1024;
pub const DB_DISCONNECTED_PREFIX: &str = "[DB_DISCONNECTED] ";

pub const OP_CONNECT: u8 = 1;
pub const OP_COLUMNS: u8 = 3;
pub const OP_EXECUTE: u8 = 5;
pub const OP_CLOSE: u8 = 6;
pub const OP_DDL: u8 = 8;
pub const OP_TABLE_DATA: u8 = 9;
pub const OP_PLAN_EDIT: u8 = 10;
pub const OP_APPLY_EDIT: u8 = 11;
pub const OP_PLAN_INSERT: u8 = 12;
pub const OP_APPLY_INSERT: u8 = 13;
pub const OP_PLAN_DELETE: u8 = 14;
pub const OP_APPLY_DELETE: u8 = 15;
pub const OP_OBJECT_PAGE: u8 = 16;
pub const OP_DATABASE_PAGE: u8 = 17;
pub const OP_CANCEL_REQUEST: u8 = 22;
pub const OP_PLAN_BATCH_EDIT: u8 = 23;
pub const OP_APPLY_BATCH_EDIT: u8 = 24;
pub const OP_PLAN_BATCH_INSERT: u8 = 25;
pub const OP_APPLY_BATCH_INSERT: u8 = 26;
pub const OP_QUERY_EX: u8 = 27;
pub const OP_TX_CONTROL: u8 = 28;
pub const OP_EXPORT_DATA: u8 = 29;
pub const OP_RUN_SQL_FILE: u8 = 30;
pub const OP_IMPORT_DATA: u8 = 31;
pub const OP_TABLE_STRUCTURE: u8 = 32;
pub const OP_PROCESS_LIST: u8 = 33;
pub const OP_KILL_PROCESS: u8 = 34;
pub const OP_AI_SCHEMA_UNIVERSAL: u8 = 35;
pub const OP_AI_SAMPLE_UNIVERSAL: u8 = 36;
pub const OP_MANAGE_INDEX_OR_FK: u8 = 37;
pub const OP_FETCH_FULL_LOB: u8 = 38;
pub const OP_LIST_EXTENDED_OBJECTS: u8 = 39;
pub const OP_EXPLAIN_QUERY: u8 = 40;
pub const OP_DUMP_DATABASE: u8 = 41;
pub const OP_DIFF_SCHEMAS: u8 = 42;

pub const TLS_VERIFY: u8 = 1;
pub const TLS_LOOPBACK_PLAIN: u8 = 2;
pub const TLS_MYSQL_ENCRYPT_ONLY: u8 = 3;
pub const TLS_AUTOMATIC: u8 = 4;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbObjectEntry {
    pub handle: i32,
    pub catalog: String,
    pub schema: String,
    pub name: String,
    /// "TABLE" | "BASE TABLE" | "PARTITIONED TABLE" | "VIEW" | "MATERIALIZED VIEW" | "FOREIGN TABLE"
    pub object_type: String,
    pub comment: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbCell {
    /// 0 = text, 1 = number/scalar, 2 = null, 3 = bytes/hex, 4 = oversized/truncated
    pub kind: u8,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbQueryResult {
    pub columns: Vec<String>,
    pub rows: Vec<Vec<DbCell>>,
    pub more: bool,
    pub updates: i64,
    #[serde(default)]
    pub executed_sql: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbTablePage {
    pub snapshot_id: u32,
    pub editable_columns: Vec<bool>,
    pub editable_cells: Vec<Vec<bool>>,
    pub can_insert: bool,
    /// Bitmask per column: 1 = ValueAllowed, 2 = NullAllowed, 4 = Omittable
    pub insert_column_flags: Vec<u8>,
    pub deletable_rows: Vec<bool>,
    pub executed_sql: String,
    pub columns: Vec<String>,
    pub rows: Vec<Vec<DbCell>>,
    pub more: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbFilterRule {
    pub column: i32,
    /// 0: =, 1: <>, 2: <, 3: <=, 4: >, 5: >=, 6: contains, 7: startsWith, 8: endsWith, 9: isNull, 10: isNotNull, 11: between, 12: notContains
    pub op: u8,
    pub first: String,
    #[serde(default)]
    pub second: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbSortRule {
    pub column: i32,
    pub ascending: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbColumnInfo {
    pub name: String,
    pub data_type: String,
    pub nullable: bool,
    pub position: i32,
    pub comment: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbDdlInfo {
    pub ddl: String,
    pub approximate: bool,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BatchCellEditItem {
    pub row_index: i32,
    pub col_index: i32,
    pub is_null: bool,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InsertColumnAssignment {
    pub col_index: i32,
    pub is_null: bool,
    pub value: String,
}

#[derive(Debug, Clone)]
pub struct SqlConnectParams {
    pub host: String,
    pub port: u16,
    pub database: String,
    pub user: String,
    pub password: String,
    pub tls_mode: u8,
    pub custom_ca_der: Option<Vec<u8>>,
    pub tls_server_name: String,
    pub socks5_proxy: String,
}

#[derive(Debug)]
pub struct SqlWireError {
    pub code: u8,
    pub sql_state: String,
    pub vendor_code: i32,
    pub detail: String,
}

impl SqlWireError {
    pub fn is_connection_lost(&self) -> bool {
        self.code == 23
    }

    pub fn to_user_message(&self) -> String {
        let prefix = if self.is_connection_lost() {
            DB_DISCONNECTED_PREFIX
        } else {
            ""
        };
        let base = match self.code {
            1 => "Invalid database request",
            2 => "Database engine driver unavailable",
            3 => "Unable to connect to database server",
            4 => "SQL execution failed",
            5 => "Result exceeds size limit",
            6 => "Database operation timed out",
            7 => "Connection is in read-only mode",
            8 => "DDL inspection is not supported for this object",
            9 => "Invalid custom CA certificate",
            10 => "TLS server certificate verification failed",
            11 => "TLS handshake failed",
            12 => "MySQL server requested RSA public key retrieval over unencrypted channel",
            13 => "This cell cannot be edited directly (primary key or full-row locator required)",
            14 => "Edit conflict: row was modified concurrently in the database; please refresh",
            15 => "Value does not match column type or constraints",
            16 => "Table snapshot expired; please refresh the table and try again",
            17 => "Table does not support direct row mutations",
            18 => "A required non-null column is missing a value",
            19 => "Row exceeds display buffer size",
            20 => "Ambiguous row match: multiple identical rows exist without a primary key",
            21 => "Unique constraint violation (duplicate key)",
            22 => "Database session is busy",
            23 => "Database connection lost",
            _ => "Database error",
        };
        let body = if !self.detail.is_empty() {
            if !self.sql_state.is_empty() {
                format!("{base} [{}]: {}", self.sql_state, self.detail)
            } else {
                format!("{base}: {}", self.detail)
            }
        } else if !self.sql_state.is_empty() || self.vendor_code != 0 {
            format!("{base} (SQLSTATE {}, code {})", self.sql_state, self.vendor_code)
        } else {
            base.to_string()
        };
        format!("{prefix}{body}")
    }
}

pub struct WireWriter {
    buf: Vec<u8>,
}

impl WireWriter {
    pub fn new() -> Self {
        Self {
            buf: Vec::with_capacity(128),
        }
    }

    pub fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    pub fn write_bool(&mut self, v: bool) {
        self.buf.push(u8::from(v));
    }

    pub fn write_u16(&mut self, v: u16) {
        self.buf.extend_from_slice(&v.to_be_bytes());
    }

    pub fn write_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_be_bytes());
    }

    pub fn write_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_be_bytes());
    }

    pub fn write_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_be_bytes());
    }

    pub fn write_text(&mut self, s: &str) {
        self.write_i32(s.len() as i32);
        self.buf.extend_from_slice(s.as_bytes());
    }

    pub fn write_bytes(&mut self, b: &[u8]) {
        self.buf.extend_from_slice(b);
    }

    pub fn into_bytes(self) -> Vec<u8> {
        self.buf
    }
}

pub struct WireReader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> WireReader<'a> {
    pub fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    pub fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    pub fn read_u8(&mut self) -> Result<u8, String> {
        if self.remaining() < 1 {
            return Err("Truncated wire u8".into());
        }
        let v = self.buf[self.pos];
        self.pos += 1;
        Ok(v)
    }

    pub fn read_bool(&mut self) -> Result<bool, String> {
        Ok(self.read_u8()? != 0)
    }

    pub fn read_i32(&mut self) -> Result<i32, String> {
        if self.remaining() < 4 {
            return Err("Truncated wire i32".into());
        }
        let v = i32::from_be_bytes(self.buf[self.pos..self.pos + 4].try_into().unwrap());
        self.pos += 4;
        Ok(v)
    }

    pub fn read_u32(&mut self) -> Result<u32, String> {
        if self.remaining() < 4 {
            return Err("Truncated wire u32".into());
        }
        let v = u32::from_be_bytes(self.buf[self.pos..self.pos + 4].try_into().unwrap());
        self.pos += 4;
        Ok(v)
    }

    pub fn read_i64(&mut self) -> Result<i64, String> {
        if self.remaining() < 8 {
            return Err("Truncated wire i64".into());
        }
        let v = i64::from_be_bytes(self.buf[self.pos..self.pos + 8].try_into().unwrap());
        self.pos += 8;
        Ok(v)
    }

    pub fn read_bytes(&mut self, len: usize) -> Result<&'a [u8], String> {
        if self.remaining() < len {
            return Err("Truncated wire bytes".into());
        }
        let slice = &self.buf[self.pos..self.pos + len];
        self.pos += len;
        Ok(slice)
    }

    pub fn read_text(&mut self) -> Result<String, String> {
        let len = self.read_i32()?;
        if len < 0 || (len as usize) > self.remaining() {
            return Err("Invalid wire text length".into());
        }
        let bytes = self.read_bytes(len as usize)?;
        Ok(String::from_utf8_lossy(bytes).into_owned())
    }
}

pub fn decode_query_result(r: &mut WireReader<'_>) -> Result<DbQueryResult, String> {
    let more = r.read_bool()?;
    let updates = r.read_i64()?;
    let col_count = r.read_i32()?.max(0) as usize;
    let mut columns = Vec::with_capacity(col_count);
    for _ in 0..col_count {
        columns.push(r.read_text()?);
    }
    let row_count = r.read_i32()?.max(0) as usize;
    let mut rows = Vec::with_capacity(row_count);
    for _ in 0..row_count {
        let mut row = Vec::with_capacity(col_count);
        for _ in 0..col_count {
            let kind = r.read_u8()?;
            let value = r.read_text()?;
            row.push(DbCell { kind, value });
        }
        rows.push(row);
    }
    Ok(DbQueryResult {
        columns,
        rows,
        more,
        updates,
        executed_sql: String::new(),
    })
}

/// Persistent broker process for one SQL engine (`fastshell-plugin-sql --engine <engine>`).
pub struct SqlEngineProcess {
    stdin: Mutex<ChildStdin>,
    pending: Arc<Mutex<HashMap<u32, oneshot::Sender<Result<Vec<u8>, SqlWireError>>>>>,
    next_req_id: AtomicU32,
    next_lane_id: AtomicU32,
    alive: Arc<AtomicBool>,
    _child: Mutex<Child>,
}

impl SqlEngineProcess {
    pub async fn spawn(bin_path: &Path, engine: &str) -> Result<Arc<Self>, String> {
        let mut cmd = Command::new(bin_path);
        cmd.arg(engine)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        configure_background_tokio_command(&mut cmd);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to start SQL plugin process: {e}"))?;
        let stdin = child.stdin.take().ok_or("Missing plugin stdin")?;
        let mut stdout = child.stdout.take().ok_or("Missing plugin stdout")?;

        let pending: Arc<Mutex<HashMap<u32, oneshot::Sender<Result<Vec<u8>, SqlWireError>>>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let alive = Arc::new(AtomicBool::new(true));

        let pending_reader = Arc::clone(&pending);
        let alive_reader = Arc::clone(&alive);
        tokio::spawn(async move {
            loop {
                let mut len_buf = [0u8; 4];
                if stdout.read_exact(&mut len_buf).await.is_err() {
                    break;
                }
                let size = u32::from_be_bytes(len_buf) as usize;
                if !(HEADER_SIZE..=MAX_REPLY_FRAME).contains(&size) {
                    break;
                }
                let mut frame = vec![0u8; size];
                if stdout.read_exact(&mut frame).await.is_err() {
                    break;
                }
                if frame[0] != WIRE_VERSION {
                    break;
                }
                let req_id = u32::from_be_bytes(frame[1..5].try_into().unwrap());
                let _lane_id = u32::from_be_bytes(frame[5..9].try_into().unwrap());
                let status = frame[9];
                let payload = frame[HEADER_SIZE..].to_vec();

                let waiter = pending_reader.lock().await.remove(&req_id);
                if let Some(tx) = waiter {
                    if status == 0 {
                        let _ = tx.send(Ok(payload));
                    } else {
                        let mut sql_state = String::new();
                        let mut vendor_code = 0;
                        let mut detail = String::new();
                        if status == 3 || status == 4 {
                            let mut r = WireReader::new(&payload);
                            if let Ok(st) = r.read_text() {
                                sql_state = st;
                            }
                            if let Ok(vc) = r.read_i32() {
                                vendor_code = vc;
                            }
                            if r.remaining() > 0 {
                                if let Ok(dt) = r.read_text() {
                                    detail = dt;
                                }
                            }
                        } else if status == 23 && !payload.is_empty() {
                            let mut r = WireReader::new(&payload);
                            if let Ok(dt) = r.read_text() {
                                detail = dt;
                            }
                        }
                        let _ = tx.send(Err(SqlWireError {
                            code: status,
                            sql_state,
                            vendor_code,
                            detail,
                        }));
                    }
                }
            }
            alive_reader.store(false, Ordering::SeqCst);
            let mut map = pending_reader.lock().await;
            for (_, tx) in map.drain() {
                let _ = tx.send(Err(SqlWireError {
                    code: 23,
                    sql_state: String::new(),
                    vendor_code: 0,
                    detail: "SQL plugin process exited".into(),
                }));
            }
        });

        Ok(Arc::new(Self {
            stdin: Mutex::new(stdin),
            pending,
            next_req_id: AtomicU32::new(1),
            next_lane_id: AtomicU32::new(1),
            alive,
            _child: Mutex::new(child),
        }))
    }

    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::SeqCst)
    }

    pub fn allocate_lane(&self) -> u32 {
        let id = self.next_lane_id.fetch_add(1, Ordering::Relaxed);
        if id == 0 {
            self.next_lane_id.fetch_add(1, Ordering::Relaxed)
        } else {
            id
        }
    }

    pub async fn request(&self, lane_id: u32, op: u8, payload: &[u8]) -> Result<Vec<u8>, String> {
        self.request_tracked(lane_id, op, payload, None).await
    }

    pub async fn request_tracked(
        &self,
        lane_id: u32,
        op: u8,
        payload: &[u8],
        active_tracker: Option<&AtomicU32>,
    ) -> Result<Vec<u8>, String> {
        struct ActiveReqReset<'a>(&'a AtomicU32, u32);
        impl Drop for ActiveReqReset<'_> {
            fn drop(&mut self) {
                let _ = self
                    .0
                    .compare_exchange(self.1, 0, Ordering::SeqCst, Ordering::SeqCst);
            }
        }

        let req_id = {
            let id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
            if id == 0 {
                self.next_req_id.fetch_add(1, Ordering::Relaxed)
            } else {
                id
            }
        };
        let _reset_guard = active_tracker.map(|tracker| {
            tracker.store(req_id, Ordering::SeqCst);
            ActiveReqReset(tracker, req_id)
        });

        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(req_id, tx);

        let frame_size = (HEADER_SIZE + payload.len()) as u32;
        let mut buf = Vec::with_capacity(4 + HEADER_SIZE + payload.len());
        buf.extend_from_slice(&frame_size.to_be_bytes());
        buf.push(WIRE_VERSION);
        buf.extend_from_slice(&req_id.to_be_bytes());
        buf.extend_from_slice(&lane_id.to_be_bytes());
        buf.push(op);
        buf.extend_from_slice(payload);

        let write_res = {
            let mut stdin = self.stdin.lock().await;
            let r = stdin.write_all(&buf).await;
            if r.is_ok() {
                let _ = stdin.flush().await;
            }
            r
        };
        if let Err(e) = write_res {
            self.pending.lock().await.remove(&req_id);
            return Err(format!(
                "{DB_DISCONNECTED_PREFIX}Failed to write to SQL plugin: {e}"
            ));
        }

        match rx.await {
            Ok(Ok(bytes)) => Ok(bytes),
            Ok(Err(err)) => Err(err.to_user_message()),
            Err(_) => Err("SQL plugin request cancelled".to_string()),
        }
    }

    pub async fn cancel_request(&self, lane_id: u32, target_req_id: u32) -> Result<(), String> {
        if lane_id == 0 || target_req_id == 0 {
            return Ok(());
        }
        let frame_size = (HEADER_SIZE + 4) as u32;
        let mut buf = [0u8; 4 + HEADER_SIZE + 4];
        buf[0..4].copy_from_slice(&frame_size.to_be_bytes());
        buf[4] = WIRE_VERSION;
        buf[5..9].copy_from_slice(&0u32.to_be_bytes());
        buf[9..13].copy_from_slice(&lane_id.to_be_bytes());
        buf[13] = OP_CANCEL_REQUEST;
        buf[14..18].copy_from_slice(&target_req_id.to_be_bytes());

        let mut stdin = self.stdin.lock().await;
        stdin
            .write_all(&buf)
            .await
            .map_err(|e| format!("Failed to send SQL cancel frame: {e}"))?;
        stdin
            .flush()
            .await
            .map_err(|e| format!("Failed to flush SQL cancel frame: {e}"))?;
        Ok(())
    }

    pub async fn send_close_lane(&self, lane_id: u32) {
        let frame_size = HEADER_SIZE as u32;
        let mut buf = [0u8; 4 + HEADER_SIZE];
        buf[0..4].copy_from_slice(&frame_size.to_be_bytes());
        buf[4] = WIRE_VERSION;
        buf[5..9].copy_from_slice(&0u32.to_be_bytes());
        buf[9..13].copy_from_slice(&lane_id.to_be_bytes());
        buf[13] = OP_CLOSE;
        let mut stdin = self.stdin.lock().await;
        let _ = stdin.write_all(&buf).await;
        let _ = stdin.flush().await;
    }

    pub async fn shutdown(&self) {
        self.alive.store(false, Ordering::SeqCst);
        let _ = self._child.lock().await.kill().await;
    }
}

/// Pool of persistent `SqlEngineProcess` instances keyed by SQL engine name.
pub struct SqlPluginBrokerPool {
    processes: Mutex<HashMap<String, Arc<SqlEngineProcess>>>,
}

impl SqlPluginBrokerPool {
    pub fn new() -> Self {
        Self {
            processes: Mutex::new(HashMap::new()),
        }
    }

    pub async fn get_or_spawn(&self, engine: &str) -> Result<Arc<SqlEngineProcess>, String> {
        let mut map = self.processes.lock().await;
        if let Some(existing) = map.get(engine) {
            if existing.is_alive() {
                return Ok(Arc::clone(existing));
            }
            map.remove(engine);
        }
        let (_, bin_path, _) = resolve_plugin_binary("sql")?;
        let proc = SqlEngineProcess::spawn(&bin_path, engine).await?;
        map.insert(engine.to_string(), Arc::clone(&proc));
        Ok(proc)
    }

    pub async fn shutdown_idle(&self, active_ptrs: &[usize]) {
        let to_stop: Vec<Arc<SqlEngineProcess>> = {
            let mut map = self.processes.lock().await;
            let idle_keys: Vec<String> = map
                .iter()
                .filter(|(_, proc)| !active_ptrs.contains(&(Arc::as_ptr(proc) as usize)))
                .map(|(k, _)| k.clone())
                .collect();
            idle_keys
                .into_iter()
                .filter_map(|k| map.remove(&k))
                .collect()
        };
        for proc in to_stop {
            proc.shutdown().await;
        }
    }
}

/// Extracts the first `-----BEGIN CERTIFICATE-----` PEM block into DER bytes.
pub fn parse_first_pem_cert_der(ca_pem: &str) -> Result<Option<Vec<u8>>, String> {
    let trimmed = ca_pem.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    let start_tag = "-----BEGIN CERTIFICATE-----";
    let end_tag = "-----END CERTIFICATE-----";
    let start = trimmed
        .find(start_tag)
        .ok_or_else(|| "Custom CA must contain a PEM -----BEGIN CERTIFICATE----- block".to_string())?;
    let rest = &trimmed[start + start_tag.len()..];
    let end = rest
        .find(end_tag)
        .ok_or_else(|| "Custom CA PEM block is missing -----END CERTIFICATE-----".to_string())?;
    let b64_clean: String = rest[..end].chars().filter(|c| !c.is_whitespace()).collect();
    let der = base64::engine::general_purpose::STANDARD
        .decode(b64_clean)
        .map_err(|_| "Invalid Base64 in custom CA PEM certificate".to_string())?;
    Ok(Some(der))
}
