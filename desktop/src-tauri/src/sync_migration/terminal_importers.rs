//! Competitor Terminal Migration Importers: Xshell, FinalShell, Termius, and VanDyke SecureCRT.

use super::{
    collect_files_recursive, default_imported_profile, json_id_str, json_str, json_u16,
    next_import_id, relative_parent_segments, CompetitorImportResult, GroupTreeBuilder,
};
use crate::vault::{
    read_import_file_lossless, ConnectionGroup, ConnectionProfile,
};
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

/// Pure-Rust implementation of `java.util.Random` (48-bit LCG) used by FinalShell's open obfuscator.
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

/// Safely attempts to decode FinalShell's open DES-ECB + MD5 obfuscated password; returns `None` if not applicable.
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

    // Validate & strip PKCS#5 padding (1..=8)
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

    // First pass: collect `*_folder_config.json` folder definitions (id -> (name, parent_id))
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
            if fname.contains("folder_config") || (!has_host && json_str(&obj, &["name"]).is_some() && json_str(&obj, &["id"]).is_some()) {
                if let (Some(id), Some(name)) = (json_str(&obj, &["id"]), json_str(&obj, &["name"])) {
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
        let Some(host) = json_str(&obj, &["host", "address", "ip"]).filter(|h| !h.is_empty()) else {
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
            if let Some(kp) = json_str(&obj, &["secret_key_path", "private_key_path", "private_key", "key_path"]) {
                prof.file_path = kp;
            }
        } else if auth_raw == "3" || auth_raw.contains("interactive") {
            prof.auth_mode = "keyboardInteractive".into();
        }

        // Resolve folder hierarchy via `parent_id` chain or relative filesystem path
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
        return Err("No valid FinalShell connections found in the selected file or directory".into());
    }
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}

// ----------------------------------------------------------------------------
// 1.3 Termius (JSON or CSV export: Hosts, Groups, Port Forwards)
// ----------------------------------------------------------------------------

pub(super) fn parse_termius_import(
    path: &Path,
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let text = read_import_file_lossless(path)?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err("Termius export file is empty".into());
    }
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        parse_termius_json(trimmed, existing_groups)
    } else {
        parse_termius_csv(trimmed, existing_groups)
    }
}

fn parse_termius_json(
    text: &str,
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let val: serde_json::Value =
        serde_json::from_str(text).map_err(|e| format!("Invalid Termius JSON: {e}"))?;

    let mut group_builder = GroupTreeBuilder::new(existing_groups);
    let mut result = CompetitorImportResult::default();

    let (hosts_arr, groups_arr, forwards_arr, identities_arr) = match &val {
        serde_json::Value::Array(arr) => (arr.clone(), Vec::new(), Vec::new(), Vec::new()),
        serde_json::Value::Object(map) => {
            let h = map
                .get("hosts")
                .or_else(|| map.get("items"))
                .or_else(|| map.get("connections"))
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let g = map
                .get("groups")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let f = map
                .get("port_forwarding")
                .or_else(|| map.get("port_forwards"))
                .or_else(|| map.get("portForwards"))
                .or_else(|| map.get("pf_rules"))
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let idents = map
                .get("identities")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            (h, g, f, idents)
        }
        _ => return Err("Unsupported Termius JSON root value".into()),
    };

    // Index Termius identities (id -> username)
    let mut ident_users: HashMap<String, String> = HashMap::new();
    for ident in &identities_arr {
        if let (Some(id), Some(user)) = (
            json_id_str(ident, &["id"]),
            json_str(ident, &["username", "user"]),
        ) {
            if !user.is_empty() {
                ident_users.insert(id, user);
            }
        }
    }

    // Index Termius groups (id -> (name, parent_id))
    let mut raw_groups: HashMap<String, (String, String)> = HashMap::new();
    for g in &groups_arr {
        if let (Some(id), Some(name)) = (
            json_id_str(g, &["id"]),
            json_str(g, &["label", "name", "title"]),
        ) {
            let pid = json_id_str(g, &["parent_group", "parent_group_id", "parentId", "parent"])
                .unwrap_or_default();
            raw_groups.insert(id, (name, pid));
        }
    }

    let mut termius_host_id_map: HashMap<String, String> = HashMap::new();

    for h in &hosts_arr {
        let Some(host) = json_str(h, &["address", "hostname", "host", "ip"]).filter(|s| !s.is_empty())
        else {
            continue;
        };
        let ssh_cfg = h.get("ssh_config").or_else(|| h.get("sshConfig"));
        let port = json_u16(h, &["port"])
            .or_else(|| ssh_cfg.and_then(|c| json_u16(c, &["port"])))
            .unwrap_or(22);
        let proto = json_str(h, &["protocol", "type"])
            .unwrap_or_else(|| "ssh".into())
            .to_ascii_lowercase();
        let kind = if proto.contains("telnet") {
            "telnet"
        } else if proto.contains("mosh") {
            "mosh"
        } else if proto.contains("serial") {
            "serial"
        } else {
            "ssh"
        };
        let name = json_str(h, &["label", "name", "alias", "title"])
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| host.clone());

        let mut prof = default_imported_profile(name, kind, host, port);
        prof.user = json_str(h, &["username", "user"])
            .or_else(|| ssh_cfg.and_then(|c| json_str(c, &["username", "user"])))
            .or_else(|| {
                json_id_str(h, &["identity", "identity_id"])
                    .or_else(|| ssh_cfg.and_then(|c| json_id_str(c, &["identity", "identity_id"])))
                    .and_then(|iid| ident_users.get(&iid).cloned())
            })
            .unwrap_or_default();

        if let Some(mut gid_raw) =
            json_id_str(h, &["group", "group_id", "groupId", "parent_group"])
        {
            let mut segs = Vec::new();
            let mut visited = HashSet::new();
            while !gid_raw.is_empty() && visited.insert(gid_raw.clone()) {
                if let Some((gname, next_pid)) = raw_groups.get(&gid_raw) {
                    segs.push(gname.clone());
                    gid_raw = next_pid.clone();
                } else {
                    if !gid_raw.chars().all(|c| c.is_ascii_digit()) {
                        segs.extend(
                            gid_raw
                                .split('/')
                                .map(|s| s.trim().to_string())
                                .filter(|s| !s.is_empty()),
                        );
                    }
                    break;
                }
            }
            segs.reverse();
            if let Some((gid, gname)) = group_builder.ensure_path(&segs) {
                prof.group_id = Some(gid);
                prof.group = gname;
            }
        }

        if let Some(pw) = json_str(h, &["password"]).filter(|s| !s.is_empty()) {
            result
                .secrets
                .push((format!("profile:{}:password", prof.id), pw));
        }

        if let Some(orig_id) = json_id_str(h, &["id"]) {
            termius_host_id_map.insert(orig_id, prof.id.clone());
        }
        result.profiles.push(prof);
    }

    for pf in &forwards_arr {
        let kind_raw = json_str(pf, &["kind", "type", "forwarding_type"])
            .unwrap_or_else(|| "local".into())
            .to_ascii_lowercase();
        let pf_kind = if kind_raw.contains("remote") || kind_raw == "r" {
            "remote"
        } else if kind_raw.contains("dynamic") || kind_raw == "d" {
            "dynamic"
        } else {
            "local"
        };
        let local_port = json_u16(pf, &["local_port", "bind_port", "from_port", "localPort"])
            .unwrap_or(0);
        let target_host = json_str(pf, &["remote_host", "target_host", "to_host", "host", "hostname"])
            .unwrap_or_else(|| "127.0.0.1".into());
        let target_port = json_u16(pf, &["remote_port", "target_port", "to_port", "remotePort"])
            .unwrap_or(0);
        let label = json_str(pf, &["label", "name"]).unwrap_or_else(|| {
            format!("{pf_kind}:{local_port}->{target_host}:{target_port}")
        });
        let linked_profile_id = json_id_str(pf, &["host", "host_id", "hostId"])
            .and_then(|hid| termius_host_id_map.get(&hid).cloned())
            .unwrap_or_default();
        if local_port > 0 {
            result.forwards.push(serde_json::json!({
                "id": next_import_id("fwd"),
                "name": label,
                "kind": pf_kind,
                "localPort": local_port,
                "targetHost": target_host,
                "targetPort": target_port,
                "profileId": linked_profile_id,
            }));
        }
    }

    if result.profiles.is_empty() {
        return Err("No valid Termius hosts found in JSON export".into());
    }
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}

fn parse_csv_line(line: &str) -> Vec<String> {
    let mut cols = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if in_quotes {
            if c == '"' {
                if chars.peek() == Some(&'"') {
                    let _ = chars.next();
                    cur.push('"');
                } else {
                    in_quotes = false;
                }
            } else {
                cur.push(c);
            }
        } else if c == '"' {
            in_quotes = true;
        } else if c == ',' {
            cols.push(cur.trim().to_string());
            cur.clear();
        } else {
            cur.push(c);
        }
    }
    cols.push(cur.trim().to_string());
    cols
}

fn parse_termius_csv(
    text: &str,
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
    let Some(header_line) = lines.next() else {
        return Err("Termius CSV export is empty".into());
    };
    let headers: Vec<String> = parse_csv_line(header_line)
        .into_iter()
        .map(|h| h.to_ascii_lowercase().replace([' ', '-', '_'], ""))
        .collect();

    let col_idx = |names: &[&str]| -> Option<usize> {
        headers
            .iter()
            .position(|h| names.iter().any(|cand| h == cand))
    };

    let idx_host = col_idx(&["address", "host", "hostname", "ip"])
        .ok_or_else(|| "Termius CSV is missing an Address / Host column".to_string())?;
    let idx_name = col_idx(&["label", "name", "alias", "title"]);
    let idx_port = col_idx(&["port", "sshport"]);
    let idx_user = col_idx(&["username", "user", "login"]);
    let idx_group = col_idx(&["group", "groups", "folder", "tags"]);
    let idx_proto = col_idx(&["protocol", "type"]);
    let idx_pw = col_idx(&["password"]);

    let mut group_builder = GroupTreeBuilder::new(existing_groups);
    let mut result = CompetitorImportResult::default();

    for line in lines {
        let cols = parse_csv_line(line);
        let host = cols.get(idx_host).cloned().unwrap_or_default();
        if host.is_empty() {
            continue;
        }
        let proto = idx_proto
            .and_then(|i| cols.get(i))
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_else(|| "ssh".into());
        let kind = if proto.contains("telnet") {
            "telnet"
        } else if proto.contains("mosh") {
            "mosh"
        } else {
            "ssh"
        };
        let default_port = if kind == "telnet" { 23 } else { 22 };
        let port = idx_port
            .and_then(|i| cols.get(i))
            .and_then(|p| p.parse::<u16>().ok())
            .filter(|&p| p > 0)
            .unwrap_or(default_port);
        let name = idx_name
            .and_then(|i| cols.get(i))
            .filter(|s| !s.is_empty())
            .cloned()
            .unwrap_or_else(|| host.clone());

        let mut prof = default_imported_profile(name, kind, host, port);
        if let Some(u) = idx_user.and_then(|i| cols.get(i)) {
            prof.user = u.clone();
        }
        if let Some(grp_raw) = idx_group.and_then(|i| cols.get(i)).filter(|s| !s.is_empty()) {
            let segs: Vec<String> = grp_raw
                .split('/')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            if let Some((gid, gname)) = group_builder.ensure_path(&segs) {
                prof.group_id = Some(gid);
                prof.group = gname;
            }
        }
        if let Some(pw) = idx_pw.and_then(|i| cols.get(i)).filter(|s| !s.is_empty()) {
            result
                .secrets
                .push((format!("profile:{}:password", prof.id), pw.clone()));
        }
        result.profiles.push(prof);
    }

    if result.profiles.is_empty() {
        return Err("No valid Termius hosts found in CSV export".into());
    }
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}

// ----------------------------------------------------------------------------
// 1.4 VanDyke SecureCRT (`.ini` file or `Sessions` directory tree)
// ----------------------------------------------------------------------------

fn parse_securecrt_dword(raw: &str) -> Option<u32> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    // SecureCRT stores `D:"..."=00000016` as 8-hex-digit DWORDs
    if s.len() == 8 && s.chars().all(|c| c.is_ascii_hexdigit()) {
        u32::from_str_radix(s, 16).ok()
    } else if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        u32::from_str_radix(hex, 16).ok()
    } else {
        s.parse::<u32>()
            .ok()
            .or_else(|| u32::from_str_radix(s, 16).ok())
    }
}

fn build_securecrt_profile_from_maps(
    session_name: &str,
    s_map: &HashMap<String, String>,
    d_map: &HashMap<String, u32>,
    segs: &[String],
    group_builder: &mut GroupTreeBuilder,
) -> Option<ConnectionProfile> {
    let proto = s_map
        .get("protocol name")
        .cloned()
        .unwrap_or_else(|| "SSH2".into())
        .to_ascii_uppercase();
    let kind = if proto.contains("TELNET") {
        "telnet"
    } else if proto.contains("SERIAL") {
        "serial"
    } else if proto.contains("RDP") {
        "rdp"
    } else {
        "ssh"
    };

    let host = s_map.get("hostname").cloned().unwrap_or_default();
    let com_port = s_map.get("com port").cloned().unwrap_or_default();
    if kind != "serial" && host.trim().is_empty() {
        return None;
    }

    let default_port: u16 = match kind {
        "telnet" => 23,
        "rdp" => 3389,
        _ => 22,
    };
    let port_u32 = if kind == "telnet" {
        d_map.get("port").or_else(|| d_map.get("[ssh2] port"))
    } else {
        d_map
            .get("[ssh2] port")
            .or_else(|| d_map.get("[ssh1] port"))
            .or_else(|| d_map.get("port"))
    };
    let port = port_u32
        .and_then(|&v| u16::try_from(v).ok())
        .filter(|&p| p > 0)
        .unwrap_or(default_port);

    let trimmed_name = session_name.trim();
    let name = if trimmed_name.is_empty() {
        host.clone()
    } else {
        trimmed_name.to_string()
    };

    let mut prof = default_imported_profile(name, kind, host, port);
    prof.user = s_map.get("username").cloned().unwrap_or_default();

    if kind == "serial" {
        if !com_port.is_empty() {
            prof.file_path = com_port.clone();
            if prof.host.is_empty() {
                prof.host = com_port;
            }
        }
        if let Some(&baud) = d_map.get("baud rate") {
            prof.options.insert("baudRate".into(), baud.to_string());
        }
    } else if let Some(key_file) = s_map
        .get("identity filename v2")
        .or_else(|| s_map.get("identity filename"))
        .filter(|s| !s.trim().is_empty())
    {
        prof.auth_mode = "privateKey".into();
        prof.file_path = key_file.clone();
    }

    if let Some((gid, gname)) = group_builder.ensure_path(segs) {
        prof.group_id = Some(gid);
        prof.group = gname;
    }
    Some(prof)
}

fn walk_securecrt_xml_key(
    node: roxmltree::Node<'_, '_>,
    path_segs: &mut Vec<String>,
    group_builder: &mut GroupTreeBuilder,
    out: &mut Vec<ConnectionProfile>,
) {
    let key_name = node.attribute("name").unwrap_or("").trim();
    if key_name.eq_ignore_ascii_case("Default") {
        return;
    }
    let mut s_map: HashMap<String, String> = HashMap::new();
    let mut d_map: HashMap<String, u32> = HashMap::new();
    let mut child_keys = Vec::new();

    for child in node.children().filter(|c| c.is_element()) {
        let tag = child.tag_name().name();
        if tag.eq_ignore_ascii_case("key") {
            child_keys.push(child);
        } else if tag.eq_ignore_ascii_case("string") {
            if let Some(attr_name) = child.attribute("name") {
                let val = child.text().unwrap_or("").trim().to_string();
                s_map.insert(attr_name.trim().to_ascii_lowercase(), val);
            }
        } else if tag.eq_ignore_ascii_case("dword") {
            if let Some(attr_name) = child.attribute("name") {
                if let Some(num) = parse_securecrt_dword(child.text().unwrap_or("")) {
                    d_map.insert(attr_name.trim().to_ascii_lowercase(), num);
                }
            }
        }
    }

    let is_session = s_map.contains_key("hostname")
        || s_map.contains_key("com port")
        || (s_map.contains_key("protocol name") && child_keys.is_empty());

    if is_session && !key_name.is_empty() {
        if let Some(prof) =
            build_securecrt_profile_from_maps(key_name, &s_map, &d_map, path_segs, group_builder)
        {
            out.push(prof);
        }
    }

    for ck in child_keys {
        let pushed = if !key_name.is_empty() && !key_name.eq_ignore_ascii_case("Sessions") {
            path_segs.push(key_name.to_string());
            true
        } else {
            false
        };
        walk_securecrt_xml_key(ck, path_segs, group_builder, out);
        if pushed {
            path_segs.pop();
        }
    }
}

fn parse_securecrt_xml_text(
    xml_text: &str,
    base_segs: &[String],
    group_builder: &mut GroupTreeBuilder,
    out: &mut Vec<ConnectionProfile>,
) -> Result<(), String> {
    let lower_probe = xml_text.to_ascii_lowercase();
    if lower_probe.contains("<!doctype") || lower_probe.contains("<!entity") {
        return Err("SecureCRT XML must not contain DTD or ENTITY declarations".into());
    }
    let doc =
        roxmltree::Document::parse(xml_text).map_err(|e| format!("Invalid SecureCRT XML: {e}"))?;
    let sessions_roots: Vec<roxmltree::Node<'_, '_>> = doc
        .descendants()
        .filter(|n| {
            n.is_element()
                && n.tag_name().name().eq_ignore_ascii_case("key")
                && n.attribute("name")
                    .is_some_and(|a| a.trim().eq_ignore_ascii_case("Sessions"))
        })
        .collect();

    if !sessions_roots.is_empty() {
        for sroot in sessions_roots {
            for child in sroot
                .children()
                .filter(|c| c.is_element() && c.tag_name().name().eq_ignore_ascii_case("key"))
            {
                let mut segs = base_segs.to_vec();
                walk_securecrt_xml_key(child, &mut segs, group_builder, out);
            }
        }
    } else {
        for child in doc
            .root_element()
            .children()
            .filter(|c| c.is_element() && c.tag_name().name().eq_ignore_ascii_case("key"))
        {
            let mut segs = base_segs.to_vec();
            walk_securecrt_xml_key(child, &mut segs, group_builder, out);
        }
    }
    Ok(())
}

pub(super) fn parse_securecrt_import(
    path: &Path,
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let files = collect_files_recursive(path, 5000, &|p| {
        let ext = p
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase());
        let stem = p
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        matches!(ext.as_deref(), Some("ini" | "xml"))
            && stem != "__folderdata__"
            && stem != "default"
    })?;
    if files.is_empty() {
        return Err("No SecureCRT .ini or .xml session files found at the specified path".into());
    }

    let mut group_builder = GroupTreeBuilder::new(existing_groups);
    let mut result = CompetitorImportResult::default();

    for file in files {
        let Ok(text) = read_import_file_lossless(&file) else {
            continue;
        };
        let segs = relative_parent_segments(path, &file);
        let is_xml = file
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("xml"))
            || text.trim_start().starts_with("<?xml")
            || text.trim_start().starts_with("<VanDyke");

        if is_xml {
            let _ = parse_securecrt_xml_text(&text, &segs, &mut group_builder, &mut result.profiles);
            continue;
        }

        let mut s_map: HashMap<String, String> = HashMap::new();
        let mut d_map: HashMap<String, u32> = HashMap::new();

        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.len() < 5 {
                continue;
            }
            if let Some(rest) = line.strip_prefix("S:\"") {
                if let Some((k, v)) = rest.split_once("\"=") {
                    s_map.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
                }
            } else if let Some(rest) = line.strip_prefix("D:\"") {
                if let Some((k, v)) = rest.split_once("\"=") {
                    if let Some(num) = parse_securecrt_dword(v) {
                        d_map.insert(k.trim().to_ascii_lowercase(), num);
                    }
                }
            }
        }

        let stem = file
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("SecureCRT Session")
            .trim();
        if let Some(prof) =
            build_securecrt_profile_from_maps(stem, &s_map, &d_map, &segs, &mut group_builder)
        {
            result.profiles.push(prof);
        }
    }

    if result.profiles.is_empty() {
        return Err(
            "No valid SecureCRT sessions found in the selected .ini/.xml file or Sessions folder"
                .into(),
        );
    }
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}
