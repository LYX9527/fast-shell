//! High-level RPC Operations for `SqlEngineProcess` (`DataPluginWire` v4).

use super::{
    decode_query_result, BatchCellEditItem, DbColumnInfo, DbDdlInfo, DbFilterRule, DbObjectEntry,
    DbQueryResult, DbSortRule, DbTablePage, InsertColumnAssignment, SqlConnectParams,
    SqlEngineProcess, WireReader, WireWriter, OP_APPLY_BATCH_EDIT, OP_APPLY_BATCH_INSERT,
    OP_APPLY_DELETE, OP_APPLY_EDIT, OP_APPLY_INSERT, OP_COLUMNS, OP_CONNECT, OP_DATABASE_PAGE,
    OP_DDL, OP_EXECUTE, OP_MANAGE_INDEX_OR_FK, OP_OBJECT_PAGE, OP_PLAN_BATCH_EDIT,
    OP_PLAN_BATCH_INSERT, OP_PLAN_DELETE, OP_PLAN_EDIT, OP_PLAN_INSERT, OP_QUERY_EX,
    OP_TABLE_DATA, OP_TABLE_STRUCTURE, OP_TX_CONTROL,
};
use std::sync::atomic::AtomicU32;

impl SqlEngineProcess {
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
            let raw = self
                .request(lane_id, OP_DATABASE_PAGE, &w.into_bytes())
                .await?;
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
            let raw = self
                .request(lane_id, OP_OBJECT_PAGE, &w.into_bytes())
                .await?;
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

    #[allow(clippy::too_many_arguments)]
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

    #[allow(clippy::too_many_arguments)]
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
        let apply_raw = self
            .request(browse_lane_id, OP_APPLY_INSERT, &payload)
            .await?;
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
        let apply_raw = self
            .request(browse_lane_id, OP_APPLY_DELETE, &payload)
            .await?;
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
