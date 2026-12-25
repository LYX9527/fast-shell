//! Pure-Rust binary framing client for `fastshell-plugin-sql` (`DataPluginWire` v4, wire header version 3).
//! Multiplexes dedicated `browse_lane` and `query_lane` sessions over one persistent plugin broker per engine.

use crate::plugin_manager::resolve_plugin_binary;
use crate::proc_util::configure_background_tokio_command;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU32, Ordering};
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
    alive: Arc< std::sync::atomic::AtomicBool >,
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
        let alive = Arc::new(std::sync::atomic::AtomicBool::new(true));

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
            return Err(format!("{DB_DISCONNECTED_PREFIX}Failed to write to SQL plugin: {e}"));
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
        // Matches plugins/internal/sqlplugin/broker.go:
        // op == OpCancelRequest (22) && reqID == 0 && laneID != 0 && len(payload) == 4 (big-endian targetReq)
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

    pub async fn connect_lane(&self, lane_id: u32, params: &SqlConnectParams) -> Result<(), String> {
        let mut w = WireWriter::new();
        w.write_text(&params.host);
        w.write_u16(params.port);
        w.write_text(&params.database);
        w.write_text(&params.user);
        w.write_text(&params.password);
        w.write_u8(params.tls_mode);
        if params.custom_ca_der.is_some()
            || !params.tls_server_name.is_empty()
            || !params.socks5_proxy.is_empty()
        {
            if let Some(ref der) = params.custom_ca_der {
                w.write_i32(der.len() as i32);
                w.write_bytes(der);
            } else {
                w.write_i32(0);
            }
            if !params.socks5_proxy.is_empty() {
                let opts = serde_json::json!({
                    "tlsServerName": params.tls_server_name,
                    "socks5Proxy": params.socks5_proxy,
                });
                w.write_text(&opts.to_string());
            } else if !params.tls_server_name.is_empty() {
                w.write_text(&params.tls_server_name);
            }
        }
        self.request(lane_id, OP_CONNECT, &w.into_bytes()).await?;
        Ok(())
    }

    pub async fn list_databases(&self, lane_id: u32) -> Result<Vec<String>, String> {
        let mut out = Vec::new();
        let mut cursor: i64 = 0;
        loop {
            let mut w = WireWriter::new();
            w.write_i64(cursor);
            let raw = self.request(lane_id, OP_DATABASE_PAGE, &w.into_bytes()).await?;
            let mut r = WireReader::new(&raw);
            let _limited = r.read_bool()?;
            let next = r.read_i64()?;
            let count = r.read_i32()?.max(0) as usize;
            for _ in 0..count {
                out.push(r.read_text()?);
            }
            if next == 0 {
                break;
            }
            cursor = next;
        }
        Ok(out)
    }

    pub async fn list_objects(&self, lane_id: u32) -> Result<Vec<DbObjectEntry>, String> {
        let mut out = Vec::new();
        let mut cursor: i64 = 0;
        loop {
            let mut w = WireWriter::new();
            w.write_i64(cursor);
            let raw = self.request(lane_id, OP_OBJECT_PAGE, &w.into_bytes()).await?;
            let mut r = WireReader::new(&raw);
            let _limited = r.read_bool()?;
            let next = r.read_i64()?;
            let count = r.read_i32()?.max(0) as usize;
            for _ in 0..count {
                let handle = r.read_i32()?;
                let catalog = r.read_text()?;
                let schema = r.read_text()?;
                let name = r.read_text()?;
                let object_type = r.read_text()?;
                let comment = r.read_text()?;
                out.push(DbObjectEntry {
                    handle,
                    catalog,
                    schema,
                    name,
                    object_type,
                    comment,
                });
            }
            if next == 0 {
                break;
            }
            cursor = next;
        }
        Ok(out)
    }

    pub async fn get_columns(&self, lane_id: u32, handle: i32) -> Result<Vec<DbColumnInfo>, String> {
        let mut w = WireWriter::new();
        w.write_i32(handle);
        w.write_bool(true); // preserve browse snapshot!
        let raw = self.request(lane_id, OP_COLUMNS, &w.into_bytes()).await?;
        let mut r = WireReader::new(&raw);
        let res = decode_query_result(&mut r)?;
        let mut cols = Vec::with_capacity(res.rows.len());
        for row in res.rows {
            if row.len() >= 5 {
                cols.push(DbColumnInfo {
                    name: row[0].value.clone(),
                    data_type: row[1].value.clone(),
                    nullable: row[2].value.eq_ignore_ascii_case("YES"),
                    position: row[3].value.parse::<i32>().unwrap_or(0),
                    comment: if row[4].kind == 2 {
                        String::new()
                    } else {
                        row[4].value.clone()
                    },
                });
            }
        }
        Ok(cols)
    }

    pub async fn get_ddl(&self, lane_id: u32, handle: i32) -> Result<DbDdlInfo, String> {
        let mut w = WireWriter::new();
        w.write_i32(handle);
        w.write_bool(true); // preserve browse snapshot!
        let raw = self.request(lane_id, OP_DDL, &w.into_bytes()).await?;
        let mut r = WireReader::new(&raw);
        let approximate = r.read_bool()?;
        let truncated = r.read_bool()?;
        let ddl = r.read_text()?;
        Ok(DbDdlInfo {
            ddl,
            approximate,
            truncated,
        })
    }

    pub async fn execute_sql(&self, query_lane_id: u32, sql: &str) -> Result<DbQueryResult, String> {
        self.execute_sql_tracked(query_lane_id, sql, None).await
    }

    pub async fn execute_sql_tracked(
        &self,
        query_lane_id: u32,
        sql: &str,
        active_tracker: Option<&AtomicU32>,
    ) -> Result<DbQueryResult, String> {
        let mut w = WireWriter::new();
        w.write_text(sql);
        let raw = self
            .request_tracked(query_lane_id, OP_EXECUTE, &w.into_bytes(), active_tracker)
            .await?;
        let mut r = WireReader::new(&raw);
        let mut res = decode_query_result(&mut r)?;
        res.executed_sql = sql.to_string();
        Ok(res)
    }

    pub async fn fetch_table_data(
        &self,
        browse_lane_id: u32,
        handle: i32,
        offset: i32,
        limit: i32,
        match_any: bool,
        filters: &[DbFilterRule],
        sorts: &[DbSortRule],
    ) -> Result<DbTablePage, String> {
        let mut w = WireWriter::new();
        w.write_i32(handle);
        w.write_i32(offset.clamp(0, 1_000_000));
        w.write_i32(limit.clamp(1, 200));
        w.write_bool(match_any);
        w.write_i32(filters.len() as i32);
        for f in filters {
            w.write_i32(f.column);
            w.write_u8(f.op);
            w.write_text(&f.first);
            w.write_text(&f.second);
        }
        w.write_i32(sorts.len() as i32);
        for s in sorts {
            w.write_i32(s.column);
            w.write_bool(s.ascending);
        }
        w.write_bool(true); // include_sql
        w.write_bool(true); // include_cell_flags
        w.write_bool(true); // include_mutations

        let raw = self
            .request(browse_lane_id, OP_TABLE_DATA, &w.into_bytes())
            .await?;
        let mut r = WireReader::new(&raw);
        let snapshot_id = r.read_u32()?;
        let edit_col_count = r.read_i32()?.max(0) as usize;
        let mut editable_columns = Vec::with_capacity(edit_col_count);
        for _ in 0..edit_col_count {
            editable_columns.push(r.read_bool()?);
        }
        let executed_sql = r.read_text()?;
        let cell_row_count = r.read_i32()?.max(0) as usize;
        let mut editable_cells = Vec::with_capacity(cell_row_count);
        for _ in 0..cell_row_count {
            let mut row_flags = Vec::with_capacity(edit_col_count);
            for _ in 0..edit_col_count {
                row_flags.push(r.read_bool()?);
            }
            editable_cells.push(row_flags);
        }
        let can_insert = r.read_bool()?;
        let ins_len = r.read_i32()?.max(0) as usize;
        let insert_column_flags = r.read_bytes(ins_len)?.to_vec();
        let del_count = r.read_i32()?.max(0) as usize;
        let mut deletable_rows = Vec::with_capacity(del_count);
        for _ in 0..del_count {
            deletable_rows.push(r.read_bool()?);
        }
        let res = decode_query_result(&mut r)?;

        Ok(DbTablePage {
            snapshot_id,
            editable_columns,
            editable_cells,
            can_insert,
            insert_column_flags,
            deletable_rows,
            executed_sql,
            columns: res.columns,
            rows: res.rows,
            more: res.more,
        })
    }

    pub async fn mutate_cell(
        &self,
        browse_lane_id: u32,
        snapshot_id: u32,
        row_index: i32,
        col_index: i32,
        is_null: bool,
        value: &str,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let mut w = WireWriter::new();
        w.write_u32(snapshot_id);
        w.write_i32(row_index);
        w.write_i32(col_index);
        w.write_bool(is_null);
        w.write_text(if is_null { "" } else { value });
        let op = if apply { OP_APPLY_EDIT } else { OP_PLAN_EDIT };
        let raw = self.request(browse_lane_id, op, &w.into_bytes()).await?;
        let mut r = WireReader::new(&raw);
        if apply {
            Ok((String::new(), r.read_i64()?))
        } else {
            Ok((r.read_text()?, 0))
        }
    }

    pub async fn mutate_batch_edit(
        &self,
        browse_lane_id: u32,
        snapshot_id: u32,
        edits: &[BatchCellEditItem],
        apply: bool,
    ) -> Result<(String, i64), String> {
        let mut w = WireWriter::new();
        w.write_u32(snapshot_id);
        w.write_i32(edits.len() as i32);
        for e in edits {
            w.write_i32(e.row_index);
            w.write_i32(e.col_index);
            w.write_bool(e.is_null);
            w.write_text(if e.is_null { "" } else { &e.value });
        }
        let op = if apply {
            OP_APPLY_BATCH_EDIT
        } else {
            OP_PLAN_BATCH_EDIT
        };
        let raw = self.request(browse_lane_id, op, &w.into_bytes()).await?;
        let mut r = WireReader::new(&raw);
        if apply {
            Ok((String::new(), r.read_i64()?))
        } else {
            Ok((r.read_text()?, 0))
        }
    }

    pub async fn mutate_insert(
        &self,
        browse_lane_id: u32,
        handle: i32,
        cols: &[InsertColumnAssignment],
        apply: bool,
    ) -> Result<(String, i64), String> {
        let mut w = WireWriter::new();
        w.write_i32(handle);
        w.write_i32(cols.len() as i32);
        for c in cols {
            w.write_i32(c.col_index);
            w.write_bool(c.is_null);
            if !c.is_null {
                w.write_text(&c.value);
            }
        }
        let payload = w.into_bytes();
        if !apply {
            let plan_raw = self.request(browse_lane_id, OP_PLAN_INSERT, &payload).await?;
            let preview_sql = WireReader::new(&plan_raw).read_text()?;
            return Ok((preview_sql, 0));
        }
        let apply_raw = self.request(browse_lane_id, OP_APPLY_INSERT, &payload).await?;
        let affected = WireReader::new(&apply_raw).read_i64()?;
        Ok((String::new(), affected))
    }

    pub async fn mutate_batch_insert(
        &self,
        browse_lane_id: u32,
        handle: i32,
        rows: &[Vec<InsertColumnAssignment>],
        apply: bool,
    ) -> Result<(String, i64), String> {
        let mut w = WireWriter::new();
        w.write_i32(handle);
        w.write_i32(rows.len() as i32);
        for row in rows {
            w.write_i32(row.len() as i32);
            for c in row {
                w.write_i32(c.col_index);
                w.write_bool(c.is_null);
                if !c.is_null {
                    w.write_text(&c.value);
                }
            }
        }
        let op = if apply {
            OP_APPLY_BATCH_INSERT
        } else {
            OP_PLAN_BATCH_INSERT
        };
        let raw = self.request(browse_lane_id, op, &w.into_bytes()).await?;
        let mut r = WireReader::new(&raw);
        if apply {
            Ok((String::new(), r.read_i64()?))
        } else {
            Ok((r.read_text()?, 0))
        }
    }

    pub async fn mutate_delete(
        &self,
        browse_lane_id: u32,
        snapshot_id: u32,
        row_indices: &[i32],
        apply: bool,
    ) -> Result<(String, i64), String> {
        let mut w = WireWriter::new();
        w.write_u32(snapshot_id);
        w.write_i32(row_indices.len() as i32);
        for &idx in row_indices {
            w.write_i32(idx);
        }
        let payload = w.into_bytes();
        if !apply {
            let plan_raw = self.request(browse_lane_id, OP_PLAN_DELETE, &payload).await?;
            let preview_sql = WireReader::new(&plan_raw).read_text()?;
            return Ok((preview_sql, 0));
        }
        let apply_raw = self.request(browse_lane_id, OP_APPLY_DELETE, &payload).await?;
        let affected = WireReader::new(&apply_raw).read_i64()?;
        Ok((String::new(), affected))
    }

    pub async fn execute_sql_ex_tracked(
        &self,
        query_lane_id: u32,
        sql: &str,
        max_rows: u32,
        offset: u32,
        active_tracker: Option<&AtomicU32>,
    ) -> Result<DbQueryResult, String> {
        let mut w = WireWriter::new();
        w.write_text(sql);
        w.write_u32(max_rows);
        w.write_u32(offset);
        let raw = self
            .request_tracked(query_lane_id, OP_QUERY_EX, &w.into_bytes(), active_tracker)
            .await?;
        let mut r = WireReader::new(&raw);
        let mut res = decode_query_result(&mut r)?;
        res.executed_sql = sql.to_string();
        Ok(res)
    }

    pub async fn tx_control(
        &self,
        query_lane_id: u32,
        action: &str,
    ) -> Result<serde_json::Value, String> {
        let mut w = WireWriter::new();
        w.write_text(action.trim());
        let raw = self
            .request(query_lane_id, OP_TX_CONTROL, &w.into_bytes())
            .await?;
        let json_str = WireReader::new(&raw).read_text()?;
        serde_json::from_str(&json_str).map_err(|e| format!("Invalid TxControl JSON reply: {e}"))
    }

    pub async fn request_json_op(
        &self,
        lane_id: u32,
        op: u8,
        req_json: Option<&serde_json::Value>,
        active_tracker: Option<&AtomicU32>,
    ) -> Result<serde_json::Value, String> {
        let payload = if let Some(val) = req_json {
            let json_str = serde_json::to_string(val).map_err(|e| e.to_string())?;
            let mut w = WireWriter::new();
            w.write_text(&json_str);
            w.into_bytes()
        } else {
            Vec::new()
        };
        let raw = self
            .request_tracked(lane_id, op, &payload, active_tracker)
            .await?;
        let json_str = WireReader::new(&raw).read_text()?;
        serde_json::from_str(&json_str).map_err(|e| format!("Invalid SQL plugin JSON reply: {e}"))
    }

    pub async fn table_structure(
        &self,
        browse_lane_id: u32,
        handle: Option<u32>,
        schema: Option<&str>,
        table: Option<&str>,
    ) -> Result<serde_json::Value, String> {
        let table_trimmed = table.unwrap_or("").trim();
        let mut w = WireWriter::new();
        if let Some(h) = handle.filter(|_| table_trimmed.is_empty()) {
            w.write_i32(h as i32);
        } else {
            let req = serde_json::json!({
                "handle": handle.map(|h| h as i32),
                "schema": schema.unwrap_or("").trim(),
                "table": table_trimmed,
            });
            w.write_text(&req.to_string());
        }
        let raw = self
            .request(browse_lane_id, OP_TABLE_STRUCTURE, &w.into_bytes())
            .await?;
        let json_str = WireReader::new(&raw).read_text()?;
        serde_json::from_str(&json_str)
            .map_err(|e| format!("Invalid TableStructure JSON reply: {e}"))
    }

    pub async fn manage_index_or_fk(
        &self,
        browse_lane_id: u32,
        req: &serde_json::Value,
    ) -> Result<String, String> {
        let json_str = serde_json::to_string(req).map_err(|e| e.to_string())?;
        let mut w = WireWriter::new();
        w.write_text(&json_str);
        let raw = self
            .request(browse_lane_id, OP_MANAGE_INDEX_OR_FK, &w.into_bytes())
            .await?;
        WireReader::new(&raw).read_text()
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
