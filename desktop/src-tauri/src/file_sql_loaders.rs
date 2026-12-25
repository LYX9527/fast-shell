//! CSV / TSV / JSON / JSONL Table Loaders for `FileSQL` (`file_sql_loaders.rs`).

use crate::file_sql_host::{quote_sqlite_ident, FileSqlColMeta, MAX_FILESQL_LOAD_ROWS};
use rusqlite::{types::Value as SqlValue, Connection as SqliteConn};
use std::collections::{BTreeMap, HashSet};
use std::path::Path;

pub(crate) fn detect_file_format(path: &Path, sample: &[u8]) -> &'static str {
    if sample.len() >= 4 && &sample[..4] == b"PAR1" {
        return "parquet";
    }
    match path.extension().and_then(|s| s.to_str()).unwrap_or("").to_ascii_lowercase().as_str() {
        "parquet" | "pq" => "parquet",
        "tsv" => "tsv",
        "jsonl" | "ndjson" => "jsonl",
        "json" => "json",
        "csv" => "csv",
        _ => {
            let s = String::from_utf8_lossy(&sample[..sample.len().min(512)]);
            let t = s.trim_start();
            if t.starts_with('[') {
                "json"
            } else if t.starts_with('{') {
                "jsonl"
            } else if t.lines().next().is_some_and(|l| l.contains('\t')) {
                "tsv"
            } else {
                "csv"
            }
        }
    }
}

fn parse_delimited_records(text: &str, delim: u8) -> Vec<Vec<String>> {
    let bytes = text.as_bytes();
    let mut i = if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) { 3 } else { 0 };
    let (mut rows, mut row, mut field, mut in_quotes) = (Vec::new(), Vec::new(), Vec::new(), false);

    while i < bytes.len() && rows.len() <= MAX_FILESQL_LOAD_ROWS {
        let b = bytes[i];
        if in_quotes {
            if b == b'"' {
                if bytes.get(i + 1) == Some(&b'"') {
                    field.push(b'"');
                    i += 2;
                    continue;
                }
                in_quotes = false;
            } else {
                field.push(b);
            }
        } else if b == b'"' && field.is_empty() {
            in_quotes = true;
        } else if b == delim {
            row.push(String::from_utf8_lossy(&field).into_owned());
            field.clear();
        } else if b == b'\n' || b == b'\r' {
            if b == b'\r' && bytes.get(i + 1) == Some(&b'\n') {
                i += 1;
            }
            row.push(String::from_utf8_lossy(&field).into_owned());
            field.clear();
            if !(row.len() == 1 && row[0].is_empty()) {
                rows.push(std::mem::take(&mut row));
            } else {
                row.clear();
            }
        } else {
            field.push(b);
        }
        i += 1;
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(String::from_utf8_lossy(&field).into_owned());
        rows.push(row);
    }
    rows
}

fn coerce_text_cell(s: &str) -> SqlValue {
    let t = s.trim();
    if t.is_empty() || t.eq_ignore_ascii_case("null") {
        return SqlValue::Null;
    }
    if let Ok(iv) = t.parse::<i64>() {
        return SqlValue::Integer(iv);
    }
    if let Ok(fv) = t.parse::<f64>() {
        if fv.is_finite() {
            return SqlValue::Real(fv);
        }
    }
    SqlValue::Text(s.to_string())
}

fn json_val_to_sql(v: &serde_json::Value) -> SqlValue {
    match v {
        serde_json::Value::Null => SqlValue::Null,
        serde_json::Value::Bool(b) => SqlValue::Integer(i64::from(*b)),
        serde_json::Value::Number(n) => n
            .as_i64()
            .map(SqlValue::Integer)
            .or_else(|| n.as_f64().map(SqlValue::Real))
            .unwrap_or_else(|| SqlValue::Text(n.to_string())),
        serde_json::Value::String(s) => SqlValue::Text(s.clone()),
        other => SqlValue::Text(other.to_string()),
    }
}

fn infer_sqlite_col_type(vals: &[SqlValue]) -> &'static str {
    let (mut saw_int, mut saw_real) = (false, false);
    for v in vals {
        match v {
            SqlValue::Null => {}
            SqlValue::Integer(_) => saw_int = true,
            SqlValue::Real(_) => saw_real = true,
            SqlValue::Text(_) | SqlValue::Blob(_) => return "TEXT",
        }
    }
    if saw_real { "REAL" } else if saw_int { "INTEGER" } else { "TEXT" }
}

pub(crate) fn load_delimited_into_sqlite(
    conn: &SqliteConn,
    alias: &str,
    text: &str,
    delim: u8,
) -> Result<(Vec<FileSqlColMeta>, usize), String> {
    let records = parse_delimited_records(text, delim);
    let qt = quote_sqlite_ident(alias);
    if records.is_empty() {
        conn.execute_batch(&format!("CREATE TABLE {qt} (\"empty\" TEXT);")).map_err(|e| e.to_string())?;
        return Ok((vec![FileSqlColMeta { name: "empty".into(), data_type: "TEXT".into() }], 0));
    }
    let max_cols = records.iter().map(Vec::len).max().unwrap_or(1).max(1);
    let (mut headers, mut seen_hdr) = (Vec::with_capacity(max_cols), HashSet::new());
    for idx in 0..max_cols {
        let raw = records[0].get(idx).map(|s| s.trim()).filter(|s| !s.is_empty());
        let mut h = raw.map(str::to_owned).unwrap_or_else(|| format!("col_{}", idx + 1));
        if !seen_hdr.insert(h.to_ascii_lowercase()) {
            h = format!("{h}_{}", idx + 1);
            seen_hdr.insert(h.to_ascii_lowercase());
        }
        headers.push(h);
    }

    let data_rows = &records[1..];
    let sample_cnt = data_rows.len().min(256);
    let col_meta: Vec<FileSqlColMeta> = headers
        .iter()
        .enumerate()
        .map(|(ci, h)| {
            let sample: Vec<SqlValue> = data_rows[..sample_cnt]
                .iter()
                .map(|r| r.get(ci).map(|s| coerce_text_cell(s)).unwrap_or(SqlValue::Null))
                .collect();
            FileSqlColMeta { name: h.clone(), data_type: infer_sqlite_col_type(&sample).into() }
        })
        .collect();

    let defs: Vec<String> = col_meta.iter().map(|c| format!("{} {}", quote_sqlite_ident(&c.name), c.data_type)).collect();
    conn.execute_batch(&format!("CREATE TABLE {qt} ({});", defs.join(", "))).map_err(|e| e.to_string())?;
    let ins_sql = format!("INSERT INTO {qt} VALUES ({})", vec!["?"; max_cols].join(", "));
    conn.execute_batch("BEGIN;").map_err(|e| e.to_string())?;
    {
        let mut stmt = conn.prepare(&ins_sql).map_err(|e| e.to_string())?;
        for r in data_rows {
            let vals: Vec<SqlValue> = (0..max_cols).map(|ci| r.get(ci).map(|s| coerce_text_cell(s)).unwrap_or(SqlValue::Null)).collect();
            stmt.execute(rusqlite::params_from_iter(vals.iter())).map_err(|e| e.to_string())?;
        }
    }
    conn.execute_batch("COMMIT;").map_err(|e| e.to_string())?;
    Ok((col_meta, data_rows.len()))
}

pub(crate) fn load_json_into_sqlite(
    conn: &SqliteConn,
    alias: &str,
    text: &str,
    is_jsonl: bool,
) -> Result<(Vec<FileSqlColMeta>, usize), String> {
    let mut objs: Vec<serde_json::Map<String, serde_json::Value>> = Vec::new();
    let trimmed = text.trim();
    if !is_jsonl && trimmed.starts_with('[') {
        let arr: Vec<serde_json::Value> = serde_json::from_str(trimmed).map_err(|e| format!("Invalid JSON array: {e}"))?;
        for item in arr.into_iter().take(MAX_FILESQL_LOAD_ROWS) {
            match item {
                serde_json::Value::Object(m) => objs.push(m),
                other => {
                    let mut m = serde_json::Map::new();
                    m.insert("value".into(), other);
                    objs.push(m);
                }
            }
        }
    } else if !is_jsonl && trimmed.starts_with('{') && !trimmed.contains('\n') {
        let val: serde_json::Value = serde_json::from_str(trimmed).map_err(|e| format!("Invalid JSON object: {e}"))?;
        if let Some(arr) = val.as_object().and_then(|o| o.values().find_map(|v| v.as_array())) {
            for item in arr.iter().take(MAX_FILESQL_LOAD_ROWS) {
                if let Some(m) = item.as_object() {
                    objs.push(m.clone());
                }
            }
        } else if let serde_json::Value::Object(m) = val {
            objs.push(m);
        }
    } else {
        for line in trimmed.lines().map(str::trim).filter(|l| !l.is_empty()).take(MAX_FILESQL_LOAD_ROWS) {
            if let Ok(val) = serde_json::from_str::<serde_json::Value>(line) {
                match val {
                    serde_json::Value::Object(m) => objs.push(m),
                    other => {
                        let mut m = serde_json::Map::new();
                        m.insert("value".into(), other);
                        objs.push(m);
                    }
                }
            }
        }
    }

    let (mut col_order, mut col_samples) = (Vec::new(), BTreeMap::<String, Vec<SqlValue>>::new());
    for (ri, obj) in objs.iter().enumerate() {
        for (k, v) in obj {
            if !col_samples.contains_key(k) {
                col_order.push(k.clone());
                col_samples.insert(k.clone(), Vec::new());
            }
            if ri < 256 {
                if let Some(sv) = col_samples.get_mut(k) {
                    sv.push(json_val_to_sql(v));
                }
            }
        }
    }
    if col_order.is_empty() {
        col_order.push("value".into());
    }
    let col_meta: Vec<FileSqlColMeta> = col_order
        .iter()
        .map(|k| FileSqlColMeta {
            name: k.clone(),
            data_type: infer_sqlite_col_type(col_samples.get(k).map(Vec::as_slice).unwrap_or(&[])).into(),
        })
        .collect();

    let qt = quote_sqlite_ident(alias);
    let defs: Vec<String> = col_meta.iter().map(|c| format!("{} {}", quote_sqlite_ident(&c.name), c.data_type)).collect();
    conn.execute_batch(&format!("CREATE TABLE {qt} ({});", defs.join(", "))).map_err(|e| e.to_string())?;
    let ins_sql = format!("INSERT INTO {qt} VALUES ({})", vec!["?"; col_order.len()].join(", "));
    conn.execute_batch("BEGIN;").map_err(|e| e.to_string())?;
    {
        let mut stmt = conn.prepare(&ins_sql).map_err(|e| e.to_string())?;
        for obj in &objs {
            let vals: Vec<SqlValue> = col_order.iter().map(|k| obj.get(k).map(json_val_to_sql).unwrap_or(SqlValue::Null)).collect();
            stmt.execute(rusqlite::params_from_iter(vals.iter())).map_err(|e| e.to_string())?;
        }
    }
    conn.execute_batch("COMMIT;").map_err(|e| e.to_string())?;
    Ok((col_meta, objs.len()))
}
