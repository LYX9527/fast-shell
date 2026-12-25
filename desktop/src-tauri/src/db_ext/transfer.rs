//! Pure-Rust Streaming Export (CSV / JSON / NDJSON / SQL INSERT / OpenXML `.xlsx`) & SQL / CSV / JSON Importer.

use super::sqlite_ext::strip_leading_sql_comments;
use crate::db_host::{
    open_sqlite_conn, qualify_table, quote_ident, quote_sql_literal, read_sqlite_columns,
    sqlite_param_from_input, sqlite_value_to_cell, ClickHouseBackend, SqliteBackend,
};
use crate::sql_wire::DbCell;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufWriter, Write};
use std::path::Path;

// ============================================================================
// Pure-Rust Export: CSV / JSON / NDJSON / SQL INSERT / OpenXML `.xlsx` ZIP
// ============================================================================

pub(super) fn resolve_export_query_and_target(
    engine: &str,
    table_schema: Option<&str>,
    table_name: Option<&str>,
    sql: Option<&str>,
) -> Result<(String, String), String> {
    let sch = table_schema.unwrap_or("").trim();
    let tbl = table_name.unwrap_or("").trim();
    let q = sql.unwrap_or("").trim();
    if !q.is_empty() {
        let target = if !tbl.is_empty() {
            qualify_table(engine, sch, tbl)
        } else {
            quote_ident(engine, "export_data")
        };
        Ok((q.to_string(), target))
    } else if !tbl.is_empty() {
        let target = qualify_table(engine, sch, tbl);
        Ok((format!("SELECT * FROM {target}"), target))
    } else {
        Err("Either tableName or sql is required for export".into())
    }
}

pub(super) fn collect_sqlite_export_rows(
    guard: &mut SqliteBackend,
    query_sql: &str,
    max_rows: Option<u64>,
) -> Result<(Vec<String>, Vec<Vec<DbCell>>), String> {
    let temp_conn = if guard.tx_conn.is_none() {
        Some(open_sqlite_conn(&guard.file_path, true)?)
    } else {
        None
    };
    let conn = guard
        .tx_conn
        .as_ref()
        .or(temp_conn.as_ref())
        .expect("sqlite connection");
    let mut stmt = conn.prepare(query_sql).map_err(|e| e.to_string())?;
    let col_count = stmt.column_count();
    let columns: Vec<String> = stmt.column_names().into_iter().map(str::to_owned).collect();
    let mut rows_iter = stmt.query([]).map_err(|e| e.to_string())?;
    let cap = max_rows.unwrap_or(u64::MAX);
    let mut rows = Vec::new();
    while (rows.len() as u64) < cap {
        let Some(r) = rows_iter.next().map_err(|e| e.to_string())? else {
            break;
        };
        let mut row = Vec::with_capacity(col_count);
        for idx in 0..col_count {
            row.push(sqlite_value_to_cell(
                r.get_ref(idx).map_err(|e| e.to_string())?,
            ));
        }
        rows.push(row);
    }
    Ok((columns, rows))
}

struct CountingWriter<W: Write> {
    inner: W,
    bytes_written: u64,
}

impl<W: Write> Write for CountingWriter<W> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let n = self.inner.write(buf)?;
        self.bytes_written += n as u64;
        Ok(n)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.inner.flush()
    }
}

pub(super) fn write_export_file(
    engine: &str,
    dest_path: &str,
    format: &str,
    target_table: &str,
    columns: &[String],
    rows: &[Vec<DbCell>],
) -> Result<(u64, u64), String> {
    if let Some(parent) = Path::new(dest_path).parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    let file = File::create(dest_path).map_err(|e| format!("Cannot create '{dest_path}': {e}"))?;
    let mut cw = CountingWriter {
        inner: file,
        bytes_written: 0,
    };
    {
        let mut w = BufWriter::with_capacity(128 * 1024, &mut cw);
        match format {
            "csv" => write_csv_export(&mut w, columns, rows).map_err(|e| e.to_string())?,
            "json" => write_json_export(&mut w, columns, rows, false).map_err(|e| e.to_string())?,
            "ndjson" => write_json_export(&mut w, columns, rows, true).map_err(|e| e.to_string())?,
            "sql" => write_sql_export(&mut w, engine, target_table, columns, rows)
                .map_err(|e| e.to_string())?,
            "xlsx" => write_xlsx_export(&mut w, columns, rows).map_err(|e| e.to_string())?,
            _ => return Err(format!("Unsupported export format: {format}")),
        }
        w.flush().map_err(|e| e.to_string())?;
    }
    cw.flush().map_err(|e| e.to_string())?;
    Ok((rows.len() as u64, cw.bytes_written))
}

fn write_csv_field<W: Write>(w: &mut W, s: &str) -> std::io::Result<()> {
    if s.contains([',', '"', '\n', '\r']) {
        w.write_all(b"\"")?;
        for b in s.as_bytes() {
            if *b == b'"' {
                w.write_all(b"\"\"")?;
            } else {
                w.write_all(&[*b])?;
            }
        }
        w.write_all(b"\"")
    } else {
        w.write_all(s.as_bytes())
    }
}

fn write_csv_export<W: Write>(
    w: &mut W,
    columns: &[String],
    rows: &[Vec<DbCell>],
) -> std::io::Result<()> {
    for (i, c) in columns.iter().enumerate() {
        if i > 0 {
            w.write_all(b",")?;
        }
        write_csv_field(w, c)?;
    }
    w.write_all(b"\n")?;
    for row in rows {
        for (i, cell) in row.iter().enumerate() {
            if i > 0 {
                w.write_all(b",")?;
            }
            if cell.kind != 2 {
                write_csv_field(w, &cell.value)?;
            }
        }
        w.write_all(b"\n")?;
    }
    Ok(())
}

fn cell_to_json_val(cell: &DbCell) -> serde_json::Value {
    match cell.kind {
        2 => serde_json::Value::Null,
        1 => {
            if let Ok(i) = cell.value.parse::<i64>() {
                serde_json::Value::from(i)
            } else if let Ok(f) = cell.value.parse::<f64>() {
                if f.is_finite() {
                    serde_json::Value::from(f)
                } else {
                    serde_json::Value::String(cell.value.clone())
                }
            } else if cell.value == "true" {
                serde_json::Value::Bool(true)
            } else if cell.value == "false" {
                serde_json::Value::Bool(false)
            } else {
                serde_json::Value::String(cell.value.clone())
            }
        }
        _ => serde_json::Value::String(cell.value.clone()),
    }
}

fn write_json_export<W: Write>(
    w: &mut W,
    columns: &[String],
    rows: &[Vec<DbCell>],
    ndjson: bool,
) -> std::io::Result<()> {
    if !ndjson {
        w.write_all(b"[\n")?;
    }
    for (r_idx, row) in rows.iter().enumerate() {
        let mut obj = serde_json::Map::with_capacity(columns.len());
        for (c_idx, col_name) in columns.iter().enumerate() {
            let val = row
                .get(c_idx)
                .map(cell_to_json_val)
                .unwrap_or(serde_json::Value::Null);
            obj.insert(col_name.clone(), val);
        }
        let line = serde_json::to_string(&serde_json::Value::Object(obj)).unwrap_or_default();
        if ndjson {
            w.write_all(line.as_bytes())?;
            w.write_all(b"\n")?;
        } else {
            if r_idx > 0 {
                w.write_all(b",\n")?;
            }
            w.write_all(b"  ")?;
            w.write_all(line.as_bytes())?;
        }
    }
    if !ndjson {
        w.write_all(b"\n]\n")?;
    }
    Ok(())
}

fn write_sql_export<W: Write>(
    w: &mut W,
    engine: &str,
    target_table: &str,
    columns: &[String],
    rows: &[Vec<DbCell>],
) -> std::io::Result<()> {
    let quoted_cols: Vec<String> = columns.iter().map(|c| quote_ident(engine, c)).collect();
    let cols_joined = quoted_cols.join(", ");
    for row in rows {
        let mut vals = Vec::with_capacity(columns.len());
        for idx in 0..columns.len() {
            let Some(cell) = row.get(idx) else {
                vals.push("NULL".to_string());
                continue;
            };
            match cell.kind {
                2 => vals.push("NULL".to_string()),
                1 if cell.value.parse::<f64>().is_ok_and(|f| f.is_finite()) => {
                    vals.push(cell.value.clone())
                }
                3 if engine == "sqlite" => {
                    let hex_clean = cell
                        .value
                        .strip_prefix("0x")
                        .or_else(|| cell.value.strip_prefix("0X"))
                        .unwrap_or(&cell.value);
                    vals.push(format!("X'{hex_clean}'"));
                }
                _ => vals.push(quote_sql_literal(&cell.value)),
            }
        }
        writeln!(
            w,
            "INSERT INTO {target_table} ({cols_joined}) VALUES ({});",
            vals.join(", ")
        )?;
    }
    Ok(())
}

fn xlsx_col_letters(mut idx: usize) -> String {
    let mut chars = Vec::new();
    loop {
        chars.push((b'A' + (idx % 26) as u8) as char);
        if idx < 26 {
            break;
        }
        idx = idx / 26 - 1;
    }
    chars.iter().rev().collect()
}

fn xml_escape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 8);
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            c if c.is_control() && !matches!(c, '\t' | '\n' | '\r') => {}
            c => out.push(c),
        }
    }
    out
}

/// Writes a valid OpenXML `.xlsx` archive (PKZIP Deflate with `[Content_Types].xml`, `_rels/.rels`,
/// `xl/workbook.xml`, `xl/_rels/workbook.xml.rels`, `xl/styles.xml`, and `xl/worksheets/sheet1.xml`).
fn write_xlsx_export<W: Write>(
    out: &mut W,
    columns: &[String],
    rows: &[Vec<DbCell>],
) -> std::io::Result<()> {
    let mut sheet = String::with_capacity(4096 + rows.len() * 96);
    sheet.push_str(r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#);
    sheet.push_str(
        r#"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#,
    );

    // Header row (row 1)
    sheet.push_str(r#"<row r="1">"#);
    for (c_idx, col_name) in columns.iter().enumerate() {
        let coord = format!("{}1", xlsx_col_letters(c_idx));
        sheet.push_str(&format!(
            r#"<c r="{coord}" s="1" t="inlineStr"><is><t xml:space="preserve">{}</t></is></c>"#,
            xml_escape(col_name)
        ));
    }
    sheet.push_str("</row>");

    // Data rows (row 2..)
    for (r_idx, row) in rows.iter().enumerate() {
        let row_num = r_idx + 2;
        sheet.push_str(&format!(r#"<row r="{row_num}">"#));
        for (c_idx, cell) in row.iter().enumerate() {
            if cell.kind == 2 {
                continue;
            }
            let coord = format!("{}{row_num}", xlsx_col_letters(c_idx));
            if cell.kind == 1
                && cell.value.len() <= 15
                && cell.value.parse::<f64>().is_ok_and(|f| f.is_finite())
            {
                sheet.push_str(&format!(r#"<c r="{coord}"><v>{}</v></c>"#, cell.value));
            } else {
                sheet.push_str(&format!(
                    r#"<c r="{coord}" t="inlineStr"><is><t xml:space="preserve">{}</t></is></c>"#,
                    xml_escape(&cell.value)
                ));
            }
        }
        sheet.push_str("</row>");
    }
    sheet.push_str("</sheetData></worksheet>");

    let entries: &[(&str, &[u8])] = &[
        (
            "[Content_Types].xml",
            br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
</Types>"#,
        ),
        (
            "_rels/.rels",
            br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>"#,
        ),
        (
            "xl/workbook.xml",
            br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Export" sheetId="1" r:id="rId1"/>
  </sheets>
</workbook>"#,
        ),
        (
            "xl/_rels/workbook.xml.rels",
            br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>"#,
        ),
        (
            "xl/styles.xml",
            br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <fonts count="2">
    <font><sz val="11"/><name val="Calibri"/></font>
    <font><b/><sz val="11"/><name val="Calibri"/></font>
  </fonts>
  <fills count="2">
    <fill><patternFill patternType="none"/></fill>
    <fill><patternFill patternType="gray125"/></fill>
  </fills>
  <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="2">
    <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
    <xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>
  </cellXfs>
</styleSheet>"#,
        ),
        ("xl/worksheets/sheet1.xml", sheet.as_bytes()),
    ];

    struct ZipCentralRecord {
        name: Vec<u8>,
        crc32: u32,
        comp_size: u32,
        uncomp_size: u32,
        local_offset: u32,
    }

    let mut offset: u32 = 0;
    let mut central: Vec<ZipCentralRecord> = Vec::with_capacity(entries.len());

    for &(name, data) in entries {
        let mut hasher = crc32fast::Hasher::new();
        hasher.update(data);
        let crc = hasher.finalize();

        let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
        enc.write_all(data)?;
        let compressed = enc.finish()?;

        let name_bytes = name.as_bytes().to_vec();
        let comp_size = compressed.len() as u32;
        let uncomp_size = data.len() as u32;
        let local_offset = offset;

        // Local file header (30 bytes + filename)
        out.write_all(&0x0403_4b50u32.to_le_bytes())?;
        out.write_all(&20u16.to_le_bytes())?; // version needed = 2.0
        out.write_all(&0x0800u16.to_le_bytes())?; // UTF-8 flag
        out.write_all(&8u16.to_le_bytes())?; // method 8 = Deflate
        out.write_all(&0u16.to_le_bytes())?; // mod time
        out.write_all(&0u16.to_le_bytes())?; // mod date
        out.write_all(&crc.to_le_bytes())?;
        out.write_all(&comp_size.to_le_bytes())?;
        out.write_all(&uncomp_size.to_le_bytes())?;
        out.write_all(&(name_bytes.len() as u16).to_le_bytes())?;
        out.write_all(&0u16.to_le_bytes())?; // extra len
        out.write_all(&name_bytes)?;
        out.write_all(&compressed)?;

        offset += 30 + (name_bytes.len() as u32) + comp_size;
        central.push(ZipCentralRecord {
            name: name_bytes,
            crc32: crc,
            comp_size,
            uncomp_size,
            local_offset,
        });
    }

    let cd_offset = offset;
    let mut cd_size: u32 = 0;
    for rec in &central {
        out.write_all(&0x0201_4b50u32.to_le_bytes())?;
        out.write_all(&20u16.to_le_bytes())?; // version made by
        out.write_all(&20u16.to_le_bytes())?; // version needed
        out.write_all(&0x0800u16.to_le_bytes())?; // UTF-8
        out.write_all(&8u16.to_le_bytes())?; // Deflate
        out.write_all(&0u16.to_le_bytes())?;
        out.write_all(&0u16.to_le_bytes())?;
        out.write_all(&rec.crc32.to_le_bytes())?;
        out.write_all(&rec.comp_size.to_le_bytes())?;
        out.write_all(&rec.uncomp_size.to_le_bytes())?;
        out.write_all(&(rec.name.len() as u16).to_le_bytes())?;
        out.write_all(&0u16.to_le_bytes())?; // extra
        out.write_all(&0u16.to_le_bytes())?; // comment
        out.write_all(&0u16.to_le_bytes())?; // disk start
        out.write_all(&0u16.to_le_bytes())?; // internal attr
        out.write_all(&0u32.to_le_bytes())?; // external attr
        out.write_all(&rec.local_offset.to_le_bytes())?;
        out.write_all(&rec.name)?;
        cd_size += 46 + (rec.name.len() as u32);
    }

    // End of central directory record (22 bytes)
    out.write_all(&0x0605_4b50u32.to_le_bytes())?;
    out.write_all(&0u16.to_le_bytes())?;
    out.write_all(&0u16.to_le_bytes())?;
    out.write_all(&(central.len() as u16).to_le_bytes())?;
    out.write_all(&(central.len() as u16).to_le_bytes())?;
    out.write_all(&cd_size.to_le_bytes())?;
    out.write_all(&cd_offset.to_le_bytes())?;
    out.write_all(&0u16.to_le_bytes())?;
    Ok(())
}

// ============================================================================
// Pure-Rust SQL Script Splitter & CSV / JSON Importer
// ============================================================================

pub(super) fn read_sql_script_file(path: &str) -> Result<String, String> {
    let bytes = fs::read(path).map_err(|e| format!("Cannot read '{path}': {e}"))?;
    if bytes.len() > 64 * 1024 * 1024 {
        return Err("File exceeds 64 MiB safety limit".into());
    }
    let slice = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&bytes);
    Ok(String::from_utf8_lossy(slice).into_owned())
}

pub(super) fn split_sql_statements(script: &str) -> Vec<String> {
    let mut stmts = Vec::new();
    let mut cur = String::new();
    let mut chars = script.chars().peekable();
    let mut quote: Option<char> = None;

    while let Some(ch) = chars.next() {
        if let Some(q) = quote {
            cur.push(ch);
            if ch == '\\' && q == '\'' {
                if let Some(escaped) = chars.next() {
                    cur.push(escaped);
                }
            } else if ch == q {
                if chars.peek() == Some(&q) {
                    if let Some(doubled) = chars.next() {
                        cur.push(doubled);
                    }
                } else {
                    quote = None;
                }
            }
            continue;
        }

        if ch == '-' && chars.peek() == Some(&'-') {
            let _ = chars.next();
            for c in chars.by_ref() {
                if c == '\n' {
                    cur.push('\n');
                    break;
                }
            }
            continue;
        }
        if ch == '/' && chars.peek() == Some(&'*') {
            let _ = chars.next();
            while let Some(c) = chars.next() {
                if c == '*' && chars.peek() == Some(&'/') {
                    let _ = chars.next();
                    break;
                }
            }
            cur.push(' ');
            continue;
        }
        if matches!(ch, '\'' | '"' | '`') {
            quote = Some(ch);
            cur.push(ch);
            continue;
        }
        if ch == ';' {
            let clean = strip_leading_sql_comments(&cur).trim();
            if !clean.is_empty() {
                stmts.push(cur.trim().to_string());
            }
            cur.clear();
            continue;
        }
        cur.push(ch);
    }

    let clean = strip_leading_sql_comments(&cur).trim();
    if !clean.is_empty() {
        stmts.push(cur.trim().to_string());
    }
    stmts
}

fn parse_csv_records(content: &str) -> Vec<Vec<String>> {
    let mut rows: Vec<Vec<String>> = Vec::new();
    let mut row: Vec<String> = Vec::new();
    let mut field = String::new();
    let mut in_quotes = false;
    let mut chars = content.chars().peekable();

    while let Some(ch) = chars.next() {
        if in_quotes {
            if ch == '"' {
                if chars.peek() == Some(&'"') {
                    let _ = chars.next();
                    field.push('"');
                } else {
                    in_quotes = false;
                }
            } else {
                field.push(ch);
            }
        } else {
            match ch {
                '"' if field.is_empty() => in_quotes = true,
                ',' => {
                    row.push(std::mem::take(&mut field));
                }
                '\r' => {
                    if chars.peek() == Some(&'\n') {
                        let _ = chars.next();
                    }
                    row.push(std::mem::take(&mut field));
                    if !(row.len() == 1 && row[0].is_empty()) {
                        rows.push(std::mem::take(&mut row));
                    } else {
                        row.clear();
                    }
                }
                '\n' => {
                    row.push(std::mem::take(&mut field));
                    if !(row.len() == 1 && row[0].is_empty()) {
                        rows.push(std::mem::take(&mut row));
                    } else {
                        row.clear();
                    }
                }
                other => field.push(other),
            }
        }
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(field);
        if !(row.len() == 1 && row[0].is_empty()) {
            rows.push(row);
        }
    }
    rows
}

pub(super) fn parse_import_dataset(
    format: &str,
    raw_text: &str,
    has_header: bool,
    table_cols: &[String],
    null_tokens: &HashSet<String>,
) -> Result<(Vec<String>, Vec<Vec<Option<String>>>), String> {
    if format == "csv" {
        let records = parse_csv_records(raw_text);
        if records.is_empty() {
            return Ok((Vec::new(), Vec::new()));
        }
        let (target_cols, start_idx) = if has_header {
            let hdr: Vec<String> = records[0].iter().map(|s| s.trim().to_string()).collect();
            (hdr, 1usize)
        } else {
            let count = records[0].len().min(table_cols.len());
            (table_cols[..count].to_vec(), 0usize)
        };
        if target_cols.is_empty() {
            return Err("CSV contains no columns to import".into());
        }
        let mut out_rows = Vec::with_capacity(records.len().saturating_sub(start_idx));
        for rec in &records[start_idx..] {
            let mut vals = Vec::with_capacity(target_cols.len());
            for idx in 0..target_cols.len() {
                let raw = rec.get(idx).cloned().unwrap_or_default();
                if null_tokens.contains(&raw) {
                    vals.push(None);
                } else {
                    vals.push(Some(raw));
                }
            }
            out_rows.push(vals);
        }
        Ok((target_cols, out_rows))
    } else {
        let trimmed = raw_text.trim();
        if trimmed.is_empty() {
            return Ok((Vec::new(), Vec::new()));
        }
        let objs: Vec<serde_json::Value> = if trimmed.starts_with('[') {
            serde_json::from_str(trimmed).map_err(|e| format!("Invalid JSON array: {e}"))?
        } else {
            let mut list = Vec::new();
            for line in trimmed.lines() {
                let l = line.trim();
                if !l.is_empty() {
                    list.push(
                        serde_json::from_str(l).map_err(|e| format!("Invalid NDJSON line: {e}"))?,
                    );
                }
            }
            list
        };
        if objs.is_empty() {
            return Ok((Vec::new(), Vec::new()));
        }
        let first_map = objs[0]
            .as_object()
            .ok_or_else(|| "JSON import items must be JSON objects".to_string())?;
        let mut target_cols: Vec<String> = Vec::new();
        for col in table_cols {
            if first_map.keys().any(|k| k.eq_ignore_ascii_case(col)) {
                target_cols.push(col.clone());
            }
        }
        if target_cols.is_empty() {
            target_cols = first_map.keys().cloned().collect();
        }
        let mut out_rows = Vec::with_capacity(objs.len());
        for item in &objs {
            let Some(m) = item.as_object() else {
                continue;
            };
            let mut row = Vec::with_capacity(target_cols.len());
            for col in &target_cols {
                let matched = m
                    .get(col)
                    .or_else(|| m.iter().find(|(k, _)| k.eq_ignore_ascii_case(col)).map(|(_, v)| v));
                match matched {
                    None | Some(serde_json::Value::Null) => row.push(None),
                    Some(serde_json::Value::String(s)) if null_tokens.contains(s) => row.push(None),
                    Some(serde_json::Value::String(s)) => row.push(Some(s.clone())),
                    Some(other) => row.push(Some(other.to_string())),
                }
            }
            out_rows.push(row);
        }
        Ok((target_cols, out_rows))
    }
}

pub(super) fn import_into_sqlite(
    guard: &mut SqliteBackend,
    table_name: &str,
    format: &str,
    raw_text: &str,
    has_header: bool,
    null_tokens: &HashSet<String>,
) -> Result<u64, String> {
    let ro_conn = open_sqlite_conn(&guard.file_path, true)?;
    let schema_cols = read_sqlite_columns(&ro_conn, table_name)?;
    drop(ro_conn);
    if schema_cols.is_empty() {
        return Err(format!("SQLite table '{table_name}' does not exist"));
    }
    let col_names: Vec<String> = schema_cols.iter().map(|c| c.name.clone()).collect();
    let type_map: HashMap<String, String> = schema_cols
        .into_iter()
        .map(|c| (c.name.to_ascii_lowercase(), c.data_type))
        .collect();

    let (target_cols, rows) =
        parse_import_dataset(format, raw_text, has_header, &col_names, null_tokens)?;
    if rows.is_empty() {
        return Ok(0);
    }

    let quoted_cols: Vec<String> = target_cols
        .iter()
        .map(|c| quote_ident("sqlite", c))
        .collect();
    let placeholders: Vec<&str> = vec!["?"; target_cols.len()];
    let insert_sql = format!(
        "INSERT INTO {} ({}) VALUES ({})",
        quote_ident("sqlite", table_name),
        quoted_cols.join(", "),
        placeholders.join(", ")
    );

    if let Some(ref conn) = guard.tx_conn {
        let mut stmt = conn.prepare(&insert_sql).map_err(|e| e.to_string())?;
        for r in &rows {
            let mut params = Vec::with_capacity(target_cols.len());
            for (idx, cell_opt) in r.iter().enumerate() {
                let dt = type_map
                    .get(&target_cols[idx].to_ascii_lowercase())
                    .map(String::as_str)
                    .unwrap_or("TEXT");
                params.push(match cell_opt {
                    None => rusqlite::types::Value::Null,
                    Some(v) => sqlite_param_from_input(dt, false, v)?,
                });
            }
            stmt.execute(rusqlite::params_from_iter(params))
                .map_err(|e| e.to_string())?;
        }
    } else {
        let mut conn = open_sqlite_conn(&guard.file_path, false)?;
        let tx = conn.transaction().map_err(|e| e.to_string())?;
        {
            let mut stmt = tx.prepare(&insert_sql).map_err(|e| e.to_string())?;
            for r in &rows {
                let mut params = Vec::with_capacity(target_cols.len());
                for (idx, cell_opt) in r.iter().enumerate() {
                    let dt = type_map
                        .get(&target_cols[idx].to_ascii_lowercase())
                        .map(String::as_str)
                        .unwrap_or("TEXT");
                    params.push(match cell_opt {
                        None => rusqlite::types::Value::Null,
                        Some(v) => sqlite_param_from_input(dt, false, v)?,
                    });
                }
                stmt.execute(rusqlite::params_from_iter(params))
                    .map_err(|e| e.to_string())?;
            }
        }
        tx.commit().map_err(|e| e.to_string())?;
    }
    guard.snapshots.clear();
    Ok(rows.len() as u64)
}

pub(super) async fn import_into_clickhouse(
    ch: &ClickHouseBackend,
    db: &str,
    table_name: &str,
    format: &str,
    raw_text: &str,
    has_header: bool,
    null_tokens: &HashSet<String>,
) -> Result<u64, String> {
    let col_sql = format!(
        "SELECT name FROM system.columns WHERE database = {} AND table = {} ORDER BY position FORMAT JSONCompact",
        quote_sql_literal(db),
        quote_sql_literal(table_name)
    );
    let col_res = ch.query_json_compact(&col_sql, db).await?;
    let col_names: Vec<String> = col_res
        .rows
        .into_iter()
        .filter_map(|r| r.first().map(|c| c.value.clone()))
        .collect();
    if col_names.is_empty() {
        return Err(format!("ClickHouse table '{db}.{table_name}' does not exist"));
    }

    let (target_cols, rows) =
        parse_import_dataset(format, raw_text, has_header, &col_names, null_tokens)?;
    if rows.is_empty() {
        return Ok(0);
    }

    let quoted_cols: Vec<String> = target_cols
        .iter()
        .map(|c| quote_ident("clickhouse", c))
        .collect();
    let header = format!(
        "INSERT INTO {}.{} ({}) VALUES ",
        quote_ident("clickhouse", db),
        quote_ident("clickhouse", table_name),
        quoted_cols.join(", ")
    );

    for chunk in rows.chunks(500) {
        let tuples: Vec<String> = chunk
            .iter()
            .map(|r| {
                let vals: Vec<String> = r
                    .iter()
                    .map(|opt| match opt {
                        None => "NULL".to_string(),
                        Some(v) => quote_sql_literal(v),
                    })
                    .collect();
                format!("({})", vals.join(", "))
            })
            .collect();
        let batch_sql = format!("{header}{}", tuples.join(", "));
        ch.raw_exec(&batch_sql, db).await?;
    }
    Ok(rows.len() as u64)
}
