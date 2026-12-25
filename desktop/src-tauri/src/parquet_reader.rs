//! Pure-Rust Apache Parquet (`PAR1`) Columnar Reader for `FileSQL` (`parquet_reader.rs`).

use crate::parquet_thrift::{
    decode_rle_hybrid, decompress_page, parse_file_metadata, parse_page_header, ColMeta, SchemaElem,
};
use rusqlite::{types::Value as SqlValue, Connection as SqliteConn};

#[derive(Debug, Clone)]
pub struct ParquetLeafCol {
    pub name: String,
    pub phys_type: i32,
    pub type_len: i32,
    pub max_def_level: u8,
    pub max_rep_level: u8,
    pub sql_type: &'static str,
}

fn collect_leaves(
    schema: &[SchemaElem],
    idx: &mut usize,
    prefix: &str,
    def_lvl: u8,
    rep_lvl: u8,
    out: &mut Vec<ParquetLeafCol>,
) {
    let Some(elem) = schema.get(*idx) else { return };
    *idx += 1;
    let is_root = prefix.is_empty() && elem.phys_type.is_none() && *idx == 1;
    let next_def = if is_root { 0 } else { def_lvl + u8::from(matches!(elem.repetition_type, Some(1 | 2))) };
    let next_rep = if is_root { 0 } else { rep_lvl + u8::from(elem.repetition_type == Some(2)) };
    let full_name = if is_root {
        String::new()
    } else if prefix.is_empty() {
        elem.name.clone()
    } else {
        format!("{prefix}.{}", elem.name)
    };
    if let Some(nc) = elem.num_children.filter(|&n| n > 0) {
        for _ in 0..nc {
            collect_leaves(schema, idx, &full_name, next_def, next_rep, out);
        }
    } else if let Some(pt) = elem.phys_type {
        out.push(ParquetLeafCol {
            name: full_name,
            phys_type: pt,
            type_len: elem.type_length,
            max_def_level: next_def,
            max_rep_level: next_rep,
            sql_type: match pt {
                0..=2 => "INTEGER",
                4 | 5 => "REAL",
                _ => "TEXT",
            },
        });
    }
}

fn decode_plain_values(phys_type: i32, type_len: i32, buf: &[u8], count: usize) -> Result<Vec<SqlValue>, String> {
    let (mut out, mut pos) = (Vec::with_capacity(count), 0usize);
    if phys_type == 0 {
        for i in 0..count {
            out.push(SqlValue::Integer(i64::from((*buf.get(i / 8).unwrap_or(&0) >> (i % 8)) & 1)));
        }
        return Ok(out);
    }
    for _ in 0..count {
        match phys_type {
            1 => {
                let s = buf.get(pos..pos + 4).ok_or("INT32 EOF")?;
                pos += 4;
                out.push(SqlValue::Integer(i64::from(i32::from_le_bytes([s[0], s[1], s[2], s[3]]))));
            }
            2 => {
                let s = buf.get(pos..pos + 8).ok_or("INT64 EOF")?;
                pos += 8;
                out.push(SqlValue::Integer(i64::from_le_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]])));
            }
            3 => {
                let s = buf.get(pos..pos + 12).ok_or("INT96 EOF")?;
                pos += 12;
                let nanos = u64::from_le_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]]);
                let julian = i64::from(u32::from_le_bytes([s[8], s[9], s[10], s[11]]));
                out.push(SqlValue::Integer((julian - 2_440_588) * 86_400_000 + (nanos / 1_000_000) as i64));
            }
            4 => {
                let s = buf.get(pos..pos + 4).ok_or("FLOAT EOF")?;
                pos += 4;
                out.push(SqlValue::Real(f64::from(f32::from_le_bytes([s[0], s[1], s[2], s[3]]))));
            }
            5 => {
                let s = buf.get(pos..pos + 8).ok_or("DOUBLE EOF")?;
                pos += 8;
                out.push(SqlValue::Real(f64::from_le_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]])));
            }
            6 => {
                let ls = buf.get(pos..pos + 4).ok_or("BYTE_ARRAY len EOF")?;
                let len = u32::from_le_bytes([ls[0], ls[1], ls[2], ls[3]]) as usize;
                pos += 4;
                let bs = buf.get(pos..pos + len).ok_or("BYTE_ARRAY payload EOF")?;
                pos += len;
                out.push(SqlValue::Text(
                    std::str::from_utf8(bs).map(str::to_owned).unwrap_or_else(|_| format!("0x{}", hex::encode(bs))),
                ));
            }
            7 => {
                let len = type_len.max(0) as usize;
                let bs = buf.get(pos..pos + len).ok_or("FIXED_LEN EOF")?;
                pos += len;
                out.push(SqlValue::Text(
                    std::str::from_utf8(bs).map(str::to_owned).unwrap_or_else(|_| format!("0x{}", hex::encode(bs))),
                ));
            }
            _ => out.push(SqlValue::Null),
        }
    }
    Ok(out)
}

fn bit_width_for_max(v: u8) -> u8 {
    if v == 0 { 0 } else { (8 - v.leading_zeros()) as u8 }
}

fn read_column_chunk(file_bytes: &[u8], leaf: &ParquetLeafCol, meta: &ColMeta, max_rows: usize) -> Result<Vec<SqlValue>, String> {
    let mut pos = meta.dict_page_offset.filter(|&o| o > 0).unwrap_or(meta.data_page_offset) as usize;
    let target = (meta.num_values.max(0) as usize).min(max_rows);
    let mut dict: Option<Vec<SqlValue>> = None;
    let mut values = Vec::with_capacity(target);

    while values.len() < target && pos < file_bytes.len() {
        let (ph, hdr_len) = parse_page_header(&file_bytes[pos..])?;
        pos += hdr_len;
        let comp_len = ph.compressed_size.max(0) as usize;
        let page_raw = file_bytes.get(pos..pos + comp_len).ok_or("Parquet page payload EOF")?;
        pos += comp_len;

        if ph.page_type == 2 {
            let uncomp = decompress_page(meta.codec, page_raw, ph.uncompressed_size.max(0) as usize)?;
            dict = Some(decode_plain_values(leaf.phys_type, leaf.type_len, &uncomp, ph.num_values.max(0) as usize)?);
            continue;
        }
        if ph.page_type != 0 && ph.page_type != 3 {
            continue;
        }

        let nvals = ph.num_values.max(0) as usize;
        let (def_levels, val_bytes) = if ph.page_type == 3 {
            let (rep_len, def_len) = (ph.rep_levels_byte_len.max(0) as usize, ph.def_levels_byte_len.max(0) as usize);
            let defs = if leaf.max_def_level > 0 {
                decode_rle_hybrid(page_raw.get(rep_len..rep_len + def_len).unwrap_or(&[]), bit_width_for_max(leaf.max_def_level), nvals)?
            } else {
                vec![0; nvals]
            };
            let rest = page_raw.get(rep_len + def_len..).unwrap_or(&[]);
            let uncomp = if ph.is_compressed_v2 {
                decompress_page(meta.codec, rest, (ph.uncompressed_size as usize).saturating_sub(rep_len + def_len))?
            } else {
                rest.to_vec()
            };
            (defs, uncomp)
        } else {
            let uncomp = decompress_page(meta.codec, page_raw, ph.uncompressed_size.max(0) as usize)?;
            let mut off = 0usize;
            if leaf.max_rep_level > 0 && uncomp.len() >= 4 {
                off += 4 + u32::from_le_bytes([uncomp[0], uncomp[1], uncomp[2], uncomp[3]]) as usize;
            }
            let defs = if leaf.max_def_level > 0 && off + 4 <= uncomp.len() {
                let dlen = u32::from_le_bytes([uncomp[off], uncomp[off + 1], uncomp[off + 2], uncomp[off + 3]]) as usize;
                off += 4;
                let dslice = uncomp.get(off..off + dlen).unwrap_or(&[]);
                off += dlen;
                decode_rle_hybrid(dslice, bit_width_for_max(leaf.max_def_level), nvals)?
            } else {
                vec![u32::from(leaf.max_def_level); nvals]
            };
            (defs, uncomp.get(off..).unwrap_or(&[]).to_vec())
        };

        let non_null = def_levels.iter().filter(|&&d| d == u32::from(leaf.max_def_level)).count();
        let non_null_vals = if matches!(ph.encoding, 2 | 8) {
            let d = dict.as_ref().ok_or("Dictionary page missing before RLE_DICTIONARY data page")?;
            let idxs = decode_rle_hybrid(val_bytes.get(1..).unwrap_or(&[]), *val_bytes.first().unwrap_or(&0), non_null)?;
            idxs.into_iter().map(|i| d.get(i as usize).cloned().unwrap_or(SqlValue::Null)).collect()
        } else if ph.encoding == 0 {
            decode_plain_values(leaf.phys_type, leaf.type_len, &val_bytes, non_null)?
        } else {
            return Err(format!("Unsupported Parquet page encoding {}", ph.encoding));
        };

        let mut vi = 0usize;
        for d in def_levels {
            if values.len() >= target {
                break;
            }
            if d == u32::from(leaf.max_def_level) {
                values.push(non_null_vals.get(vi).cloned().unwrap_or(SqlValue::Null));
                vi += 1;
            } else {
                values.push(SqlValue::Null);
            }
        }
    }
    Ok(values)
}

pub fn load_parquet_into_sqlite(
    conn: &SqliteConn,
    table_alias: &str,
    file_bytes: &[u8],
    max_load_rows: usize,
) -> Result<(Vec<(String, String)>, usize), String> {
    if file_bytes.len() < 12 || &file_bytes[..4] != b"PAR1" || &file_bytes[file_bytes.len() - 4..] != b"PAR1" {
        return Err("Not a valid Apache Parquet (PAR1) file".into());
    }
    let flen_off = file_bytes.len() - 8;
    let footer_len = u32::from_le_bytes([file_bytes[flen_off], file_bytes[flen_off + 1], file_bytes[flen_off + 2], file_bytes[flen_off + 3]]) as usize;
    let footer_start = flen_off.checked_sub(footer_len).ok_or("Corrupt Parquet footer length")?;
    let (num_rows, schema, row_groups) = parse_file_metadata(&file_bytes[footer_start..flen_off])?;
    let (mut leaves, mut s_idx) = (Vec::new(), 0usize);
    collect_leaves(&schema, &mut s_idx, "", 0, 0, &mut leaves);
    if leaves.is_empty() {
        return Err("Parquet file contains no readable leaf columns".into());
    }

    let col_defs: Vec<String> = leaves.iter().map(|c| format!("\"{}\" {}", c.name.replace('"', "\"\""), c.sql_type)).collect();
    let q_tbl = format!("\"{}\"", table_alias.replace('"', "\"\""));
    conn.execute_batch(&format!("CREATE TABLE {q_tbl} ({});", col_defs.join(", ")))
        .map_err(|e| format!("Parquet SQLite table create failed: {e}"))?;

    let insert_sql = format!("INSERT INTO {q_tbl} VALUES ({})", vec!["?"; leaves.len()].join(", "));
    let mut total_loaded = 0usize;
    conn.execute_batch("BEGIN;").map_err(|e| e.to_string())?;
    {
        let mut stmt = conn.prepare(&insert_sql).map_err(|e| e.to_string())?;
        for rg_cols in &row_groups {
            if total_loaded >= max_load_rows || rg_cols.len() < leaves.len() {
                break;
            }
            let rem = max_load_rows - total_loaded;
            let mut decoded_cols = Vec::with_capacity(leaves.len());
            let mut rg_row_cnt = usize::MAX;
            for (ci, leaf) in leaves.iter().enumerate() {
                let col_vals = read_column_chunk(file_bytes, leaf, &rg_cols[ci], rem)?;
                rg_row_cnt = rg_row_cnt.min(col_vals.len());
                decoded_cols.push(col_vals);
            }
            if rg_row_cnt == usize::MAX {
                rg_row_cnt = 0;
            }
            for r in 0..rg_row_cnt {
                let row_params: Vec<&SqlValue> = decoded_cols.iter().map(|c| &c[r]).collect();
                stmt.execute(rusqlite::params_from_iter(row_params))
                    .map_err(|e| format!("Parquet row insert failed: {e}"))?;
            }
            total_loaded += rg_row_cnt;
        }
    }
    conn.execute_batch("COMMIT;").map_err(|e| e.to_string())?;
    let meta_cols = leaves.into_iter().map(|c| (c.name, c.sql_type.to_string())).collect();
    Ok((meta_cols, (num_rows.max(total_loaded as i64)) as usize))
}
