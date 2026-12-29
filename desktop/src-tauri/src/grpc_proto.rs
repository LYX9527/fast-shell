//! Dynamic Protobuf Schema Registry, `FileDescriptorProto` Decoder & `.proto` Text Parser (`grpc_proto.rs`).

use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProtoFieldKind {
    Double, Float, Int64, Uint64, Int32, Fixed64, Fixed32, Bool, String,
    Message(String), Bytes, Uint32, Enum(String), Sfixed32, Sfixed64, Sint32, Sint64,
}

#[derive(Debug, Clone)]
pub struct ProtoFieldDef {
    pub name: String,
    pub json_name: String,
    pub number: u32,
    pub repeated: bool,
    pub kind: ProtoFieldKind,
}

#[derive(Debug, Clone, Default)]
pub struct ProtoMessageDef {
    pub full_name: String,
    pub fields: Vec<ProtoFieldDef>,
    pub is_map_entry: bool,
}

#[derive(Debug, Clone, Default)]
pub struct ProtoEnumDef {
    pub values: Vec<(String, i32)>,
}

#[derive(Debug, Clone)]
pub struct ProtoMethodDef {
    pub name: String,
    pub input_type: String,
    pub output_type: String,
    pub client_streaming: bool,
    pub server_streaming: bool,
}

#[derive(Debug, Clone)]
pub struct ProtoServiceDef {
    pub full_name: String,
    pub methods: Vec<ProtoMethodDef>,
}

#[derive(Debug, Clone, Default)]
pub struct ProtoSchemaRegistry {
    pub messages: HashMap<String, ProtoMessageDef>,
    pub enums: HashMap<String, ProtoEnumDef>,
    pub services: Vec<ProtoServiceDef>,
    pub loaded_files: HashSet<String>,
}

pub(crate) fn to_lower_camel(s: &str) -> String {
    let (mut out, mut cap) = (String::with_capacity(s.len()), false);
    for ch in s.chars() {
        if ch == '_' {
            cap = true;
        } else if cap {
            out.extend(ch.to_uppercase());
            cap = false;
        } else {
            out.push(ch);
        }
    }
    out
}

pub fn encode_varint(buf: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        buf.push(((v & 0x7f) as u8) | 0x80);
        v >>= 7;
    }
    buf.push(v as u8);
}

pub fn decode_varint(buf: &[u8], pos: &mut usize) -> Result<u64, String> {
    let (mut res, mut shift) = (0u64, 0);
    loop {
        let b = *buf.get(*pos).ok_or("Protobuf varint EOF")?;
        *pos += 1;
        res |= u64::from(b & 0x7f) << shift;
        if (b & 0x80) == 0 {
            return Ok(res);
        }
        shift += 7;
        if shift > 63 {
            return Err("Protobuf varint overflow".into());
        }
    }
}

#[derive(Debug, Clone)]
pub enum RawWireVal {
    Varint(u64),
    Fixed64(u64),
    Bytes(Vec<u8>),
    Fixed32(u32),
}

pub fn parse_raw_wire_fields(buf: &[u8]) -> Result<Vec<(u32, RawWireVal)>, String> {
    let (mut pos, mut out) = (0usize, Vec::new());
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let (fnum, wtype) = ((tag >> 3) as u32, (tag & 0x07) as u8);
        if fnum == 0 {
            return Err("Invalid Protobuf field number 0".into());
        }
        let val = match wtype {
            0 => RawWireVal::Varint(decode_varint(buf, &mut pos)?),
            1 => {
                let s = buf.get(pos..pos + 8).ok_or("Fixed64 EOF")?;
                pos += 8;
                RawWireVal::Fixed64(u64::from_le_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]]))
            }
            2 => {
                let len = decode_varint(buf, &mut pos)? as usize;
                let s = buf.get(pos..pos + len).ok_or("Length-delimited EOF")?;
                pos += len;
                RawWireVal::Bytes(s.to_vec())
            }
            5 => {
                let s = buf.get(pos..pos + 4).ok_or("Fixed32 EOF")?;
                pos += 4;
                RawWireVal::Fixed32(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
            }
            other => return Err(format!("Unsupported Protobuf wire type {other}")),
        };
        out.push((fnum, val));
    }
    Ok(out)
}

impl ProtoSchemaRegistry {
    pub fn add_file_descriptor_proto(&mut self, bytes: &[u8]) -> Result<Vec<String>, String> {
        let (mut fname, mut pkg, mut deps) = (String::new(), String::new(), Vec::new());
        let (mut msg_blobs, mut enum_blobs, mut svc_blobs) = (Vec::new(), Vec::new(), Vec::new());
        for (num, val) in parse_raw_wire_fields(bytes)? {
            match (num, val) {
                (1, RawWireVal::Bytes(b)) => fname = String::from_utf8_lossy(&b).into_owned(),
                (2, RawWireVal::Bytes(b)) => pkg = String::from_utf8_lossy(&b).into_owned(),
                (3, RawWireVal::Bytes(b)) => deps.push(String::from_utf8_lossy(&b).into_owned()),
                (4, RawWireVal::Bytes(b)) => msg_blobs.push(b),
                (5, RawWireVal::Bytes(b)) => enum_blobs.push(b),
                (6, RawWireVal::Bytes(b)) => svc_blobs.push(b),
                _ => {}
            }
        }
        if !fname.is_empty() && !self.loaded_files.insert(fname) {
            return Ok(deps);
        }
        for eb in enum_blobs { self.decode_enum_proto(&pkg, &eb)?; }
        for mb in msg_blobs { self.decode_descriptor_proto(&pkg, &mb)?; }
        for sb in svc_blobs { self.decode_service_proto(&pkg, &sb)?; }
        Ok(deps)
    }

    fn qualify(prefix: &str, name: &str) -> String {
        if prefix.is_empty() { name.to_string() } else { format!("{prefix}.{name}") }
    }

    fn decode_enum_proto(&mut self, prefix: &str, bytes: &[u8]) -> Result<(), String> {
        let (mut ename, mut vals) = (String::new(), Vec::new());
        for (num, val) in parse_raw_wire_fields(bytes)? {
            match (num, val) {
                (1, RawWireVal::Bytes(b)) => ename = String::from_utf8_lossy(&b).into_owned(),
                (2, RawWireVal::Bytes(b)) => {
                    let (mut vn, mut vnum) = (String::new(), 0i32);
                    for (fn2, fv2) in parse_raw_wire_fields(&b)? {
                        match (fn2, fv2) {
                            (1, RawWireVal::Bytes(nb)) => vn = String::from_utf8_lossy(&nb).into_owned(),
                            (2, RawWireVal::Varint(n)) => vnum = n as i32,
                            _ => {}
                        }
                    }
                    vals.push((vn, vnum));
                }
                _ => {}
            }
        }
        if !ename.is_empty() {
            self.enums.insert(Self::qualify(prefix, &ename), ProtoEnumDef { values: vals });
        }
        Ok(())
    }

    fn decode_descriptor_proto(&mut self, prefix: &str, bytes: &[u8]) -> Result<(), String> {
        let (mut mname, mut raw_fields, mut nested_msgs, mut nested_enums, mut is_map) = (String::new(), Vec::new(), Vec::new(), Vec::new(), false);
        for (num, val) in parse_raw_wire_fields(bytes)? {
            match (num, val) {
                (1, RawWireVal::Bytes(b)) => mname = String::from_utf8_lossy(&b).into_owned(),
                (2, RawWireVal::Bytes(b)) => raw_fields.push(b),
                (3, RawWireVal::Bytes(b)) => nested_msgs.push(b),
                (4, RawWireVal::Bytes(b)) => nested_enums.push(b),
                (7, RawWireVal::Bytes(b)) => {
                    for (on, ov) in parse_raw_wire_fields(&b)? {
                        if on == 7 && matches!(ov, RawWireVal::Varint(v) if v != 0) { is_map = true; }
                    }
                }
                _ => {}
            }
        }
        let full = Self::qualify(prefix, &mname);
        for eb in nested_enums { self.decode_enum_proto(&full, &eb)?; }
        for nb in nested_msgs { self.decode_descriptor_proto(&full, &nb)?; }
        let mut fields = Vec::with_capacity(raw_fields.len());
        for fb in raw_fields {
            let (mut name, mut jname, mut tname, mut number, mut label, mut ftype) = (String::new(), String::new(), String::new(), 0u32, 1u64, 9u64);
            for (fn2, fv2) in parse_raw_wire_fields(&fb)? {
                match (fn2, fv2) {
                    (1, RawWireVal::Bytes(b)) => name = String::from_utf8_lossy(&b).into_owned(),
                    (3, RawWireVal::Varint(v)) => number = v as u32,
                    (4, RawWireVal::Varint(v)) => label = v,
                    (5, RawWireVal::Varint(v)) => ftype = v,
                    (6, RawWireVal::Bytes(b)) => tname = String::from_utf8_lossy(&b).trim_start_matches('.').to_string(),
                    (10, RawWireVal::Bytes(b)) => jname = String::from_utf8_lossy(&b).into_owned(),
                    _ => {}
                }
            }
            if jname.is_empty() { jname = to_lower_camel(&name); }
            let kind = match ftype {
                1 => ProtoFieldKind::Double, 2 => ProtoFieldKind::Float, 3 => ProtoFieldKind::Int64,
                4 => ProtoFieldKind::Uint64, 5 => ProtoFieldKind::Int32, 6 => ProtoFieldKind::Fixed64,
                7 => ProtoFieldKind::Fixed32, 8 => ProtoFieldKind::Bool, 9 => ProtoFieldKind::String,
                11 => ProtoFieldKind::Message(self.resolve_type_name(&full, &tname)),
                12 => ProtoFieldKind::Bytes, 13 => ProtoFieldKind::Uint32,
                14 => ProtoFieldKind::Enum(self.resolve_type_name(&full, &tname)),
                15 => ProtoFieldKind::Sfixed32, 16 => ProtoFieldKind::Sfixed64,
                17 => ProtoFieldKind::Sint32, 18 => ProtoFieldKind::Sint64,
                _ => ProtoFieldKind::Bytes,
            };
            fields.push(ProtoFieldDef { name, json_name: jname, number, repeated: label == 3, kind });
        }
        self.messages.insert(full.clone(), ProtoMessageDef { full_name: full, fields, is_map_entry: is_map });
        Ok(())
    }

    fn decode_service_proto(&mut self, pkg: &str, bytes: &[u8]) -> Result<(), String> {
        let (mut sname, mut methods) = (String::new(), Vec::new());
        for (num, val) in parse_raw_wire_fields(bytes)? {
            match (num, val) {
                (1, RawWireVal::Bytes(b)) => sname = String::from_utf8_lossy(&b).into_owned(),
                (2, RawWireVal::Bytes(b)) => {
                    let (mut mn, mut inp, mut outp, mut cs, mut ss) = (String::new(), String::new(), String::new(), false, false);
                    for (fn2, fv2) in parse_raw_wire_fields(&b)? {
                        match (fn2, fv2) {
                            (1, RawWireVal::Bytes(x)) => mn = String::from_utf8_lossy(&x).into_owned(),
                            (2, RawWireVal::Bytes(x)) => inp = String::from_utf8_lossy(&x).trim_start_matches('.').to_string(),
                            (3, RawWireVal::Bytes(x)) => outp = String::from_utf8_lossy(&x).trim_start_matches('.').to_string(),
                            (5, RawWireVal::Varint(v)) => cs = v != 0,
                            (6, RawWireVal::Varint(v)) => ss = v != 0,
                            _ => {}
                        }
                    }
                    methods.push(ProtoMethodDef {
                        name: mn,
                        input_type: self.resolve_type_name(pkg, &inp),
                        output_type: self.resolve_type_name(pkg, &outp),
                        client_streaming: cs,
                        server_streaming: ss,
                    });
                }
                _ => {}
            }
        }
        let full = Self::qualify(pkg, &sname);
        if !full.is_empty() && !self.services.iter().any(|s| s.full_name == full) {
            self.services.push(ProtoServiceDef { full_name: full, methods });
        }
        Ok(())
    }

    fn resolve_type_name(&self, scope: &str, raw: &str) -> String {
        let clean = raw.trim().trim_start_matches('.');
        if clean.contains('.') || scope.is_empty() { return clean.to_string(); }
        let mut cur = scope;
        loop {
            let cand = format!("{cur}.{clean}");
            if self.messages.contains_key(&cand) || self.enums.contains_key(&cand) { return cand; }
            match cur.rsplit_once('.') {
                Some((parent, _)) => cur = parent,
                None => return format!("{cur}.{clean}"),
            }
        }
    }

    pub fn inject_well_known_types(&mut self) {
        let field = |name: &str, number: u32, repeated: bool, kind: ProtoFieldKind| ProtoFieldDef {
            name: name.to_string(),
            json_name: to_lower_camel(name),
            number,
            repeated,
            kind,
        };
        let mut add_msg = |full_name: &str, fields: Vec<ProtoFieldDef>, is_map_entry: bool| {
            self.messages
                .entry(full_name.to_string())
                .or_insert_with(|| ProtoMessageDef {
                    full_name: full_name.to_string(),
                    fields,
                    is_map_entry,
                });
        };

        self.enums
            .entry("google.protobuf.NullValue".to_string())
            .or_insert_with(|| ProtoEnumDef {
                values: vec![("NULL_VALUE".to_string(), 0)],
            });

        add_msg("google.protobuf.Empty", Vec::new(), false);
        add_msg(
            "google.protobuf.Timestamp",
            vec![
                field("seconds", 1, false, ProtoFieldKind::Int64),
                field("nanos", 2, false, ProtoFieldKind::Int32),
            ],
            false,
        );
        add_msg(
            "google.protobuf.Duration",
            vec![
                field("seconds", 1, false, ProtoFieldKind::Int64),
                field("nanos", 2, false, ProtoFieldKind::Int32),
            ],
            false,
        );
        add_msg(
            "google.protobuf.Any",
            vec![
                field("type_url", 1, false, ProtoFieldKind::String),
                field("value", 2, false, ProtoFieldKind::Bytes),
            ],
            false,
        );
        add_msg(
            "google.protobuf.FieldMask",
            vec![field("paths", 1, true, ProtoFieldKind::String)],
            false,
        );
        add_msg(
            "google.protobuf.Struct.fieldsEntry",
            vec![
                field("key", 1, false, ProtoFieldKind::String),
                field(
                    "value",
                    2,
                    false,
                    ProtoFieldKind::Message("google.protobuf.Value".to_string()),
                ),
            ],
            true,
        );
        add_msg(
            "google.protobuf.Struct",
            vec![field(
                "fields",
                1,
                true,
                ProtoFieldKind::Message("google.protobuf.Struct.fieldsEntry".to_string()),
            )],
            false,
        );
        add_msg(
            "google.protobuf.Value",
            vec![
                field(
                    "null_value",
                    1,
                    false,
                    ProtoFieldKind::Enum("google.protobuf.NullValue".to_string()),
                ),
                field("number_value", 2, false, ProtoFieldKind::Double),
                field("string_value", 3, false, ProtoFieldKind::String),
                field("bool_value", 4, false, ProtoFieldKind::Bool),
                field(
                    "struct_value",
                    5,
                    false,
                    ProtoFieldKind::Message("google.protobuf.Struct".to_string()),
                ),
                field(
                    "list_value",
                    6,
                    false,
                    ProtoFieldKind::Message("google.protobuf.ListValue".to_string()),
                ),
            ],
            false,
        );
        add_msg(
            "google.protobuf.ListValue",
            vec![field(
                "values",
                1,
                true,
                ProtoFieldKind::Message("google.protobuf.Value".to_string()),
            )],
            false,
        );

        // google/protobuf/wrappers.proto
        for (wname, wkind) in [
            ("google.protobuf.DoubleValue", ProtoFieldKind::Double),
            ("google.protobuf.FloatValue", ProtoFieldKind::Float),
            ("google.protobuf.Int64Value", ProtoFieldKind::Int64),
            ("google.protobuf.UInt64Value", ProtoFieldKind::Uint64),
            ("google.protobuf.Int32Value", ProtoFieldKind::Int32),
            ("google.protobuf.UInt32Value", ProtoFieldKind::Uint32),
            ("google.protobuf.BoolValue", ProtoFieldKind::Bool),
            ("google.protobuf.StringValue", ProtoFieldKind::String),
            ("google.protobuf.BytesValue", ProtoFieldKind::Bytes),
        ] {
            add_msg(wname, vec![field("value", 1, false, wkind)], false);
        }
    }

    pub fn parse_proto_text(text: &str) -> Result<Self, String> {
        let tokens = tokenize_proto(&strip_proto_comments(text));
        let (mut reg, mut pkg, mut i) = (Self::default(), String::new(), 0usize);
        while i < tokens.len() {
            match tokens[i].as_str() {
                "syntax" | "import" | "option" => {
                    skip_to_proto_semicolon(&tokens, &mut i);
                    continue;
                }
                "package" => {
                    i += 1;
                    pkg.clear();
                    while i < tokens.len() && tokens[i] != ";" { pkg.push_str(&tokens[i]); i += 1; }
                }
                "message" => { i += 1; reg.parse_text_message(&pkg, &tokens, &mut i)?; continue; }
                "enum" => { i += 1; reg.parse_text_enum(&pkg, &tokens, &mut i)?; continue; }
                "service" => { i += 1; reg.parse_text_service(&pkg, &tokens, &mut i)?; continue; }
                _ => {}
            }
            i += 1;
        }
        reg.inject_well_known_types();
        let enum_keys: HashSet<String> = reg.enums.keys().cloned().collect();
        let msg_keys: HashSet<String> = reg.messages.keys().cloned().collect();
        for msg in reg.messages.values_mut() {
            let scope = msg.full_name.clone();
            for f in &mut msg.fields {
                if let ProtoFieldKind::Message(ref tn) = f.kind {
                    let r = resolve_against_sets(&scope, &pkg, tn, &msg_keys, &enum_keys);
                    f.kind = if enum_keys.contains(&r) { ProtoFieldKind::Enum(r) } else { ProtoFieldKind::Message(r) };
                }
            }
        }
        for svc in &mut reg.services {
            for m in &mut svc.methods {
                m.input_type = resolve_against_sets(&pkg, &pkg, &m.input_type, &msg_keys, &enum_keys);
                m.output_type = resolve_against_sets(&pkg, &pkg, &m.output_type, &msg_keys, &enum_keys);
            }
        }
        Ok(reg)
    }

    fn parse_text_enum(&mut self, scope: &str, toks: &[String], i: &mut usize) -> Result<(), String> {
        let name = toks.get(*i).cloned().ok_or("Expected enum name")?;
        while *i < toks.len() && toks[*i] != "{" { *i += 1; }
        *i += 1;
        let mut vals = Vec::new();
        while *i < toks.len() && toks[*i] != "}" {
            if matches!(toks[*i].as_str(), "option" | "reserved") {
                skip_to_proto_semicolon(toks, i);
                continue;
            } else if toks.get(*i + 1).map(String::as_str) == Some("=") {
                vals.push((toks[*i].clone(), toks.get(*i + 2).and_then(|s| s.parse().ok()).unwrap_or(0)));
                skip_to_proto_semicolon(toks, i);
                continue;
            }
            *i += 1;
        }
        if *i < toks.len() { *i += 1; }
        self.enums.insert(Self::qualify(scope, &name), ProtoEnumDef { values: vals });
        Ok(())
    }

    fn parse_text_message(&mut self, scope: &str, toks: &[String], i: &mut usize) -> Result<(), String> {
        let name = toks.get(*i).cloned().ok_or("Expected message name")?;
        let full = Self::qualify(scope, &name);
        while *i < toks.len() && toks[*i] != "{" { *i += 1; }
        if *i < toks.len() { *i += 1; }
        let mut fields = Vec::new();
        let mut oneof_depth = 0usize;
        while *i < toks.len() {
            if toks[*i] == "}" {
                if oneof_depth > 0 {
                    oneof_depth -= 1;
                    *i += 1;
                    continue;
                }
                break;
            }
            match toks[*i].as_str() {
                "message" => { *i += 1; self.parse_text_message(&full, toks, i)?; continue; }
                "enum" => { *i += 1; self.parse_text_enum(&full, toks, i)?; continue; }
                "option" | "reserved" | "extensions" => {
                    skip_to_proto_semicolon(toks, i);
                    continue;
                }
                "oneof" => {
                    while *i < toks.len() && toks[*i] != "{" { *i += 1; }
                    if *i < toks.len() && toks[*i] == "{" {
                        oneof_depth += 1;
                        *i += 1;
                    }
                    continue;
                }
                "map" if toks.get(*i + 1).map(String::as_str) == Some("<") => {
                    *i += 2; // consume "map" and "<"
                    let mut kt = String::new();
                    while *i < toks.len() && toks[*i] != "," && toks[*i] != ">" {
                        kt.push_str(&toks[*i]);
                        *i += 1;
                    }
                    if toks.get(*i).map(String::as_str) == Some(",") {
                        *i += 1;
                    }
                    let mut vt = String::new();
                    while *i < toks.len() && toks[*i] != ">" {
                        vt.push_str(&toks[*i]);
                        *i += 1;
                    }
                    if toks.get(*i).map(String::as_str) == Some(">") {
                        *i += 1;
                    }
                    let fname = toks.get(*i).cloned().unwrap_or_default();
                    while *i < toks.len() && !matches!(toks[*i].as_str(), "=" | ";" | "}") { *i += 1; }
                    let fnum = if toks.get(*i).map(String::as_str) == Some("=") {
                        toks.get(*i + 1).and_then(|s| s.parse().ok()).unwrap_or(1)
                    } else {
                        1
                    };
                    let entry_name = format!("{full}.{}Entry", to_lower_camel(&fname));
                    self.messages.insert(entry_name.clone(), ProtoMessageDef {
                        full_name: entry_name.clone(),
                        is_map_entry: true,
                        fields: vec![
                            ProtoFieldDef { name: "key".into(), json_name: "key".into(), number: 1, repeated: false, kind: parse_scalar_or_msg_kind(&kt) },
                            ProtoFieldDef { name: "value".into(), json_name: "value".into(), number: 2, repeated: false, kind: parse_scalar_or_msg_kind(&vt) },
                        ],
                    });
                    fields.push(ProtoFieldDef { json_name: to_lower_camel(&fname), name: fname, number: fnum, repeated: true, kind: ProtoFieldKind::Message(entry_name) });
                    skip_to_proto_semicolon(toks, i);
                    continue;
                }
                ";" => { *i += 1; continue; }
                _ => {}
            }
            let mut repeated = false;
            if matches!(toks[*i].as_str(), "repeated" | "optional" | "required") {
                repeated = toks[*i] == "repeated";
                *i += 1;
            }
            if *i + 2 >= toks.len() || toks[*i] == "}" { continue; }
            let mut ftype = String::new();
            if toks[*i] == "." {
                ftype.push('.');
                *i += 1;
            }
            if *i < toks.len() {
                ftype.push_str(&toks[*i]);
                *i += 1;
            }
            while *i + 1 < toks.len() && toks[*i] == "." {
                ftype.push('.');
                ftype.push_str(&toks[*i + 1]);
                *i += 2;
            }
            let fname = toks.get(*i).cloned().unwrap_or_default();
            while *i < toks.len() && !matches!(toks[*i].as_str(), "=" | ";" | "}") { *i += 1; }
            if toks.get(*i).map(String::as_str) == Some("=") {
                if let Some(fnum) = toks.get(*i + 1).and_then(|s| s.parse::<u32>().ok()).filter(|&n| n > 0) {
                    fields.push(ProtoFieldDef { json_name: to_lower_camel(&fname), name: fname, number: fnum, repeated, kind: parse_scalar_or_msg_kind(&ftype) });
                }
            }
            skip_to_proto_semicolon(toks, i);
        }
        if *i < toks.len() { *i += 1; }
        self.messages.insert(full.clone(), ProtoMessageDef { full_name: full, fields, is_map_entry: false });
        Ok(())
    }

    fn parse_text_service(&mut self, pkg: &str, toks: &[String], i: &mut usize) -> Result<(), String> {
        let name = toks.get(*i).cloned().ok_or("Expected service name")?;
        while *i < toks.len() && toks[*i] != "{" { *i += 1; }
        *i += 1;
        let mut methods = Vec::new();
        while *i < toks.len() && toks[*i] != "}" {
            if toks[*i] == "rpc" {
                let mname = toks.get(*i + 1).cloned().unwrap_or_default();
                while *i < toks.len() && toks[*i] != "(" { *i += 1; }
                *i += 1;
                let cs = toks.get(*i).map(String::as_str) == Some("stream");
                if cs { *i += 1; }
                let inp = read_dotted_ident(toks, i);
                while *i < toks.len() && toks[*i] != "returns" { *i += 1; }
                while *i < toks.len() && toks[*i] != "(" { *i += 1; }
                *i += 1;
                let ss = toks.get(*i).map(String::as_str) == Some("stream");
                if ss { *i += 1; }
                let outp = read_dotted_ident(toks, i);
                methods.push(ProtoMethodDef { name: mname, input_type: inp, output_type: outp, client_streaming: cs, server_streaming: ss });
                while *i < toks.len() && !matches!(toks[*i].as_str(), ";" | "{") { *i += 1; }
                if toks.get(*i).map(String::as_str) == Some("{") {
                    let mut depth = 1usize;
                    *i += 1;
                    while *i < toks.len() && depth > 0 {
                        if toks[*i] == "{" { depth += 1; } else if toks[*i] == "}" { depth -= 1; }
                        *i += 1;
                    }
                    continue;
                }
            }
            *i += 1;
        }
        *i += 1;
        self.services.push(ProtoServiceDef { full_name: Self::qualify(pkg, &name), methods });
        Ok(())
    }
}

fn parse_scalar_or_msg_kind(t: &str) -> ProtoFieldKind {
    match t.trim() {
        "double" => ProtoFieldKind::Double, "float" => ProtoFieldKind::Float,
        "int64" => ProtoFieldKind::Int64, "uint64" => ProtoFieldKind::Uint64,
        "int32" => ProtoFieldKind::Int32, "fixed64" => ProtoFieldKind::Fixed64,
        "fixed32" => ProtoFieldKind::Fixed32, "bool" => ProtoFieldKind::Bool,
        "string" => ProtoFieldKind::String, "bytes" => ProtoFieldKind::Bytes,
        "uint32" => ProtoFieldKind::Uint32, "sfixed32" => ProtoFieldKind::Sfixed32,
        "sfixed64" => ProtoFieldKind::Sfixed64, "sint32" => ProtoFieldKind::Sint32,
        "sint64" => ProtoFieldKind::Sint64,
        other => ProtoFieldKind::Message(other.trim_start_matches('.').to_string()),
    }
}

fn resolve_against_sets(scope: &str, pkg: &str, raw: &str, msgs: &HashSet<String>, enums: &HashSet<String>) -> String {
    let clean = raw.trim().trim_start_matches('.');
    if msgs.contains(clean) || enums.contains(clean) { return clean.to_string(); }
    let mut cur = scope;
    while !cur.is_empty() {
        let cand = format!("{cur}.{clean}");
        if msgs.contains(&cand) || enums.contains(&cand) { return cand; }
        cur = cur.rsplit_once('.').map(|(p, _)| p).unwrap_or("");
    }
    if !pkg.is_empty() {
        let pc = format!("{pkg}.{clean}");
        if msgs.contains(&pc) || enums.contains(&pc) { return pc; }
    }
    clean.to_string()
}

fn read_dotted_ident(toks: &[String], i: &mut usize) -> String {
    let mut out = String::new();
    while *i < toks.len() && toks[*i] != ")" { out.push_str(&toks[*i]); *i += 1; }
    out.trim_start_matches('.').to_string()
}

fn strip_proto_comments(s: &str) -> String {
    let (mut out, b, mut i, mut in_str) = (String::with_capacity(s.len()), s.as_bytes(), 0usize, false);
    while i < b.len() {
        if in_str {
            if b[i] == b'\\' && i + 1 < b.len() { out.push(b[i] as char); out.push(b[i + 1] as char); i += 2; continue; }
            if b[i] == b'"' { in_str = false; }
            out.push(b[i] as char);
            i += 1;
        } else if b[i] == b'"' {
            in_str = true; out.push('"'); i += 1;
        } else if i + 1 < b.len() && b[i] == b'/' && b[i + 1] == b'/' {
            while i < b.len() && b[i] != b'\n' { i += 1; }
        } else if i + 1 < b.len() && b[i] == b'/' && b[i + 1] == b'*' {
            i += 2;
            while i + 1 < b.len() && !(b[i] == b'*' && b[i + 1] == b'/') { i += 1; }
            i += 2;
        } else if let Some(ch) = s[i..].chars().next() {
            out.push(ch); i += ch.len_utf8();
        } else { break; }
    }
    out
}

fn skip_to_proto_semicolon(toks: &[String], i: &mut usize) {
    let mut brace_depth = 0usize;
    let mut bracket_depth = 0usize;
    while *i < toks.len() {
        match toks[*i].as_str() {
            "{" => brace_depth += 1,
            "}" => {
                if brace_depth == 0 && bracket_depth == 0 {
                    return;
                }
                brace_depth = brace_depth.saturating_sub(1);
            }
            "[" => bracket_depth += 1,
            "]" => bracket_depth = bracket_depth.saturating_sub(1),
            ";" if brace_depth == 0 && bracket_depth == 0 => {
                *i += 1;
                return;
            }
            _ => {}
        }
        *i += 1;
    }
}

fn tokenize_proto(s: &str) -> Vec<String> {
    let (mut toks, mut cur, mut in_str) = (Vec::new(), String::new(), false);
    for ch in s.chars() {
        if in_str {
            cur.push(ch);
            if ch == '"' { in_str = false; toks.push(std::mem::take(&mut cur)); }
        } else if ch == '"' {
            if !cur.is_empty() { toks.push(std::mem::take(&mut cur)); }
            in_str = true; cur.push(ch);
        } else if ch.is_whitespace() {
            if !cur.is_empty() { toks.push(std::mem::take(&mut cur)); }
        } else if matches!(ch, '{' | '}' | '(' | ')' | '<' | '>' | ';' | '=' | ',' | '[' | ']' | '.') {
            if !cur.is_empty() { toks.push(std::mem::take(&mut cur)); }
            toks.push(ch.to_string());
        } else { cur.push(ch); }
    }
    if !cur.is_empty() { toks.push(cur); }
    toks
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_oneof_without_losing_trailing_fields_and_supports_field_options() {
        let proto = r#"
            syntax = "proto3";
            package shop.v1;

            message CardInfo { string last4 = 1; }
            message WalletInfo { string provider = 1; }

            message CreateOrderRequest {
                string order_id = 1;
                oneof payment_method {
                    CardInfo card = 2;
                    shop.v1.WalletInfo wallet = 3 [(validate.rules) = { required: true }];
                }
                int64 amount_cents = 4;
                repeated string tags = 5;
                bool urgent = 6;
            }
        "#;

        let reg = ProtoSchemaRegistry::parse_proto_text(proto).expect("parse proto");
        let msg = reg
            .messages
            .get("shop.v1.CreateOrderRequest")
            .expect("CreateOrderRequest message present");
        let names: Vec<&str> = msg.fields.iter().map(|f| f.name.as_str()).collect();
        assert_eq!(
            names,
            vec!["order_id", "card", "wallet", "amount_cents", "tags", "urgent"]
        );
        let nums: Vec<u32> = msg.fields.iter().map(|f| f.number).collect();
        assert_eq!(nums, vec![1, 2, 3, 4, 5, 6]);
    }

    #[test]
    fn parses_map_with_qualified_package_value_type_and_wkt_imports() {
        let proto = r#"
            syntax = "proto3";
            package demo.api;
            import "google/protobuf/empty.proto";
            import "google/protobuf/timestamp.proto";
            import "google/protobuf/duration.proto";
            import "google/protobuf/wrappers.proto";
            import "google/protobuf/struct.proto";
            import "google/protobuf/field_mask.proto";
            import "google/protobuf/any.proto";

            message SubItem {
                string title = 1;
            }

            message ComplexEnvelope {
                map<string, demo.api.SubItem> items = 1;
                map<string, google.protobuf.Timestamp> checkpoints = 2;
                google.protobuf.Timestamp created_at = 3;
                google.protobuf.Duration ttl = 4;
                google.protobuf.StringValue note = 5;
                google.protobuf.Struct extra = 6;
                google.protobuf.FieldMask update_mask = 7;
                google.protobuf.Any payload = 8;
                string after_maps = 9;
            }

            service DemoService {
                rpc Ping(google.protobuf.Empty) returns (ComplexEnvelope);
            }
        "#;

        let reg = ProtoSchemaRegistry::parse_proto_text(proto).expect("parse proto");
        let env = reg
            .messages
            .get("demo.api.ComplexEnvelope")
            .expect("ComplexEnvelope exists");
        assert_eq!(env.fields.len(), 9);
        assert_eq!(env.fields[8].name, "after_maps");

        let items_entry = reg
            .messages
            .get("demo.api.ComplexEnvelope.itemsEntry")
            .expect("itemsEntry map message exists");
        assert!(items_entry.is_map_entry);
        assert_eq!(
            items_entry.fields[1].kind,
            ProtoFieldKind::Message("demo.api.SubItem".to_string())
        );

        let cp_entry = reg
            .messages
            .get("demo.api.ComplexEnvelope.checkpointsEntry")
            .expect("checkpointsEntry map message exists");
        assert_eq!(
            cp_entry.fields[1].kind,
            ProtoFieldKind::Message("google.protobuf.Timestamp".to_string())
        );

        // Verify round-trip wire encoding & decoding with map + WKT fields
        let input_json = serde_json::json!({
            "items": { "k1": { "title": "first" } },
            "createdAt": { "seconds": 1700000000, "nanos": 500 },
            "ttl": { "seconds": 30, "nanos": 0 },
            "note": { "value": "hello wkt" },
            "updateMask": { "paths": ["title", "note"] },
            "afterMaps": "preserved"
        });
        let wire = reg
            .encode_json_message("demo.api.ComplexEnvelope", &input_json)
            .expect("encode json");
        assert!(!wire.is_empty());
        let decoded = reg
            .decode_wire_to_json("demo.api.ComplexEnvelope", &wire)
            .expect("decode wire");
        assert_eq!(decoded["items"]["k1"]["title"], "first");
        assert_eq!(decoded["createdAt"]["seconds"], 1700000000);
        assert_eq!(decoded["note"]["value"], "hello wkt");
        assert_eq!(decoded["afterMaps"], "preserved");
    }
}
