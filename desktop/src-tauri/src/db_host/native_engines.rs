//! Built-in Zero-Plugin ClickHouse HTTP Backend & SQLite / SQL Quoting Helpers.

use super::ClickHouseBackend;
use crate::sql_wire::{DbCell, DbColumnInfo, DbQueryResult, DB_DISCONNECTED_PREFIX};
use rusqlite::{types::ValueRef, Connection as SqliteConn, OpenFlags};

impl ClickHouseBackend {
    pub(crate) async fn raw_query(&self, sql: &str) -> Result<String, String> {
        let db = self.database.lock().unwrap_or_else(|e| e.into_inner()).clone();
        self.raw_exec_with_output(sql, &db).await
    }

    pub(crate) async fn raw_exec(&self, sql: &str, db: &str) -> Result<(), String> {
        self.raw_exec_with_output(sql, db).await.map(|_| ())
    }

    pub(crate) async fn raw_exec_with_output(&self, sql: &str, db: &str) -> Result<String, String> {
        let resp = self
            .client
            .post(&self.base_url)
            .query(&[("database", db)])
            .header("X-ClickHouse-User", &self.user)
            .header("X-ClickHouse-Key", &self.password)
            .body(sql.to_string())
            .send()
            .await
            .map_err(|e| {
                if e.is_connect() {
                    format!("{DB_DISCONNECTED_PREFIX}ClickHouse connection failed: {e}")
                } else {
                    format!("ClickHouse request failed: {e}")
                }
            })?;
        let status = resp.status();
        let text = resp.text().await.map_err(|e| e.to_string())?;
        if !status.is_success() {
            return Err(format!("ClickHouse error ({status}): {}", text.trim()));
        }
        Ok(text)
    }

    pub(crate) async fn query_json_compact(&self, sql: &str, db: &str) -> Result<DbQueryResult, String> {
        self.query_json_compact_paged(sql, db, 500, 0).await
    }

    pub(crate) async fn query_json_compact_paged(
        &self,
        sql: &str,
        db: &str,
        max_rows: usize,
        offset: usize,
    ) -> Result<DbQueryResult, String> {
        let raw = self.raw_exec_with_output(sql, db).await?;
        let parsed: serde_json::Value =
            serde_json::from_str(&raw).map_err(|e| format!("Invalid ClickHouse JSONCompact payload: {e}"))?;
        let columns: Vec<String> = parsed
            .get("meta")
            .and_then(|m| m.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|item| {
                        item.get("name")
                            .and_then(|n| n.as_str())
                            .unwrap_or("")
                            .to_string()
                    })
                    .collect()
            })
            .unwrap_or_default();
        let cap = max_rows.clamp(1, 50_000);
        let mut rows = Vec::new();
        if let Some(data) = parsed.get("data").and_then(|d| d.as_array()) {
            for r in data.iter().skip(offset).take(cap + 1) {
                if let Some(cells_arr) = r.as_array() {
                    let mut row = Vec::with_capacity(cells_arr.len());
                    for val in cells_arr {
                        row.push(match val {
                            serde_json::Value::Null => DbCell {
                                kind: 2,
                                value: String::new(),
                            },
                            serde_json::Value::Number(n) => DbCell {
                                kind: 1,
                                value: n.to_string(),
                            },
                            serde_json::Value::Bool(b) => DbCell {
                                kind: 1,
                                value: b.to_string(),
                            },
                            serde_json::Value::String(s) => DbCell {
                                kind: 0,
                                value: s.clone(),
                            },
                            other => DbCell {
                                kind: 0,
                                value: other.to_string(),
                            },
                        });
                    }
                    rows.push(row);
                }
            }
        }
        let more = rows.len() > cap;
        if more {
            rows.truncate(cap);
        }
        Ok(DbQueryResult {
            columns,
            rows,
            more,
            updates: -1,
            executed_sql: sql.to_string(),
        })
    }
}

pub(crate) fn open_sqlite_conn(path: &str, read_only: bool) -> Result<SqliteConn, String> {
    let flags = if read_only {
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX
    } else {
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NO_MUTEX
    };
    SqliteConn::open_with_flags(path, flags).map_err(|e| format!("SQLite error: {e}"))
}

pub(crate) fn read_sqlite_columns(conn: &SqliteConn, table_name: &str) -> Result<Vec<DbColumnInfo>, String> {
    let sql = format!("PRAGMA table_info({})", quote_ident("sqlite", table_name));
    let mut stmt = conn.prepare(&sql).map_err(|e| e.to_string())?;
    let iter = stmt
        .query_map([], |r| {
            let cid: i32 = r.get(0)?;
            let name: String = r.get(1)?;
            let dtype: String = r.get(2)?;
            let notnull: i32 = r.get(3)?;
            let pk: i32 = r.get(5)?;
            Ok(DbColumnInfo {
                name,
                data_type: if dtype.is_empty() { "ANY".into() } else { dtype },
                nullable: notnull == 0 && pk == 0,
                position: cid + 1,
                comment: if pk > 0 { "PRIMARY KEY".into() } else { String::new() },
            })
        })
        .map_err(|e| e.to_string())?;
    let mut cols = Vec::new();
    for item in iter {
        cols.push(item.map_err(|e| e.to_string())?);
    }
    Ok(cols)
}

pub(crate) fn sqlite_value_to_cell(v: ValueRef<'_>) -> DbCell {
    const MAX_FULL_BLOB_BYTES: usize = 64 * 1024;
    const OVERSIZED_PREVIEW_BYTES: usize = 256;

    match v {
        ValueRef::Null => DbCell {
            kind: 2,
            value: String::new(),
        },
        ValueRef::Integer(i) => DbCell {
            kind: 1,
            value: i.to_string(),
        },
        ValueRef::Real(f) => DbCell {
            kind: 1,
            value: f.to_string(),
        },
        ValueRef::Text(bytes) => DbCell {
            kind: 0,
            value: String::from_utf8_lossy(bytes).into_owned(),
        },
        ValueRef::Blob(bytes) => {
            if bytes.len() <= MAX_FULL_BLOB_BYTES {
                let mut hex = String::with_capacity(2 + bytes.len() * 2);
                hex.push_str("0x");
                for b in bytes {
                    use std::fmt::Write as _;
                    let _ = write!(&mut hex, "{b:02x}");
                }
                DbCell { kind: 3, value: hex }
            } else {
                let mut hex = String::with_capacity(2 + OVERSIZED_PREVIEW_BYTES * 2 + 24);
                hex.push_str("0x");
                for b in bytes.iter().take(OVERSIZED_PREVIEW_BYTES) {
                    use std::fmt::Write as _;
                    let _ = write!(&mut hex, "{b:02x}");
                }
                hex.push_str(&format!("… ({} bytes)", bytes.len()));
                DbCell { kind: 4, value: hex }
            }
        }
    }
}

pub(crate) fn sqlite_param_from_input(
    col_type: &str,
    is_null: bool,
    raw: &str,
) -> Result<rusqlite::types::Value, String> {
    if is_null {
        return Ok(rusqlite::types::Value::Null);
    }
    let upper_type = col_type.to_ascii_uppercase();
    let is_blob_col = upper_type.contains("BLOB") || upper_type.contains("BINARY") || upper_type.contains("BYTEA");
    if raw.contains('…') && (is_blob_col || raw.starts_with("0x") || raw.starts_with("0X")) {
        return Err("Oversized truncated BLOB preview cannot be written back directly".into());
    }
    if let Some(hex_body) = raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X")) {
        if is_blob_col {
            let clean: Vec<u8> = hex_body.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
            if clean.len() % 2 != 0 {
                return Err("Invalid hex length for BLOB value".into());
            }
            let mut decoded = Vec::with_capacity(clean.len() / 2);
            for pair in clean.chunks_exact(2) {
                let hi = (pair[0] as char).to_digit(16).ok_or("Invalid hex digit in BLOB value")?;
                let lo = (pair[1] as char).to_digit(16).ok_or("Invalid hex digit in BLOB value")?;
                decoded.push(((hi << 4) | lo) as u8);
            }
            return Ok(rusqlite::types::Value::Blob(decoded));
        }
    }
    Ok(rusqlite::types::Value::Text(raw.to_string()))
}

pub fn parse_all_reqwest_certs(ca_pem: &str) -> Result<Vec<reqwest::Certificate>, String> {
    let trimmed = ca_pem.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    if let Ok(certs) = reqwest::Certificate::from_pem_bundle(trimmed.as_bytes()) {
        if !certs.is_empty() {
            return Ok(certs);
        }
    }
    let single = reqwest::Certificate::from_pem(trimmed.as_bytes())
        .map_err(|e| format!("Invalid custom CA PEM: {e}"))?;
    Ok(vec![single])
}

pub fn quote_ident(engine: &str, name: &str) -> String {
    match engine {
        "mysql" | "mariadb" | "clickhouse" => format!("`{}`", name.replace('`', "``")),
        "sqlserver" => format!("[{}]", name.replace(']', "]]")),
        _ => format!("\"{}\"", name.replace('"', "\"\"")),
    }
}

pub fn quote_sql_literal(val: &str) -> String {
    format!("'{}'", val.replace('\'', "''"))
}

pub(crate) fn qualify_table(engine: &str, schema: &str, table: &str) -> String {
    if schema.trim().is_empty() || engine == "sqlite" {
        quote_ident(engine, table.trim())
    } else {
        format!(
            "{}.{}",
            quote_ident(engine, schema.trim()),
            quote_ident(engine, table.trim())
        )
    }
}
