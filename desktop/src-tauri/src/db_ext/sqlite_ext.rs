//! Built-in SQLite Stateful Execution / Transactions, Table Structure / Index / FK DDL Designer & File Diff.

use crate::db_host::{
    open_sqlite_conn, qualify_table, quote_ident, quote_sql_literal, read_sqlite_columns,
    sqlite_value_to_cell, ClickHouseBackend, SqliteBackend,
};
use crate::sql_wire::DbQueryResult;
use rusqlite::Connection as SqliteConn;
use std::collections::HashMap;

// ============================================================================
// SQLite Execution & Transaction Helpers
// ============================================================================

pub(super) fn strip_leading_sql_comments(mut s: &str) -> &str {
    loop {
        s = s.trim_start();
        if s.starts_with("--") {
            match s.find('\n') {
                Some(nl) => s = &s[nl + 1..],
                None => return "",
            }
        } else if s.starts_with("/*") {
            match s.find("*/") {
                Some(end) => s = &s[end + 2..],
                None => return "",
            }
        } else {
            return s;
        }
    }
}

pub(super) fn execute_sqlite_query_on_backend(
    guard: &mut SqliteBackend,
    trimmed: &str,
    max_rows: usize,
    offset: usize,
) -> Result<DbQueryResult, String> {
    let kw = strip_leading_sql_comments(trimmed)
        .trim_end_matches(';')
        .trim()
        .to_ascii_uppercase();
    if matches!(kw.as_str(), "BEGIN" | "BEGIN TRANSACTION" | "BEGIN IMMEDIATE" | "BEGIN DEFERRED") {
        if guard.read_only {
            return Err("SQLite connection is locked in read-only mode".into());
        }
        if guard.tx_conn.as_ref().is_none_or(|c| c.is_autocommit()) {
            let conn = open_sqlite_conn(&guard.file_path, false)?;
            conn.execute_batch(trimmed).map_err(|e| e.to_string())?;
            guard.tx_conn = Some(conn);
        }
        return Ok(DbQueryResult {
            columns: Vec::new(),
            rows: Vec::new(),
            more: false,
            updates: 0,
            executed_sql: trimmed.to_string(),
        });
    }
    if matches!(kw.as_str(), "COMMIT" | "COMMIT TRANSACTION" | "END" | "END TRANSACTION") {
        if let Some(conn) = guard.tx_conn.take() {
            if !conn.is_autocommit() {
                conn.execute_batch("COMMIT").map_err(|e| e.to_string())?;
            }
            guard.snapshots.clear();
        }
        return Ok(DbQueryResult {
            columns: Vec::new(),
            rows: Vec::new(),
            more: false,
            updates: 0,
            executed_sql: trimmed.to_string(),
        });
    }
    if matches!(kw.as_str(), "ROLLBACK" | "ROLLBACK TRANSACTION") {
        if let Some(conn) = guard.tx_conn.take() {
            if !conn.is_autocommit() {
                let _ = conn.execute_batch("ROLLBACK");
            }
        }
        return Ok(DbQueryResult {
            columns: Vec::new(),
            rows: Vec::new(),
            more: false,
            updates: 0,
            executed_sql: trimmed.to_string(),
        });
    }

    let temp_conn = if guard.tx_conn.is_none() {
        Some(open_sqlite_conn(&guard.file_path, guard.read_only)?)
    } else {
        None
    };
    let conn = guard
        .tx_conn
        .as_ref()
        .or(temp_conn.as_ref())
        .expect("sqlite connection");

    let mut stmt = conn.prepare(trimmed).map_err(|e| e.to_string())?;
    let col_count = stmt.column_count();
    if col_count > 0 {
        let columns: Vec<String> = stmt.column_names().into_iter().map(str::to_owned).collect();
        let mut rows_iter = stmt.query([]).map_err(|e| e.to_string())?;
        let mut skipped = 0usize;
        while skipped < offset {
            if rows_iter.next().map_err(|e| e.to_string())?.is_none() {
                return Ok(DbQueryResult {
                    columns,
                    rows: Vec::new(),
                    more: false,
                    updates: -1,
                    executed_sql: trimmed.to_string(),
                });
            }
            skipped += 1;
        }
        let mut out_rows = Vec::new();
        let mut more = false;
        while let Some(r) = rows_iter.next().map_err(|e| e.to_string())? {
            if out_rows.len() == max_rows {
                more = true;
                break;
            }
            let mut row = Vec::with_capacity(col_count);
            for idx in 0..col_count {
                row.push(sqlite_value_to_cell(
                    r.get_ref(idx).map_err(|e| e.to_string())?,
                ));
            }
            out_rows.push(row);
        }
        Ok(DbQueryResult {
            columns,
            rows: out_rows,
            more,
            updates: -1,
            executed_sql: trimmed.to_string(),
        })
    } else {
        drop(stmt);
        let affected = conn.execute(trimmed, []).map_err(|e| e.to_string())?;
        guard.snapshots.clear();
        Ok(DbQueryResult {
            columns: Vec::new(),
            rows: Vec::new(),
            more: false,
            updates: affected as i64,
            executed_sql: trimmed.to_string(),
        })
    }
}

// ============================================================================
// Table Structure & Index / Foreign Key DDL Designer (SQLite & ClickHouse)
// ============================================================================

pub(super) fn inspect_sqlite_table_structure(
    conn: &SqliteConn,
    table_name: &str,
) -> Result<serde_json::Value, String> {
    let create_sql: String = conn
        .query_row(
            "SELECT COALESCE(sql, '') FROM sqlite_master WHERE name = ?1",
            [table_name],
            |r| r.get(0),
        )
        .unwrap_or_default();
    let has_autoinc = create_sql.to_ascii_uppercase().contains("AUTOINCREMENT");

    let mut stmt = conn
        .prepare(&format!(
            "PRAGMA table_info({})",
            quote_ident("sqlite", table_name)
        ))
        .map_err(|e| e.to_string())?;
    let col_iter = stmt
        .query_map([], |r| {
            let name: String = r.get(1)?;
            let dtype: String = r.get(2)?;
            let notnull: i32 = r.get(3)?;
            let dflt: Option<String> = r.get(4)?;
            let pk: i32 = r.get(5)?;
            Ok(serde_json::json!({
                "name": name,
                "dataType": if dtype.is_empty() { "ANY".to_string() } else { dtype },
                "nullable": notnull == 0 && pk == 0,
                "isPrimaryKey": pk > 0,
                "isAutoIncrement": pk > 0 && has_autoinc,
                "defaultValue": dflt,
                "comment": "",
            }))
        })
        .map_err(|e| e.to_string())?;
    let mut columns = Vec::new();
    for item in col_iter {
        columns.push(item.map_err(|e| e.to_string())?);
    }
    if columns.is_empty() {
        return Err(format!("SQLite table '{table_name}' not found"));
    }

    // PRAGMA index_list + PRAGMA index_info
    let mut idx_stmt = conn
        .prepare(&format!(
            "PRAGMA index_list({})",
            quote_ident("sqlite", table_name)
        ))
        .map_err(|e| e.to_string())?;
    let idx_list: Vec<(String, bool, String)> = idx_stmt
        .query_map([], |r| {
            let name: String = r.get(1)?;
            let unique: i32 = r.get(2)?;
            let origin: String = r.get::<_, String>(3).unwrap_or_default();
            Ok((name, unique != 0, origin))
        })
        .map_err(|e| e.to_string())?
        .filter_map(Result::ok)
        .collect();

    let mut indexes = Vec::new();
    for (idx_name, unique, origin) in idx_list {
        let mut info_stmt = conn
            .prepare(&format!(
                "PRAGMA index_info({})",
                quote_ident("sqlite", &idx_name)
            ))
            .map_err(|e| e.to_string())?;
        let idx_cols: Vec<String> = info_stmt
            .query_map([], |r| r.get::<_, Option<String>>(2))
            .map_err(|e| e.to_string())?
            .filter_map(|res| res.ok().flatten())
            .collect();
        let is_primary = origin == "pk";
        indexes.push(serde_json::json!({
            "name": idx_name,
            "unique": unique || is_primary,
            "primary": is_primary,
            "method": "BTREE",
            "columns": idx_cols,
            "comment": "",
        }));
    }

    // PRAGMA foreign_key_list
    let mut fk_stmt = conn
        .prepare(&format!(
            "PRAGMA foreign_key_list({})",
            quote_ident("sqlite", table_name)
        ))
        .map_err(|e| e.to_string())?;
    struct RawSqliteFk {
        ref_table: String,
        cols: Vec<String>,
        ref_cols: Vec<String>,
        on_update: String,
        on_delete: String,
    }
    let mut fk_order: Vec<i32> = Vec::new();
    let mut fk_map: HashMap<i32, RawSqliteFk> = HashMap::new();
    let fk_rows = fk_stmt
        .query_map([], |r| {
            Ok((
                r.get::<_, i32>(0)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, Option<String>>(4)?.unwrap_or_default(),
                r.get::<_, Option<String>>(5)?.unwrap_or_else(|| "NO ACTION".into()),
                r.get::<_, Option<String>>(6)?.unwrap_or_else(|| "NO ACTION".into()),
            ))
        })
        .map_err(|e| e.to_string())?;
    for item in fk_rows.flatten() {
        let (id, ref_tbl, from_col, to_col, on_upd, on_del) = item;
        let entry = fk_map.entry(id).or_insert_with(|| {
            fk_order.push(id);
            RawSqliteFk {
                ref_table: ref_tbl,
                cols: Vec::new(),
                ref_cols: Vec::new(),
                on_update: on_upd.to_ascii_uppercase(),
                on_delete: on_del.to_ascii_uppercase(),
            }
        });
        entry.cols.push(from_col);
        if !to_col.is_empty() {
            entry.ref_cols.push(to_col);
        }
    }
    let foreign_keys: Vec<serde_json::Value> = fk_order
        .into_iter()
        .filter_map(|id| {
            let fk = fk_map.remove(&id)?;
            Some(serde_json::json!({
                "name": format!("fk_{table_name}_{id}"),
                "columns": fk.cols,
                "refSchema": "main",
                "refTable": fk.ref_table,
                "refColumns": fk.ref_cols,
                "onUpdate": fk.on_update,
                "onDelete": fk.on_delete,
            }))
        })
        .collect();

    Ok(serde_json::json!({
        "catalog": "main",
        "schema": "main",
        "table": table_name,
        "columns": columns,
        "indexes": indexes,
        "foreignKeys": foreign_keys,
    }))
}

pub(super) async fn inspect_clickhouse_table_structure(
    ch: &ClickHouseBackend,
    db: &str,
    table_name: &str,
) -> Result<serde_json::Value, String> {
    let col_sql = format!(
        "SELECT name, type, default_expression, comment, is_in_primary_key FROM system.columns WHERE database = {} AND table = {} ORDER BY position FORMAT JSONCompact",
        quote_sql_literal(db),
        quote_sql_literal(table_name)
    );
    let col_res = ch.query_json_compact(&col_sql, db).await?;
    if col_res.rows.is_empty() {
        return Err(format!("ClickHouse table '{db}.{table_name}' not found"));
    }
    let mut pk_cols = Vec::new();
    let mut columns = Vec::with_capacity(col_res.rows.len());
    for r in col_res.rows {
        if r.len() >= 5 {
            let name = r[0].value.clone();
            let dt = r[1].value.clone();
            let def_val = (!r[2].value.is_empty()).then(|| r[2].value.clone());
            let comment = r[3].value.clone();
            let is_pk = r[4].value == "1" || r[4].value.eq_ignore_ascii_case("true");
            if is_pk {
                pk_cols.push(name.clone());
            }
            columns.push(serde_json::json!({
                "name": name,
                "dataType": dt,
                "nullable": dt.starts_with("Nullable("),
                "isPrimaryKey": is_pk,
                "isAutoIncrement": false,
                "defaultValue": def_val,
                "comment": comment,
            }));
        }
    }

    let mut indexes = Vec::new();
    if !pk_cols.is_empty() {
        indexes.push(serde_json::json!({
            "name": "PRIMARY",
            "unique": false,
            "primary": true,
            "method": "SPARSE_PRIMARY",
            "columns": pk_cols,
            "comment": "MergeTree Primary / Sorting Key",
        }));
    }
    let skip_sql = format!(
        "SELECT name, type_full, expr FROM system.data_skipping_indices WHERE database = {} AND table = {} FORMAT JSONCompact",
        quote_sql_literal(db),
        quote_sql_literal(table_name)
    );
    if let Ok(skip_res) = ch.query_json_compact(&skip_sql, db).await {
        for r in skip_res.rows {
            if r.len() >= 3 {
                indexes.push(serde_json::json!({
                    "name": r[0].value,
                    "unique": false,
                    "primary": false,
                    "method": r[1].value,
                    "columns": [r[2].value],
                    "comment": "",
                }));
            }
        }
    }

    Ok(serde_json::json!({
        "catalog": db,
        "schema": db,
        "table": table_name,
        "columns": columns,
        "indexes": indexes,
        "foreignKeys": [],
    }))
}

pub(super) fn build_builtin_index_or_fk_ddl(
    engine: &str,
    default_db: &str,
    req: &serde_json::Value,
) -> Result<String, String> {
    let schema = req
        .get("schema")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(default_db);
    let table = req
        .get("table")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Table name is required".to_string())?;
    let action = req
        .get("action")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let qualified = qualify_table(engine, schema, table);

    match action {
        "createIndex" => {
            let idx = req
                .get("index")
                .and_then(|v| v.as_object())
                .ok_or_else(|| "Index specification is required".to_string())?;
            let idx_name = idx
                .get("name")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "Index name is required".to_string())?;
            let unique = idx.get("unique").and_then(|v| v.as_bool()).unwrap_or(false);
            let cols: Vec<String> = idx
                .get("columns")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str())
                        .map(|s| quote_ident(engine, s.trim()))
                        .collect()
                })
                .unwrap_or_default();
            if cols.is_empty() {
                return Err("At least one index column is required".into());
            }
            if engine == "clickhouse" {
                let method = idx
                    .get("method")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("minmax");
                Ok(format!(
                    "ALTER TABLE {qualified} ADD INDEX {} ({}) TYPE {method} GRANULARITY 1",
                    quote_ident(engine, idx_name),
                    cols.join(", ")
                ))
            } else {
                let uq = if unique { "UNIQUE " } else { "" };
                Ok(format!(
                    "CREATE {uq}INDEX {} ON {qualified} ({})",
                    quote_ident(engine, idx_name),
                    cols.join(", ")
                ))
            }
        }
        "dropIndex" => {
            let idx_name = req
                .get("index")
                .and_then(|v| v.get("name"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "Index name is required".to_string())?;
            if engine == "clickhouse" {
                Ok(format!(
                    "ALTER TABLE {qualified} DROP INDEX {}",
                    quote_ident(engine, idx_name)
                ))
            } else {
                Ok(format!("DROP INDEX {}", quote_ident(engine, idx_name)))
            }
        }
        "createForeignKey" | "dropForeignKey" => {
            Err(format!(
                "{engine} does not support ALTER TABLE ADD/DROP FOREIGN KEY in-place; define foreign keys at CREATE TABLE time"
            ))
        }
        _ => Err(format!("Unsupported schema action: {action}")),
    }
}

pub(super) fn diff_sqlite_files(src_path: &str, tgt_path: &str) -> Result<serde_json::Value, String> {
    let src_conn = open_sqlite_conn(src_path, true)?;
    let tgt_conn = open_sqlite_conn(tgt_path, true)?;
    let load_tables = |conn: &SqliteConn| -> Result<HashMap<String, (String, Vec<crate::sql_wire::DbColumnInfo>)>, String> {
        let mut stmt = conn
            .prepare("SELECT name, COALESCE(sql, '') FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
            .map_err(|e| e.to_string())?;
        let pairs: Vec<(String, String)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .map_err(|e| e.to_string())?
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?;
        let mut map = HashMap::new();
        for (name, ddl) in pairs {
            let cols = read_sqlite_columns(conn, &name)?;
            map.insert(name, (ddl, cols));
        }
        Ok(map)
    };
    let src_map = load_tables(&src_conn)?;
    let tgt_map = load_tables(&tgt_conn)?;
    let mut only_in_source = Vec::new();
    let mut only_in_target = Vec::new();
    let mut modified_tables = Vec::new();
    let mut forward_sql = Vec::new();
    let mut rollback_sql = Vec::new();

    let mut all_names: Vec<String> = src_map.keys().chain(tgt_map.keys()).cloned().collect();
    all_names.sort();
    all_names.dedup();
    for t in all_names {
        match (src_map.get(&t), tgt_map.get(&t)) {
            (Some((s_ddl, _)), None) => {
                only_in_source.push(t.clone());
                if !s_ddl.trim().is_empty() {
                    forward_sql.push(format!("{};", s_ddl.trim_end_matches(';')));
                }
                rollback_sql.push(format!("DROP TABLE IF EXISTS {};", quote_ident("sqlite", &t)));
            }
            (None, Some((t_ddl, _))) => {
                only_in_target.push(t.clone());
                forward_sql.push(format!("DROP TABLE IF EXISTS {};", quote_ident("sqlite", &t)));
                if !t_ddl.trim().is_empty() {
                    rollback_sql.push(format!("{};", t_ddl.trim_end_matches(';')));
                }
            }
            (Some((_, s_cols)), Some((_, t_cols))) => {
                let mut added = Vec::new();
                let mut removed = Vec::new();
                let mut modified = Vec::new();
                for sc in s_cols {
                    if let Some(tc) = t_cols.iter().find(|x| x.name.eq_ignore_ascii_case(&sc.name)) {
                        if !sc.data_type.eq_ignore_ascii_case(&tc.data_type) || sc.nullable != tc.nullable {
                            modified.push(serde_json::json!({
                                "name": sc.name,
                                "sourceType": sc.data_type,
                                "targetType": tc.data_type,
                                "sourceNullable": sc.nullable,
                                "targetNullable": tc.nullable,
                                "sourceDefault": serde_json::Value::Null,
                                "targetDefault": serde_json::Value::Null,
                            }));
                        }
                    } else {
                        added.push(serde_json::json!({
                            "name": sc.name,
                            "dataType": sc.data_type,
                            "nullable": sc.nullable,
                        }));
                        forward_sql.push(format!(
                            "ALTER TABLE {} ADD COLUMN {} {};",
                            quote_ident("sqlite", &t),
                            quote_ident("sqlite", &sc.name),
                            if sc.data_type.is_empty() { "TEXT" } else { &sc.data_type }
                        ));
                    }
                }
                for tc in t_cols {
                    if !s_cols.iter().any(|x| x.name.eq_ignore_ascii_case(&tc.name)) {
                        removed.push(serde_json::json!({
                            "name": tc.name,
                            "dataType": tc.data_type,
                            "nullable": tc.nullable,
                        }));
                    }
                }
                if !added.is_empty() || !removed.is_empty() || !modified.is_empty() {
                    modified_tables.push(serde_json::json!({
                        "table": t,
                        "addedColumns": added,
                        "removedColumns": removed,
                        "modifiedColumns": modified,
                        "addedIndexes": [],
                        "removedIndexes": [],
                        "modifiedIndexes": [],
                        "addedForeignKeys": [],
                        "removedForeignKeys": [],
                        "modifiedForeignKeys": [],
                    }));
                }
            }
            (None, None) => {}
        }
    }
    Ok(serde_json::json!({
        "sourceDialect": "sqlite",
        "targetDialect": "sqlite",
        "onlyInSource": only_in_source,
        "onlyInTarget": only_in_target,
        "modifiedTables": modified_tables,
        "forwardSql": forward_sql.join("\n"),
        "rollbackSql": rollback_sql.join("\n"),
    }))
}
