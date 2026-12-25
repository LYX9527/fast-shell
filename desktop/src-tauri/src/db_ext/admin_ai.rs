//! Table Structure, Index / FK Management, Live Process Monitor & PII-Filtered Universal AI Schema/Sample.

use super::sqlite_ext::{
    build_builtin_index_or_fk_ddl, inspect_clickhouse_table_structure,
    inspect_sqlite_table_structure,
};
use crate::db_host::{
    open_sqlite_conn, quote_ident, quote_sql_literal, read_sqlite_columns, sqlite_value_to_cell,
    ClickHouseBackend, DatabaseHost, SessionBackend,
};
use crate::sql_wire::{
    DbCell, OP_AI_SAMPLE_UNIVERSAL, OP_AI_SCHEMA_UNIVERSAL, OP_KILL_PROCESS, OP_PROCESS_LIST,
};
use rusqlite::Connection as SqliteConn;
use std::collections::{HashMap, HashSet};

fn normalize_manage_index_or_fk_request(mut req: serde_json::Value) -> serde_json::Value {
    let raw_action = req
        .get("action")
        .or_else(|| req.get("kind"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let action = match raw_action.as_str() {
        "addForeignKey" => "createForeignKey".to_string(),
        other => other.to_string(),
    };
    if let Some(obj) = req.as_object_mut() {
        obj.insert("action".into(), serde_json::Value::String(action.clone()));
        if matches!(action.as_str(), "createIndex" | "dropIndex") && !obj.contains_key("index") {
            let name = obj
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let unique = obj.get("unique").and_then(|v| v.as_bool()).unwrap_or(false);
            let method = obj
                .get("indexType")
                .or_else(|| obj.get("method"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let cols = obj
                .get("columns")
                .cloned()
                .unwrap_or_else(|| serde_json::json!([]));
            obj.insert(
                "index".into(),
                serde_json::json!({
                    "name": name,
                    "unique": unique,
                    "method": method,
                    "columns": cols,
                }),
            );
        } else if matches!(action.as_str(), "createForeignKey" | "dropForeignKey")
            && !obj.contains_key("foreignKey")
        {
            let name = obj
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let cols = obj
                .get("columns")
                .cloned()
                .unwrap_or_else(|| serde_json::json!([]));
            let ref_schema = obj
                .get("refSchema")
                .or_else(|| obj.get("referencedSchema"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let ref_table = obj
                .get("refTable")
                .or_else(|| obj.get("referencedTable"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let ref_cols = obj
                .get("refColumns")
                .or_else(|| obj.get("referencedColumns"))
                .cloned()
                .unwrap_or_else(|| serde_json::json!([]));
            let on_update = obj
                .get("onUpdate")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let on_delete = obj
                .get("onDelete")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            obj.insert(
                "foreignKey".into(),
                serde_json::json!({
                    "name": name,
                    "columns": cols,
                    "refSchema": ref_schema,
                    "refTable": ref_table,
                    "refColumns": ref_cols,
                    "onUpdate": on_update,
                    "onDelete": on_delete,
                }),
            );
        }
    }
    req
}

impl DatabaseHost {
    pub async fn get_table_structure(
        &self,
        session_id: u64,
        handle: Option<u32>,
        schema: Option<String>,
        table: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .table_structure(lane, handle, schema.as_deref(), table.as_deref())
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let resolved_table = if let Some(t) = table.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    t.to_string()
                } else if let Some(h) = handle {
                    guard
                        .objects
                        .get(h as usize)
                        .map(|o| o.name.clone())
                        .ok_or_else(|| "SQLite object handle out of date".to_string())?
                } else {
                    return Err("Table handle or table name is required".into());
                };
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                inspect_sqlite_table_structure(&conn, &resolved_table)
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let (resolved_db, resolved_table) =
                    if let Some(t) = table.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                        let s = schema
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .unwrap_or(&active_db);
                        (s.to_string(), t.to_string())
                    } else if let Some(h) = handle {
                        let obj = ch
                            .objects
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .get(h as usize)
                            .cloned()
                            .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                        (obj.schema, obj.name)
                    } else {
                        return Err("Table handle or table name is required".into());
                    };
                inspect_clickhouse_table_structure(ch, &resolved_db, &resolved_table).await
            }
        }
    }

    pub async fn manage_index_or_fk(
        &self,
        session_id: u64,
        raw_req: serde_json::Value,
    ) -> Result<String, String> {
        let req = normalize_manage_index_or_fk_request(raw_req);
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process.manage_index_or_fk(lane, &req).await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let ddl = build_builtin_index_or_fk_ddl("sqlite", "", &req)?;
                let apply = req.get("apply").and_then(|v| v.as_bool()).unwrap_or(false);
                if apply {
                    let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.read_only {
                        return Err("SQLite connection is locked in read-only mode".into());
                    }
                    let temp = if guard.tx_conn.is_none() {
                        Some(open_sqlite_conn(&guard.file_path, false)?)
                    } else {
                        None
                    };
                    let conn = guard.tx_conn.as_ref().or(temp.as_ref()).expect("conn");
                    conn.execute_batch(&ddl).map_err(|e| e.to_string())?;
                    guard.snapshots.clear();
                }
                Ok(if ddl.ends_with(';') { ddl } else { format!("{ddl};") })
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let ddl = build_builtin_index_or_fk_ddl("clickhouse", &active_db, &req)?;
                let apply = req.get("apply").and_then(|v| v.as_bool()).unwrap_or(false);
                if apply {
                    ch.raw_exec(ddl.trim_end_matches(';'), &active_db).await?;
                }
                Ok(if ddl.ends_with(';') { ddl } else { format!("{ddl};") })
            }
        }
    }

    pub async fn list_processes(&self, session_id: u64) -> Result<serde_json::Value, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .request_json_op(lane, OP_PROCESS_LIST, None, None)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(_) => Ok(serde_json::json!([])),
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let sql = "SELECT query_id, user, toString(address), current_database, 'Query', CASE WHEN is_cancelled > 0 THEN 'Cancelling' ELSE 'Running' END, toInt64(elapsed), query FROM system.processes WHERE query NOT LIKE '%FROM system.processes%' LIMIT 200 FORMAT JSONCompact";
                let res = ch.query_json_compact(sql, &active_db).await?;
                let items: Vec<serde_json::Value> = res
                    .rows
                    .into_iter()
                    .filter(|r| r.len() >= 8)
                    .map(|r| {
                        serde_json::json!({
                            "id": r[0].value,
                            "user": r[1].value,
                            "host": r[2].value,
                            "database": r[3].value,
                            "command": r[4].value,
                            "state": r[5].value,
                            "timeSeconds": r[6].value.parse::<i64>().unwrap_or(0).max(0),
                            "sql": r[7].value,
                        })
                    })
                    .collect();
                Ok(serde_json::Value::Array(items))
            }
        }
    }

    pub async fn kill_process(
        &self,
        session_id: u64,
        id: String,
        query_only: bool,
    ) -> Result<serde_json::Value, String> {
        let trimmed_id = id.trim();
        if trimmed_id.is_empty() {
            return Err("Process / Query ID is required".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "id": trimmed_id,
                    "queryOnly": query_only,
                });
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .request_json_op(lane, OP_KILL_PROCESS, Some(&req), None)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(_) => {
                Err("SQLite is an embedded local database without remote server processes".into())
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let kill_sql = format!(
                    "KILL QUERY WHERE query_id = {} SYNC",
                    quote_sql_literal(trimmed_id)
                );
                ch.raw_exec(&kill_sql, &active_db).await?;
                Ok(serde_json::json!({
                    "ok": true,
                    "id": trimmed_id,
                    "queryOnly": query_only,
                }))
            }
        }
    }

    pub async fn ai_schema_universal(&self, session_id: u64) -> Result<serde_json::Value, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .request_json_op(lane, OP_AI_SCHEMA_UNIVERSAL, None, None)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
            SessionBackend::Sqlite(sq) => {
                let (file_path, db_name) = {
                    let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    let db = entry
                        .summary
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .database
                        .clone();
                    (guard.file_path.clone(), db)
                };
                let conn = open_sqlite_conn(&file_path, true)?;
                build_sqlite_ai_schema(&conn, &db_name)
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                build_clickhouse_ai_schema(ch, &active_db).await
            }
        }
    }

    pub async fn ai_sample_universal(
        &self,
        session_id: u64,
        schema: Option<String>,
        table: String,
        columns: Vec<String>,
        sample_limit: Option<u32>,
    ) -> Result<serde_json::Value, String> {
        let tbl = table.trim();
        if tbl.is_empty() {
            return Err("Table name is required for AI sampling".into());
        }
        let limit = sample_limit.unwrap_or(200).clamp(1, 2000);
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let req = serde_json::json!({
                    "schema": schema.unwrap_or_default(),
                    "table": tbl,
                    "columns": columns,
                    "sampleLimit": limit,
                });
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .request_json_op(lane, OP_AI_SAMPLE_UNIVERSAL, Some(&req), None)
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
                sample_sqlite_ai_columns(&conn, tbl, &columns, limit as usize)
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let eff_db = schema
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&active_db);
                sample_clickhouse_ai_columns(ch, eff_db, tbl, &columns, limit as usize).await
            }
        }
    }
}

// ============================================================================
// Universal AI Schema & PII-Filtered Qualitative Sample Stats (SQLite/ClickHouse)
// ============================================================================

fn is_sensitive_ai_column(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    const SENSITIVE_PATTERNS: &[&str] = &[
        "password",
        "passwd",
        "pwd",
        "credential",
        "secret",
        "token",
        "api_key",
        "apikey",
        "private_key",
        "access_key",
        "salt",
        "hash",
        "email",
        "mail",
        "phone",
        "mobile",
        "tel",
        "address",
        "addr",
        "ssn",
        "sin",
        "tax_id",
        "id_card",
        "idcard",
        "identity",
        "passport",
        "credit_card",
        "card_no",
        "card_num",
        "bank_account",
        "iban",
        "cvv",
        "pin",
        "biometric",
        "salary",
        "wage",
        "latitude",
        "longitude",
        "gps",
    ];
    SENSITIVE_PATTERNS.iter().any(|pat| lower.contains(pat))
}

fn build_sqlite_ai_schema(conn: &SqliteConn, db_name: &str) -> Result<serde_json::Value, String> {
    let mut stmt = conn
        .prepare(
            "SELECT name, UPPER(type) FROM sqlite_master
             WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
             ORDER BY name",
        )
        .map_err(|e| e.to_string())?;
    let raw_tables: Vec<(String, String)> = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(|e| e.to_string())?
        .filter_map(Result::ok)
        .collect();

    let truncated = raw_tables.len() > 200;
    let mut tables = Vec::new();
    for (tname, ttype) in raw_tables.into_iter().take(200) {
        let Ok(st) = inspect_sqlite_table_structure(conn, &tname) else {
            continue;
        };
        let cols: Vec<serde_json::Value> = st
            .get("columns")
            .and_then(|c| c.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|c| {
                        serde_json::json!({
                            "name": c.get("name").cloned().unwrap_or(serde_json::Value::String(String::new())),
                            "dataType": c.get("dataType").cloned().unwrap_or(serde_json::Value::String(String::new())),
                            "nullable": c.get("nullable").and_then(|b| b.as_bool()).unwrap_or(true),
                            "isPrimaryKey": c.get("isPrimaryKey").and_then(|b| b.as_bool()).unwrap_or(false),
                            "comment": "",
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        let fks: Vec<serde_json::Value> = st
            .get("foreignKeys")
            .and_then(|f| f.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|f| {
                        serde_json::json!({
                            "name": f.get("name").cloned().unwrap_or_default(),
                            "columns": f.get("columns").cloned().unwrap_or_default(),
                            "refSchema": "main",
                            "refTable": f.get("refTable").cloned().unwrap_or_default(),
                            "refColumns": f.get("refColumns").cloned().unwrap_or_default(),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        tables.push(serde_json::json!({
            "schema": "main",
            "name": tname,
            "type": ttype,
            "comment": "",
            "columns": cols,
            "foreignKeys": fks,
        }));
    }

    Ok(serde_json::json!({
        "engine": "sqlite",
        "database": db_name,
        "truncated": truncated,
        "tables": tables,
    }))
}

async fn build_clickhouse_ai_schema(
    ch: &ClickHouseBackend,
    db_name: &str,
) -> Result<serde_json::Value, String> {
    let t_sql = format!(
        "SELECT name, engine, comment FROM system.tables WHERE database = {} ORDER BY name LIMIT 201 FORMAT JSONCompact",
        quote_sql_literal(db_name)
    );
    let t_res = ch.query_json_compact(&t_sql, db_name).await?;
    let truncated = t_res.rows.len() > 200;

    let c_sql = format!(
        "SELECT table, name, type, is_in_primary_key, comment FROM system.columns WHERE database = {} ORDER BY table, position FORMAT JSONCompact",
        quote_sql_literal(db_name)
    );
    let c_res = ch.query_json_compact(&c_sql, db_name).await?;
    let mut cols_by_table: HashMap<String, Vec<serde_json::Value>> = HashMap::new();
    for r in c_res.rows {
        if r.len() >= 5 {
            let dt = &r[2].value;
            cols_by_table
                .entry(r[0].value.clone())
                .or_default()
                .push(serde_json::json!({
                    "name": r[1].value,
                    "dataType": dt,
                    "nullable": dt.starts_with("Nullable("),
                    "isPrimaryKey": r[3].value == "1",
                    "comment": r[4].value,
                }));
        }
    }

    let mut tables = Vec::new();
    for r in t_res.rows.into_iter().take(200) {
        if r.len() >= 3 {
            let tname = r[0].value.clone();
            let otype = if r[1].value.to_ascii_uppercase().contains("VIEW") {
                "VIEW"
            } else {
                "TABLE"
            };
            tables.push(serde_json::json!({
                "schema": db_name,
                "name": tname.clone(),
                "type": otype,
                "comment": r[2].value,
                "columns": cols_by_table.remove(&tname).unwrap_or_default(),
                "foreignKeys": [],
            }));
        }
    }

    Ok(serde_json::json!({
        "engine": "clickhouse",
        "database": db_name,
        "truncated": truncated,
        "tables": tables,
    }))
}

fn compute_column_sample_stats(
    rows: &[Vec<DbCell>],
    safe_cols: &[String],
) -> serde_json::Map<String, serde_json::Value> {
    let mut out = serde_json::Map::new();
    for (idx, cname) in safe_cols.iter().enumerate() {
        let mut null_count = 0i64;
        let mut has_empty = false;
        let mut distinct: HashSet<String> = HashSet::new();
        for r in rows {
            if let Some(cell) = r.get(idx) {
                if cell.kind == 2 {
                    null_count += 1;
                } else {
                    if cell.value.is_empty() {
                        has_empty = true;
                    }
                    distinct.insert(cell.value.clone());
                }
            }
        }
        out.insert(
            cname.clone(),
            serde_json::json!({
                "totalRows": rows.len() as i64,
                "nullCount": null_count,
                "distinctCount": distinct.len() as i64,
                "hasEmptyString": has_empty,
            }),
        );
    }
    out
}

fn sample_sqlite_ai_columns(
    conn: &SqliteConn,
    table_name: &str,
    columns: &[String],
    sample_limit: usize,
) -> Result<serde_json::Value, String> {
    let existing_cols: HashSet<String> = read_sqlite_columns(conn, table_name)?
        .into_iter()
        .map(|c| c.name)
        .collect();
    let mut safe_cols = Vec::new();
    let mut skipped = Vec::new();
    for col in columns.iter().take(32) {
        let c = col.trim();
        if c.is_empty() || !existing_cols.contains(c) || is_sensitive_ai_column(c) {
            skipped.push(c.to_string());
        } else {
            safe_cols.push(c.to_string());
        }
    }
    if safe_cols.is_empty() {
        return Ok(serde_json::json!({
            "schema": "main",
            "table": table_name,
            "sampleLimit": sample_limit,
            "totalRows": 0,
            "skippedColumns": skipped,
            "columns": {},
        }));
    }
    let proj: Vec<String> = safe_cols.iter().map(|c| quote_ident("sqlite", c)).collect();
    let sql = format!(
        "SELECT {} FROM {} LIMIT {}",
        proj.join(", "),
        quote_ident("sqlite", table_name),
        sample_limit
    );
    let mut stmt = conn.prepare(&sql).map_err(|e| e.to_string())?;
    let mut rows_iter = stmt.query([]).map_err(|e| e.to_string())?;
    let mut rows = Vec::new();
    while let Some(r) = rows_iter.next().map_err(|e| e.to_string())? {
        let mut row = Vec::with_capacity(safe_cols.len());
        for i in 0..safe_cols.len() {
            row.push(sqlite_value_to_cell(r.get_ref(i).map_err(|e| e.to_string())?));
        }
        rows.push(row);
    }
    let stats = compute_column_sample_stats(&rows, &safe_cols);
    Ok(serde_json::json!({
        "schema": "main",
        "table": table_name,
        "sampleLimit": sample_limit,
        "totalRows": rows.len() as i64,
        "skippedColumns": skipped,
        "columns": stats,
    }))
}

async fn sample_clickhouse_ai_columns(
    ch: &ClickHouseBackend,
    db: &str,
    table_name: &str,
    columns: &[String],
    sample_limit: usize,
) -> Result<serde_json::Value, String> {
    let mut safe_cols = Vec::new();
    let mut skipped = Vec::new();
    for col in columns.iter().take(32) {
        let c = col.trim();
        if c.is_empty() || is_sensitive_ai_column(c) {
            skipped.push(c.to_string());
        } else {
            safe_cols.push(c.to_string());
        }
    }
    if safe_cols.is_empty() {
        return Ok(serde_json::json!({
            "schema": db,
            "table": table_name,
            "sampleLimit": sample_limit,
            "totalRows": 0,
            "skippedColumns": skipped,
            "columns": {},
        }));
    }
    let proj: Vec<String> = safe_cols
        .iter()
        .map(|c| quote_ident("clickhouse", c))
        .collect();
    let sql = format!(
        "SELECT {} FROM {}.{} LIMIT {} FORMAT JSONCompact",
        proj.join(", "),
        quote_ident("clickhouse", db),
        quote_ident("clickhouse", table_name),
        sample_limit
    );
    let res = ch
        .query_json_compact_paged(&sql, db, sample_limit, 0)
        .await?;
    let stats = compute_column_sample_stats(&res.rows, &safe_cols);
    Ok(serde_json::json!({
        "schema": db,
        "table": table_name,
        "sampleLimit": sample_limit,
        "totalRows": res.rows.len() as i64,
        "skippedColumns": skipped,
        "columns": stats,
    }))
}
