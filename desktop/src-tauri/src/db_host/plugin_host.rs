//! Database Browse, Table Data Paging, SQL Execution, and Row/Batch Mutations.

use super::{
    open_sqlite_conn, quote_ident, quote_sql_literal, read_sqlite_columns, sqlite_param_from_input,
    sqlite_value_to_cell, DatabaseHost, SessionBackend, SqliteSnapshot,
};
use crate::sql_wire::{
    BatchCellEditItem, DbColumnInfo, DbDdlInfo, DbFilterRule, DbObjectEntry, DbQueryResult,
    DbSortRule, DbTablePage, InsertColumnAssignment,
};
use rusqlite::types::ValueRef;
use std::collections::HashMap;
use std::sync::atomic::Ordering;

impl DatabaseHost {
    pub async fn list_databases(&self, session_id: u64) -> Result<Vec<String>, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) => {
                let sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
                Ok(vec![sum.database.clone()])
            }
            SessionBackend::ClickHouse(ch) => {
                let out = ch.raw_query("SHOW DATABASES FORMAT TabSeparated").await?;
                Ok(out
                    .lines()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect())
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process.list_databases(lane).await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn list_objects(&self, session_id: u64) -> Result<Vec<DbObjectEntry>, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let mut stmt = conn
                    .prepare(
                        "SELECT name, UPPER(type) FROM sqlite_master
                         WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
                         ORDER BY CASE WHEN type = 'table' THEN 0 ELSE 1 END, name",
                    )
                    .map_err(|e| e.to_string())?;
                let rows = stmt
                    .query_map([], |row| {
                        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                    })
                    .map_err(|e| e.to_string())?;
                let mut objs = Vec::new();
                for (idx, item) in rows.enumerate() {
                    let (name, kind) = item.map_err(|e| e.to_string())?;
                    objs.push(DbObjectEntry {
                        handle: idx as i32,
                        catalog: "main".into(),
                        schema: String::new(),
                        name,
                        object_type: kind,
                        comment: String::new(),
                    });
                }
                guard.objects = objs.clone();
                Ok(objs)
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let sql = format!(
                    "SELECT name, engine, comment FROM system.tables WHERE database = {} ORDER BY name FORMAT JSONCompact",
                    quote_sql_literal(&active_db)
                );
                let res = ch.query_json_compact(&sql, &active_db).await?;
                let mut objs = Vec::with_capacity(res.rows.len());
                for (idx, r) in res.rows.iter().enumerate() {
                    if r.len() >= 3 {
                        let eng = r[1].value.to_ascii_uppercase();
                        let otype = if eng.contains("VIEW") { "VIEW" } else { "TABLE" };
                        objs.push(DbObjectEntry {
                            handle: idx as i32,
                            catalog: active_db.clone(),
                            schema: active_db.clone(),
                            name: r[0].value.clone(),
                            object_type: otype.into(),
                            comment: r[2].value.clone(),
                        });
                    }
                }
                *ch.objects.lock().unwrap_or_else(|e| e.into_inner()) = objs.clone();
                Ok(objs)
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process.list_objects(lane).await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn get_columns(&self, session_id: u64, handle: i32) -> Result<Vec<DbColumnInfo>, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let obj = guard
                    .objects
                    .get(handle as usize)
                    .ok_or_else(|| "SQLite object handle out of date; refresh object tree".to_string())?;
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                read_sqlite_columns(&conn, &obj.name)
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let sql = format!(
                    "SELECT name, type, position, comment FROM system.columns WHERE database = {} AND table = {} ORDER BY position FORMAT JSONCompact",
                    quote_sql_literal(&obj.schema),
                    quote_sql_literal(&obj.name)
                );
                let res = ch.query_json_compact(&sql, &obj.schema).await?;
                let mut cols = Vec::with_capacity(res.rows.len());
                for r in res.rows {
                    if r.len() >= 4 {
                        let dt = r[1].value.clone();
                        cols.push(DbColumnInfo {
                            name: r[0].value.clone(),
                            nullable: dt.starts_with("Nullable("),
                            data_type: dt,
                            position: r[2].value.parse::<i32>().unwrap_or(0),
                            comment: r[3].value.clone(),
                        });
                    }
                }
                Ok(cols)
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process.get_columns(lane, handle).await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn get_ddl(&self, session_id: u64, handle: i32) -> Result<DbDdlInfo, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let obj = guard
                    .objects
                    .get(handle as usize)
                    .ok_or_else(|| "SQLite object handle out of date".to_string())?;
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let ddl: String = conn
                    .query_row(
                        "SELECT COALESCE(sql, '') FROM sqlite_master WHERE name = ?1",
                        [&obj.name],
                        |r| r.get(0),
                    )
                    .map_err(|e| e.to_string())?;
                Ok(DbDdlInfo {
                    ddl: if ddl.ends_with(';') { ddl } else { format!("{ddl};") },
                    approximate: false,
                    truncated: false,
                })
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let sql = format!(
                    "SHOW CREATE TABLE {}.{} FORMAT TabSeparatedRaw",
                    quote_ident("clickhouse", &obj.schema),
                    quote_ident("clickhouse", &obj.name)
                );
                let ddl = ch.raw_query(&sql).await?;
                Ok(DbDdlInfo {
                    ddl: ddl.trim().to_string(),
                    approximate: false,
                    truncated: false,
                })
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process.get_ddl(lane, handle).await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn fetch_table_data(
        &self,
        session_id: u64,
        handle: i32,
        offset: i32,
        limit: i32,
        match_any: bool,
        filters: Vec<DbFilterRule>,
        sorts: Vec<DbSortRule>,
    ) -> Result<DbTablePage, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let obj = guard
                    .objects
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "SQLite object handle out of date".to_string())?;
                let is_table = obj.object_type == "TABLE";
                let writable = is_table && !guard.read_only;
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let cols = read_sqlite_columns(&conn, &obj.name)?;
                if cols.is_empty() {
                    return Err("Table has no columns".into());
                }

                // Check if rowid is available on this SQLite table
                let has_rowid = is_table
                    && conn
                        .prepare(&format!(
                            "SELECT rowid FROM {} LIMIT 0",
                            quote_ident("sqlite", &obj.name)
                        ))
                        .is_ok();

                let col_idents: Vec<String> = cols
                    .iter()
                    .map(|c| quote_ident("sqlite", &c.name))
                    .collect();
                let where_sql = build_adhoc_where("sqlite", &cols, &filters, match_any)?;
                let order_sql = build_adhoc_order("sqlite", &cols, &sorts)?;
                let page_limit = limit.clamp(1, 200);
                let page_offset = offset.clamp(0, 1_000_000);

                let display_sql = format!(
                    "SELECT {} FROM {}{}{} LIMIT {} OFFSET {}",
                    col_idents.join(", "),
                    quote_ident("sqlite", &obj.name),
                    where_sql,
                    order_sql,
                    page_limit + 1,
                    page_offset
                );
                let exec_sql = if has_rowid {
                    format!(
                        "SELECT rowid, {} FROM {}{}{} LIMIT {} OFFSET {}",
                        col_idents.join(", "),
                        quote_ident("sqlite", &obj.name),
                        where_sql,
                        order_sql,
                        page_limit + 1,
                        page_offset
                    )
                } else {
                    display_sql.clone()
                };

                let mut stmt = conn.prepare(&exec_sql).map_err(|e| e.to_string())?;
                let mut rows_iter = stmt.query([]).map_err(|e| e.to_string())?;
                let mut out_rows = Vec::new();
                let mut rowids = Vec::new();
                let mut more = false;

                while let Some(r) = rows_iter.next().map_err(|e| e.to_string())? {
                    if out_rows.len() == page_limit as usize {
                        more = true;
                        break;
                    }
                    let start_col = if has_rowid {
                        let rid = match r.get_ref(0).map_err(|e| e.to_string())? {
                            ValueRef::Integer(v) => Some(v),
                            _ => None,
                        };
                        rowids.push(rid);
                        1
                    } else {
                        rowids.push(None);
                        0
                    };
                    let mut cells = Vec::with_capacity(cols.len());
                    for idx in 0..cols.len() {
                        cells.push(sqlite_value_to_cell(
                            r.get_ref(start_col + idx).map_err(|e| e.to_string())?,
                        ));
                    }
                    out_rows.push(cells);
                }

                let snap_id = if writable && has_rowid {
                    let id = self.next_sqlite_snap.fetch_add(1, Ordering::Relaxed);
                    guard.snapshots.insert(
                        id,
                        SqliteSnapshot {
                            table_name: obj.name.clone(),
                            columns: cols.clone(),
                            rowids: rowids.clone(),
                        },
                    );
                    if guard.snapshots.len() > 16 {
                        if let Some(&first_k) = guard.snapshots.keys().next() {
                            guard.snapshots.remove(&first_k);
                        }
                    }
                    id
                } else {
                    0
                };

                let can_edit = snap_id != 0;
                let editable_columns = vec![can_edit; cols.len()];
                let editable_cells: Vec<Vec<bool>> = out_rows
                    .iter()
                    .map(|row_cells| {
                        row_cells
                            .iter()
                            .map(|cell| can_edit && cell.kind != 4)
                            .collect()
                    })
                    .collect();
                let insert_flags: Vec<u8> = if writable {
                    cols.iter()
                        .map(|c| {
                            let mut f = 1u8;
                            if c.nullable {
                                f |= 2 | 4;
                            } else {
                                f |= 4; // SQLite allows INTEGER PRIMARY KEY / DEFAULT omission
                            }
                            f
                        })
                        .collect()
                } else {
                    Vec::new()
                };
                let deletable_rows = if can_edit {
                    rowids.iter().map(|r| r.is_some()).collect()
                } else {
                    Vec::new()
                };

                Ok(DbTablePage {
                    snapshot_id: snap_id,
                    editable_columns,
                    editable_cells,
                    can_insert: writable,
                    insert_column_flags: insert_flags,
                    deletable_rows,
                    executed_sql: display_sql,
                    columns: cols.into_iter().map(|c| c.name).collect(),
                    rows: out_rows,
                    more,
                })
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let cols = self.get_columns(session_id, handle).await?;
                let col_idents: Vec<String> = cols
                    .iter()
                    .map(|c| quote_ident("clickhouse", &c.name))
                    .collect();
                let where_sql = build_adhoc_where("clickhouse", &cols, &filters, match_any)?;
                let order_sql = build_adhoc_order("clickhouse", &cols, &sorts)?;
                let page_limit = limit.clamp(1, 200);
                let page_offset = offset.clamp(0, 1_000_000);
                let display_sql = format!(
                    "SELECT {} FROM {}.{}{}{} LIMIT {} OFFSET {}",
                    col_idents.join(", "),
                    quote_ident("clickhouse", &obj.schema),
                    quote_ident("clickhouse", &obj.name),
                    where_sql,
                    order_sql,
                    page_limit + 1,
                    page_offset
                );
                let res = ch
                    .query_json_compact(&format!("{display_sql} FORMAT JSONCompact"), &obj.schema)
                    .await?;
                let mut rows = res.rows;
                let more = rows.len() > page_limit as usize;
                if more {
                    rows.truncate(page_limit as usize);
                }
                let is_table = obj.object_type == "TABLE";
                let ins_flags = if is_table {
                    vec![1 | 2 | 4; cols.len()]
                } else {
                    Vec::new()
                };
                Ok(DbTablePage {
                    snapshot_id: 0,
                    editable_columns: vec![false; cols.len()],
                    editable_cells: Vec::new(),
                    can_insert: is_table,
                    insert_column_flags: ins_flags,
                    deletable_rows: Vec::new(),
                    executed_sql: display_sql,
                    columns: res.columns,
                    rows,
                    more,
                })
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .fetch_table_data(
                            lane,
                            handle,
                            offset,
                            limit,
                            match_any,
                            &filters,
                            &sorts,
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn execute_sql(&self, session_id: u64, sql: String) -> Result<DbQueryResult, String> {
        self.execute_sql_ex(session_id, sql, Some(500), Some(0)).await
    }

    pub async fn mutate_cell(
        &self,
        session_id: u64,
        snapshot_id: u32,
        row_index: i32,
        col_index: i32,
        is_null: bool,
        value: String,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) => {
                self.mutate_batch_edit(
                    session_id,
                    snapshot_id,
                    vec![BatchCellEditItem {
                        row_index,
                        col_index,
                        is_null,
                        value,
                    }],
                    apply,
                )
                .await
            }
            SessionBackend::ClickHouse(_) => {
                Err("ClickHouse uses columnar MergeTree mutations; use SQL Editor for ALTER TABLE ... UPDATE".into())
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .mutate_cell(
                            lane,
                            snapshot_id,
                            row_index,
                            col_index,
                            is_null,
                            &value,
                            apply,
                        )
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn mutate_batch_edit(
        &self,
        session_id: u64,
        snapshot_id: u32,
        edits: Vec<BatchCellEditItem>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        if edits.is_empty() {
            return Err("No cell edits provided".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                if guard.read_only {
                    return Err("SQLite connection is locked in read-only mode".into());
                }
                let snap = guard
                    .snapshots
                    .get(&snapshot_id)
                    .ok_or_else(|| "Table snapshot expired; please refresh".to_string())?;

                let mut by_row: HashMap<usize, Vec<&BatchCellEditItem>> = HashMap::new();
                for e in &edits {
                    if e.row_index < 0 || e.col_index < 0 {
                        return Err("Invalid cell coordinate".into());
                    }
                    by_row.entry(e.row_index as usize).or_default().push(e);
                }

                let mut preview_lines = Vec::new();
                let mut row_indices: Vec<usize> = by_row.keys().copied().collect();
                row_indices.sort_unstable();

                for &r_idx in &row_indices {
                    let rowid = snap
                        .rowids
                        .get(r_idx)
                        .and_then(|x| *x)
                        .ok_or_else(|| "Row lacks SQLite rowid locator".to_string())?;
                    let items = &by_row[&r_idx];
                    let set_parts: Vec<String> = items
                        .iter()
                        .map(|it| {
                            let cname = snap
                                .columns
                                .get(it.col_index as usize)
                                .map(|c| quote_ident("sqlite", &c.name))
                                .unwrap_or_else(|| "?".into());
                            let val_disp = if it.is_null {
                                "NULL".into()
                            } else {
                                quote_sql_literal(&it.value)
                            };
                            format!("{cname} = {val_disp}")
                        })
                        .collect();
                    preview_lines.push(format!(
                        "UPDATE {} SET {} WHERE rowid = {};",
                        quote_ident("sqlite", &snap.table_name),
                        set_parts.join(", "),
                        rowid
                    ));
                }
                let preview_sql = preview_lines.join("\n");
                if !apply {
                    return Ok((preview_sql, 0));
                }

                let mut conn = open_sqlite_conn(&guard.file_path, false)?;
                let tx = conn.transaction().map_err(|e| e.to_string())?;
                for &r_idx in &row_indices {
                    let rowid = snap.rowids[r_idx].unwrap();
                    let items = &by_row[&r_idx];
                    let mut set_clauses = Vec::with_capacity(items.len());
                    let mut params: Vec<rusqlite::types::Value> = Vec::with_capacity(items.len() + 1);
                    for it in items {
                        let col = snap
                            .columns
                            .get(it.col_index as usize)
                            .ok_or("Column index out of range")?;
                        set_clauses.push(format!("{} = ?", quote_ident("sqlite", &col.name)));
                        params.push(sqlite_param_from_input(&col.data_type, it.is_null, &it.value)?);
                    }
                    params.push(rusqlite::types::Value::Integer(rowid));
                    let sql = format!(
                        "UPDATE {} SET {} WHERE rowid = ?",
                        quote_ident("sqlite", &snap.table_name),
                        set_clauses.join(", ")
                    );
                    let changed = tx
                        .execute(&sql, rusqlite::params_from_iter(params))
                        .map_err(|e| e.to_string())?;
                    if changed != 1 {
                        return Err("Edit conflict: row no longer exists".into());
                    }
                }
                tx.commit().map_err(|e| e.to_string())?;
                guard.snapshots.clear();
                Ok((preview_sql, edits.len() as i64))
            }
            SessionBackend::ClickHouse(_) => {
                Err("Direct cell batch editing is not supported on ClickHouse MergeTree tables".into())
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .mutate_batch_edit(lane, snapshot_id, &edits, apply)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn mutate_insert(
        &self,
        session_id: u64,
        handle: i32,
        cols: Vec<InsertColumnAssignment>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) | SessionBackend::ClickHouse(_) => {
                self.mutate_batch_insert(session_id, handle, vec![cols], apply)
                    .await
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .mutate_insert(lane, handle, &cols, apply)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn mutate_batch_insert(
        &self,
        session_id: u64,
        handle: i32,
        rows: Vec<Vec<InsertColumnAssignment>>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        if rows.is_empty() {
            return Err("No rows to insert".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let (file_path, read_only, obj_name) = {
                    let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.read_only && apply {
                        return Err("SQLite connection is locked in read-only mode".into());
                    }
                    let obj = guard
                        .objects
                        .get(handle as usize)
                        .ok_or_else(|| "SQLite object handle out of date".to_string())?;
                    (guard.file_path.clone(), guard.read_only, obj.name.clone())
                };
                if read_only {
                    return Err("SQLite connection is locked in read-only mode".into());
                }
                let ro_conn = open_sqlite_conn(&file_path, true)?;
                let schema_cols = read_sqlite_columns(&ro_conn, &obj_name)?;
                drop(ro_conn);

                let mut preview = Vec::with_capacity(rows.len());
                for r in &rows {
                    if r.is_empty() {
                        preview.push(format!(
                            "INSERT INTO {} DEFAULT VALUES;",
                            quote_ident("sqlite", &obj_name)
                        ));
                    } else {
                        let cnames: Vec<String> = r
                            .iter()
                            .filter_map(|a| schema_cols.get(a.col_index as usize))
                            .map(|c| quote_ident("sqlite", &c.name))
                            .collect();
                        let vals: Vec<String> = r
                            .iter()
                            .map(|a| {
                                if a.is_null {
                                    "NULL".into()
                                } else {
                                    quote_sql_literal(&a.value)
                                }
                            })
                            .collect();
                        preview.push(format!(
                            "INSERT INTO {} ({}) VALUES ({});",
                            quote_ident("sqlite", &obj_name),
                            cnames.join(", "),
                            vals.join(", ")
                        ));
                    }
                }
                let preview_sql = preview.join("\n");
                if !apply {
                    return Ok((preview_sql, 0));
                }

                let mut conn = open_sqlite_conn(&file_path, false)?;
                let tx = conn.transaction().map_err(|e| e.to_string())?;
                for r in &rows {
                    if r.is_empty() {
                        let sql = format!(
                            "INSERT INTO {} DEFAULT VALUES",
                            quote_ident("sqlite", &obj_name)
                        );
                        tx.execute(&sql, []).map_err(|e| e.to_string())?;
                    } else {
                        let mut cnames = Vec::with_capacity(r.len());
                        let mut placeholders = Vec::with_capacity(r.len());
                        let mut params = Vec::with_capacity(r.len());
                        for a in r {
                            let col = schema_cols
                                .get(a.col_index as usize)
                                .ok_or("Column index out of range")?;
                            cnames.push(quote_ident("sqlite", &col.name));
                            placeholders.push("?");
                            params.push(sqlite_param_from_input(&col.data_type, a.is_null, &a.value)?);
                        }
                        let sql = format!(
                            "INSERT INTO {} ({}) VALUES ({})",
                            quote_ident("sqlite", &obj_name),
                            cnames.join(", "),
                            placeholders.join(", ")
                        );
                        tx.execute(&sql, rusqlite::params_from_iter(params))
                            .map_err(|e| e.to_string())?;
                    }
                }
                tx.commit().map_err(|e| e.to_string())?;
                Ok((preview_sql, rows.len() as i64))
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let schema_cols = self.get_columns(session_id, handle).await?;
                let mut stmts = Vec::with_capacity(rows.len());
                for r in &rows {
                    let cnames: Vec<String> = r
                        .iter()
                        .filter_map(|a| schema_cols.get(a.col_index as usize))
                        .map(|c| quote_ident("clickhouse", &c.name))
                        .collect();
                    let vals: Vec<String> = r
                        .iter()
                        .map(|a| {
                            if a.is_null {
                                "NULL".into()
                            } else {
                                quote_sql_literal(&a.value)
                            }
                        })
                        .collect();
                    stmts.push(format!(
                        "INSERT INTO {}.{} ({}) VALUES ({})",
                        quote_ident("clickhouse", &obj.schema),
                        quote_ident("clickhouse", &obj.name),
                        cnames.join(", "),
                        vals.join(", ")
                    ));
                }
                let preview = stmts.join(";\n");
                if !apply {
                    return Ok((preview, 0));
                }
                for st in &stmts {
                    ch.raw_exec(st, &obj.schema).await?;
                }
                Ok((preview, rows.len() as i64))
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .mutate_batch_insert(lane, handle, &rows, apply)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }

    pub async fn mutate_delete(
        &self,
        session_id: u64,
        snapshot_id: u32,
        row_indices: Vec<i32>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                if guard.read_only {
                    return Err("SQLite connection is locked in read-only mode".into());
                }
                let snap = guard
                    .snapshots
                    .get(&snapshot_id)
                    .ok_or_else(|| "Table snapshot expired; please refresh".to_string())?;
                let mut rids = Vec::with_capacity(row_indices.len());
                for &idx in &row_indices {
                    let rid = snap
                        .rowids
                        .get(idx as usize)
                        .and_then(|x| *x)
                        .ok_or("Row cannot be deleted without rowid")?;
                    rids.push(rid);
                }
                let id_list: Vec<String> = rids.iter().map(|id| id.to_string()).collect();
                let sql = format!(
                    "DELETE FROM {} WHERE rowid IN ({})",
                    quote_ident("sqlite", &snap.table_name),
                    id_list.join(", ")
                );
                if !apply {
                    return Ok((format!("{sql};"), 0));
                }
                let mut conn = open_sqlite_conn(&guard.file_path, false)?;
                let tx = conn.transaction().map_err(|e| e.to_string())?;
                let affected = tx.execute(&sql, []).map_err(|e| e.to_string())?;
                tx.commit().map_err(|e| e.to_string())?;
                guard.snapshots.clear();
                Ok((sql, affected as i64))
            }
            SessionBackend::ClickHouse(_) => {
                Err("Use ALTER TABLE ... DELETE WHERE ... in SQL Editor for ClickHouse".into())
            }
            SessionBackend::Plugin(p) => {
                let res = {
                    let lane = *p.browse_lane.lock().await;
                    p.process
                        .mutate_delete(lane, snapshot_id, &row_indices, apply)
                        .await
                };
                self.inspect_session_result(session_id, res).await
            }
        }
    }
}

fn build_adhoc_where(
    engine: &str,
    cols: &[DbColumnInfo],
    filters: &[DbFilterRule],
    match_any: bool,
) -> Result<String, String> {
    if filters.is_empty() {
        return Ok(String::new());
    }
    let mut parts = Vec::with_capacity(filters.len());
    for f in filters {
        let col = cols
            .get(f.column as usize)
            .ok_or("Filter column index out of range")?;
        let ident = quote_ident(engine, &col.name);
        let cond = match f.op {
            0 => format!("{ident} = {}", quote_sql_literal(&f.first)),
            1 => format!("{ident} <> {}", quote_sql_literal(&f.first)),
            2 => format!("{ident} < {}", quote_sql_literal(&f.first)),
            3 => format!("{ident} <= {}", quote_sql_literal(&f.first)),
            4 => format!("{ident} > {}", quote_sql_literal(&f.first)),
            5 => format!("{ident} >= {}", quote_sql_literal(&f.first)),
            6 => format!("{ident} LIKE {}", quote_sql_literal(&format!("%{}%", f.first))),
            7 => format!("{ident} LIKE {}", quote_sql_literal(&format!("{}%", f.first))),
            8 => format!("{ident} LIKE {}", quote_sql_literal(&format!("%{}", f.first))),
            9 => format!("{ident} IS NULL"),
            10 => format!("{ident} IS NOT NULL"),
            11 => format!(
                "{ident} BETWEEN {} AND {}",
                quote_sql_literal(&f.first),
                quote_sql_literal(&f.second)
            ),
            12 => format!("{ident} NOT LIKE {}", quote_sql_literal(&format!("%{}%", f.first))),
            _ => return Err("Invalid filter operator".into()),
        };
        parts.push(cond);
    }
    let joiner = if match_any { " OR " } else { " AND " };
    Ok(format!(" WHERE ({})", parts.join(joiner)))
}

fn build_adhoc_order(
    engine: &str,
    cols: &[DbColumnInfo],
    sorts: &[DbSortRule],
) -> Result<String, String> {
    if sorts.is_empty() {
        return Ok(String::new());
    }
    let mut parts = Vec::with_capacity(sorts.len());
    for s in sorts {
        let col = cols
            .get(s.column as usize)
            .ok_or("Sort column index out of range")?;
        let dir = if s.ascending { "ASC" } else { "DESC" };
        parts.push(format!("{} {dir}", quote_ident(engine, &col.name)));
    }
    Ok(format!(" ORDER BY {}", parts.join(", ")))
}

