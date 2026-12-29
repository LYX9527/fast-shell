mod mount;

use crate::arrow_convert::{append_record_batch_rows, format_arrow_type_label};
use crate::excel_loader::{escape_duck_str_literal, list_workbook_sheets, quote_duck_ident};
use crate::types::{
    error_response_json, FederatedSourceKind, FileSqlColMeta, FileSqlQueryResult, FileSqlTableMeta,
    MountFileOptions, SessionRpcRequest, SessionRpcResponse, DEFAULT_PREVIEW_MAX_ROWS,
    HARD_CAP_PREVIEW_MAX_ROWS,
};
use duckdb::Connection;
use serde_json::Value as JsonValue;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

static SESSION_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug)]
struct MountedSourceEntry {
    internal_id: u64,
    is_view: bool,
    source_kind: FederatedSourceKind,
    canonical_key: String,
    file_fingerprint: Option<(u64, u128)>,
    owned_temp_path: Option<PathBuf>,
    semantic_alias: String,
    bound_views: Vec<String>,
    file_path: String,
    display_source: String,
    format: String,
    columns: Vec<FileSqlColMeta>,
    row_count: usize,
    sheets: Vec<String>,
    active_sheet: Option<String>,
}

impl MountedSourceEntry {
    fn internal_name(&self) -> String {
        format!("__fs_src_{}", self.internal_id)
    }

    fn to_meta(&self, ordinal: usize) -> FileSqlTableMeta {
        FileSqlTableMeta {
            ordinal,
            alias: self.semantic_alias.clone(),
            file_alias: format!("file_{ordinal}"),
            short_alias: format!("t{ordinal}"),
            aliases: self.bound_views.clone(),
            source_kind: self.source_kind.as_str().to_string(),
            file_path: self.file_path.clone(),
            display_source: self.display_source.clone(),
            format: self.format.clone(),
            columns: self.columns.clone(),
            row_count_hint: Some(self.row_count),
            sheets: self.sheets.clone(),
            active_sheet: self.active_sheet.clone(),
        }
    }
}

/// Persistent session-scoped embedded DuckDB analytical & cross-source federation engine.
pub struct FederatedDuckSession {
    conn: Connection,
    scratch_dir: PathBuf,
    next_internal_id: u64,
    entries: Vec<MountedSourceEntry>,
}

impl Drop for FederatedDuckSession {
    fn drop(&mut self) {
        for entry in &self.entries {
            if let Some(p) = &entry.owned_temp_path {
                let _ = fs::remove_file(p);
            }
        }
        let _ = fs::remove_dir_all(&self.scratch_dir);
    }
}

pub fn sanitize_sql_identifier(raw: &str, fallback: &str) -> String {
    let mut cleaned = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            cleaned.push(ch);
        } else if !cleaned.ends_with('_') {
            cleaned.push('_');
        }
    }
    let trimmed = cleaned.trim_matches('_');
    let base = if trimmed.is_empty() {
        fallback.to_string()
    } else if trimmed.as_bytes()[0].is_ascii_digit() {
        format!("t_{trimmed}")
    } else {
        trimmed.to_string()
    };
    base.chars().take(64).collect()
}

fn apply_source_prefix(base_ident: &str, kind: FederatedSourceKind) -> String {
    let lower = base_ident.to_ascii_lowercase();
    match kind {
        FederatedSourceKind::S3 => {
            if lower.starts_with("s3_") {
                base_ident.to_string()
            } else {
                format!("s3_{base_ident}")
            }
        }
        FederatedSourceKind::Api => {
            if lower.starts_with("api_") {
                base_ident.to_string()
            } else {
                format!("api_{base_ident}")
            }
        }
        FederatedSourceKind::Db => {
            if lower.starts_with("db_") {
                base_ident.to_string()
            } else {
                format!("db_{base_ident}")
            }
        }
        FederatedSourceKind::Local | FederatedSourceKind::Sftp => base_ident.to_string(),
    }
}

impl FederatedDuckSession {
    pub fn new() -> Result<Self, String> {
        let sid = SESSION_COUNTER.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let scratch_dir = std::env::temp_dir()
            .join("fastshell-duckdb")
            .join(format!("p{pid}_s{sid}"));
        fs::create_dir_all(&scratch_dir)
            .map_err(|e| format!("Failed to create DuckDB scratch directory: {e}"))?;

        let conn = Connection::open_in_memory()
            .map_err(|e| format!("Failed to initialize embedded DuckDB engine: {e}"))?;

        let spill_dir = scratch_dir.join("spill");
        let _ = fs::create_dir_all(&spill_dir);
        let _ = conn.execute_batch(&format!(
            "SET temp_directory = {};",
            escape_duck_str_literal(&spill_dir.to_string_lossy())
        ));

        Ok(Self {
            conn,
            scratch_dir,
            next_internal_id: 1,
            entries: Vec::new(),
        })
    }

    pub fn scratch_dir(&self) -> &Path {
        &self.scratch_dir
    }

    pub fn list_tables(&self) -> Vec<FileSqlTableMeta> {
        self.entries
            .iter()
            .enumerate()
            .map(|(idx, e)| e.to_meta(idx + 1))
            .collect()
    }

    fn allocate_unique_semantic_alias(
        &self,
        desired: &str,
        replacing_index: Option<usize>,
    ) -> String {
        let mut used = HashSet::with_capacity(self.entries.len());
        for (idx, e) in self.entries.iter().enumerate() {
            if Some(idx) != replacing_index {
                used.insert(e.semantic_alias.to_ascii_lowercase());
            }
        }
        if !used.contains(&desired.to_ascii_lowercase()) {
            return desired.to_string();
        }
        let mut seq = 2usize;
        loop {
            let cand = format!("{desired}_{seq}");
            if !used.contains(&cand.to_ascii_lowercase()) {
                return cand;
            }
            seq += 1;
        }
    }

    fn drop_entry_backing(&self, entry: &MountedSourceEntry) {
        for v in &entry.bound_views {
            let _ = self
                .conn
                .execute_batch(&format!("DROP VIEW IF EXISTS {};", quote_duck_ident(v)));
        }
        let qint = quote_duck_ident(&entry.internal_name());
        if entry.is_view {
            let _ = self.conn.execute_batch(&format!("DROP VIEW IF EXISTS {qint};"));
        } else {
            let _ = self
                .conn
                .execute_batch(&format!("DROP TABLE IF EXISTS {qint};"));
        }
        if let Some(p) = &entry.owned_temp_path {
            let _ = fs::remove_file(p);
        }
    }

    fn rebind_all_views(&mut self) -> Result<(), String> {
        // First drop all previously bound views so ordinal shifts (`file_1`, `t1`) never leave stale aliases
        for entry in &mut self.entries {
            for v in entry.bound_views.drain(..) {
                let _ = self
                    .conn
                    .execute_batch(&format!("DROP VIEW IF EXISTS {};", quote_duck_ident(&v)));
            }
        }

        let reserved_semantics: HashSet<String> = self
            .entries
            .iter()
            .map(|e| e.semantic_alias.to_ascii_lowercase())
            .collect();

        for idx in 0..self.entries.len() {
            let ordinal = idx + 1;
            let internal = self.entries[idx].internal_name();
            let qint = quote_duck_ident(&internal);
            let semantic = self.entries[idx].semantic_alias.clone();
            let file_alias = format!("file_{ordinal}");
            let short_alias = format!("t{ordinal}");

            let mut bound = Vec::with_capacity(3);

            // 1. Primary semantic view
            self.conn
                .execute_batch(&format!(
                    "CREATE OR REPLACE VIEW {} AS SELECT * FROM {qint};",
                    quote_duck_ident(&semantic)
                ))
                .map_err(|e| format!("Failed to bind view '{}': {e}", semantic))?;
            bound.push(semantic.clone());

            // 2. Positional `file_N` view
            let file_lower = file_alias.to_ascii_lowercase();
            if !semantic.eq_ignore_ascii_case(&file_alias)
                && !reserved_semantics.contains(&file_lower)
            {
                self.conn
                    .execute_batch(&format!(
                        "CREATE OR REPLACE VIEW {} AS SELECT * FROM {qint};",
                        quote_duck_ident(&file_alias)
                    ))
                    .map_err(|e| format!("Failed to bind view '{}': {e}", file_alias))?;
                bound.push(file_alias);
            } else if semantic.eq_ignore_ascii_case(&file_alias) {
                // Already bound as semantic alias
            }

            // 3. Positional `tN` view
            let short_lower = short_alias.to_ascii_lowercase();
            if !semantic.eq_ignore_ascii_case(&short_alias)
                && !file_lower.eq(&short_lower)
                && !reserved_semantics.contains(&short_lower)
            {
                self.conn
                    .execute_batch(&format!(
                        "CREATE OR REPLACE VIEW {} AS SELECT * FROM {qint};",
                        quote_duck_ident(&short_alias)
                    ))
                    .map_err(|e| format!("Failed to bind view '{}': {e}", short_alias))?;
                bound.push(short_alias);
            }

            self.entries[idx].bound_views = bound;
        }
        Ok(())
    }

    fn inspect_relation_meta(
        &self,
        internal_name: &str,
    ) -> Result<(Vec<FileSqlColMeta>, usize), String> {
        let qint = quote_duck_ident(internal_name);
        let mut cols = Vec::new();

        // Discover native DuckDB column names & logical types via DESCRIBE
        if let Ok(mut stmt) = self.conn.prepare(&format!("DESCRIBE SELECT * FROM {qint};")) {
            if let Ok(mut rows) = stmt.query([]) {
                while let Ok(Some(r)) = rows.next() {
                    let name: String = r.get(0).unwrap_or_default();
                    let dtype: String = r.get(1).unwrap_or_else(|_| "VARCHAR".into());
                    if !name.is_empty() {
                        cols.push(FileSqlColMeta {
                            name,
                            data_type: dtype,
                        });
                    }
                }
            }
        }

        if cols.is_empty() {
            let mut stmt = self
                .conn
                .prepare(&format!("SELECT * FROM {qint} LIMIT 0;"))
                .map_err(|e| format!("DuckDB schema probe failed: {e}"))?;
            let arrow = stmt
                .query_arrow([])
                .map_err(|e| format!("DuckDB Arrow schema probe failed: {e}"))?;
            let schema = arrow.get_schema();
            for field in schema.fields() {
                cols.push(FileSqlColMeta {
                    name: field.name().clone(),
                    data_type: format_arrow_type_label(field.data_type()),
                });
            }
        }

        let row_count: i64 = self
            .conn
            .query_row(&format!("SELECT COUNT(*) FROM {qint};"), [], |r| r.get(0))
            .map_err(|e| format!("DuckDB COUNT(*) failed: {e}"))?;

        Ok((cols, row_count.max(0) as usize))
    }

    /// Unmounts a source matching `semantic_alias`, `file_N`, `tN`, or `file_path`.
    pub fn unmount(&mut self, target: &str) -> Result<Vec<FileSqlTableMeta>, String> {
        let needle = target.trim();
        if needle.is_empty() {
            return Ok(self.list_tables());
        }
        let pos = self.entries.iter().position(|e| {
            e.semantic_alias.eq_ignore_ascii_case(needle)
                || e.file_path == needle
                || e.bound_views.iter().any(|v| v.eq_ignore_ascii_case(needle))
        });
        if let Some(idx) = pos {
            let removed = self.entries.remove(idx);
            self.drop_entry_backing(&removed);
            self.rebind_all_views()?;
        }
        Ok(self.list_tables())
    }

    /// Clears all mounted sources from the session.
    pub fn clear(&mut self) {
        let drained: Vec<MountedSourceEntry> = self.entries.drain(..).collect();
        for entry in drained {
            self.drop_entry_backing(&entry);
        }
    }

    fn rewrite_sql_file_literals(&mut self, sql: &str) -> Result<String, String> {
        let mut path_to_alias: HashMap<String, String> = HashMap::new();
        for entry in &self.entries {
            path_to_alias.insert(entry.file_path.clone(), entry.semantic_alias.clone());
            if let Some(fname) = Path::new(&entry.file_path)
                .file_name()
                .and_then(|s| s.to_str())
            {
                path_to_alias
                    .entry(fname.to_string())
                    .or_insert_with(|| entry.semantic_alias.clone());
            }
        }

        let (mut out, bytes, mut i) = (
            String::with_capacity(sql.len() + 32),
            sql.as_bytes(),
            0usize,
        );
        while i < bytes.len() {
            if bytes[i] == b'\'' {
                i += 1;
                let mut lit = String::new();
                while i < bytes.len() {
                    if bytes[i] == b'\'' {
                        if bytes.get(i + 1) == Some(&b'\'') {
                            lit.push('\'');
                            i += 2;
                            continue;
                        }
                        i += 1;
                        break;
                    }
                    if let Some(ch) = sql[i..].chars().next() {
                        lit.push(ch);
                        i += ch.len_utf8();
                    } else {
                        break;
                    }
                }
                let lower = lit.to_ascii_lowercase();
                let is_data_ext = [
                    ".parquet", ".pq", ".csv", ".tsv", ".json", ".jsonl", ".ndjson", ".xlsx",
                    ".xls", ".xlsm", ".xlsb", ".ods",
                ]
                .iter()
                .any(|ext| lower.ends_with(ext));

                if is_data_ext && (path_to_alias.contains_key(&lit) || Path::new(&lit).is_file()) {
                    let alias = if let Some(existing) = path_to_alias.get(&lit) {
                        existing.clone()
                    } else {
                        let meta = self.mount_file(MountFileOptions {
                            path: lit.clone(),
                            preferred_alias: None,
                            source_kind: Some("local".into()),
                            display_source: None,
                            sheet_name: None,
                            owned_temp_file: false,
                        })?;
                        path_to_alias.insert(lit.clone(), meta.alias.clone());
                        meta.alias
                    };
                    out.push_str(&quote_duck_ident(&alias));
                } else {
                    out.push_str(&escape_duck_str_literal(&lit));
                }
            } else if let Some(ch) = sql[i..].chars().next() {
                out.push(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
        }
        Ok(out)
    }

    /// Executes an ad-hoc federated SQL query across all mounted sources in this DuckDB session.
    /// Zero load-time truncation: aggregations (`COUNT`, `SUM`, `AVG`, `GROUP BY`, `JOIN`) run on
    /// 100% of rows; only the final output preview rows returned to UI are bounded by `max_rows`.
    pub fn query(
        &mut self,
        sql: &str,
        max_rows: Option<usize>,
    ) -> Result<FileSqlQueryResult, String> {
        let started = Instant::now();
        let preview_cap = max_rows
            .unwrap_or(DEFAULT_PREVIEW_MAX_ROWS)
            .clamp(1, HARD_CAP_PREVIEW_MAX_ROWS);

        let effective_sql = if sql.trim().is_empty() {
            let first = self.entries.first().ok_or_else(|| {
                "Provide a SQL query or mount at least one data source".to_string()
            })?;
            format!(
                "SELECT * FROM {} LIMIT {preview_cap}",
                quote_duck_ident(&first.semantic_alias)
            )
        } else {
            sql.trim().trim_end_matches(';').trim().to_string()
        };

        if effective_sql.is_empty() {
            return Err("SQL query cannot be empty".into());
        }

        let rewritten = self.rewrite_sql_file_literals(&effective_sql)?;

        let mut stmt = self
            .conn
            .prepare(&rewritten)
            .map_err(|e| format!("DuckDB SQL error: {e}"))?;

        let mut arrow_stream = stmt
            .query_arrow([])
            .map_err(|e| format!("DuckDB query execution failed: {e}"))?;

        let mut rows: Vec<Vec<JsonValue>> = Vec::new();
        let mut truncated = false;
        let mut columns: Vec<String> = Vec::new();
        let mut column_types: Vec<FileSqlColMeta> = Vec::new();
        let mut schema_populated = false;

        while let Some(batch) = arrow_stream.next() {
            if !schema_populated {
                let schema = batch.schema();
                for f in schema.fields() {
                    columns.push(f.name().clone());
                    column_types.push(FileSqlColMeta {
                        name: f.name().clone(),
                        data_type: format_arrow_type_label(f.data_type()),
                    });
                }
                schema_populated = true;
            }
            let batch_rows = batch.num_rows();
            if batch_rows == 0 {
                continue;
            }
            if rows.len() >= preview_cap {
                truncated = true;
                break;
            }
            let remaining = preview_cap - rows.len();
            if batch_rows > remaining {
                append_record_batch_rows(&batch, remaining, &mut rows)?;
                truncated = true;
                break;
            } else {
                append_record_batch_rows(&batch, batch_rows, &mut rows)?;
            }
        }

        if !schema_populated {
            let schema = arrow_stream.get_schema();
            for f in schema.fields() {
                columns.push(f.name().clone());
                column_types.push(FileSqlColMeta {
                    name: f.name().clone(),
                    data_type: format_arrow_type_label(f.data_type()),
                });
            }
        }

        Ok(FileSqlQueryResult {
            columns,
            column_types,
            rows,
            tables: self.list_tables(),
            elapsed_ms: started.elapsed().as_millis() as u64,
            truncated,
            result_truncated: truncated,
            affected_rows: None,
        })
    }

    /// Handles a JSON-encoded RPC command (shared by macOS Swift C-FFI and Tauri IPC).
    pub fn handle_rpc_json(&mut self, request_json: &str) -> String {
        let req: SessionRpcRequest = match serde_json::from_str(request_json) {
            Ok(r) => r,
            Err(e) => return error_response_json(format!("Invalid FileSQL RPC payload: {e}")),
        };
        match req {
            SessionRpcRequest::MountFile {
                path,
                preferred_alias,
                source_kind,
                display_source,
                sheet_name,
                owned_temp_file,
            } => match self.mount_file(MountFileOptions {
                path,
                preferred_alias,
                source_kind,
                display_source,
                sheet_name,
                owned_temp_file,
            }) {
                Ok(meta) => serde_json::to_string(&SessionRpcResponse::success(meta))
                    .unwrap_or_else(|e| error_response_json(e.to_string())),
                Err(e) => error_response_json(e),
            },
            SessionRpcRequest::MountApiJson {
                name,
                json_body,
                display_source,
            } => match self.mount_api_json(&name, &json_body, display_source) {
                Ok(meta) => serde_json::to_string(&SessionRpcResponse::success(meta))
                    .unwrap_or_else(|e| error_response_json(e.to_string())),
                Err(e) => error_response_json(e),
            },
            SessionRpcRequest::MountDbResult {
                name,
                columns,
                rows,
                display_source,
            } => match self.mount_db_result(&name, &columns, &rows, display_source) {
                Ok(meta) => serde_json::to_string(&SessionRpcResponse::success(meta))
                    .unwrap_or_else(|e| error_response_json(e.to_string())),
                Err(e) => error_response_json(e),
            },
            SessionRpcRequest::Unmount { alias } => match self.unmount(&alias) {
                Ok(tables) => serde_json::to_string(&SessionRpcResponse::success(tables))
                    .unwrap_or_else(|e| error_response_json(e.to_string())),
                Err(e) => error_response_json(e),
            },
            SessionRpcRequest::Clear => {
                self.clear();
                serde_json::to_string(&SessionRpcResponse::success(Vec::<FileSqlTableMeta>::new()))
                    .unwrap_or_else(|e| error_response_json(e.to_string()))
            }
            SessionRpcRequest::ListTables => {
                serde_json::to_string(&SessionRpcResponse::success(self.list_tables()))
                    .unwrap_or_else(|e| error_response_json(e.to_string()))
            }
            SessionRpcRequest::ListExcelSheets { path } => {
                match list_workbook_sheets(Path::new(path.trim())) {
                    Ok(sheets) => serde_json::to_string(&SessionRpcResponse::success(sheets))
                        .unwrap_or_else(|e| error_response_json(e.to_string())),
                    Err(e) => error_response_json(e),
                }
            }
            SessionRpcRequest::Query {
                sql,
                max_rows,
                sync_files,
            } => {
                if let Some(files) = sync_files {
                    if let Err(e) = self.sync_local_files(&files) {
                        return error_response_json(e);
                    }
                }
                match self.query(&sql, max_rows) {
                    Ok(res) => serde_json::to_string(&SessionRpcResponse::success(res))
                        .unwrap_or_else(|e| error_response_json(e.to_string())),
                    Err(e) => error_response_json(e),
                }
            }
        }
    }
}
