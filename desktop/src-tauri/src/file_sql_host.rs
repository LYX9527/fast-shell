//! Built-In `FileSQL` Zero-Import Analytical Engine (`file_sql_host.rs`):
//! - Runs SQL analytics over local or SFTP-downloaded `.parquet`, `.csv`, `.tsv`, `.json`, `.jsonl`/`.ndjson`
//!   inside an ephemeral in-memory `rusqlite` database
//! - Automatically rewrites `FROM 'path/to/file.parquet'` or `JOIN 'other.csv'` to sanitized virtual table aliases.

use crate::file_sql_loaders::{detect_file_format, load_delimited_into_sqlite, load_json_into_sqlite};
use crate::parquet_reader::load_parquet_into_sqlite;
use crate::terminal_ssh::TerminalManager;
use rusqlite::{types::ValueRef, Connection as SqliteConn};
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

pub(crate) const MAX_FILESQL_LOAD_ROWS: usize = 250_000;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSqlColMeta {
    pub name: String,
    pub data_type: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSqlTableMeta {
    pub alias: String,
    pub file_path: String,
    pub format: String,
    pub columns: Vec<FileSqlColMeta>,
    pub row_count_hint: Option<usize>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSqlQueryResult {
    pub columns: Vec<String>,
    pub rows: Vec<Vec<serde_json::Value>>,
    pub tables: Vec<FileSqlTableMeta>,
    pub elapsed_ms: u64,
    pub truncated: bool,
}

pub(crate) fn quote_sqlite_ident(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

fn derive_unique_alias(file_path: &str, used: &mut HashSet<String>) -> String {
    let stem = Path::new(file_path).file_stem().and_then(|s| s.to_str()).unwrap_or("dataset");
    let mut base = String::with_capacity(stem.len());
    for ch in stem.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' {
            base.push(ch);
        } else if !base.ends_with('_') {
            base.push('_');
        }
    }
    let trimmed = base.trim_matches('_');
    let mut cand = if trimmed.is_empty() {
        "dataset".to_string()
    } else if trimmed.as_bytes()[0].is_ascii_digit() {
        format!("t_{trimmed}")
    } else {
        trimmed.to_string()
    };
    if !used.insert(cand.to_ascii_lowercase()) {
        let mut seq = 2usize;
        loop {
            let next = format!("{cand}_{seq}");
            if used.insert(next.to_ascii_lowercase()) {
                cand = next;
                break;
            }
            seq += 1;
        }
    }
    cand
}

fn load_single_file(
    conn: &SqliteConn,
    file_path: &str,
    alias: &str,
    positional_alias: Option<&str>,
) -> Result<FileSqlTableMeta, String> {
    let p = Path::new(file_path);
    let bytes = fs::read(p).map_err(|e| format!("Failed to read '{}': {e}", file_path))?;
    let fmt = detect_file_format(p, &bytes);
    let (columns, row_cnt) = match fmt {
        "parquet" => {
            let (cols, cnt) = load_parquet_into_sqlite(conn, alias, &bytes, MAX_FILESQL_LOAD_ROWS)?;
            (cols.into_iter().map(|(name, data_type)| FileSqlColMeta { name, data_type }).collect(), cnt)
        }
        "tsv" => load_delimited_into_sqlite(conn, alias, &String::from_utf8_lossy(&bytes), b'\t')?,
        "json" => load_json_into_sqlite(conn, alias, &String::from_utf8_lossy(&bytes), false)?,
        "jsonl" => load_json_into_sqlite(conn, alias, &String::from_utf8_lossy(&bytes), true)?,
        _ => load_delimited_into_sqlite(conn, alias, &String::from_utf8_lossy(&bytes), b',')?,
    };
    if let Some(pos_alias) = positional_alias.filter(|pa| !pa.eq_ignore_ascii_case(alias)) {
        let _ = conn.execute_batch(&format!(
            "CREATE VIEW IF NOT EXISTS {} AS SELECT * FROM {};",
            quote_sqlite_ident(pos_alias),
            quote_sqlite_ident(alias)
        ));
    }
    Ok(FileSqlTableMeta {
        alias: alias.to_string(),
        file_path: file_path.to_string(),
        format: fmt.to_string(),
        columns,
        row_count_hint: Some(row_cnt),
    })
}

fn rewrite_sql_file_literals(
    sql: &str,
    conn: &SqliteConn,
    path_to_alias: &mut HashMap<String, String>,
    used_aliases: &mut HashSet<String>,
    tables: &mut Vec<FileSqlTableMeta>,
) -> Result<String, String> {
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
            let is_data = [".parquet", ".pq", ".csv", ".tsv", ".json", ".jsonl", ".ndjson"]
                .iter()
                .any(|ext| lower.ends_with(ext));
            if is_data && (path_to_alias.contains_key(&lit) || Path::new(&lit).is_file()) {
                let alias = if let Some(existing) = path_to_alias.get(&lit) {
                    existing.clone()
                } else {
                    let a = derive_unique_alias(&lit, used_aliases);
                    let meta = load_single_file(conn, &lit, &a, None)?;
                    path_to_alias.insert(lit.clone(), a.clone());
                    if let Some(fname) = Path::new(&lit).file_name().and_then(|s| s.to_str()) {
                        path_to_alias.entry(fname.to_string()).or_insert_with(|| a.clone());
                    }
                    tables.push(meta);
                    a
                };
                out.push_str(&quote_sqlite_ident(&alias));
            } else {
                out.push_str(&format!("'{}'", lit.replace('\'', "''")));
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

pub fn execute_filesql_query(
    file_paths: Vec<String>,
    sql: String,
    limit: Option<usize>,
) -> Result<FileSqlQueryResult, String> {
    let started = Instant::now();
    let max_rows = limit.unwrap_or(500).clamp(1, 50_000);
    let conn = SqliteConn::open_in_memory().map_err(|e| e.to_string())?;
    let (mut used_aliases, mut path_to_alias, mut tables) = (HashSet::new(), HashMap::new(), Vec::new());

    for (idx, raw_path) in file_paths.iter().enumerate() {
        let fp = raw_path.trim();
        if fp.is_empty() || path_to_alias.contains_key(fp) {
            continue;
        }
        let alias = derive_unique_alias(fp, &mut used_aliases);
        let meta = load_single_file(&conn, fp, &alias, Some(&format!("t{}", idx + 1)))?;
        path_to_alias.insert(fp.to_string(), alias.clone());
        if let Some(fname) = Path::new(fp).file_name().and_then(|s| s.to_str()) {
            path_to_alias.entry(fname.to_string()).or_insert_with(|| alias.clone());
        }
        tables.push(meta);
    }

    let raw_sql = if sql.trim().is_empty() {
        let first = tables.first().ok_or("Provide a SQL query or at least one data file")?;
        format!("SELECT * FROM {} LIMIT {max_rows}", quote_sqlite_ident(&first.alias))
    } else {
        sql
    };

    let rewritten = rewrite_sql_file_literals(
        raw_sql.trim().trim_end_matches(';'),
        &conn,
        &mut path_to_alias,
        &mut used_aliases,
        &mut tables,
    )?;

    let mut stmt = conn.prepare(&rewritten).map_err(|e| format!("FileSQL error: {e}"))?;
    let columns: Vec<String> = stmt.column_names().into_iter().map(str::to_owned).collect();
    let (col_cnt, mut rows, mut truncated) = (columns.len(), Vec::new(), false);

    if col_cnt > 0 {
        let mut qrows = stmt.query([]).map_err(|e| format!("FileSQL query failed: {e}"))?;
        while let Some(r) = qrows.next().map_err(|e| e.to_string())? {
            if rows.len() >= max_rows {
                truncated = true;
                break;
            }
            let mut row = Vec::with_capacity(col_cnt);
            for ci in 0..col_cnt {
                let cell = match r.get_ref(ci).map_err(|e| e.to_string())? {
                    ValueRef::Null => serde_json::Value::Null,
                    ValueRef::Integer(i) => serde_json::Value::from(i),
                    ValueRef::Real(f) => serde_json::Number::from_f64(f).map(serde_json::Value::Number).unwrap_or(serde_json::Value::Null),
                    ValueRef::Text(b) => serde_json::Value::String(String::from_utf8_lossy(b).into_owned()),
                    ValueRef::Blob(b) => serde_json::Value::String(format!("0x{}", hex::encode(b))),
                };
                row.push(cell);
            }
            rows.push(row);
        }
    } else {
        stmt.execute([]).map_err(|e| format!("FileSQL execution failed: {e}"))?;
    }

    Ok(FileSqlQueryResult {
        columns,
        rows,
        tables,
        elapsed_ms: started.elapsed().as_millis() as u64,
        truncated,
    })
}

pub async fn export_sftp_for_filesql(
    term_mgr: &Arc<TerminalManager>,
    ssh_session_id: u64,
    remote_path: String,
) -> Result<String, String> {
    let clean_remote = remote_path.trim();
    if clean_remote.is_empty() {
        return Err("Remote SFTP path is required".into());
    }
    let fname = Path::new(clean_remote).file_name().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("remote_dataset.csv");
    let safe_name: String = fname.chars().map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '_' }).collect();
    let stage_dir: PathBuf = std::env::temp_dir().join("fastshell-filesql").join(format!("s{ssh_session_id}"));
    fs::create_dir_all(&stage_dir).map_err(|e| format!("Failed to create FileSQL staging folder: {e}"))?;
    let local_str = stage_dir.join(safe_name).to_string_lossy().into_owned();
    term_mgr.sftp_download(ssh_session_id, clean_remote.to_string(), local_str.clone()).await?;
    Ok(local_str)
}
