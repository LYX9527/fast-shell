//! Parquet Thrift Compact Metadata & Page Compression/RLE Primitives (`parquet_thrift.rs`).

use flate2::read::{GzDecoder, ZlibDecoder};
use std::io::Read;

#[derive(Debug, Clone, Default)]
pub(crate) struct SchemaElem {
    pub phys_type: Option<i32>,
    pub type_length: i32,
    pub repetition_type: Option<i32>,
    pub name: String,
    pub num_children: Option<i32>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct ColMeta {
    pub codec: i32,
    pub num_values: i64,
    pub data_page_offset: i64,
    pub dict_page_offset: Option<i64>,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct PageHdr {
    pub page_type: i32,
    pub uncompressed_size: i32,
    pub compressed_size: i32,
    pub num_values: i32,
    pub encoding: i32,
    pub def_levels_byte_len: i32,
    pub rep_levels_byte_len: i32,
    pub is_compressed_v2: bool,
}

struct ThriftReader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> ThriftReader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }
    fn read_u8(&mut self) -> Result<u8, String> {
        let b = *self.buf.get(self.pos).ok_or("Unexpected EOF in Parquet metadata")?;
        self.pos += 1;
        Ok(b)
    }
    fn read_varint(&mut self) -> Result<u64, String> {
        let (mut res, mut shift) = (0u64, 0);
        loop {
            let b = self.read_u8()?;
            res |= u64::from(b & 0x7f) << shift;
            if (b & 0x80) == 0 {
                return Ok(res);
            }
            shift += 7;
            if shift > 63 {
                return Err("Varint overflow in Parquet Thrift".into());
            }
        }
    }
    fn read_i32(&mut self) -> Result<i32, String> {
        let n = self.read_varint()? as u32;
        Ok(((n >> 1) as i32) ^ -((n & 1) as i32))
    }
    fn read_i64(&mut self) -> Result<i64, String> {
        let n = self.read_varint()?;
        Ok(((n >> 1) as i64) ^ -((n & 1) as i64))
    }
    fn read_bytes(&mut self) -> Result<&'a [u8], String> {
        let len = self.read_varint()? as usize;
        let end = self.pos.checked_add(len).ok_or("Overflow in Thrift binary")?;
        let slice = self.buf.get(self.pos..end).ok_or("EOF in Thrift binary")?;
        self.pos = end;
        Ok(slice)
    }
    fn read_field_header(&mut self, last_id: &mut i16) -> Result<Option<(i16, u8)>, String> {
        let b = self.read_u8()?;
        if b == 0 {
            return Ok(None);
        }
        let delta = (b >> 4) as i16;
        let fid = if delta == 0 { self.read_i32()? as i16 } else { *last_id + delta };
        *last_id = fid;
        Ok(Some((fid, b & 0x0f)))
    }
    fn read_list_header(&mut self) -> Result<(usize, u8), String> {
        let b = self.read_u8()?;
        let mut size = (b >> 4) as usize;
        if size == 15 {
            size = self.read_varint()? as usize;
        }
        Ok((size, b & 0x0f))
    }
    fn skip(&mut self, ftype: u8) -> Result<(), String> {
        match ftype {
            1 | 2 => Ok(()),
            3 => self.read_u8().map(|_| ()),
            4..=6 => self.read_varint().map(|_| ()),
            7 => {
                self.pos = self.pos.checked_add(8).filter(|&p| p <= self.buf.len()).ok_or("EOF")?;
                Ok(())
            }
            8 => self.read_bytes().map(|_| ()),
            9 | 10 => {
                let (cnt, et) = self.read_list_header()?;
                for _ in 0..cnt {
                    self.skip(et)?;
                }
                Ok(())
            }
            11 => {
                let cnt = self.read_varint()? as usize;
                if cnt > 0 {
                    let kv = self.read_u8()?;
                    for _ in 0..cnt {
                        self.skip(kv >> 4)?;
                        self.skip(kv & 0x0f)?;
                    }
                }
                Ok(())
            }
            12 => {
                let mut last = 0i16;
                while let Some((_, ft)) = self.read_field_header(&mut last)? {
                    self.skip(ft)?;
                }
                Ok(())
            }
            _ => Err(format!("Unsupported Thrift compact type {ftype}")),
        }
    }
}

pub(crate) fn parse_file_metadata(footer: &[u8]) -> Result<(i64, Vec<SchemaElem>, Vec<Vec<ColMeta>>), String> {
    let mut tr = ThriftReader::new(footer);
    let (mut num_rows, mut schema, mut row_groups, mut last) = (0i64, Vec::new(), Vec::new(), 0i16);
    while let Some((fid, ft)) = tr.read_field_header(&mut last)? {
        match (fid, ft) {
            (2, 9) => {
                let (cnt, _) = tr.read_list_header()?;
                for _ in 0..cnt {
                    let (mut e, mut el) = (SchemaElem::default(), 0i16);
                    while let Some((efid, eft)) = tr.read_field_header(&mut el)? {
                        match (efid, eft) {
                            (1, 5) => e.phys_type = Some(tr.read_i32()?),
                            (2, 5) => e.type_length = tr.read_i32()?,
                            (3, 5) => e.repetition_type = Some(tr.read_i32()?),
                            (4, 8) => e.name = String::from_utf8_lossy(tr.read_bytes()?).into_owned(),
                            (5, 5) => e.num_children = Some(tr.read_i32()?),
                            _ => tr.skip(eft)?,
                        }
                    }
                    schema.push(e);
                }
            }
            (3, 6) => num_rows = tr.read_i64()?,
            (4, 9) => {
                let (rg_cnt, _) = tr.read_list_header()?;
                for _ in 0..rg_cnt {
                    let (mut rg_last, mut cols) = (0i16, Vec::new());
                    while let Some((rfid, rft)) = tr.read_field_header(&mut rg_last)? {
                        if rfid == 1 && rft == 9 {
                            let (c_cnt, _) = tr.read_list_header()?;
                            for _ in 0..c_cnt {
                                let (mut cc_last, mut meta) = (0i16, None);
                                while let Some((cfid, cft)) = tr.read_field_header(&mut cc_last)? {
                                    if cfid == 3 && cft == 12 {
                                        let (mut cm, mut ml) = (ColMeta::default(), 0i16);
                                        while let Some((mfid, mft)) = tr.read_field_header(&mut ml)? {
                                            match (mfid, mft) {
                                                (4, 5) => cm.codec = tr.read_i32()?,
                                                (5, 6) => cm.num_values = tr.read_i64()?,
                                                (9, 6) => cm.data_page_offset = tr.read_i64()?,
                                                (11, 6) => cm.dict_page_offset = Some(tr.read_i64()?),
                                                _ => tr.skip(mft)?,
                                            }
                                        }
                                        meta = Some(cm);
                                    } else {
                                        tr.skip(cft)?;
                                    }
                                }
                                if let Some(m) = meta {
                                    cols.push(m);
                                }
                            }
                        } else {
                            tr.skip(rft)?;
                        }
                    }
                    row_groups.push(cols);
                }
            }
            _ => tr.skip(ft)?,
        }
    }
    Ok((num_rows, schema, row_groups))
}

pub(crate) fn parse_page_header(buf: &[u8]) -> Result<(PageHdr, usize), String> {
    let mut tr = ThriftReader::new(buf);
    let mut ph = PageHdr { is_compressed_v2: true, ..Default::default() };
    let mut last = 0i16;
    while let Some((fid, ft)) = tr.read_field_header(&mut last)? {
        match (fid, ft) {
            (1, 5) => ph.page_type = tr.read_i32()?,
            (2, 5) => ph.uncompressed_size = tr.read_i32()?,
            (3, 5) => ph.compressed_size = tr.read_i32()?,
            (5 | 7, 12) => {
                let mut dl = 0i16;
                while let Some((dfid, dft)) = tr.read_field_header(&mut dl)? {
                    match (dfid, dft) {
                        (1, 5) => ph.num_values = tr.read_i32()?,
                        (2, 5) => ph.encoding = tr.read_i32()?,
                        _ => tr.skip(dft)?,
                    }
                }
            }
            (8, 12) => {
                let mut dl = 0i16;
                while let Some((dfid, dft)) = tr.read_field_header(&mut dl)? {
                    match (dfid, dft) {
                        (1, 5) => ph.num_values = tr.read_i32()?,
                        (4, 5) => ph.encoding = tr.read_i32()?,
                        (5, 5) => ph.def_levels_byte_len = tr.read_i32()?,
                        (6, 5) => ph.rep_levels_byte_len = tr.read_i32()?,
                        (7, 1) => ph.is_compressed_v2 = true,
                        (7, 2) => ph.is_compressed_v2 = false,
                        _ => tr.skip(dft)?,
                    }
                }
            }
            _ => tr.skip(ft)?,
        }
    }
    Ok((ph, tr.pos))
}

fn decompress_snappy(src: &[u8]) -> Result<Vec<u8>, String> {
    let (mut pos, mut total_len, mut shift) = (0usize, 0usize, 0);
    loop {
        let b = *src.get(pos).ok_or("Snappy EOF")?;
        pos += 1;
        total_len |= ((b & 0x7f) as usize) << shift;
        if (b & 0x80) == 0 {
            break;
        }
        shift += 7;
    }
    let mut out = Vec::with_capacity(total_len.min(64 * 1024 * 1024));
    let copy_back = |out: &mut Vec<u8>, off: usize, len: usize| -> Result<(), String> {
        if off == 0 || off > out.len() {
            return Err("Invalid Snappy offset".into());
        }
        let s = out.len() - off;
        for i in 0..len {
            let b = out[s + i];
            out.push(b);
        }
        Ok(())
    };
    while pos < src.len() {
        let tag = src[pos];
        pos += 1;
        match tag & 0x03 {
            0 => {
                let code = (tag >> 2) as usize;
                let lit_len = if code < 60 {
                    code + 1
                } else {
                    let n = code - 59;
                    let mut l = 0usize;
                    for i in 0..n {
                        l |= (*src.get(pos + i).ok_or("Snappy EOF")? as usize) << (i * 8);
                    }
                    pos += n;
                    l + 1
                };
                out.extend_from_slice(src.get(pos..pos + lit_len).ok_or("Snappy slice EOF")?);
                pos += lit_len;
            }
            1 => {
                let len = (((tag >> 2) & 0x07) as usize) + 4;
                let off = (((tag & 0xe0) as usize) << 3) | (*src.get(pos).ok_or("Snappy EOF")? as usize);
                pos += 1;
                copy_back(&mut out, off, len)?;
            }
            2 => {
                let len = ((tag >> 2) as usize) + 1;
                let off = u16::from_le_bytes([*src.get(pos).ok_or("EOF")?, *src.get(pos + 1).ok_or("EOF")?]) as usize;
                pos += 2;
                copy_back(&mut out, off, len)?;
            }
            _ => {
                let len = ((tag >> 2) as usize) + 1;
                let s = src.get(pos..pos + 4).ok_or("EOF")?;
                pos += 4;
                copy_back(&mut out, u32::from_le_bytes([s[0], s[1], s[2], s[3]]) as usize, len)?;
            }
        }
    }
    Ok(out)
}

pub(crate) fn decompress_page(codec: i32, data: &[u8], expected: usize) -> Result<Vec<u8>, String> {
    match codec {
        0 => Ok(data.to_vec()),
        1 => decompress_snappy(data),
        2 => {
            let mut out = Vec::with_capacity(expected.max(data.len()));
            if GzDecoder::new(data).read_to_end(&mut out).is_ok() && !out.is_empty() {
                return Ok(out);
            }
            out.clear();
            ZlibDecoder::new(data).read_to_end(&mut out).map_err(|e| format!("Parquet GZIP error: {e}"))?;
            Ok(out)
        }
        other => Err(format!("Unsupported Parquet compression codec {other}")),
    }
}

pub(crate) fn decode_rle_hybrid(buf: &[u8], bit_width: u8, count: usize) -> Result<Vec<u32>, String> {
    if bit_width == 0 || count == 0 {
        return Ok(vec![0; count]);
    }
    let (mut out, mut pos) = (Vec::with_capacity(count), 0usize);
    let mask = if bit_width == 32 { u32::MAX } else { (1u32 << bit_width) - 1 };
    while out.len() < count && pos < buf.len() {
        let (mut hdr, mut sh) = (0u64, 0);
        loop {
            let b = *buf.get(pos).ok_or("RLE header EOF")?;
            pos += 1;
            hdr |= u64::from(b & 0x7f) << sh;
            if (b & 0x80) == 0 {
                break;
            }
            sh += 7;
        }
        if (hdr & 1) == 0 {
            let run_len = (hdr >> 1) as usize;
            let nbytes = (bit_width as usize).div_ceil(8);
            let mut val = 0u32;
            for i in 0..nbytes {
                val |= u32::from(*buf.get(pos + i).unwrap_or(&0)) << (i * 8);
            }
            pos += nbytes;
            out.extend(std::iter::repeat(val & mask).take(run_len.min(count - out.len())));
        } else {
            let num_groups = (hdr >> 1) as usize;
            let total_bytes = num_groups * (bit_width as usize);
            let chunk = buf.get(pos..pos.saturating_add(total_bytes).min(buf.len())).unwrap_or(&[]);
            pos += total_bytes;
            let mut bit_pos = 0usize;
            for _ in 0..(num_groups * 8) {
                if out.len() >= count {
                    break;
                }
                let mut v = 0u32;
                for b_idx in 0..(bit_width as usize) {
                    if let Some(&byte) = chunk.get((bit_pos + b_idx) / 8) {
                        v |= u32::from((byte >> ((bit_pos + b_idx) % 8)) & 1) << b_idx;
                    }
                }
                out.push(v & mask);
                bit_pos += bit_width as usize;
            }
        }
    }
    out.resize(count, 0);
    Ok(out)
}
