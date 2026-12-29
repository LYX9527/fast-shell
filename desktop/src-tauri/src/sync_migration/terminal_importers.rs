//! Competitor Terminal Migration Importers: Xshell and FinalShell (re-exporting Termius & SecureCRT).

pub(super) use super::termius_securecrt_importers::{parse_securecrt_import, parse_termius_import};
use super::{
    collect_files_recursive, default_imported_profile, json_str, json_u16,
    relative_parent_segments, CompetitorImportResult, GroupTreeBuilder,
};
use crate::vault::{read_import_file_lossless, ConnectionGroup};
use base64::Engine as _;
use des::cipher::{Block, BlockCipherDecrypt, KeyInit as _};
use des::Des;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

// ----------------------------------------------------------------------------
// 1.1 Xshell (`.xsh` INI file or directory tree)
// ----------------------------------------------------------------------------

pub(super) fn parse_xshell_import(
    path: &Path,
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let files = collect_files_recursive(path, 5000, &|p| {
        p.extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("xsh"))
    })?;
    if files.is_empty() {
        return Err("No Xshell .xsh session files found at the specified path".into());
    }

    let mut group_builder = GroupTreeBuilder::new(existing_groups);
    let mut result = CompetitorImportResult::default();

    for file in files {
        let Ok(text) = read_import_file_lossless(&file) else {
            continue;
        };
        let mut section = String::new();
        let mut kv: HashMap<String, String> = HashMap::new();
        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with(';') || line.starts_with('#') {
                continue;
            }
            if line.starts_with('[') && line.ends_with(']') {
                section = line[1..line.len() - 1].trim().to_ascii_uppercase();
                continue;
            }
            if let Some((k, v)) = line.split_once('=') {
                let key_norm = k.trim().to_ascii_lowercase();
                let val_clean = v.trim().trim_matches('"').to_string();
                kv.insert(format!("{section}.{key_norm}"), val_clean.clone());
                kv.entry(key_norm).or_insert(val_clean);
            }
        }

        let proto_raw = kv
            .get("connection.protocol")
            .or_else(|| kv.get("protocol"))
            .map(|s| s.to_ascii_uppercase())
            .unwrap_or_else(|| "SSH".into());

        let kind = if proto_raw.contains("TELNET") {
            "telnet"
        } else if proto_raw.contains("SERIAL") {
            "serial"
        } else {
            "ssh"
        };

        let host = kv
            .get("connection.host")
            .or_else(|| kv.get("host"))
            .cloned()
            .unwrap_or_default();
        let serial_port = kv
            .get("connection:serial.comport")
            .or_else(|| kv.get("comport"))
            .or_else(|| kv.get("serial.port"))
            .cloned()
            .unwrap_or_default();

        if kind != "serial" && host.trim().is_empty() {
            continue;
        }

        let default_port = if kind == "telnet" { 23 } else { 22 };
        let port = kv
            .get("connection.port")
            .or_else(|| kv.get("port"))
            .and_then(|p| p.parse::<u16>().ok())
            .filter(|&p| p > 0)
            .unwrap_or(default_port);

        let stem = file
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("Xshell Session")
            .trim();
        let name = if stem.is_empty() {
            if host.is_empty() {
                serial_port.clone()
            } else {
                host.clone()
            }
        } else {
            stem.to_string()
        };

        let mut prof = default_imported_profile(name, kind, host, port);
        prof.user = kv
            .get("connection:authentication.username")
            .or_else(|| kv.get("username"))
            .cloned()
            .unwrap_or_default();

        if kind == "serial" {
            if !serial_port.is_empty() {
                prof.file_path = serial_port.clone();
                if prof.host.is_empty() {
                    prof.host = serial_port;
                }
            }
            if let Some(baud) = kv
                .get("connection:serial.baudrate")
                .or_else(|| kv.get("baudrate"))
            {
                prof.options.insert("baudRate".into(), baud.clone());
            }
        } else {
            let method = kv
                .get("connection:authentication.method")
                .or_else(|| kv.get("method"))
                .map(|s| s.to_ascii_lowercase())
                .unwrap_or_default();
            let user_key = kv
                .get("connection:authentication.userkey")
                .or_else(|| kv.get("userkey"))
                .cloned()
                .unwrap_or_default();
            if method.contains("public") || method.contains("key") {
                prof.auth_mode = "privateKey".into();
                if !user_key.is_empty() && (user_key.contains('/') || user_key.contains('\\')) {
                    prof.file_path = user_key;
                }
            } else if method.contains("keyboard") {
                prof.auth_mode = "keyboardInteractive".into();
            }
        }

        let segs = relative_parent_segments(path, &file);
        if let Some((gid, gname)) = group_builder.ensure_path(&segs) {
            prof.group_id = Some(gid);
            prof.group = gname;
        }

        result.profiles.push(prof);
    }

    if result.profiles.is_empty() {
        return Err("No valid Xshell hosts could be parsed from the selected .xsh file(s)".into());
    }
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}

// ----------------------------------------------------------------------------
// 1.2 FinalShell (`*_connect_config.json` file or directory, + DES/MD5 decoder)
// ----------------------------------------------------------------------------

struct JavaLcgRandom {
    seed: u64,
}

impl JavaLcgRandom {
    const MULT: u64 = 0x5DEECE66D;
    const ADD: u64 = 0xB;
    const MASK: u64 = (1u64 << 48) - 1;

    fn new(initial: i64) -> Self {
        Self {
            seed: ((initial as u64) ^ Self::MULT) & Self::MASK,
        }
    }

    fn next_bits(&mut self, bits: u32) -> i32 {
        self.seed = (self.seed.wrapping_mul(Self::MULT).wrapping_add(Self::ADD)) & Self::MASK;
        (self.seed >> (48 - bits)) as i32
    }

    fn next_int_bound(&mut self, bound: i32) -> i32 {
        if bound <= 0 {
            return 0;
        }
        if (bound & -bound) == bound {
            return (((bound as i64) * (self.next_bits(31) as i64)) >> 31) as i32;
        }
        loop {
            let bits = self.next_bits(31);
            let val = bits % bound;
            if bits.wrapping_sub(val).wrapping_add(bound - 1) >= 0 {
                return val;
            }
        }
    }

    fn next_long(&mut self) -> i64 {
        ((self.next_bits(32) as i64) << 32).wrapping_add(self.next_bits(32) as i64)
    }
}

fn try_decrypt_finalshell_password(encoded: &str) -> Option<String> {
    let trimmed = encoded.trim();
    if trimmed.is_empty() {
        return None;
    }
    let raw = base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .ok()?;
    if raw.len() <= 8 || (raw.len() - 8) % 8 != 0 {
        return None;
    }
    let head = &raw[..8];
    let cipher_bytes = &raw[8..];

    let divisor = JavaLcgRandom::new(head[5] as i8 as i64).next_int_bound(127) as i64;
    if divisor == 0 {
        return None;
    }
    let ks: i64 = 3_680_984_568_597_093_857_i64 / divisor;
    let mut r2 = JavaLcgRandom::new(ks);
    let t = head[0] as i8 as i32;
    for _ in 0..t.max(0) {
        let _ = r2.next_long();
    }
    let n = r2.next_long();
    let mut r3 = JavaLcgRandom::new(n);
    let ld: [i64; 8] = [
        head[4] as i8 as i64,
        r3.next_long(),
        head[7] as i8 as i64,
        head[3] as i8 as i64,
        r3.next_long(),
        head[1] as i8 as i64,
        r2.next_long(),
        head[2] as i8 as i64,
    ];
    let mut key_material = Vec::with_capacity(64);
    for v in ld {
        key_material.extend_from_slice(&v.to_be_bytes());
    }
    let digest = md5::compute(&key_material).0;
    let key8: [u8; 8] = digest[..8].try_into().ok()?;

    let des = Des::new(&key8.into());
    let mut out = cipher_bytes.to_vec();
    for chunk in out.chunks_exact_mut(8) {
        let arr: [u8; 8] = (&*chunk).try_into().ok()?;
        let mut blk: Block<Des> = arr.into();
        des.decrypt_block(&mut blk);
        chunk.copy_from_slice(blk.as_slice());
    }

    let pad = *out.last()? as usize;
    if pad == 0 || pad > 8 || pad > out.len() {
        return None;
    }
    if !out[out.len() - pad..].iter().all(|&b| b as usize == pad) {
        return None;
    }
    out.truncate(out.len() - pad);
    let s = String::from_utf8(out).ok()?;
    if s.is_empty() || s.chars().any(|c| c.is_control() && c != '\t') {
        return None;
    }
    Some(s)
}

pub(super) fn parse_finalshell_import(
    path: &Path,
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let files = collect_files_recursive(path, 5000, &|p| {
        p.extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("json"))
    })?;
    if files.is_empty() {
        return Err("No FinalShell JSON config files found at the specified path".into());
    }

    let mut fs_folders: HashMap<String, (String, String)> = HashMap::new();
    let mut conn_objects: Vec<(PathBuf, serde_json::Value)> = Vec::new();

    for file in &files {
        let Ok(text) = read_import_file_lossless(file) else {
            continue;
        };
        let Ok(val) = serde_json::from_str::<serde_json::Value>(&text) else {
            continue;
        };
        let fname = file
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();

        let items: Vec<serde_json::Value> = match val {
            serde_json::Value::Array(arr) => arr,
            serde_json::Value::Object(ref map) => {
                if let Some(serde_json::Value::Array(conns)) =
                    map.get("connections").or_else(|| map.get("items"))
                {
                    if let Some(serde_json::Value::Array(folders)) = map.get("folders") {
                        for f in folders {
                            if let (Some(id), Some(name)) = (
                                json_str(f, &["id"]),
                                json_str(f, &["name", "folder_name"]),
                            ) {
                                let pid = json_str(f, &["parent_id", "parentId"]).unwrap_or_default();
                                fs_folders.insert(id, (name, pid));
                            }
                        }
                    }
                    conns.clone()
                } else {
                    vec![val]
                }
            }
            _ => continue,
        };

        for obj in items {
            let has_host = json_str(&obj, &["host", "address", "ip"])
                .is_some_and(|h| !h.trim().is_empty());
            if fname.contains("folder_config")
                || (!has_host
                    && json_str(&obj, &["name"]).is_some()
                    && json_str(&obj, &["id"]).is_some())
            {
                if let (Some(id), Some(name)) = (json_str(&obj, &["id"]), json_str(&obj, &["name"]))
                {
                    let pid = json_str(&obj, &["parent_id", "parentId"]).unwrap_or_default();
                    fs_folders.insert(id, (name, pid));
                }
            } else if has_host {
                conn_objects.push((file.clone(), obj));
            }
        }
    }

    let mut group_builder = GroupTreeBuilder::new(existing_groups);
    let mut result = CompetitorImportResult::default();

    for (file, obj) in conn_objects {
        let Some(host) = json_str(&obj, &["host", "address", "ip"]).filter(|h| !h.is_empty())
        else {
            continue;
        };
        let port = json_u16(&obj, &["port"]).unwrap_or(22);
        let conn_type = json_str(&obj, &["type", "protocol", "os_type"])
            .unwrap_or_default()
            .to_ascii_lowercase();
        let kind = if conn_type.contains("rdp") || conn_type.contains("windows") || port == 3389 {
            "rdp"
        } else {
            "ssh"
        };
        let name = json_str(&obj, &["name", "title"])
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| host.clone());

        let mut prof = default_imported_profile(name, kind, host, port);
        prof.user = json_str(&obj, &["user_name", "username", "user"]).unwrap_or_default();

        let auth_raw = obj
            .get("authentication_type")
            .or_else(|| obj.get("auth_type"))
            .map(|v| match v {
                serde_json::Value::Number(n) => n.to_string(),
                serde_json::Value::String(s) => s.to_ascii_lowercase(),
                _ => String::new(),
            })
            .unwrap_or_default();
        if auth_raw == "2" || auth_raw.contains("key") || auth_raw.contains("public") {
            prof.auth_mode = "privateKey".into();
            if let Some(kp) = json_str(
                &obj,
                &[
                    "secret_key_path",
                    "private_key_path",
                    "private_key",
                    "key_path",
                ],
            ) {
                prof.file_path = kp;
            }
        } else if auth_raw == "3" || auth_raw.contains("interactive") {
            prof.auth_mode = "keyboardInteractive".into();
        }

        let mut segs = Vec::new();
        if let Some(mut pid) = json_str(&obj, &["parent_id", "parentId", "group"]) {
            let mut visited = HashSet::new();
            while !pid.is_empty() && pid != "0" && pid != "root" && visited.insert(pid.clone()) {
                if let Some((fname, next_pid)) = fs_folders.get(&pid) {
                    segs.push(fname.clone());
                    pid = next_pid.clone();
                } else {
                    if !pid.chars().all(|c| c.is_ascii_digit()) && pid.len() < 48 {
                        segs.push(pid);
                    }
                    break;
                }
            }
            segs.reverse();
        }
        if segs.is_empty() {
            segs = relative_parent_segments(path, &file);
        }
        if let Some((gid, gname)) = group_builder.ensure_path(&segs) {
            prof.group_id = Some(gid);
            prof.group = gname;
        }

        if let Some(raw_pw) = json_str(&obj, &["password"]).filter(|s| !s.is_empty()) {
            if let Some(decoded) = try_decrypt_finalshell_password(&raw_pw) {
                result
                    .secrets
                    .push((format!("profile:{}:password", prof.id), decoded));
            }
        }

        result.profiles.push(prof);
    }

    if result.profiles.is_empty() {
        return Err(
            "No valid FinalShell connections found in the selected file or directory".into(),
        );
    }
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}
