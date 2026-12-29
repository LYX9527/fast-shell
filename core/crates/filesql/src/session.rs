use crate::arrow_convert::{append_record_batch_rows, format_arrow_type_label};
use crate::excel_loader::{
    escape_duck_str_literal, is_excel_file, list_workbook_sheets, load_excel_into_duckdb,
    quote_duck_ident,
};
use crate::json_ingest::{load_api_json_into_duckdb, load_db_result_into_duckdb};
use crate::types::{
    error_response_json, DbColumnInput, FederatedSourceKind, FileSqlColMeta, FileSqlQueryResult,
    FileSqlTableMeta, MountFileOptions, SessionRpcRequest, SessionRpcResponse,
    DEFAULT_PREVIEW_MAX_ROWS, HARD_CAP_PREVIEW_MAX_ROWS,
};
use duckdb::Connection;
use serde_json::Value as JsonValue;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, UNIX_EPOCH};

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

fn file_fingerprint(path: &Path) -> Option<(u64, u128)> {
    let meta = fs::metadata(path).ok()?;
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    Some((meta.len(), mtime))
}

fn read_magic_prefix(path: &Path) -> Result<[u8; 64], String> {
    let mut f = fs::File::open(path)
        .map_err(|e| format!("Failed to open '{}': {e}", path.display()))?;
    let mut buf = [0u8; 64];
    let _ = f
        .read(&mut buf)
        .map_err(|e| format!("Failed to read '{}': {e}", path.display()))?;
    Ok(buf)
}

fn read_parquet_tail_magic(path: &Path, len: u64) -> bool {
    use std::io::{Seek, SeekFrom};
    if len < 12 {
        return false;
    }
    let Ok(mut f) = fs::File::open(path) else {
        return false;
    };
    if f.seek(SeekFrom::End(-4)).is_err() {
        return false;
    }
    let mut tail = [0u8; 4];
    f.read_exact(&mut tail).is_ok() && &tail == b"PAR1"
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
            let _ = self.conn.execute_batch(&format!("DROP TABLE IF EXISTS {qint};"));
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

    fn inspect_relation_meta(&self, internal_name: &str) -> Result<(Vec<FileSqlColMeta>, usize), String> {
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

    /// Mounts a local file, SFTP-staged file, or S3-staged file into the persistent DuckDB session.
    /// Supports `.parquet`, `.csv`, `.tsv`, `.json`, `.jsonl`/`.ndjson`, and `.xlsx`/`.xls`/`.ods`.
    pub fn mount_file(&mut self, opts: MountFileOptions) -> Result<FileSqlTableMeta, String> {
        let trimmed_path = opts.path.trim();
        if trimmed_path.is_empty() {
            return Err("File path cannot be empty".into());
        }
        let path = Path::new(trimmed_path);
        if !path.is_file() {
            return Err(format!("Data file not found: '{}'", trimmed_path));
        }

        let kind = FederatedSourceKind::parse_opt(opts.source_kind.as_deref());
        let fp = file_fingerprint(path);
        let sheet_suffix = opts
            .sheet_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| format!("#sheet={s}"))
            .unwrap_or_default();
        let canonical_base = opts
            .display_source
            .as_deref()
            .filter(|_| kind == FederatedSourceKind::S3)
            .unwrap_or(trimmed_path);
        let canonical_key = format!("{}:{canonical_base}{sheet_suffix}", kind.as_str());

        let existing_idx = self
            .entries
            .iter()
            .position(|e| e.canonical_key == canonical_key);

        // Fast-path O(1) cache hit when local/SFTP file has not been modified on disk!
        if let Some(idx) = existing_idx {
            if !opts.owned_temp_file
                && fp.is_some()
                && self.entries[idx].file_fingerprint == fp
                && opts.preferred_alias.is_none()
            {
                return Ok(self.entries[idx].to_meta(idx + 1));
            }
        }

        let raw_stem = opts
            .preferred_alias
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| {
                let stem = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or("dataset");
                if let Some(sh) = opts
                    .sheet_name
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    format!("{stem}_{sh}")
                } else {
                    stem.to_string()
                }
            });
        let sanitized_base = sanitize_sql_identifier(&raw_stem, "dataset");
        let prefixed_desired = apply_source_prefix(&sanitized_base, kind);
        let semantic_alias = self.allocate_unique_semantic_alias(&prefixed_desired, existing_idx);

        let internal_id = self.next_internal_id;
        self.next_internal_id += 1;
        let internal_name = format!("__fs_src_{internal_id}");
        let qint = quote_duck_ident(&internal_name);

        let magic = read_magic_prefix(path)?;
        let file_len = fp.map(|(l, _)| l).unwrap_or(0);
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();

        let is_parquet = (file_len >= 12 && &magic[..4] == b"PAR1" && read_parquet_tail_magic(path, file_len))
            || matches!(ext.as_str(), "parquet" | "pq");

        let (is_view, format_label, columns, row_count, sheets, active_sheet) = if is_parquet {
            let create_sql = format!(
                "CREATE OR REPLACE VIEW {qint} AS SELECT * FROM read_parquet({});",
                escape_duck_str_literal(trimmed_path)
            );
            self.conn
                .execute_batch(&create_sql)
                .map_err(|e| format!("DuckDB Parquet mount failed for '{}': {e}", trimmed_path))?;
            let (cols, cnt) = self.inspect_relation_meta(&internal_name)?;
            (true, "Parquet".to_string(), cols, cnt, Vec::new(), None)
        } else if is_excel_file(path, &magic) {
            let excel = load_excel_into_duckdb(
                &self.conn,
                &internal_name,
                path,
                opts.sheet_name.as_deref(),
            )?;
            (
                false,
                "Excel".to_string(),
                excel.columns,
                excel.row_count,
                excel.sheets,
                Some(excel.active_sheet),
            )
        } else if matches!(ext.as_str(), "jsonl" | "ndjson") {
            if file_len == 0 {
                self.conn
                    .execute_batch(&format!("CREATE TABLE {qint} (\"empty\" VARCHAR);"))
                    .map_err(|e| e.to_string())?;
                (
                    false,
                    "JSONL".to_string(),
                    vec![FileSqlColMeta {
                        name: "empty".into(),
                        data_type: "VARCHAR".into(),
                    }],
                    0,
                    Vec::new(),
                    None,
                )
            } else {
                let create_sql = format!(
                    "CREATE OR REPLACE VIEW {qint} AS SELECT * FROM read_json_auto({}, maximum_object_size=67108864);",
                    escape_duck_str_literal(trimmed_path)
                );
                self.conn
                    .execute_batch(&create_sql)
                    .map_err(|e| format!("DuckDB JSONL mount failed for '{}': {e}", trimmed_path))?;
                let (cols, cnt) = self.inspect_relation_meta(&internal_name)?;
                (true, "JSONL".to_string(), cols, cnt, Vec::new(), None)
            }
        } else if ext == "json" || magic_looks_like_json(&magic) {
            let fmt_lbl = if magic_looks_like_ndjson(path, file_len) {
                "JSONL"
            } else {
                "JSON"
            };
            if file_len == 0 {
                self.conn
                    .execute_batch(&format!("CREATE TABLE {qint} (\"empty\" VARCHAR);"))
                    .map_err(|e| e.to_string())?;
                (
                    false,
                    fmt_lbl.to_string(),
                    vec![FileSqlColMeta {
                        name: "empty".into(),
                        data_type: "VARCHAR".into(),
                    }],
                    0,
                    Vec::new(),
                    None,
                )
            } else {
                let create_sql = format!(
                    "CREATE OR REPLACE VIEW {qint} AS SELECT * FROM read_json_auto({}, maximum_object_size=67108864);",
                    escape_duck_str_literal(trimmed_path)
                );
                match self
                    .conn
                    .execute_batch(&create_sql)
                    .map_err(|e| e.to_string())
                    .and_then(|_| self.inspect_relation_meta(&internal_name))
                {
                    Ok((cols, cnt)) => (true, fmt_lbl.to_string(), cols, cnt, Vec::new(), None),
                    Err(_) => {
                        let raw = fs::read_to_string(path)
                            .map_err(|e| format!("Failed to read JSON '{}': {e}", trimmed_path))?;
                        let _ = self.conn.execute_batch(&format!("DROP VIEW IF EXISTS {qint};"));
                        let stage = self.scratch_dir.join(format!("json_fallback_{internal_id}.ndjson"));
                        let _ = load_api_json_into_duckdb(&self.conn, &internal_name, &stage, &raw)?;
                        let (cols, cnt) = self.inspect_relation_meta(&internal_name)?;
                        (false, fmt_lbl.to_string(), cols, cnt, Vec::new(), None)
                    }
                }
            }
        } else if matches!(ext.as_str(), "tsv" | "tab") || magic_looks_like_tsv(&magic) {
            if file_len == 0 {
                self.conn
                    .execute_batch(&format!("CREATE TABLE {qint} (\"empty\" VARCHAR);"))
                    .map_err(|e| e.to_string())?;
                (
                    false,
                    "TSV".to_string(),
                    vec![FileSqlColMeta {
                        name: "empty".into(),
                        data_type: "VARCHAR".into(),
                    }],
                    0,
                    Vec::new(),
                    None,
                )
            } else {
                let create_sql = format!(
                    "CREATE OR REPLACE VIEW {qint} AS SELECT * FROM read_csv_auto({}, delim='\t', sample_size=20480);",
                    escape_duck_str_literal(trimmed_path)
                );
                self.conn
                    .execute_batch(&create_sql)
                    .map_err(|e| format!("DuckDB TSV mount failed for '{}': {e}", trimmed_path))?;
                let (cols, cnt) = self.inspect_relation_meta(&internal_name)?;
                (true, "TSV".to_string(), cols, cnt, Vec::new(), None)
            }
        } else if file_len == 0 {
            self.conn
                .execute_batch(&format!("CREATE TABLE {qint} (\"empty\" VARCHAR);"))
                .map_err(|e| e.to_string())?;
            (
                false,
                "CSV".to_string(),
                vec![FileSqlColMeta {
                    name: "empty".into(),
                    data_type: "VARCHAR".into(),
                }],
                0,
                Vec::new(),
                None,
            )
        } else {
            let create_sql = format!(
                "CREATE OR REPLACE VIEW {qint} AS SELECT * FROM read_csv_auto({}, sample_size=20480);",
                escape_duck_str_literal(trimmed_path)
            );
            self.conn
                .execute_batch(&create_sql)
                .map_err(|e| format!("DuckDB CSV mount failed for '{}': {e}", trimmed_path))?;
            let (cols, cnt) = self.inspect_relation_meta(&internal_name)?;
            (true, "CSV".to_string(), cols, cnt, Vec::new(), None)
        };

        let display_source = opts
            .display_source
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                path.file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(trimmed_path)
                    .to_string()
            });
        let logical_path = if kind == FederatedSourceKind::S3 {
            opts.display_source
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| trimmed_path.to_string())
        } else {
            trimmed_path.to_string()
        };

        let new_entry = MountedSourceEntry {
            internal_id,
            is_view,
            source_kind: kind,
            canonical_key,
            file_fingerprint: fp,
            owned_temp_path: opts.owned_temp_file.then(|| PathBuf::from(trimmed_path)),
            semantic_alias,
            bound_views: Vec::new(),
            file_path: logical_path,
            display_source,
            format: format_label,
            columns,
            row_count,
            sheets,
            active_sheet,
        };

        let final_idx = if let Some(idx) = existing_idx {
            let old = std::mem::replace(&mut self.entries[idx], new_entry);
            self.drop_entry_backing(&old);
            idx
        } else {
            self.entries.push(new_entry);
            self.entries.len() - 1
        };

        self.rebind_all_views()?;
        Ok(self.entries[final_idx].to_meta(final_idx + 1))
    }

    /// Mounts an API Workbench JSON / NDJSON response body as an `api_<name>` DuckDB table.
    pub fn mount_api_json(
        &mut self,
        name_hint: &str,
        json_body: &str,
        display_source: Option<String>,
    ) -> Result<FileSqlTableMeta, String> {
        let clean_base = sanitize_sql_identifier(name_hint, "response");
        let prefixed = apply_source_prefix(&clean_base, FederatedSourceKind::Api);
        let canonical_key = format!("api:{prefixed}");
        let existing_idx = self
            .entries
            .iter()
            .position(|e| e.canonical_key.eq_ignore_ascii_case(&canonical_key));
        let semantic_alias = self.allocate_unique_semantic_alias(&prefixed, existing_idx);

        let internal_id = self.next_internal_id;
        self.next_internal_id += 1;
        let internal_name = format!("__fs_src_{internal_id}");
        let stage_path = self.scratch_dir.join(format!("api_{internal_id}.ndjson"));

        let row_cnt = load_api_json_into_duckdb(&self.conn, &internal_name, &stage_path, json_body)?;
        let (columns, verified_cnt) = self.inspect_relation_meta(&internal_name)?;

        let disp = display_source
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("API · {}", name_hint.trim()));

        let new_entry = MountedSourceEntry {
            internal_id,
            is_view: false,
            source_kind: FederatedSourceKind::Api,
            canonical_key,
            file_fingerprint: None,
            owned_temp_path: None,
            semantic_alias: semantic_alias.clone(),
            bound_views: Vec::new(),
            file_path: format!("api://{semantic_alias}"),
            display_source: disp,
            format: "API JSON".into(),
            columns,
            row_count: verified_cnt.max(row_cnt),
            sheets: Vec::new(),
            active_sheet: None,
        };

        let final_idx = if let Some(idx) = existing_idx {
            let old = std::mem::replace(&mut self.entries[idx], new_entry);
            self.drop_entry_backing(&old);
            idx
        } else {
            self.entries.push(new_entry);
            self.entries.len() - 1
        };

        self.rebind_all_views()?;
        Ok(self.entries[final_idx].to_meta(final_idx + 1))
    }

    /// Mounts a Database (SQL / ClickHouse / MongoDB) query result set as a `db_<name>` DuckDB table,
    /// preserving column names and numeric / boolean / date / timestamp / text types.
    pub fn mount_db_result(
        &mut self,
        name_hint: &str,
        columns: &[DbColumnInput],
        rows: &[Vec<JsonValue>],
        display_source: Option<String>,
    ) -> Result<FileSqlTableMeta, String> {
        let clean_base = sanitize_sql_identifier(name_hint, "query");
        let prefixed = apply_source_prefix(&clean_base, FederatedSourceKind::Db);
        let canonical_key = format!("db:{prefixed}");
        let existing_idx = self
            .entries
            .iter()
            .position(|e| e.canonical_key.eq_ignore_ascii_case(&canonical_key));
        let semantic_alias = self.allocate_unique_semantic_alias(&prefixed, existing_idx);

        let internal_id = self.next_internal_id;
        self.next_internal_id += 1;
        let internal_name = format!("__fs_src_{internal_id}");

        let (col_metas, row_count) =
            load_db_result_into_duckdb(&self.conn, &internal_name, columns, rows)?;

        let disp = display_source
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("DB · {}", name_hint.trim()));

        let new_entry = MountedSourceEntry {
            internal_id,
            is_view: false,
            source_kind: FederatedSourceKind::Db,
            canonical_key,
            file_fingerprint: None,
            owned_temp_path: None,
            semantic_alias: semantic_alias.clone(),
            bound_views: Vec::new(),
            file_path: format!("db://{semantic_alias}"),
            display_source: disp,
            format: "DB Result".into(),
            columns: col_metas,
            row_count,
            sheets: Vec::new(),
            active_sheet: None,
        };

        let final_idx = if let Some(idx) = existing_idx {
            let old = std::mem::replace(&mut self.entries[idx], new_entry);
            self.drop_entry_backing(&old);
            idx
        } else {
            self.entries.push(new_entry);
            self.entries.len() - 1
        };

        self.rebind_all_views()?;
        Ok(self.entries[final_idx].to_meta(final_idx + 1))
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

    /// Synchronizes a list of local/SFTP file paths with the session without disturbing
    /// already-mounted S3 / API / DB federated tables! Unchanged files are O(1) cache hits.
    pub fn sync_local_files(&mut self, file_paths: &[String]) -> Result<(), String> {
        let mut desired_paths: Vec<String> = Vec::new();
        let mut desired_set: HashSet<String> = HashSet::new();
        for raw in file_paths {
            let p = raw.trim();
            if !p.is_empty() && desired_set.insert(p.to_string()) {
                desired_paths.push(p.to_string());
            }
        }

        // Remove local/sftp entries that are no longer in `file_paths` (preserving S3, API, DB entries!)
        let mut i = 0;
        let mut removed_any = false;
        while i < self.entries.len() {
            let is_local_or_sftp = matches!(
                self.entries[i].source_kind,
                FederatedSourceKind::Local | FederatedSourceKind::Sftp
            );
            if is_local_or_sftp && !desired_set.contains(&self.entries[i].file_path) {
                let removed = self.entries.remove(i);
                self.drop_entry_backing(&removed);
                removed_any = true;
            } else {
                i += 1;
            }
        }
        if removed_any {
            self.rebind_all_views()?;
        }

        for fp in desired_paths {
            self.mount_file(MountFileOptions {
                path: fp,
                preferred_alias: None,
                source_kind: Some("local".into()),
                display_source: None,
                sheet_name: None,
                owned_temp_file: false,
            })?;
        }
        Ok(())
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

        let (mut out, bytes, mut i) = (String::with_capacity(sql.len() + 32), sql.as_bytes(), 0usize);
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
            let first = self
                .entries
                .first()
                .ok_or_else(|| "Provide a SQL query or mount at least one data source".to_string())?;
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

fn magic_looks_like_json(magic: &[u8]) -> bool {
    let s = String::from_utf8_lossy(magic);
    let t = s.trim_start_matches('\u{feff}').trim_start();
    t.starts_with('[') || t.starts_with('{')
}

fn magic_looks_like_ndjson(path: &Path, len: u64) -> bool {
    if len == 0 {
        return false;
    }
    let Ok(mut f) = fs::File::open(path) else {
        return false;
    };
    let mut buf = vec![0u8; (len as usize).min(4096)];
    let Ok(n) = f.read(&mut buf) else {
        return false;
    };
    let s = String::from_utf8_lossy(&buf[..n]);
    let mut lines = s
        .trim_start_matches('\u{feff}')
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty());
    let Some(first) = lines.next() else {
        return false;
    };
    let Some(second) = lines.next() else {
        return false;
    };
    first.starts_with('{') && first.ends_with('}') && second.starts_with('{')
}

fn magic_looks_like_tsv(magic: &[u8]) -> bool {
    let s = String::from_utf8_lossy(magic);
    s.lines()
        .next()
        .is_some_and(|line| line.contains('\t') && !line.contains(','))
}
