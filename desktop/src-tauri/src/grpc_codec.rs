//! Dynamic Protobuf JSON <-> Wire Encoder, Decoder & Sample Payload Generator (`grpc_codec.rs`).

use crate::grpc_proto::{
    decode_varint, encode_varint, parse_raw_wire_fields, ProtoEnumDef, ProtoFieldKind,
    ProtoSchemaRegistry, RawWireVal,
};
use base64::Engine as _;
use std::collections::{BTreeMap, HashMap};

impl ProtoSchemaRegistry {
    pub fn sample_json_for_message(&self, msg_name: &str, depth: usize) -> serde_json::Value {
        if depth > 4 {
            return serde_json::json!({});
        }
        if msg_name == "google.protobuf.Value" && depth > 1 {
            return serde_json::json!({ "stringValue": "" });
        }
        let Some(m) = self.messages.get(msg_name) else {
            return serde_json::json!({});
        };
        let mut obj = serde_json::Map::new();
        for f in &m.fields {
            if let ProtoFieldKind::Message(ref sub) = f.kind {
                if self.messages.get(sub).is_some_and(|sm| sm.is_map_entry) {
                    obj.insert(f.json_name.clone(), serde_json::json!({}));
                    continue;
                }
            }
            let single = match &f.kind {
                ProtoFieldKind::Double | ProtoFieldKind::Float => serde_json::json!(0.0),
                ProtoFieldKind::Bool => serde_json::json!(false),
                ProtoFieldKind::String | ProtoFieldKind::Bytes => serde_json::json!(""),
                ProtoFieldKind::Enum(en) => self
                    .enums
                    .get(en)
                    .and_then(|e| e.values.first())
                    .map(|(n, _)| serde_json::Value::String(n.clone()))
                    .unwrap_or_else(|| serde_json::json!(0)),
                ProtoFieldKind::Message(sub) => self.sample_json_for_message(sub, depth + 1),
                _ => serde_json::json!(0),
            };
            obj.insert(f.json_name.clone(), if f.repeated { serde_json::json!([single]) } else { single });
        }
        serde_json::Value::Object(obj)
    }

    pub fn encode_json_message(&self, msg_name: &str, val: &serde_json::Value) -> Result<Vec<u8>, String> {
        let Some(m) = self.messages.get(msg_name) else {
            return Ok(Vec::new());
        };
        let coerced: Option<serde_json::Value> = if !val.is_object() {
            match msg_name {
                "google.protobuf.DoubleValue"
                | "google.protobuf.FloatValue"
                | "google.protobuf.Int64Value"
                | "google.protobuf.UInt64Value"
                | "google.protobuf.Int32Value"
                | "google.protobuf.UInt32Value"
                | "google.protobuf.BoolValue"
                | "google.protobuf.StringValue"
                | "google.protobuf.BytesValue" => Some(serde_json::json!({ "value": val })),
                "google.protobuf.FieldMask" if val.is_string() => {
                    let paths: Vec<&str> = val
                        .as_str()
                        .unwrap_or("")
                        .split(',')
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .collect();
                    Some(serde_json::json!({ "paths": paths }))
                }
                "google.protobuf.Duration" if val.is_string() => {
                    let raw = val.as_str().unwrap_or("").trim().trim_end_matches('s');
                    if let Ok(secs_f) = raw.parse::<f64>() {
                        let secs = secs_f.trunc() as i64;
                        let nanos = ((secs_f - secs as f64) * 1_000_000_000.0).round() as i32;
                        Some(serde_json::json!({ "seconds": secs, "nanos": nanos }))
                    } else {
                        None
                    }
                }
                "google.protobuf.ListValue" if val.is_array() => {
                    Some(serde_json::json!({ "values": val }))
                }
                "google.protobuf.Value" => Some(match val {
                    serde_json::Value::Null => serde_json::json!({ "nullValue": "NULL_VALUE" }),
                    serde_json::Value::Bool(b) => serde_json::json!({ "boolValue": b }),
                    serde_json::Value::Number(n) => serde_json::json!({ "numberValue": n }),
                    serde_json::Value::String(s) => serde_json::json!({ "stringValue": s }),
                    serde_json::Value::Array(a) => serde_json::json!({ "listValue": { "values": a } }),
                    serde_json::Value::Object(_) => unreachable!(),
                }),
                _ => None,
            }
        } else {
            None
        };
        let eff_val = coerced.as_ref().unwrap_or(val);
        let Some(obj) = eff_val.as_object() else {
            return Ok(Vec::new());
        };
        let mut out = Vec::new();
        for f in &m.fields {
            let Some(fv) = obj.get(&f.json_name).or_else(|| obj.get(&f.name)) else { continue };
            if fv.is_null() {
                continue;
            }
            if let ProtoFieldKind::Message(ref sub) = f.kind {
                if self.messages.get(sub).is_some_and(|sm| sm.is_map_entry) {
                    if let Some(mobj) = fv.as_object() {
                        for (mk, mv) in mobj {
                            let eb = self.encode_json_message(sub, &serde_json::json!({ "key": mk, "value": mv }))?;
                            encode_varint(&mut out, (u64::from(f.number) << 3) | 2);
                            encode_varint(&mut out, eb.len() as u64);
                            out.extend_from_slice(&eb);
                        }
                        continue;
                    }
                }
            }
            if f.repeated {
                if let Some(arr) = fv.as_array() {
                    for item in arr {
                        self.encode_single_field(&mut out, f.number, &f.kind, item)?;
                    }
                }
            } else {
                self.encode_single_field(&mut out, f.number, &f.kind, fv)?;
            }
        }
        Ok(out)
    }

    fn encode_single_field(&self, out: &mut Vec<u8>, num: u32, kind: &ProtoFieldKind, v: &serde_json::Value) -> Result<(), String> {
        let as_i64 = || v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())).unwrap_or(0);
        let as_u64 = || v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok())).unwrap_or(0);
        match kind {
            ProtoFieldKind::Double => {
                encode_varint(out, (u64::from(num) << 3) | 1);
                out.extend_from_slice(&v.as_f64().unwrap_or(0.0).to_le_bytes());
            }
            ProtoFieldKind::Float => {
                encode_varint(out, (u64::from(num) << 3) | 5);
                out.extend_from_slice(&(v.as_f64().unwrap_or(0.0) as f32).to_le_bytes());
            }
            ProtoFieldKind::Int64 | ProtoFieldKind::Int32 => {
                encode_varint(out, u64::from(num) << 3);
                encode_varint(out, as_i64() as u64);
            }
            ProtoFieldKind::Uint64 | ProtoFieldKind::Uint32 => {
                encode_varint(out, u64::from(num) << 3);
                encode_varint(out, as_u64());
            }
            ProtoFieldKind::Sint32 => {
                let n = as_i64() as i32;
                encode_varint(out, u64::from(num) << 3);
                encode_varint(out, u64::from(((n << 1) ^ (n >> 31)) as u32));
            }
            ProtoFieldKind::Sint64 => {
                let n = as_i64();
                encode_varint(out, u64::from(num) << 3);
                encode_varint(out, ((n << 1) ^ (n >> 63)) as u64);
            }
            ProtoFieldKind::Fixed64 | ProtoFieldKind::Sfixed64 => {
                encode_varint(out, (u64::from(num) << 3) | 1);
                out.extend_from_slice(&as_u64().to_le_bytes());
            }
            ProtoFieldKind::Fixed32 | ProtoFieldKind::Sfixed32 => {
                encode_varint(out, (u64::from(num) << 3) | 5);
                out.extend_from_slice(&(as_u64() as u32).to_le_bytes());
            }
            ProtoFieldKind::Bool => {
                encode_varint(out, u64::from(num) << 3);
                encode_varint(out, u64::from(v.as_bool().unwrap_or(false)));
            }
            ProtoFieldKind::String => {
                let s = v.as_str().map(str::to_owned).unwrap_or_else(|| v.to_string());
                encode_varint(out, (u64::from(num) << 3) | 2);
                encode_varint(out, s.len() as u64);
                out.extend_from_slice(s.as_bytes());
            }
            ProtoFieldKind::Bytes => {
                let raw = v.as_str().map(|s| base64::engine::general_purpose::STANDARD.decode(s).unwrap_or_else(|_| s.as_bytes().to_vec())).unwrap_or_default();
                encode_varint(out, (u64::from(num) << 3) | 2);
                encode_varint(out, raw.len() as u64);
                out.extend_from_slice(&raw);
            }
            ProtoFieldKind::Enum(en) => {
                let code = if let Some(s) = v.as_str() {
                    self.enums.get(en).and_then(|e| e.values.iter().find(|(n, _)| n == s).map(|(_, c)| *c)).unwrap_or_else(|| s.parse().unwrap_or(0))
                } else {
                    as_i64() as i32
                };
                encode_varint(out, u64::from(num) << 3);
                encode_varint(out, code as i64 as u64);
            }
            ProtoFieldKind::Message(sub) => {
                let sub_bytes = self.encode_json_message(sub, v)?;
                encode_varint(out, (u64::from(num) << 3) | 2);
                encode_varint(out, sub_bytes.len() as u64);
                out.extend_from_slice(&sub_bytes);
            }
        }
        Ok(())
    }

    pub fn decode_wire_to_json(&self, msg_name: &str, bytes: &[u8]) -> Result<serde_json::Value, String> {
        let raw_fields = parse_raw_wire_fields(bytes)?;
        let Some(m) = self.messages.get(msg_name) else {
            return Ok(decode_schemaless_wire(&raw_fields));
        };
        let mut obj = serde_json::Map::new();
        for f in &m.fields {
            if f.repeated {
                let init = if let ProtoFieldKind::Message(ref sub) = f.kind {
                    if self.messages.get(sub).is_some_and(|sm| sm.is_map_entry) { serde_json::json!({}) } else { serde_json::json!([]) }
                } else {
                    serde_json::json!([])
                };
                obj.insert(f.json_name.clone(), init);
            }
        }
        for (fnum, rval) in raw_fields {
            let Some(f) = m.fields.iter().find(|x| x.number == fnum) else {
                obj.insert(format!("unknown_{fnum}"), raw_val_to_json(&rval));
                continue;
            };
            if let ProtoFieldKind::Message(ref sub) = f.kind {
                if self.messages.get(sub).is_some_and(|sm| sm.is_map_entry) {
                    if let RawWireVal::Bytes(b) = rval {
                        let ev = self.decode_wire_to_json(sub, &b)?;
                        let k = ev.get("key").and_then(|x| x.as_str()).map(str::to_owned).unwrap_or_else(|| ev.get("key").map(|x| x.to_string()).unwrap_or_default());
                        let val_item = ev.get("value").cloned().unwrap_or(serde_json::Value::Null);
                        if let Some(mobj) = obj.entry(f.json_name.clone()).or_insert_with(|| serde_json::json!({})).as_object_mut() {
                            mobj.insert(k, val_item);
                        }
                        continue;
                    }
                }
            }
            if f.repeated {
                if let RawWireVal::Bytes(ref b) = rval {
                    if !matches!(f.kind, ProtoFieldKind::String | ProtoFieldKind::Bytes | ProtoFieldKind::Message(_)) {
                        for pv in unpack_packed_scalars(&f.kind, b, &self.enums) {
                            if let Some(arr) = obj.get_mut(&f.json_name).and_then(|x| x.as_array_mut()) {
                                arr.push(pv);
                            }
                        }
                        continue;
                    }
                }
                let jv = self.decode_single_val(&f.kind, rval)?;
                if let Some(arr) = obj.get_mut(&f.json_name).and_then(|x| x.as_array_mut()) {
                    arr.push(jv);
                }
            } else {
                obj.insert(f.json_name.clone(), self.decode_single_val(&f.kind, rval)?);
            }
        }
        Ok(serde_json::Value::Object(obj))
    }

    fn decode_single_val(&self, kind: &ProtoFieldKind, r: RawWireVal) -> Result<serde_json::Value, String> {
        Ok(match (kind, r) {
            (ProtoFieldKind::Double, RawWireVal::Fixed64(u)) => serde_json::json!(f64::from_bits(u)),
            (ProtoFieldKind::Float, RawWireVal::Fixed32(u)) => serde_json::json!(f32::from_bits(u)),
            (ProtoFieldKind::Int32, RawWireVal::Varint(u)) => serde_json::json!(u as i32),
            (ProtoFieldKind::Int64, RawWireVal::Varint(u)) => serde_json::json!(u as i64),
            (ProtoFieldKind::Uint32 | ProtoFieldKind::Uint64, RawWireVal::Varint(u)) => serde_json::json!(u),
            (ProtoFieldKind::Sint32, RawWireVal::Varint(u)) => serde_json::json!((((u as u32) >> 1) as i32) ^ -(((u as u32) & 1) as i32)),
            (ProtoFieldKind::Sint64, RawWireVal::Varint(u)) => serde_json::json!(((u >> 1) as i64) ^ -((u & 1) as i64)),
            (ProtoFieldKind::Fixed32, RawWireVal::Fixed32(u)) => serde_json::json!(u),
            (ProtoFieldKind::Sfixed32, RawWireVal::Fixed32(u)) => serde_json::json!(u as i32),
            (ProtoFieldKind::Fixed64, RawWireVal::Fixed64(u)) => serde_json::json!(u),
            (ProtoFieldKind::Sfixed64, RawWireVal::Fixed64(u)) => serde_json::json!(u as i64),
            (ProtoFieldKind::Bool, RawWireVal::Varint(u)) => serde_json::json!(u != 0),
            (ProtoFieldKind::String, RawWireVal::Bytes(b)) => serde_json::json!(String::from_utf8_lossy(&b)),
            (ProtoFieldKind::Bytes, RawWireVal::Bytes(b)) => serde_json::json!(base64::engine::general_purpose::STANDARD.encode(b)),
            (ProtoFieldKind::Enum(en), RawWireVal::Varint(u)) => {
                let code = u as i32;
                self.enums.get(en).and_then(|e| e.values.iter().find(|(_, c)| *c == code).map(|(n, _)| serde_json::json!(n))).unwrap_or_else(|| serde_json::json!(code))
            }
            (ProtoFieldKind::Message(sub), RawWireVal::Bytes(b)) => self.decode_wire_to_json(sub, &b)?,
            (_, other) => raw_val_to_json(&other),
        })
    }
}

fn unpack_packed_scalars(kind: &ProtoFieldKind, b: &[u8], enums: &HashMap<String, ProtoEnumDef>) -> Vec<serde_json::Value> {
    let (mut pos, mut out) = (0usize, Vec::new());
    while pos < b.len() {
        match kind {
            ProtoFieldKind::Float | ProtoFieldKind::Fixed32 | ProtoFieldKind::Sfixed32 if pos + 4 <= b.len() => {
                let u = u32::from_le_bytes([b[pos], b[pos + 1], b[pos + 2], b[pos + 3]]);
                pos += 4;
                out.push(match kind {
                    ProtoFieldKind::Float => serde_json::json!(f32::from_bits(u)),
                    ProtoFieldKind::Sfixed32 => serde_json::json!(u as i32),
                    _ => serde_json::json!(u),
                });
            }
            ProtoFieldKind::Double | ProtoFieldKind::Fixed64 | ProtoFieldKind::Sfixed64 if pos + 8 <= b.len() => {
                let u = u64::from_le_bytes([b[pos], b[pos + 1], b[pos + 2], b[pos + 3], b[pos + 4], b[pos + 5], b[pos + 6], b[pos + 7]]);
                pos += 8;
                out.push(match kind {
                    ProtoFieldKind::Double => serde_json::json!(f64::from_bits(u)),
                    ProtoFieldKind::Sfixed64 => serde_json::json!(u as i64),
                    _ => serde_json::json!(u),
                });
            }
            _ => {
                let Ok(u) = decode_varint(b, &mut pos) else { break };
                out.push(match kind {
                    ProtoFieldKind::Bool => serde_json::json!(u != 0),
                    ProtoFieldKind::Int32 => serde_json::json!(u as i32),
                    ProtoFieldKind::Int64 => serde_json::json!(u as i64),
                    ProtoFieldKind::Sint32 => serde_json::json!((((u as u32) >> 1) as i32) ^ -(((u as u32) & 1) as i32)),
                    ProtoFieldKind::Sint64 => serde_json::json!(((u >> 1) as i64) ^ -((u & 1) as i64)),
                    ProtoFieldKind::Enum(en) => enums.get(en).and_then(|e| e.values.iter().find(|(_, c)| *c == u as i32).map(|(n, _)| serde_json::json!(n))).unwrap_or_else(|| serde_json::json!(u as i32)),
                    _ => serde_json::json!(u),
                });
            }
        }
    }
    out
}

fn decode_schemaless_wire(fields: &[(u32, RawWireVal)]) -> serde_json::Value {
    let mut map: BTreeMap<String, Vec<serde_json::Value>> = BTreeMap::new();
    for (num, val) in fields {
        map.entry(format!("field_{num}")).or_default().push(raw_val_to_json(val));
    }
    let mut obj = serde_json::Map::new();
    for (k, mut v) in map {
        obj.insert(k, if v.len() == 1 { v.remove(0) } else { serde_json::Value::Array(v) });
    }
    serde_json::Value::Object(obj)
}

fn raw_val_to_json(r: &RawWireVal) -> serde_json::Value {
    match r {
        RawWireVal::Varint(u) => serde_json::json!(u),
        RawWireVal::Fixed32(u) => serde_json::json!(u),
        RawWireVal::Fixed64(u) => serde_json::json!(u),
        RawWireVal::Bytes(b) => match std::str::from_utf8(b) {
            Ok(s) if s.chars().all(|c| !c.is_control() || matches!(c, '\n' | '\r' | '\t')) => serde_json::json!(s),
            _ => serde_json::json!(base64::engine::general_purpose::STANDARD.encode(b)),
        },
    }
}
