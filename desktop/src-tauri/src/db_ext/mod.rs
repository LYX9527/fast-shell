//! Phase 1+2 Database Extensions (`db_ext.rs`):
//! - `sql.fsplugin` Wire v3 Ops `27..=37` (`OpQueryEx`, `OpTxControl`, `OpExportData`, `OpRunSQLFile`,
//!   `OpImportData`, `OpTableStructure`, `OpProcessList`, `OpKillProcess`, `OpAISchemaUniversal`,
//!   `OpAISampleUniversal`, `OpManageIndexOrFK`)
//! - Full pure-Rust parity for built-in SQLite (`rusqlite`) & ClickHouse (`reqwest`), including:
//!   - Paged SQL execution (`max_rows`, `offset`) & stateful SQLite transactions
//!   - Streaming export to CSV, JSON, NDJSON, SQL `INSERT`, and pure-Rust OpenXML `.xlsx` ZIP
//!   - Streaming `.sql` script runner & CSV/JSON data importer
//!   - Visual table structure inspector (`PRAGMA index_list/index_info/foreign_key_list` & `system.*`)
//!   - Index / Foreign Key DDL designer, live `system.processes` monitor & kill, and PII-safe Universal AI Schema/Sample.

mod admin_ai;
mod clickhouse_ext;
mod sqlite_ext;
mod transfer;

use crate::db_host::{open_sqlite_conn, DatabaseHost, SessionBackend};
use crate::sql_wire::{
    DbQueryResult, OP_EXPORT_DATA, OP_IMPORT_DATA, OP_RUN_SQL_FILE,
};
use sqlite_ext::{execute_sqlite_query_on_backend, strip_leading_sql_comments};
use std::collections::HashSet;
use std::sync::Arc;
use std::time::Instant;
use transfer::{
    collect_sqlite_export_rows, import_into_clickhouse, import_into_sqlite, read_sql_script_file,
    resolve_export_query_and_target, split_sql_statements, write_export_file,
};

impl DatabaseHost {
    pub async fn execute_sql_ex(
        &self,
        session_id: u64,
        sql: String,
        max_rows: Option<u32>,
        offset: Option<u32>,
    ) -> Result<DbQueryResult, String> {
        let trimmed = sql.trim();
        if trimmed.is_empty() {
            return Err("SQL statement cannot be empty".into());
        }
        let max_r = max_rows.unwrap_or(1000).clamp(1, 10_000);
        let off = offset.unwrap_or(0).min(10_000_000);

        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                execute_sqlite_query_on_backend(&mut guard, trimmed, max_r as usize, off as usize)
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let upper = strip_leading_sql_comments(trimmed)
                    .trim_end_matches(';')
                    .trim()
                    .to_ascii_uppercase();
                let returns_rows = ["SELECT", "SHOW", "DESCRIBE", "DESC", "EXPLAIN", "WITH"]
                    .iter()
                    .any(|kw| upper.starts_with(kw));
                let entry_clone = Arc::clone(&entry);
                let sql_owned = trimmed.to_string();
                let task = tokio::spawn(async move {
                    let SessionBackend::ClickHouse(ref ch_inner) = entry_clone.backend else {
                        unreachable!()
                    };
                    if returns_rows {
                        let clean = sql_owned.trim_end_matches(';').trim();
                        let q = if upper.contains(" FORMAT ") {
                            clean.to_string()
                        } else {
                            format!("{clean} FORMAT JSONCompact")
                        };
                        let mut res = ch_inner
                            .query_json_compact_paged(&q, &active_db, max_r as usize, off as usize)
                            .await?;
                        res.executed_sql = sql_owned;
                        Ok(res)
                    } else {
                        ch_inner
                            .raw_exec(sql_owned.trim_end_matches(';'), &active_db)
                            .await?;
                        Ok(DbQueryResult {
                            columns: Vec::new(),
                            rows: Vec::new(),
                            more: false,
                            updates: 0,
                            executed_sql: sql_owned,
                        })
                    }
                });
                *ch.active_abort.lock().unwrap_or_else(|e| e.into_inner()) =
                    Some(task.abort_handle());
                let joined = task.await;
                *ch.active_abort.lock().unwrap_or_else(|e| e.into_inner()) = None;
                match joined {
                    Ok(res) => res,
                    Err(e) if e.is_cancelled() => Err("Query cancelled".into()),
                    Err(e) => Err(format!("ClickHouse query error: {e}")),
                }
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process
                        .execute_sql_ex_tracked(
                            lane,
                            trimmed,
                            max_r,
                            off,
                            Some(&p.active_query_req_id),
                        )
                        .await
                };
                if res.is_ok() {
                    let upper_kw = strip_leading_sql_comments(trimmed)
                        .trim_end_matches(';')
                        .trim()
                        .to_ascii_uppercase();
                    if upper_kw == "BEGIN"
                        || upper_kw.starts_with("BEGIN ")
                        || upper_kw.starts_with("START TRANSACTION")
                    {
                        p.in_manual_tx.store(true, std::sync::atomic::Ordering::SeqCst);
                    } else if upper_kw == "COMMIT"
                        || upper_kw.starts_with("COMMIT ")
                        || upper_kw == "ROLLBACK"
                        || upper_kw.starts_with("ROLLBACK ")
                    {
                        p.in_manual_tx
                            .store(false, std::sync::atomic::Ordering::SeqCst);
                    }
                }
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn tx_control(
        &self,
        session_id: u64,
        action: String,
    ) -> Result<serde_json::Value, String> {
        let act = action.trim().to_ascii_lowercase();
        if !matches!(act.as_str(), "begin" | "commit" | "rollback" | "status") {
            return Err(format!("Invalid transaction action: {action}"));
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                match act.as_str() {
                    "begin" => {
                        if guard.read_only {
                            return Err("SQLite connection is locked in read-only mode".into());
                        }
                        if guard.tx_conn.as_ref().is_some_and(|c| !c.is_autocommit()) {
                            return Err("A transaction is already active on this SQLite session".into());
                        }
                        let conn = open_sqlite_conn(&guard.file_path, false)?;
                        conn.execute_batch("BEGIN")
                            .map_err(|e| format!("SQLite BEGIN failed: {e}"))?;
                        guard.tx_conn = Some(conn);
                    }
                    "commit" => {
                        let Some(conn) = guard.tx_conn.take() else {
                            return Err("No active SQLite transaction to commit".into());
                        };
                        if !conn.is_autocommit() {
                            conn.execute_batch("COMMIT")
                                .map_err(|e| format!("SQLite COMMIT failed: {e}"))?;
                        }
                        guard.snapshots.clear();
                    }
                    "rollback" => {
                        if let Some(conn) = guard.tx_conn.take() {
                            if !conn.is_autocommit() {
                                let _ = conn.execute_batch("ROLLBACK");
                            }
                        }
                    }
                    "status" => {
                        if guard.tx_conn.as_ref().is_some_and(|c| c.is_autocommit()) {
                            guard.tx_conn = None;
                        }
                    }
                    _ => unreachable!(),
                }
                let in_tx = guard.tx_conn.as_ref().is_some_and(|c| !c.is_autocommit());
                Ok(serde_json::json!({ "inTransaction": in_tx }))
            }
            SessionBackend::ClickHouse(_) => {
                if act == "status" {
                    Ok(serde_json::json!({ "inTransaction": false }))
                } else {
                    Err("ClickHouse uses atomic MergeTree part inserts rather than interactive multi-statement SQL transactions".into())
                }
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process.tx_control(lane, &act).await
                };
                if let Ok(ref val) = res {
                    let in_tx = val
                        .get("inTransaction")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(act == "begin");
                    p.in_manual_tx
                        .store(in_tx, std::sync::atomic::Ordering::SeqCst);
                }
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn export_data(
        &self,
        session_id: u64,
        dest_path: String,
        format: String,
        table_schema: Option<String>,
        table_name: Option<String>,
        sql: Option<String>,
        max_rows: Option<u64>,
    ) -> Result<serde_json::Value, String> {
        let fmt = format.trim().to_ascii_lowercase();
        if !matches!(fmt.as_str(), "csv" | "json" | "ndjson" | "sql" | "xlsx") {
            return Err(format!("Unsupported export format: {format}"));
        }
        let dest = dest_path.trim();
        if dest.is_empty() {
            return Err("Destination export path is required".into());
        }

        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let mut req = serde_json::json!({
                    "destPath": dest,
                    "format": fmt,
                });
                if let Some(s) = table_schema.filter(|s| !s.trim().is_empty()) {
                    req["tableSchema"] = serde_json::Value::String(s);
                }
                if let Some(t) = table_name.filter(|s| !s.trim().is_empty()) {
                    req["tableName"] = serde_json::Value::String(t);
                }
                if let Some(q) = sql.filter(|s| !s.trim().is_empty()) {
                    req["sql"] = serde_json::Value::String(q);
                }
                if let Some(mr) = max_rows.filter(|&m| m > 0) {
                    req["maxRows"] = serde_json::Value::from(mr);
                }
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process
                        .request_json_op(
                            lane,
                            OP_EXPORT_DATA,
                            Some(&req),
                            Some(&p.active_query_req_id),
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let (query_sql, target_table) = resolve_export_query_and_target(
                    "sqlite",
                    table_schema.as_deref(),
                    table_name.as_deref(),
                    sql.as_deref(),
                )?;
                let (columns, rows) = {
                    let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    collect_sqlite_export_rows(&mut guard, &query_sql, max_rows)?
                };
                let (rows_exported, bytes_written) =
                    write_export_file("sqlite", dest, &fmt, &target_table, &columns, &rows)?;
                Ok(serde_json::json!({
                    "rowsExported": rows_exported,
                    "bytesWritten": bytes_written,
                }))
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let eff_schema = table_schema
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or(&active_db);
                let (query_sql, target_table) = resolve_export_query_and_target(
                    "clickhouse",
                    Some(eff_schema),
                    table_name.as_deref(),
                    sql.as_deref(),
                )?;
                let clean = query_sql.trim_end_matches(';').trim();
                let limit_cap = max_rows.unwrap_or(50_000).clamp(1, 200_000) as usize;
                let ch_sql = if clean.to_ascii_uppercase().contains(" FORMAT ") {
                    clean.to_string()
                } else {
                    format!("{clean} FORMAT JSONCompact")
                };
                let res = ch
                    .query_json_compact_paged(&ch_sql, &active_db, limit_cap, 0)
                    .await?;
                let (rows_exported, bytes_written) = write_export_file(
                    "clickhouse",
                    dest,
                    &fmt,
                    &target_table,
                    &res.columns,
                    &res.rows,
                )?;
                Ok(serde_json::json!({
                    "rowsExported": rows_exported,
                    "bytesWritten": bytes_written,
                }))
            }
        }
    }

    pub async fn run_sql_file(
        &self,
        session_id: u64,
        file_path: String,
        continue_on_error: bool,
    ) -> Result<serde_json::Value, String> {
        let fp = file_path.trim();
        if fp.is_empty() {
            return Err("SQL file path is required".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "filePath": fp,
                    "continueOnError": continue_on_error,
                });
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process
                        .request_json_op(
                            lane,
                            OP_RUN_SQL_FILE,
                            Some(&req),
                            Some(&p.active_query_req_id),
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let content = read_sql_script_file(fp)?;
                let stmts = split_sql_statements(&content);
                let started = Instant::now();
                let mut total = 0u64;
                let mut succeeded = 0u64;
                let mut failed = 0u64;
                let mut errors: Vec<String> = Vec::new();
                {
                    let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.read_only {
                        return Err("SQLite connection is locked in read-only mode".into());
                    }
                    let temp_conn = if guard.tx_conn.is_none() {
                        Some(open_sqlite_conn(&guard.file_path, false)?)
                    } else {
                        None
                    };
                    let conn = guard
                        .tx_conn
                        .as_ref()
                        .or(temp_conn.as_ref())
                        .expect("sqlite conn");
                    for (idx, stmt) in stmts.iter().enumerate() {
                        total += 1;
                        match conn.execute_batch(stmt) {
                            Ok(()) => succeeded += 1,
                            Err(e) => {
                                failed += 1;
                                if errors.len() < 50 {
                                    errors.push(format!("Statement #{}: {e}", idx + 1));
                                }
                                if !continue_on_error {
                                    break;
                                }
                            }
                        }
                    }
                    guard.snapshots.clear();
                }
                Ok(serde_json::json!({
                    "totalStatements": total,
                    "succeeded": succeeded,
                    "failed": failed,
                    "durationMs": started.elapsed().as_millis() as u64,
                    "errors": errors,
                }))
            }
            SessionBackend::ClickHouse(ch) => {
                let content = read_sql_script_file(fp)?;
                let stmts = split_sql_statements(&content);
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let started = Instant::now();
                let mut total = 0u64;
                let mut succeeded = 0u64;
                let mut failed = 0u64;
                let mut errors: Vec<String> = Vec::new();
                for (idx, stmt) in stmts.iter().enumerate() {
                    total += 1;
                    match ch.raw_exec(stmt.trim_end_matches(';'), &active_db).await {
                        Ok(()) => succeeded += 1,
                        Err(e) => {
                            failed += 1;
                            if errors.len() < 50 {
                                errors.push(format!("Statement #{}: {e}", idx + 1));
                            }
                            if !continue_on_error {
                                break;
                            }
                        }
                    }
                }
                Ok(serde_json::json!({
                    "totalStatements": total,
                    "succeeded": succeeded,
                    "failed": failed,
                    "durationMs": started.elapsed().as_millis() as u64,
                    "errors": errors,
                }))
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn import_data(
        &self,
        session_id: u64,
        file_path: String,
        format: String,
        schema: Option<String>,
        table: String,
        has_header: bool,
        null_tokens: Option<Vec<String>>,
    ) -> Result<serde_json::Value, String> {
        let fp = file_path.trim();
        let tbl = table.trim();
        let fmt = format.trim().to_ascii_lowercase();
        if fp.is_empty() || tbl.is_empty() {
            return Err("Import file path and target table name are required".into());
        }
        if !matches!(fmt.as_str(), "csv" | "json") {
            return Err(format!("Unsupported import format: {format}"));
        }

        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "filePath": fp,
                    "format": fmt,
                    "schema": schema.unwrap_or_default(),
                    "table": tbl,
                    "hasHeader": has_header,
                    "nullTokens": null_tokens.unwrap_or_default(),
                });
                let res = {
                    let lane = *p.query_lane.lock().await;
                    p.process
                        .request_json_op(
                            lane,
                            OP_IMPORT_DATA,
                            Some(&req),
                            Some(&p.active_query_req_id),
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let raw_text = read_sql_script_file(fp)?;
                let null_set: HashSet<String> =
                    null_tokens.unwrap_or_default().into_iter().collect();
                let rows_imported = {
                    let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.read_only {
                        return Err("SQLite connection is locked in read-only mode".into());
                    }
                    import_into_sqlite(&mut guard, tbl, &fmt, &raw_text, has_header, &null_set)?
                };
                Ok(serde_json::json!({ "rowsImported": rows_imported }))
            }
            SessionBackend::ClickHouse(ch) => {
                let raw_text = read_sql_script_file(fp)?;
                let null_set: HashSet<String> =
                    null_tokens.unwrap_or_default().into_iter().collect();
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let target_db = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&active_db);
                let rows_imported = import_into_clickhouse(
                    ch,
                    target_db,
                    tbl,
                    &fmt,
                    &raw_text,
                    has_header,
                    &null_set,
                )
                .await?;
                Ok(serde_json::json!({ "rowsImported": rows_imported }))
            }
        }
    }
}
