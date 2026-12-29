use super::{apply_source_prefix, sanitize_sql_identifier, FederatedDuckSession, MountedSourceEntry};
use crate::excel_loader::{
    escape_duck_str_literal, is_excel_file, load_excel_into_duckdb, quote_duck_ident,
};
use crate::json_ingest::{load_api_json_into_duckdb, load_db_result_into_duckdb};
use crate::types::{
    DbColumnInput, FederatedSourceKind, FileSqlColMeta, FileSqlTableMeta, MountFileOptions,
};
use serde_json::Value as JsonValue;
use std::collections::HashSet;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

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
    let mut f =
        fs::File::open(path).map_err(|e| format!("Failed to open '{}': {e}", path.display()))?;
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

impl FederatedDuckSession {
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

        let is_parquet = (file_len >= 12
            && &magic[..4] == b"PAR1"
            && read_parquet_tail_magic(path, file_len))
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
                self.conn.execute_batch(&create_sql).map_err(|e| {
                    format!("DuckDB JSONL mount failed for '{}': {e}", trimmed_path)
                })?;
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
                        let stage = self
                            .scratch_dir
                            .join(format!("json_fallback_{internal_id}.ndjson"));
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

        let row_cnt =
            load_api_json_into_duckdb(&self.conn, &internal_name, &stage_path, json_body)?;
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
}
