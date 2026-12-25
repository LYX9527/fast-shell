//! Wire v4 Ops 38..=42 (`FetchFullLob`, `ListExtendedObjects`, `ExplainQuery`, `DumpDatabase`, `DiffSchemas`).

use super::sqlite_ext::diff_sqlite_files;
use crate::db_host::{
    open_sqlite_conn, quote_ident, quote_sql_literal, read_sqlite_columns, sqlite_value_to_cell,
    DatabaseHost, SessionBackend,
};
use crate::sql_wire::{
    parse_first_pem_cert_der, SqlConnectParams, OP_DIFF_SCHEMAS, OP_DUMP_DATABASE,
    OP_EXPLAIN_QUERY, OP_FETCH_FULL_LOB, OP_LIST_EXTENDED_OBJECTS, TLS_AUTOMATIC,
    TLS_LOOPBACK_PLAIN, TLS_MYSQL_ENCRYPT_ONLY, TLS_VERIFY,
};
use crate::terminal_ssh::{Socks5ProxyLease, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::Path;
use std::sync::Arc;

// ============================================================================
// Wire v4 Ops 38..=42 (`FetchFullLob`, `ListExtendedObjects`, `ExplainQuery`,
// `DumpDatabase`, `DiffSchemas`) + Built-in SQLite & ClickHouse Fallbacks
// ============================================================================

fn detect_lob_mime_and_encoding(bytes: &[u8]) -> (&'static str, &'static str, String) {
    if bytes.starts_with(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]) {
        return (
            "image/png",
            "base64",
            base64::engine::general_purpose::STANDARD.encode(bytes),
        );
    }
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return (
            "image/jpeg",
            "base64",
            base64::engine::general_purpose::STANDARD.encode(bytes),
        );
    }
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        return (
            "image/gif",
            "base64",
            base64::engine::general_purpose::STANDARD.encode(bytes),
        );
    }
    if bytes.starts_with(b"%PDF-") {
        return (
            "application/pdf",
            "base64",
            base64::engine::general_purpose::STANDARD.encode(bytes),
        );
    }
    if let Ok(txt) = std::str::from_utf8(bytes) {
        if !txt.contains('\0') {
            let trimmed = txt.trim();
            let mime = if (trimmed.starts_with('{') && trimmed.ends_with('}'))
                || (trimmed.starts_with('[') && trimmed.ends_with(']'))
            {
                if serde_json::from_str::<serde_json::Value>(trimmed).is_ok() {
                    "application/json"
                } else {
                    "text/plain"
                }
            } else if trimmed.starts_with("<?xml") || (trimmed.starts_with('<') && trimmed.ends_with('>')) {
                "application/xml"
            } else {
                "text/plain"
            };
            return (mime, "utf8", txt.to_string());
        }
    }
    (
        "application/octet-stream",
        "base64",
        base64::engine::general_purpose::STANDARD.encode(bytes),
    )
}

impl DatabaseHost {
    #[allow(clippy::too_many_arguments)]
    pub async fn fetch_full_lob(
        &self,
        session_id: u64,
        database: Option<String>,
        schema: Option<String>,
        table: String,
        column: String,
        pk_columns: Vec<String>,
        pk_values: Vec<serde_json::Value>,
    ) -> Result<serde_json::Value, String> {
        if table.trim().is_empty() || column.trim().is_empty() {
            return Err("Table and column names are required".into());
        }
        if pk_columns.is_empty() || pk_columns.len() != pk_values.len() {
            return Err("Primary key columns and values must be non-empty and match in length".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "database": database.unwrap_or_default(),
                    "schema": schema.unwrap_or_default(),
                    "table": table.trim(),
                    "column": column.trim(),
                    "pkColumns": pk_columns,
                    "pkValues": pk_values,
                });
                let res = {
                    let lane = if p.in_manual_tx.load(std::sync::atomic::Ordering::SeqCst) {
                        *p.query_lane.lock().await
                    } else {
                        *p.browse_lane.lock().await
                    };
                    p.process
                        .request_json_op(lane, OP_FETCH_FULL_LOB, Some(&req), None)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let temp = if guard.tx_conn.is_none() {
                    Some(open_sqlite_conn(&guard.file_path, true)?)
                } else {
                    None
                };
                let conn = guard.tx_conn.as_ref().or(temp.as_ref()).expect("sqlite conn");
                let mut conds = Vec::with_capacity(pk_columns.len());
                let mut bind_vals: Vec<rusqlite::types::Value> = Vec::with_capacity(pk_values.len());
                for (pkc, pkv) in pk_columns.iter().zip(pk_values.iter()) {
                    let qk = quote_ident("sqlite", pkc.trim());
                    match pkv {
                        serde_json::Value::Null => conds.push(format!("{qk} IS NULL")),
                        serde_json::Value::Number(n) => {
                            conds.push(format!("{qk} = ?"));
                            if let Some(i) = n.as_i64() {
                                bind_vals.push(rusqlite::types::Value::Integer(i));
                            } else if let Some(f) = n.as_f64() {
                                bind_vals.push(rusqlite::types::Value::Real(f));
                            } else {
                                bind_vals.push(rusqlite::types::Value::Text(n.to_string()));
                            }
                        }
                        serde_json::Value::Bool(b) => {
                            conds.push(format!("{qk} = ?"));
                            bind_vals.push(rusqlite::types::Value::Integer(i64::from(*b)));
                        }
                        serde_json::Value::String(s) => {
                            conds.push(format!("{qk} = ?"));
                            bind_vals.push(rusqlite::types::Value::Text(s.clone()));
                        }
                        other => {
                            conds.push(format!("{qk} = ?"));
                            bind_vals.push(rusqlite::types::Value::Text(other.to_string()));
                        }
                    }
                }
                let sql = format!(
                    "SELECT {} FROM {} WHERE {} LIMIT 1",
                    quote_ident("sqlite", column.trim()),
                    quote_ident("sqlite", table.trim()),
                    conds.join(" AND ")
                );
                let mut stmt = conn.prepare(&sql).map_err(|e| e.to_string())?;
                let mut rows = stmt
                    .query(rusqlite::params_from_iter(bind_vals.iter()))
                    .map_err(|e| e.to_string())?;
                let Some(row) = rows.next().map_err(|e| e.to_string())? else {
                    return Err("Target row not found for LOB inspection".into());
                };
                match row.get_ref(0).map_err(|e| e.to_string())? {
                    rusqlite::types::ValueRef::Null => Ok(serde_json::json!({
                        "isNull": true,
                        "byteLength": 0,
                        "mime": "text/plain",
                        "encoding": "utf8",
                        "data": "",
                    })),
                    rusqlite::types::ValueRef::Text(b) | rusqlite::types::ValueRef::Blob(b) => {
                        let (mime, enc, data) = detect_lob_mime_and_encoding(b);
                        Ok(serde_json::json!({
                            "isNull": false,
                            "byteLength": b.len(),
                            "mime": mime,
                            "encoding": enc,
                            "data": data,
                        }))
                    }
                    rusqlite::types::ValueRef::Integer(i) => {
                        let s = i.to_string();
                        Ok(serde_json::json!({
                            "isNull": false,
                            "byteLength": s.len(),
                            "mime": "text/plain",
                            "encoding": "utf8",
                            "data": s,
                        }))
                    }
                    rusqlite::types::ValueRef::Real(f) => {
                        let s = f.to_string();
                        Ok(serde_json::json!({
                            "isNull": false,
                            "byteLength": s.len(),
                            "mime": "text/plain",
                            "encoding": "utf8",
                            "data": s,
                        }))
                    }
                }
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let db_eff = schema
                    .as_deref()
                    .or(database.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&active_db);
                let mut conds = Vec::with_capacity(pk_columns.len());
                for (pkc, pkv) in pk_columns.iter().zip(pk_values.iter()) {
                    let qk = quote_ident("clickhouse", pkc.trim());
                    match pkv {
                        serde_json::Value::Null => conds.push(format!("isNull({qk})")),
                        serde_json::Value::Number(n) => conds.push(format!("{qk} = {n}")),
                        serde_json::Value::Bool(b) => conds.push(format!("{qk} = {b}")),
                        serde_json::Value::String(s) => {
                            conds.push(format!("toString({qk}) = {}", quote_sql_literal(s)))
                        }
                        other => conds.push(format!(
                            "toString({qk}) = {}",
                            quote_sql_literal(&other.to_string())
                        )),
                    }
                }
                let qcol = quote_ident("clickhouse", column.trim());
                let sql = format!(
                    "SELECT isNull({qcol}), base64Encode(toString({qcol})) FROM {}.{} WHERE {} LIMIT 1 FORMAT JSONCompact",
                    quote_ident("clickhouse", db_eff),
                    quote_ident("clickhouse", table.trim()),
                    conds.join(" AND ")
                );
                let res = ch.query_json_compact(&sql, db_eff).await?;
                let Some(row) = res.rows.first() else {
                    return Err("Target row not found for ClickHouse LOB inspection".into());
                };
                if row.first().is_some_and(|c| c.value == "1" || c.value == "true") {
                    return Ok(serde_json::json!({
                        "isNull": true,
                        "byteLength": 0,
                        "mime": "text/plain",
                        "encoding": "utf8",
                        "data": "",
                    }));
                }
                let raw_b64 = row.get(1).map(|c| c.value.as_str()).unwrap_or("");
                let raw_bytes = base64::engine::general_purpose::STANDARD
                    .decode(raw_b64)
                    .unwrap_or_default();
                let (mime, enc, data) = detect_lob_mime_and_encoding(&raw_bytes);
                Ok(serde_json::json!({
                    "isNull": false,
                    "byteLength": raw_bytes.len(),
                    "mime": mime,
                    "encoding": enc,
                    "data": data,
                }))
            }
        }
    }

    pub async fn list_extended_objects(
        &self,
        session_id: u64,
        database: Option<String>,
        schema: Option<String>,
        kind: Option<String>,
        refresh_mat_view: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let entry = self.get_session(session_id).await?;
        let kind_str = kind.unwrap_or_else(|| "all".into());
        let refresh_str = refresh_mat_view.unwrap_or_default();
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "database": database.unwrap_or_default(),
                    "schema": schema.unwrap_or_default(),
                    "kind": kind_str,
                    "refreshMatView": refresh_str,
                });
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .request_json_op(lane, OP_LIST_EXTENDED_OBJECTS, Some(&req), None)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let want_triggers = matches!(
                    kind_str.trim().to_ascii_lowercase().as_str(),
                    "" | "all" | "trigger" | "triggers"
                );
                let mut objects = Vec::new();
                if want_triggers {
                    let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    let conn = open_sqlite_conn(&guard.file_path, true)?;
                    let mut stmt = conn
                        .prepare(
                            "SELECT name, tbl_name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'trigger' ORDER BY name",
                        )
                        .map_err(|e| e.to_string())?;
                    let rows = stmt
                        .query_map([], |r| {
                            Ok((
                                r.get::<_, String>(0)?,
                                r.get::<_, String>(1)?,
                                r.get::<_, String>(2)?,
                            ))
                        })
                        .map_err(|e| e.to_string())?;
                    for item in rows {
                        let (name, tbl, def) = item.map_err(|e| e.to_string())?;
                        objects.push(serde_json::json!({
                            "name": name,
                            "schema": "main",
                            "kind": "trigger",
                            "detail": format!("ON {tbl}"),
                            "definition": def,
                        }));
                    }
                }
                Ok(serde_json::json!({ "objects": objects }))
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let db_eff = schema
                    .as_deref()
                    .or(database.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&active_db);
                let mut refreshed = String::new();
                if !refresh_str.trim().is_empty() {
                    let mv = refresh_str.trim();
                    let _ = ch
                        .raw_exec(
                            &format!(
                                "SYSTEM REFRESH VIEW {}.{}",
                                quote_ident("clickhouse", db_eff),
                                quote_ident("clickhouse", mv)
                            ),
                            db_eff,
                        )
                        .await;
                    refreshed = mv.to_string();
                }
                let kl = kind_str.trim().to_ascii_lowercase();
                let mut objects = Vec::new();
                if matches!(kl.as_str(), "" | "all" | "matview" | "matviews" | "materialized_views") {
                    let sql = format!(
                        "SELECT name, engine, create_table_query FROM system.tables WHERE database = {} AND engine LIKE '%MaterializedView%' ORDER BY name FORMAT JSONCompact",
                        quote_sql_literal(db_eff)
                    );
                    if let Ok(res) = ch.query_json_compact(&sql, db_eff).await {
                        for r in res.rows {
                            if r.len() >= 3 {
                                objects.push(serde_json::json!({
                                    "name": r[0].value,
                                    "schema": db_eff,
                                    "kind": "matview",
                                    "detail": r[1].value,
                                    "definition": r[2].value,
                                }));
                            }
                        }
                    }
                }
                if matches!(kl.as_str(), "" | "all" | "function" | "functions") {
                    let sql = "SELECT name, create_query FROM system.functions WHERE origin = 'SQLUserDefined' ORDER BY name FORMAT JSONCompact";
                    if let Ok(res) = ch.query_json_compact(sql, db_eff).await {
                        for r in res.rows {
                            if r.len() >= 2 {
                                objects.push(serde_json::json!({
                                    "name": r[0].value,
                                    "schema": db_eff,
                                    "kind": "function",
                                    "detail": "SQL UDF",
                                    "definition": r[1].value,
                                }));
                            }
                        }
                    }
                }
                Ok(serde_json::json!({
                    "objects": objects,
                    "refreshed": refreshed,
                }))
            }
        }
    }

    pub async fn explain_query(
        &self,
        session_id: u64,
        database: Option<String>,
        sql: String,
    ) -> Result<serde_json::Value, String> {
        let sql_trim = sql.trim();
        if sql_trim.is_empty() {
            return Err("SQL statement is required for EXPLAIN".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "database": database.unwrap_or_default(),
                    "sql": sql_trim,
                });
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process
                        .request_json_op(
                            lane,
                            OP_EXPLAIN_QUERY,
                            Some(&req),
                            Some(&p.active_query_req_id),
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let clean = sql_trim.trim_end_matches(';');
                let mut stmt = conn
                    .prepare(&format!("EXPLAIN QUERY PLAN {clean}"))
                    .map_err(|e| format!("SQLite EXPLAIN QUERY PLAN failed: {e}"))?;
                let rows = stmt
                    .query_map([], |r| {
                        Ok((
                            r.get::<_, i64>(0)?,
                            r.get::<_, i64>(1)?,
                            r.get::<_, String>(3)?,
                        ))
                    })
                    .map_err(|e| e.to_string())?;
                let mut raw_lines = Vec::new();
                let mut flat: Vec<(i64, i64, String)> = Vec::new();
                let mut has_full_scan = false;
                let mut warnings = Vec::new();
                for item in rows {
                    let (id, parent, detail) = item.map_err(|e| e.to_string())?;
                    raw_lines.push(format!("[{id}<-{parent}] {detail}"));
                    flat.push((id, parent, detail));
                }
                fn build_sqlite_plan_tree(
                    parent_id: i64,
                    flat: &[(i64, i64, String)],
                    has_full_scan: &mut bool,
                    warnings: &mut Vec<String>,
                ) -> Vec<serde_json::Value> {
                    let mut out = Vec::new();
                    for (id, _p, detail) in flat.iter().filter(|(_, p, _)| *p == parent_id) {
                        let upper = detail.to_ascii_uppercase();
                        let is_full = upper.starts_with("SCAN ") && !upper.contains("USING INDEX") && !upper.contains("COVERING INDEX");
                        if is_full {
                            *has_full_scan = true;
                        }
                        let obj_name = detail
                            .split_whitespace()
                            .nth(1)
                            .unwrap_or("")
                            .to_string();
                        let suggestion = if is_full && !obj_name.is_empty() {
                            let s = format!("Full table scan on '{obj_name}'; consider adding an index on filtered/joined columns.");
                            if !warnings.contains(&s) {
                                warnings.push(s.clone());
                            }
                            s
                        } else {
                            String::new()
                        };
                        let scan_type = if is_full {
                            "FULL TABLE SCAN"
                        } else if upper.contains("COVERING INDEX") {
                            "COVERING INDEX"
                        } else if upper.contains("SEARCH") {
                            "INDEX SEARCH"
                        } else {
                            "STEP"
                        };
                        let children = build_sqlite_plan_tree(*id, flat, has_full_scan, warnings);
                        out.push(serde_json::json!({
                            "id": id.to_string(),
                            "operation": detail,
                            "objectName": obj_name,
                            "scanType": scan_type,
                            "rows": 0,
                            "cost": 0.0,
                            "filtered": 100.0,
                            "isHotspot": is_full,
                            "extra": "",
                            "suggestion": suggestion,
                            "children": children,
                        }));
                    }
                    out
                }
                let nodes = build_sqlite_plan_tree(0, &flat, &mut has_full_scan, &mut warnings);
                Ok(serde_json::json!({
                    "dialect": "sqlite",
                    "rawText": raw_lines.join("\n"),
                    "totalCost": 0.0,
                    "hasFullTableScan": has_full_scan,
                    "warnings": warnings,
                    "nodes": nodes,
                }))
            }
            SessionBackend::ClickHouse(ch) => {
                let clean = sql_trim.trim_end_matches(';');
                let raw_plan = ch
                    .raw_query(&format!("EXPLAIN indexes = 1 {clean} FORMAT TabSeparatedRaw"))
                    .await?;
                let mut nodes = Vec::new();
                for (idx, line) in raw_plan.lines().enumerate() {
                    let trimmed = line.trim();
                    if trimmed.is_empty() {
                        continue;
                    }
                    nodes.push(serde_json::json!({
                        "id": format!("ch-{idx}"),
                        "operation": trimmed,
                        "objectName": "",
                        "scanType": if trimmed.contains("ReadFromMergeTree") { "MergeTree" } else { "Step" },
                        "rows": 0,
                        "cost": 0.0,
                        "filtered": 100.0,
                        "isHotspot": false,
                        "extra": "",
                        "suggestion": "",
                        "children": [],
                    }));
                }
                Ok(serde_json::json!({
                    "dialect": "clickhouse",
                    "rawText": raw_plan,
                    "totalCost": 0.0,
                    "hasFullTableScan": false,
                    "warnings": [],
                    "nodes": nodes,
                }))
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn dump_database(
        &self,
        session_id: u64,
        database: Option<String>,
        schema: Option<String>,
        tables: Option<Vec<String>>,
        include_drop: bool,
        include_data: bool,
        output_path: String,
    ) -> Result<serde_json::Value, String> {
        let out_path = output_path.trim();
        if out_path.is_empty() {
            return Err("Dump output file path is required".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "database": database.unwrap_or_default(),
                    "schema": schema.unwrap_or_default(),
                    "tables": tables.unwrap_or_default(),
                    "includeDrop": include_drop,
                    "includeData": include_data,
                    "outputPath": out_path,
                });
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process
                        .request_json_op(
                            lane,
                            OP_DUMP_DATABASE,
                            Some(&req),
                            Some(&p.active_query_req_id),
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let file_path = sq
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .file_path
                    .clone();
                let conn = open_sqlite_conn(&file_path, true)?;
                if let Some(parent) = Path::new(out_path).parent() {
                    if !parent.as_os_str().is_empty() {
                        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                    }
                }
                let f = File::create(out_path).map_err(|e| e.to_string())?;
                let mut bw = BufWriter::with_capacity(128 * 1024, f);
                writeln!(bw, "-- FastShell Native SQL Dump (SQLite)\nPRAGMA foreign_keys = OFF;\nBEGIN TRANSACTION;\n")
                    .map_err(|e| e.to_string())?;

                let wanted: Option<HashSet<String>> = tables
                    .filter(|t| !t.is_empty())
                    .map(|t| t.into_iter().collect());
                let mut stmt = conn
                    .prepare("SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
                    .map_err(|e| e.to_string())?;
                let tbl_rows: Vec<(String, String)> = stmt
                    .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                    .map_err(|e| e.to_string())?
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|e| e.to_string())?;

                let mut tables_dumped = 0usize;
                let mut rows_dumped = 0i64;
                for (tname, create_sql) in tbl_rows {
                    if let Some(ref w) = wanted {
                        if !w.contains(&tname) {
                            continue;
                        }
                    }
                    tables_dumped += 1;
                    let qt = quote_ident("sqlite", &tname);
                    if include_drop {
                        writeln!(bw, "DROP TABLE IF EXISTS {qt};").map_err(|e| e.to_string())?;
                    }
                    if !create_sql.trim().is_empty() {
                        writeln!(bw, "{};\n", create_sql.trim_end_matches(';'))
                            .map_err(|e| e.to_string())?;
                    }
                    if include_data {
                        let cols = read_sqlite_columns(&conn, &tname)?;
                        if !cols.is_empty() {
                            let qcols: Vec<String> =
                                cols.iter().map(|c| quote_ident("sqlite", &c.name)).collect();
                            let mut dstmt = conn
                                .prepare(&format!("SELECT {} FROM {qt}", qcols.join(", ")))
                                .map_err(|e| e.to_string())?;
                            let mut drows = dstmt.query([]).map_err(|e| e.to_string())?;
                            while let Some(r) = drows.next().map_err(|e| e.to_string())? {
                                let mut vals = Vec::with_capacity(cols.len());
                                for i in 0..cols.len() {
                                    let cell = sqlite_value_to_cell(
                                        r.get_ref(i).map_err(|e| e.to_string())?,
                                    );
                                    let lit = match cell.kind {
                                        2 => "NULL".to_string(),
                                        1 => cell.value,
                                        3 => format!("X'{}'", cell.value.trim_start_matches("0x")),
                                        _ => quote_sql_literal(&cell.value),
                                    };
                                    vals.push(lit);
                                }
                                writeln!(
                                    bw,
                                    "INSERT INTO {qt} ({}) VALUES ({});",
                                    qcols.join(", "),
                                    vals.join(", ")
                                )
                                .map_err(|e| e.to_string())?;
                                rows_dumped += 1;
                            }
                            writeln!(bw).map_err(|e| e.to_string())?;
                        }
                    }
                }
                writeln!(bw, "COMMIT;").map_err(|e| e.to_string())?;
                bw.flush().map_err(|e| e.to_string())?;
                let bytes_written = fs::metadata(out_path).map(|m| m.len() as i64).unwrap_or(0);
                Ok(serde_json::json!({
                    "tablesDumped": tables_dumped,
                    "rowsDumped": rows_dumped,
                    "bytesWritten": bytes_written,
                    "outputPath": out_path,
                }))
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let db_eff = schema
                    .as_deref()
                    .or(database.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&active_db);
                if let Some(parent) = Path::new(out_path).parent() {
                    if !parent.as_os_str().is_empty() {
                        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                    }
                }
                let f = File::create(out_path).map_err(|e| e.to_string())?;
                let mut bw = BufWriter::with_capacity(128 * 1024, f);
                writeln!(bw, "-- FastShell Native SQL Dump (ClickHouse: {db_eff})\n")
                    .map_err(|e| e.to_string())?;
                let tsql = format!(
                    "SELECT name, create_table_query FROM system.tables WHERE database = {} AND engine NOT LIKE '%View%' ORDER BY name FORMAT JSONCompact",
                    quote_sql_literal(db_eff)
                );
                let tres = ch.query_json_compact(&tsql, db_eff).await?;
                let wanted: Option<HashSet<String>> = tables
                    .filter(|t| !t.is_empty())
                    .map(|t| t.into_iter().collect());
                let mut tables_dumped = 0usize;
                let mut rows_dumped = 0i64;
                for r in tres.rows {
                    if r.len() < 2 {
                        continue;
                    }
                    let tname = &r[0].value;
                    if let Some(ref w) = wanted {
                        if !w.contains(tname) {
                            continue;
                        }
                    }
                    tables_dumped += 1;
                    let qt = format!("{}.{}", quote_ident("clickhouse", db_eff), quote_ident("clickhouse", tname));
                    if include_drop {
                        writeln!(bw, "DROP TABLE IF EXISTS {qt};").map_err(|e| e.to_string())?;
                    }
                    writeln!(bw, "{};\n", r[1].value.trim_end_matches(';'))
                        .map_err(|e| e.to_string())?;
                    if include_data {
                        let dsql = format!("SELECT * FROM {qt} LIMIT 50000 FORMAT JSONCompact");
                        if let Ok(dres) = ch.query_json_compact(&dsql, db_eff).await {
                            if !dres.columns.is_empty() {
                                let qcols: Vec<String> = dres
                                    .columns
                                    .iter()
                                    .map(|c| quote_ident("clickhouse", c))
                                    .collect();
                                for drow in dres.rows {
                                    let vals: Vec<String> = drow
                                        .iter()
                                        .map(|c| match c.kind {
                                            2 => "NULL".to_string(),
                                            1 => c.value.clone(),
                                            _ => quote_sql_literal(&c.value),
                                        })
                                        .collect();
                                    writeln!(
                                        bw,
                                        "INSERT INTO {qt} ({}) VALUES ({});",
                                        qcols.join(", "),
                                        vals.join(", ")
                                    )
                                    .map_err(|e| e.to_string())?;
                                    rows_dumped += 1;
                                }
                                writeln!(bw).map_err(|e| e.to_string())?;
                            }
                        }
                    }
                }
                bw.flush().map_err(|e| e.to_string())?;
                let bytes_written = fs::metadata(out_path).map(|m| m.len() as i64).unwrap_or(0);
                Ok(serde_json::json!({
                    "tablesDumped": tables_dumped,
                    "rowsDumped": rows_dumped,
                    "bytesWritten": bytes_written,
                    "outputPath": out_path,
                }))
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn diff_schemas(
        &self,
        session_id: Option<u64>,
        source_profile: Option<&ConnectionProfile>,
        source_database: Option<String>,
        source_schema: Option<String>,
        target_profile: Option<&ConnectionProfile>,
        mut target_conn_json: Option<serde_json::Value>,
        target_database: Option<String>,
        target_schema: Option<String>,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<serde_json::Value, String> {
        let mut socks_leases: Vec<Socks5ProxyLease> = Vec::new();

        // Build `targetConn` automatically from `target_profile` when selected, provisioning SOCKS5 if tunneled!
        if target_conn_json.is_none() {
            if let Some(tp) = target_profile {
                let t_pw = SecretVault::get(&format!("profile:{}:password", tp.id))
                    .ok()
                    .flatten()
                    .unwrap_or_default();
                let mut t_socks = String::new();
                if !tp.ssh_tunnel_profile_id.trim().is_empty() {
                    let lease = term_mgr
                        .acquire_ssh_socks5_lease(&tp.ssh_tunnel_profile_id)
                        .await?;
                    t_socks = lease.proxy_addr.clone();
                    socks_leases.push(lease);
                }
                let tls_num: u8 = match tp.tls_mode.as_str() {
                    "verify" => TLS_VERIFY,
                    "plain" => TLS_LOOPBACK_PLAIN,
                    "encryptOnly" => TLS_MYSQL_ENCRYPT_ONLY,
                    _ => TLS_AUTOMATIC,
                };
                let def_p = match tp.engine.as_str() {
                    "postgres" => 5432,
                    "sqlserver" => 1433,
                    "oracle" => 1521,
                    "dm" => 5236,
                    "kingbase" => 54321,
                    _ => 3306,
                };
                target_conn_json = Some(serde_json::json!({
                    "dialect": tp.engine,
                    "host": if tp.host.trim().is_empty() { "127.0.0.1" } else { tp.host.trim() },
                    "port": if tp.port == 0 { def_p } else { tp.port },
                    "user": tp.user.trim(),
                    "password": t_pw,
                    "database": target_database.clone().filter(|s| !s.trim().is_empty()).unwrap_or_else(|| tp.database.clone()),
                    "tlsMode": tls_num,
                    "caPem": tp.ca_pem,
                    "tlsServerName": if tls_num == TLS_VERIFY { tp.host.trim() } else { "" },
                    "socks5Proxy": t_socks,
                }));
            }
        } else if let Some(ref mut tc) = target_conn_json {
            // If caller supplied sshTunnelProfileId inside targetConn JSON, provision SOCKS5 proxy automatically
            if let Some(tid) = tc
                .get("sshTunnelProfileId")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let lease = term_mgr.acquire_ssh_socks5_lease(tid).await?;
                if let Some(obj) = tc.as_object_mut() {
                    obj.insert(
                        "socks5Proxy".into(),
                        serde_json::Value::String(lease.proxy_addr.clone()),
                    );
                }
                socks_leases.push(lease);
            }
        }

        let req = serde_json::json!({
            "sourceDatabase": source_database.clone().unwrap_or_default(),
            "sourceSchema": source_schema.clone().unwrap_or_default(),
            "targetConn": target_conn_json,
            "targetDatabase": target_database.clone().unwrap_or_default(),
            "targetSchema": target_schema.clone().unwrap_or_default(),
        });

        // Case 1: Active `session_id` provided
        if let Some(sid) = session_id {
            let entry = self.get_session(sid).await?;
            match &entry.backend {
                SessionBackend::Plugin(p) => {
                    let res = {
                        let lane = *p.browse_lane.lock().await;
                        p.process
                            .request_json_op(lane, OP_DIFF_SCHEMAS, Some(&req), None)
                            .await
                    };
                    drop(socks_leases);
                    return self.inspect_session_result(sid, res).await;
                }
                SessionBackend::Sqlite(sq) => {
                    let src_fp = sq.lock().unwrap_or_else(|e| e.into_inner()).file_path.clone();
                    let tgt_fp = target_profile
                        .map(|tp| tp.file_path.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| src_fp.clone());
                    return diff_sqlite_files(&src_fp, &tgt_fp);
                }
                SessionBackend::ClickHouse(_) => {
                    return Err("Schema Diff is supported for relational SQL engines and SQLite".into());
                }
            }
        }

        // Case 2: Source specified by `source_profile` without an open session (provision SOCKS5 if tunneled!)
        let sp = source_profile
            .ok_or_else(|| "Either sessionId or sourceProfileId is required for schema diff".to_string())?;
        let engine = sp.engine.trim().to_ascii_lowercase();
        if engine == "sqlite" {
            let src_fp = sp.file_path.trim();
            let tgt_fp = target_profile
                .map(|tp| tp.file_path.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or(src_fp);
            return diff_sqlite_files(src_fp, tgt_fp);
        }

        let s_pw = SecretVault::get(&format!("profile:{}:password", sp.id))
            .ok()
            .flatten()
            .unwrap_or_default();
        let mut s_socks = String::new();
        if !sp.ssh_tunnel_profile_id.trim().is_empty() {
            let lease = term_mgr
                .acquire_ssh_socks5_lease(&sp.ssh_tunnel_profile_id)
                .await?;
            s_socks = lease.proxy_addr.clone();
            socks_leases.push(lease);
        }
        let custom_ca_der = parse_first_pem_cert_der(&sp.ca_pem)?;
        let tls_mode = if custom_ca_der.is_some() || sp.tls_mode == "verify" {
            TLS_VERIFY
        } else if sp.tls_mode == "plain" {
            TLS_LOOPBACK_PLAIN
        } else if sp.tls_mode == "encryptOnly" {
            TLS_MYSQL_ENCRYPT_ONLY
        } else {
            TLS_AUTOMATIC
        };
        let def_p = match engine.as_str() {
            "postgres" => 5432,
            "sqlserver" => 1433,
            "oracle" => 1521,
            "dm" => 5236,
            "kingbase" => 54321,
            _ => 3306,
        };
        let host = if sp.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            sp.host.trim().to_string()
        };
        let params = SqlConnectParams {
            host: host.clone(),
            port: if sp.port == 0 { def_p } else { sp.port },
            database: source_database
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| sp.database.clone()),
            user: sp.user.trim().to_string(),
            password: s_pw,
            tls_mode,
            custom_ca_der,
            tls_server_name: if tls_mode == TLS_VERIFY { host } else { String::new() },
            socks5_proxy: s_socks,
        };
        let proc = self.broker_pool().get_or_spawn(&engine).await?;
        let temp_lane = proc.allocate_lane();
        proc.connect_lane(temp_lane, &params).await?;
        let res = proc
            .request_json_op(temp_lane, OP_DIFF_SCHEMAS, Some(&req), None)
            .await;
        proc.send_close_lane(temp_lane).await;
        drop(socks_leases);
        res
    }
}

