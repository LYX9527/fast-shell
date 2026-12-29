use crate::excel_loader::{escape_duck_str_literal, quote_duck_ident};
use crate::types::{DbColumnInput, FileSqlColMeta};
use duckdb::{types::Value as DuckValue, Connection};
use serde_json::{Map, Value as JsonValue};
use std::collections::HashSet;
use std::fs;
use std::io::{BufWriter, Write};
use std::path::Path;

const PRIORITY_ARRAY_KEYS: &[&str] = &[
    "data",
    "items",
    "results",
    "records",
    "rows",
    "list",
    "entries",
    "hits",
    "nodes",
    "edges",
    "documents",
    "objects",
    "payload",
    "content",
    "values",
];

fn normalize_array_elements(arr: Vec<JsonValue>) -> Vec<JsonValue> {
    arr.into_iter()
        .map(|item| match item {
            JsonValue::Object(_) => item,
            other => {
                let mut m = Map::with_capacity(1);
                m.insert("value".into(), other);
                JsonValue::Object(m)
            }
        })
        .collect()
}

fn find_priority_array_in_object(map: &Map<String, JsonValue>, depth: usize) -> Option<Vec<JsonValue>> {
    // 1. Exact priority envelope key -> Array
    for &pkey in PRIORITY_ARRAY_KEYS {
        if let Some((_, val)) = map.iter().find(|(k, _)| k.eq_ignore_ascii_case(pkey)) {
            if let JsonValue::Array(arr) = val {
                return Some(normalize_array_elements(arr.clone()));
            }
        }
    }
    // 2. Priority envelope key -> nested Object containing an array (e.g. `{ "data": { "items": [...] } }` or GraphQL `{ "data": { "users": [...] } }`)
    if depth < 2 {
        for &pkey in PRIORITY_ARRAY_KEYS {
            if let Some((_, JsonValue::Object(inner))) =
                map.iter().find(|(k, _)| k.eq_ignore_ascii_case(pkey))
            {
                if let Some(found) = find_priority_array_in_object(inner, depth + 1) {
                    return Some(found);
                }
            }
        }
    }
    // 3. First non-empty array of objects among fields
    for (_, val) in map {
        if let JsonValue::Array(arr) = val {
            if arr.iter().any(JsonValue::is_object) {
                return Some(normalize_array_elements(arr.clone()));
            }
        }
    }
    // 4. First array of any kind among fields
    for (_, val) in map {
        if let JsonValue::Array(arr) = val {
            return Some(normalize_array_elements(arr.clone()));
        }
    }
    None
}

/// Smartly extracts tabular JSON rows from an API response body:
/// - Root array `[...]` -> directly extracted
/// - Root envelope `{ "data": [...], "items": [...] }` (including 2-level envelopes like GraphQL / pagination) -> extracts target object array
/// - Single JSON resource object `{ "id": 1, "status": "ok" }` -> wrapped as a 1-row table
/// - NDJSON / JSONL streaming response -> line-by-line extracted
pub fn extract_api_json_records(raw_body: &str) -> Result<Vec<JsonValue>, String> {
    let trimmed = raw_body.trim_start_matches('\u{feff}').trim();
    if trimmed.is_empty() {
        return Err("API response body is empty".into());
    }

    if let Ok(parsed) = serde_json::from_str::<JsonValue>(trimmed) {
        return Ok(match parsed {
            JsonValue::Array(arr) => normalize_array_elements(arr),
            JsonValue::Object(map) => {
                if let Some(arr) = find_priority_array_in_object(&map, 0) {
                    arr
                } else {
                    vec![JsonValue::Object(map)]
                }
            }
            scalar => {
                let mut m = Map::with_capacity(1);
                m.insert("value".into(), scalar);
                vec![JsonValue::Object(m)]
            }
        });
    }

    // Fallback: NDJSON / JSONL streaming response
    let mut lines_out = Vec::new();
    for (idx, line) in trimmed.lines().enumerate() {
        let l = line.trim();
        if l.is_empty() || l.starts_with("data:") && l[5..].trim() == "[DONE]" {
            continue;
        }
        let payload = l.strip_prefix("data:").map(str::trim).unwrap_or(l);
        if payload.is_empty() {
            continue;
        }
        let val: JsonValue = serde_json::from_str(payload)
            .map_err(|e| format!("Invalid JSON / NDJSON at line {}: {e}", idx + 1))?;
        match val {
            JsonValue::Object(_) => lines_out.push(val),
            other => {
                let mut m = Map::with_capacity(1);
                m.insert("value".into(), other);
                lines_out.push(JsonValue::Object(m));
            }
        }
    }

    if lines_out.is_empty() {
        return Err("API response did not contain any valid JSON records".into());
    }
    Ok(lines_out)
}

pub fn load_api_json_into_duckdb(
    conn: &Connection,
    internal_table: &str,
    staging_ndjson_path: &Path,
    raw_body: &str,
) -> Result<usize, String> {
    let records = extract_api_json_records(raw_body)?;
    let qt = quote_duck_ident(internal_table);
    let _ = conn.execute_batch(&format!("DROP VIEW IF EXISTS {qt}; DROP TABLE IF EXISTS {qt};"));

    if records.is_empty() {
        conn.execute_batch(&format!("CREATE TABLE {qt} (\"value\" VARCHAR);"))
            .map_err(|e| format!("DuckDB create empty API table failed: {e}"))?;
        return Ok(0);
    }

    {
        let file = fs::File::create(staging_ndjson_path)
            .map_err(|e| format!("Failed to create temporary API JSON staging file: {e}"))?;
        let mut writer = BufWriter::new(file);
        for rec in &records {
            serde_json::to_writer(&mut writer, rec)
                .map_err(|e| format!("Failed to serialize API record: {e}"))?;
            writer
                .write_all(b"\n")
                .map_err(|e| format!("Failed to write API NDJSON newline: {e}"))?;
        }
        writer
            .flush()
            .map_err(|e| format!("Failed to flush API NDJSON file: {e}"))?;
    }

    let path_str = staging_ndjson_path.to_string_lossy();
    let create_sql = format!(
        "CREATE TABLE {qt} AS SELECT * FROM read_json_auto({}, format='newline_delimited', maximum_object_size=67108864);",
        escape_duck_str_literal(&path_str)
    );
    let res = conn.execute_batch(&create_sql);
    let _ = fs::remove_file(staging_ndjson_path);
    res.map_err(|e| format!("DuckDB read_json_auto failed on API response: {e}"))?;

    Ok(records.len())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DbTargetKind {
    Boolean,
    BigInt,
    Double,
    Date,
    Timestamp,
    Varchar,
}

impl DbTargetKind {
    fn duck_type(self) -> &'static str {
        match self {
            Self::Boolean => "BOOLEAN",
            Self::BigInt => "BIGINT",
            Self::Double => "DOUBLE",
            Self::Date => "DATE",
            Self::Timestamp => "TIMESTAMP",
            Self::Varchar => "VARCHAR",
        }
    }
}

fn parse_bool_cell(v: &JsonValue, hint_is_bool: bool) -> Option<bool> {
    match v {
        JsonValue::Bool(b) => Some(*b),
        JsonValue::Number(n) if hint_is_bool => match n.as_i64() {
            Some(1) => Some(true),
            Some(0) => Some(false),
            _ => None,
        },
        JsonValue::String(s) => match s.trim().to_ascii_lowercase().as_str() {
            "true" => Some(true),
            "false" => Some(false),
            "1" | "t" | "yes" if hint_is_bool => Some(true),
            "0" | "f" | "no" if hint_is_bool => Some(false),
            _ => None,
        },
        _ => None,
    }
}

fn parse_i64_cell(v: &JsonValue) -> Option<i64> {
    match v {
        JsonValue::Number(n) => n.as_i64(),
        JsonValue::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn parse_f64_cell(v: &JsonValue) -> Option<f64> {
    match v {
        JsonValue::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        JsonValue::String(s) => s.trim().parse::<f64>().ok().filter(|f| f.is_finite()),
        _ => None,
    }
}

fn looks_like_iso_date(s: &str) -> bool {
    let b = s.trim().as_bytes();
    b.len() == 10
        && b[4] == b'-'
        && b[7] == b'-'
        && b[0..4].iter().all(u8::is_ascii_digit)
        && b[5..7].iter().all(u8::is_ascii_digit)
        && b[8..10].iter().all(u8::is_ascii_digit)
}

fn looks_like_iso_timestamp(s: &str) -> bool {
    let t = s.trim();
    let b = t.as_bytes();
    b.len() >= 19
        && b[4] == b'-'
        && b[7] == b'-'
        && matches!(b[10], b' ' | b'T' | b't')
        && b[13] == b':'
        && b[16] == b':'
        && b[0..4].iter().all(u8::is_ascii_digit)
}

fn infer_db_column_kind(
    declared_hint: Option<&str>,
    col_idx: usize,
    rows: &[Vec<JsonValue>],
) -> DbTargetKind {
    let hint = declared_hint.unwrap_or("").trim().to_ascii_uppercase();
    let hint_is_bool = hint.contains("BOOL") || hint == "BIT(1)";
    let hint_is_float = hint.contains("FLOAT")
        || hint.contains("DOUBLE")
        || hint.contains("REAL")
        || hint.contains("DEC")
        || hint.contains("NUMERIC")
        || hint.contains("MONEY");
    let hint_is_int = !hint_is_float
        && (hint.contains("INT") || hint.contains("SERIAL") || hint == "NUMBER");
    let hint_is_date = hint == "DATE";
    let hint_is_ts = hint.contains("TIME") || hint.contains("DATE") && !hint_is_date;
    let hint_is_text = hint.contains("CHAR")
        || hint.contains("TEXT")
        || hint.contains("STRING")
        || hint.contains("JSON")
        || hint.contains("UUID")
        || hint.contains("CLOB");

    let mut saw_non_null = false;
    let mut all_bool = true;
    let mut all_i64 = true;
    let mut all_f64 = true;
    let mut all_date = true;
    let mut all_ts = true;
    let mut saw_json_number_or_bool = false;

    for r in rows {
        let Some(v) = r.get(col_idx) else { continue };
        if v.is_null() {
            continue;
        }
        if let JsonValue::String(s) = v {
            if s.is_empty() && !hint_is_text {
                // Only treat empty string as empty string for text, or fail numeric checks
            }
        }
        saw_non_null = true;
        if matches!(v, JsonValue::Number(_) | JsonValue::Bool(_)) {
            saw_json_number_or_bool = true;
        }
        if all_bool && parse_bool_cell(v, hint_is_bool).is_none() {
            all_bool = false;
        }
        if all_i64 && parse_i64_cell(v).is_none() {
            all_i64 = false;
        }
        if all_f64 && parse_f64_cell(v).is_none() {
            all_f64 = false;
        }
        if all_date {
            match v {
                JsonValue::String(s) if looks_like_iso_date(s) => {}
                _ => all_date = false,
            }
        }
        if all_ts {
            match v {
                JsonValue::String(s) if looks_like_iso_timestamp(s) || looks_like_iso_date(s) => {}
                _ => all_ts = false,
            }
        }
    }

    if !saw_non_null {
        return if hint_is_bool {
            DbTargetKind::Boolean
        } else if hint_is_int {
            DbTargetKind::BigInt
        } else if hint_is_float {
            DbTargetKind::Double
        } else if hint_is_date {
            DbTargetKind::Date
        } else if hint_is_ts {
            DbTargetKind::Timestamp
        } else {
            DbTargetKind::Varchar
        };
    }

    // Never silently coerce an explicit VARCHAR column (like zip codes "01234") into BIGINT!
    if hint_is_text && !saw_json_number_or_bool {
        return DbTargetKind::Varchar;
    }

    if hint_is_bool && all_bool {
        return DbTargetKind::Boolean;
    }
    if all_bool && (saw_json_number_or_bool || !all_i64) {
        return DbTargetKind::Boolean;
    }
    if all_i64 && !hint_is_float {
        // Guard against leading-zero string IDs like "0042" when no numeric hint was provided
        let has_leading_zero_str = !hint_is_int
            && rows.iter().any(|r| {
                matches!(r.get(col_idx), Some(JsonValue::String(s)) if {
                    let t = s.trim().strip_prefix('-').unwrap_or(s.trim());
                    t.len() > 1 && t.starts_with('0')
                })
            });
        if !has_leading_zero_str {
            return DbTargetKind::BigInt;
        }
    }
    if all_f64 && (hint_is_float || hint_is_int || hint == "NUMBER" || saw_json_number_or_bool) {
        return DbTargetKind::Double;
    }
    if all_f64 && !hint_is_text {
        // Numeric strings from DB wire grids (e.g. Decimal / Float cells with kind="number" or unhinted)
        let has_leading_zero_int_str = rows.iter().any(|r| {
            matches!(r.get(col_idx), Some(JsonValue::String(s)) if {
                let t = s.trim();
                !t.contains('.') && t.len() > 1 && t.starts_with('0')
            })
        });
        if !has_leading_zero_int_str {
            return DbTargetKind::Double;
        }
    }
    if all_date {
        return DbTargetKind::Date;
    }
    if all_ts {
        return DbTargetKind::Timestamp;
    }
    DbTargetKind::Varchar
}

fn json_cell_to_text(v: &JsonValue) -> String {
    match v {
        JsonValue::Null => String::new(),
        JsonValue::String(s) => s.clone(),
        JsonValue::Bool(b) => b.to_string(),
        JsonValue::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

pub fn load_db_result_into_duckdb(
    conn: &Connection,
    internal_table: &str,
    columns: &[DbColumnInput],
    rows: &[Vec<JsonValue>],
) -> Result<(Vec<FileSqlColMeta>, usize), String> {
    let qt = quote_duck_ident(internal_table);
    let _ = conn.execute_batch(&format!("DROP VIEW IF EXISTS {qt}; DROP TABLE IF EXISTS {qt};"));

    if columns.is_empty() {
        conn.execute_batch(&format!("CREATE TABLE {qt} (\"empty\" VARCHAR);"))
            .map_err(|e| format!("DuckDB create empty DB result table failed: {e}"))?;
        return Ok((
            vec![FileSqlColMeta {
                name: "empty".into(),
                data_type: "VARCHAR".into(),
            }],
            0,
        ));
    }

    let mut seen = HashSet::with_capacity(columns.len());
    let clean_names: Vec<String> = columns
        .iter()
        .enumerate()
        .map(|(idx, c)| {
            let base = if c.name.trim().is_empty() {
                format!("col_{}", idx + 1)
            } else {
                c.name.trim().to_string()
            };
            if seen.insert(base.to_ascii_lowercase()) {
                base
            } else {
                let mut seq = 2usize;
                loop {
                    let cand = format!("{base}_{seq}");
                    if seen.insert(cand.to_ascii_lowercase()) {
                        break cand;
                    }
                    seq += 1;
                }
            }
        })
        .collect();

    let kinds: Vec<DbTargetKind> = columns
        .iter()
        .enumerate()
        .map(|(ci, col)| infer_db_column_kind(col.data_type.as_deref(), ci, rows))
        .collect();

    let defs: Vec<String> = clean_names
        .iter()
        .zip(kinds.iter())
        .map(|(name, kind)| {
            let storage = match kind {
                DbTargetKind::Date | DbTargetKind::Timestamp => "VARCHAR",
                other => other.duck_type(),
            };
            format!("{} {}", quote_duck_ident(name), storage)
        })
        .collect();

    conn.execute_batch(&format!("CREATE TABLE {qt} ({});", defs.join(", ")))
        .map_err(|e| format!("DuckDB create DB result table failed: {e}"))?;

    {
        let mut appender = conn
            .appender(internal_table)
            .map_err(|e| format!("DuckDB DB result appender failed: {e}"))?;
        let mut row_buf: Vec<DuckValue> = Vec::with_capacity(clean_names.len());
        for r in rows {
            row_buf.clear();
            for (ci, &kind) in kinds.iter().enumerate() {
                let cell = r.get(ci).unwrap_or(&JsonValue::Null);
                let dv = if cell.is_null() {
                    DuckValue::Null
                } else {
                    match kind {
                        DbTargetKind::Boolean => parse_bool_cell(cell, true)
                            .map(DuckValue::Boolean)
                            .unwrap_or(DuckValue::Null),
                        DbTargetKind::BigInt => parse_i64_cell(cell)
                            .map(DuckValue::BigInt)
                            .unwrap_or(DuckValue::Null),
                        DbTargetKind::Double => parse_f64_cell(cell)
                            .map(DuckValue::Double)
                            .unwrap_or(DuckValue::Null),
                        DbTargetKind::Date | DbTargetKind::Timestamp => {
                            let s = json_cell_to_text(cell);
                            if s.trim().is_empty() {
                                DuckValue::Null
                            } else {
                                DuckValue::Text(s)
                            }
                        }
                        DbTargetKind::Varchar => DuckValue::Text(json_cell_to_text(cell)),
                    }
                };
                row_buf.push(dv);
            }
            appender
                .append_row(duckdb::appender_params_from_iter(row_buf.iter()))
                .map_err(|e| format!("DuckDB DB result append row failed: {e}"))?;
        }
        appender
            .flush()
            .map_err(|e| format!("DuckDB DB result appender flush failed: {e}"))?;
    }

    let mut col_metas = Vec::with_capacity(clean_names.len());
    for (ci, name) in clean_names.iter().enumerate() {
        let mut final_ty = kinds[ci].duck_type().to_string();
        if matches!(kinds[ci], DbTargetKind::Date | DbTargetKind::Timestamp) {
            let qcol = quote_duck_ident(name);
            let target_ty = kinds[ci].duck_type();
            let alter = format!(
                "ALTER TABLE {qt} ALTER {qcol} TYPE {target_ty} USING TRY_CAST({qcol} AS {target_ty});"
            );
            if conn.execute_batch(&alter).is_err() {
                final_ty = "VARCHAR".into();
            }
        }
        col_metas.push(FileSqlColMeta {
            name: name.clone(),
            data_type: final_ty,
        });
    }

    Ok((col_metas, rows.len()))
}
