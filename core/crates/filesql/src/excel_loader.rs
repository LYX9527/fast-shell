use crate::types::FileSqlColMeta;
use calamine::{open_workbook_auto, Data, DataType as CalamineDataType, Reader};
use duckdb::{types::Value as DuckValue, Connection};
use std::collections::HashSet;
use std::path::Path;

pub fn quote_duck_ident(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

pub fn escape_duck_str_literal(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "''"))
}

pub fn is_excel_file(path: &Path, header_magic: &[u8]) -> bool {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(ext.as_str(), "xlsx" | "xls" | "xlsm" | "xlsb" | "ods") {
        return true;
    }
    // OLE2 Compound Document (.xls)
    if header_magic.len() >= 8
        && header_magic[..8] == [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    {
        return true;
    }
    // ZIP container (.xlsx / .ods) even when staged without a file extension
    if header_magic.len() >= 4 && &header_magic[..4] == b"PK\x03\x04" {
        return open_workbook_auto(path).is_ok();
    }
    false
}

pub fn list_workbook_sheets(path: &Path) -> Result<Vec<String>, String> {
    let workbook = open_workbook_auto(path)
        .map_err(|e| format!("Failed to open Excel workbook '{}': {e}", path.display()))?;
    Ok(workbook.sheet_names().to_vec())
}

#[derive(Debug, Clone)]
enum NormalizedExcelCell {
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    DateIso(String),
    TimestampIso(String),
    Text(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum InferredExcelColKind {
    Boolean,
    BigInt,
    Double,
    Date,
    Timestamp,
    Varchar,
}

impl InferredExcelColKind {
    fn duck_sql_type(self) -> &'static str {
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

fn normalize_calamine_cell(cell: &Data) -> NormalizedExcelCell {
    match cell {
        Data::Empty => NormalizedExcelCell::Null,
        Data::Bool(b) => NormalizedExcelCell::Bool(*b),
        Data::Int(i) => NormalizedExcelCell::Int(*i),
        Data::Float(f) => {
            if !f.is_finite() {
                NormalizedExcelCell::Text(f.to_string())
            } else if f.fract() == 0.0
                && *f >= -9_007_199_254_740_991.0
                && *f <= 9_007_199_254_740_991.0
            {
                // Excel OOXML stores integer numbers in <v> as IEEE-754 doubles; preserve exact integer identity
                // when the column has no fractional values, while promoting mixed columns to DOUBLE seamlessly.
                NormalizedExcelCell::Int(*f as i64)
            } else {
                NormalizedExcelCell::Float(*f)
            }
        }
        Data::DateTime(dt) => {
            if let Some(ndt) = dt.as_datetime() {
                if dt.as_f64().fract() == 0.0 {
                    NormalizedExcelCell::DateIso(ndt.format("%Y-%m-%d").to_string())
                } else {
                    NormalizedExcelCell::TimestampIso(ndt.format("%Y-%m-%d %H:%M:%S").to_string())
                }
            } else {
                NormalizedExcelCell::Text(dt.to_string())
            }
        }
        Data::DateTimeIso(s) => {
            let t = s.trim();
            if t.is_empty() {
                NormalizedExcelCell::Null
            } else if is_iso_date_only(t) {
                NormalizedExcelCell::DateIso(t.to_string())
            } else {
                NormalizedExcelCell::TimestampIso(t.replace('T', " "))
            }
        }
        Data::DurationIso(s) => NormalizedExcelCell::Text(s.clone()),
        Data::String(s) => {
            if s.trim().is_empty() {
                NormalizedExcelCell::Null
            } else {
                NormalizedExcelCell::Text(s.clone())
            }
        }
        Data::Error(e) => NormalizedExcelCell::Text(format!("{e:?}")),
    }
}

fn is_iso_date_only(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 10
        && b[4] == b'-'
        && b[7] == b'-'
        && b[0..4].iter().all(u8::is_ascii_digit)
        && b[5..7].iter().all(u8::is_ascii_digit)
        && b[8..10].iter().all(u8::is_ascii_digit)
}

fn cell_header_text(cell: &Data) -> String {
    match cell {
        Data::Empty => String::new(),
        Data::String(s) => s.trim().to_string(),
        Data::Int(i) => i.to_string(),
        Data::Float(f) => {
            if f.is_finite() && f.fract() == 0.0 {
                (*f as i64).to_string()
            } else {
                f.to_string()
            }
        }
        Data::Bool(b) => b.to_string(),
        other => other
            .as_string()
            .unwrap_or_else(|| other.to_string())
            .trim()
            .to_string(),
    }
}

fn deduplicate_headers(raw_headers: &[String]) -> Vec<String> {
    let mut seen = HashSet::with_capacity(raw_headers.len());
    raw_headers
        .iter()
        .enumerate()
        .map(|(idx, raw)| {
            let base = if raw.trim().is_empty() {
                format!("col_{}", idx + 1)
            } else {
                raw.trim().to_string()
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
        .collect()
}

pub struct ExcelLoadOutcome {
    pub columns: Vec<FileSqlColMeta>,
    pub row_count: usize,
    pub sheets: Vec<String>,
    pub active_sheet: String,
}

pub fn load_excel_into_duckdb(
    conn: &Connection,
    internal_table: &str,
    path: &Path,
    requested_sheet: Option<&str>,
) -> Result<ExcelLoadOutcome, String> {
    let mut workbook = open_workbook_auto(path)
        .map_err(|e| format!("Failed to open Excel workbook '{}': {e}", path.display()))?;
    let sheets: Vec<String> = workbook.sheet_names().to_vec();
    if sheets.is_empty() {
        return Err(format!(
            "Excel workbook '{}' contains no worksheets",
            path.display()
        ));
    }

    let chosen_sheet = if let Some(req) = requested_sheet.map(str::trim).filter(|s| !s.is_empty()) {
        sheets
            .iter()
            .find(|s| s.as_str() == req)
            .or_else(|| sheets.iter().find(|s| s.eq_ignore_ascii_case(req)))
            .cloned()
            .ok_or_else(|| {
                format!(
                    "Worksheet '{}' not found in '{}' (available: {})",
                    req,
                    path.display(),
                    sheets.join(", ")
                )
            })?
    } else {
        let mut non_empty_choice = None;
        for name in &sheets {
            if let Ok(r) = workbook.worksheet_range(name) {
                if !r.is_empty() {
                    non_empty_choice = Some(name.clone());
                    break;
                }
            }
        }
        non_empty_choice.unwrap_or_else(|| sheets[0].clone())
    };

    let range = workbook
        .worksheet_range(&chosen_sheet)
        .map_err(|e| format!("Failed to read worksheet '{}': {e}", chosen_sheet))?;

    let qt = quote_duck_ident(internal_table);
    let _ = conn.execute_batch(&format!("DROP VIEW IF EXISTS {qt}; DROP TABLE IF EXISTS {qt};"));

    let mut row_iter = range.rows();
    // Skip any completely blank leading rows
    let header_slice = loop {
        match row_iter.next() {
            Some(r) if r.iter().any(|c| !c.is_empty() && !cell_header_text(c).is_empty()) => {
                break Some(r);
            }
            Some(_) => continue,
            None => break None,
        }
    };

    let Some(header_cells) = header_slice else {
        conn.execute_batch(&format!("CREATE TABLE {qt} (\"empty\" VARCHAR);"))
            .map_err(|e| format!("DuckDB create empty Excel table failed: {e}"))?;
        return Ok(ExcelLoadOutcome {
            columns: vec![FileSqlColMeta {
                name: "empty".into(),
                data_type: "VARCHAR".into(),
            }],
            row_count: 0,
            sheets,
            active_sheet: chosen_sheet,
        });
    };

    // Trim trailing completely empty columns where neither header nor data rows have values
    let raw_data_rows: Vec<&[Data]> = row_iter.collect();
    let max_width = std::iter::once(header_cells.len())
        .chain(raw_data_rows.iter().map(|r| r.len()))
        .max()
        .unwrap_or(1)
        .max(1);

    let mut effective_cols = max_width;
    while effective_cols > 1 {
        let idx = effective_cols - 1;
        let hdr_empty = header_cells
            .get(idx)
            .map(|c| cell_header_text(c).is_empty())
            .unwrap_or(true);
        let data_empty = raw_data_rows.iter().all(|r| {
            r.get(idx)
                .map(|c| matches!(normalize_calamine_cell(c), NormalizedExcelCell::Null))
                .unwrap_or(true)
        });
        if hdr_empty && data_empty {
            effective_cols -= 1;
        } else {
            break;
        }
    }

    let raw_hdrs: Vec<String> = (0..effective_cols)
        .map(|i| header_cells.get(i).map(cell_header_text).unwrap_or_default())
        .collect();
    let headers = deduplicate_headers(&raw_hdrs);

    let mut normalized_rows: Vec<Vec<NormalizedExcelCell>> =
        Vec::with_capacity(raw_data_rows.len());
    for raw_row in raw_data_rows {
        let mut row_cells = Vec::with_capacity(effective_cols);
        let mut has_non_null = false;
        for ci in 0..effective_cols {
            let cell = raw_row
                .get(ci)
                .map(normalize_calamine_cell)
                .unwrap_or(NormalizedExcelCell::Null);
            if !matches!(cell, NormalizedExcelCell::Null) {
                has_non_null = true;
            }
            row_cells.push(cell);
        }
        if has_non_null {
            normalized_rows.push(row_cells);
        }
    }

    let col_kinds: Vec<InferredExcelColKind> = (0..effective_cols)
        .map(|ci| {
            let (mut saw_bool, mut saw_int, mut saw_float, mut saw_date, mut saw_ts, mut saw_txt) =
                (false, false, false, false, false, false);
            for r in &normalized_rows {
                match &r[ci] {
                    NormalizedExcelCell::Null => {}
                    NormalizedExcelCell::Bool(_) => saw_bool = true,
                    NormalizedExcelCell::Int(_) => saw_int = true,
                    NormalizedExcelCell::Float(_) => saw_float = true,
                    NormalizedExcelCell::DateIso(_) => saw_date = true,
                    NormalizedExcelCell::TimestampIso(_) => saw_ts = true,
                    NormalizedExcelCell::Text(_) => {
                        saw_txt = true;
                        break;
                    }
                }
            }
            if saw_txt {
                return InferredExcelColKind::Varchar;
            }
            let families = u8::from(saw_bool)
                + u8::from(saw_int || saw_float)
                + u8::from(saw_date || saw_ts);
            if families > 1 {
                InferredExcelColKind::Varchar
            } else if saw_float {
                InferredExcelColKind::Double
            } else if saw_int {
                InferredExcelColKind::BigInt
            } else if saw_bool {
                InferredExcelColKind::Boolean
            } else if saw_ts {
                InferredExcelColKind::Timestamp
            } else if saw_date {
                InferredExcelColKind::Date
            } else {
                InferredExcelColKind::Varchar
            }
        })
        .collect();

    // Create physical table (using VARCHAR temporarily for DATE/TIMESTAMP columns so Appender
    // inserts fast without calendar math mismatches, then cast cleanly in-engine via TRY_CAST).
    let physical_defs: Vec<String> = headers
        .iter()
        .zip(col_kinds.iter())
        .map(|(h, k)| {
            let storage_ty = match k {
                InferredExcelColKind::Date | InferredExcelColKind::Timestamp => "VARCHAR",
                other => other.duck_sql_type(),
            };
            format!("{} {}", quote_duck_ident(h), storage_ty)
        })
        .collect();

    conn.execute_batch(&format!("CREATE TABLE {qt} ({});", physical_defs.join(", ")))
        .map_err(|e| format!("DuckDB create Excel table failed: {e}"))?;

    {
        let mut appender = conn
            .appender(internal_table)
            .map_err(|e| format!("DuckDB appender init failed: {e}"))?;
        let mut row_buf: Vec<DuckValue> = Vec::with_capacity(effective_cols);
        for row in &normalized_rows {
            row_buf.clear();
            for (ci, cell) in row.iter().enumerate() {
                let dv = match (col_kinds[ci], cell) {
                    (_, NormalizedExcelCell::Null) => DuckValue::Null,
                    (InferredExcelColKind::Boolean, NormalizedExcelCell::Bool(b)) => {
                        DuckValue::Boolean(*b)
                    }
                    (InferredExcelColKind::BigInt, NormalizedExcelCell::Int(i)) => {
                        DuckValue::BigInt(*i)
                    }
                    (InferredExcelColKind::Double, NormalizedExcelCell::Int(i)) => {
                        DuckValue::Double(*i as f64)
                    }
                    (InferredExcelColKind::Double, NormalizedExcelCell::Float(f)) => {
                        DuckValue::Double(*f)
                    }
                    (_, NormalizedExcelCell::Bool(b)) => DuckValue::Text(b.to_string()),
                    (_, NormalizedExcelCell::Int(i)) => DuckValue::Text(i.to_string()),
                    (_, NormalizedExcelCell::Float(f)) => DuckValue::Text(f.to_string()),
                    (_, NormalizedExcelCell::DateIso(s) | NormalizedExcelCell::TimestampIso(s) | NormalizedExcelCell::Text(s)) => {
                        DuckValue::Text(s.clone())
                    }
                };
                row_buf.push(dv);
            }
            appender
                .append_row(duckdb::appender_params_from_iter(row_buf.iter()))
                .map_err(|e| format!("DuckDB appender write failed: {e}"))?;
        }
        appender
            .flush()
            .map_err(|e| format!("DuckDB appender flush failed: {e}"))?;
    }

    let mut final_cols = Vec::with_capacity(effective_cols);
    for (ci, h) in headers.iter().enumerate() {
        let mut resolved_type = col_kinds[ci].duck_sql_type().to_string();
        if matches!(
            col_kinds[ci],
            InferredExcelColKind::Date | InferredExcelColKind::Timestamp
        ) {
            let qcol = quote_duck_ident(h);
            let target_ty = col_kinds[ci].duck_sql_type();
            let alter = format!(
                "ALTER TABLE {qt} ALTER {qcol} TYPE {target_ty} USING TRY_CAST({qcol} AS {target_ty});"
            );
            if conn.execute_batch(&alter).is_err() {
                resolved_type = "VARCHAR".into();
            }
        }
        final_cols.push(FileSqlColMeta {
            name: h.clone(),
            data_type: resolved_type,
        });
    }

    Ok(ExcelLoadOutcome {
        columns: final_cols,
        row_count: normalized_rows.len(),
        sheets,
        active_sheet: chosen_sheet,
    })
}
