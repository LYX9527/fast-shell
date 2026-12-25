//! Cross-Platform OS Credential Vault (`SecretVault`) and OpenSSH / Navicat NCX Connection Parsers.

#[cfg(not(any(windows, target_os = "macos")))]
use super::app_data_root;
use super::{now_epoch_secs, ConnectionProfile, SshHopConfig};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

/// - Windows: Win32 Credential Manager (`CredWriteW` / `CredReadW` / `CredDeleteW`)
/// - macOS: macOS Keychain (`security` CLI)
/// - Test / Linux headless fallback: `FASTSHELL_TEST_VAULT_DIR` or restricted `0600` file
pub struct SecretVault;

impl SecretVault {
    pub fn set(account: &str, secret: &str) -> Result<(), String> {
        if secret.is_empty() {
            return Self::delete(account);
        }
        if let Some(dir) = test_vault_dir() {
            return write_file_vault(&dir, account, secret);
        }
        #[cfg(windows)]
        {
            return win32_cred::write(account, secret);
        }
        #[cfg(target_os = "macos")]
        {
            return macos_keychain::write(account, secret);
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let dir = app_data_root().join(".vault");
            write_file_vault(&dir, account, secret)
        }
    }

    pub fn get(account: &str) -> Result<Option<String>, String> {
        if let Some(dir) = test_vault_dir() {
            return Ok(read_file_vault(&dir, account));
        }
        #[cfg(windows)]
        {
            return win32_cred::read(account);
        }
        #[cfg(target_os = "macos")]
        {
            return macos_keychain::read(account);
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let dir = app_data_root().join(".vault");
            Ok(read_file_vault(&dir, account))
        }
    }

    pub fn delete(account: &str) -> Result<(), String> {
        if let Some(dir) = test_vault_dir() {
            delete_file_vault(&dir, account);
            return Ok(());
        }
        #[cfg(windows)]
        {
            return win32_cred::delete(account);
        }
        #[cfg(target_os = "macos")]
        {
            return macos_keychain::delete(account);
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let dir = app_data_root().join(".vault");
            delete_file_vault(&dir, account);
            Ok(())
        }
    }
}

fn test_vault_dir() -> Option<PathBuf> {
    std::env::var("FASTSHELL_TEST_VAULT_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
}

fn safe_vault_filename(account: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(account.as_bytes());
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn write_file_vault(dir: &Path, account: &str, secret: &str) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let path = dir.join(safe_vault_filename(account));
    fs::write(&path, secret.as_bytes()).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

fn read_file_vault(dir: &Path, account: &str) -> Option<String> {
    let path = dir.join(safe_vault_filename(account));
    fs::read_to_string(path).ok()
}

fn delete_file_vault(dir: &Path, account: &str) {
    let path = dir.join(safe_vault_filename(account));
    let _ = fs::remove_file(path);
}

#[cfg(target_os = "macos")]
mod macos_keychain {
    use std::process::Command;

    const SERVICE: &str = "com.fastshell.workbench.desktop";

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let status = Command::new("/usr/bin/security")
            .args([
                "add-generic-password",
                "-U",
                "-s",
                SERVICE,
                "-a",
                account,
                "-w",
                secret,
            ])
            .status()
            .map_err(|e| e.to_string())?;
        if status.success() {
            Ok(())
        } else {
            Err("Keychain write failed".to_string())
        }
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let output = Command::new("/usr/bin/security")
            .args(["find-generic-password", "-s", SERVICE, "-a", account, "-w"])
            .output()
            .map_err(|e| e.to_string())?;
        if !output.status.success() {
            return Ok(None);
        }
        let mut s = String::from_utf8_lossy(&output.stdout).into_owned();
        while s.ends_with('\n') || s.ends_with('\r') {
            s.pop();
        }
        Ok(Some(s))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let _ = Command::new("/usr/bin/security")
            .args(["delete-generic-password", "-s", SERVICE, "-a", account])
            .output();
        Ok(())
    }
}

#[cfg(windows)]
mod win32_cred {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    const CRED_TYPE_GENERIC: u32 = 1;
    const CRED_PERSIST_LOCAL_MACHINE: u32 = 2;
    const ERROR_NOT_FOUND: u32 = 1168;

    #[repr(C)]
    struct FILETIME {
        dw_low_date_time: u32,
        dw_high_date_time: u32,
    }

    #[repr(C)]
    struct CREDENTIALW {
        flags: u32,
        cred_type: u32,
        target_name: *mut u16,
        comment: *mut u16,
        last_written: FILETIME,
        credential_blob_size: u32,
        credential_blob: *mut u8,
        persist: u32,
        attribute_count: u32,
        attributes: *mut core::ffi::c_void,
        target_alias: *mut u16,
        user_name: *mut u16,
    }

    #[link(name = "Advapi32")]
    extern "system" {
        fn CredWriteW(credential: *const CREDENTIALW, flags: u32) -> i32;
        fn CredReadW(target_name: *const u16, cred_type: u32, flags: u32, credential: *mut *mut CREDENTIALW) -> i32;
        fn CredDeleteW(target_name: *const u16, cred_type: u32, flags: u32) -> i32;
        fn CredFree(buffer: *mut core::ffi::c_void);
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn GetLastError() -> u32;
    }

    fn target_wide(account: &str) -> Vec<u16> {
        let name = format!("FastShell/{account}");
        OsStr::new(&name).encode_wide().chain(std::iter::once(0)).collect()
    }

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let mut target = target_wide(account);
        let mut user: Vec<u16> = OsStr::new(account).encode_wide().chain(std::iter::once(0)).collect();
        let mut blob = secret.as_bytes().to_vec();
        let cred = CREDENTIALW {
            flags: 0,
            cred_type: CRED_TYPE_GENERIC,
            target_name: target.as_mut_ptr(),
            comment: ptr::null_mut(),
            last_written: FILETIME {
                dw_low_date_time: 0,
                dw_high_date_time: 0,
            },
            credential_blob_size: blob.len() as u32,
            credential_blob: blob.as_mut_ptr(),
            persist: CRED_PERSIST_LOCAL_MACHINE,
            attribute_count: 0,
            attributes: ptr::null_mut(),
            target_alias: ptr::null_mut(),
            user_name: user.as_mut_ptr(),
        };
        // SAFETY: All pointers in `cred` reference live stack buffers valid for the duration of `CredWriteW`.
        let ok = unsafe { CredWriteW(&cred, 0) };
        if ok != 0 {
            Ok(())
        } else {
            let code = unsafe { GetLastError() };
            Err(format!("Windows Credential Manager write failed ({code})"))
        }
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let target = target_wide(account);
        let mut pcred: *mut CREDENTIALW = ptr::null_mut();
        // SAFETY: `target` is NUL-terminated UTF-16 and `pcred` receives an OS-allocated CREDENTIALW freed via `CredFree`.
        let ok = unsafe { CredReadW(target.as_ptr(), CRED_TYPE_GENERIC, 0, &mut pcred) };
        if ok == 0 {
            let code = unsafe { GetLastError() };
            if code == ERROR_NOT_FOUND {
                return Ok(None);
            }
            return Err(format!("Windows Credential Manager read failed ({code})"));
        }
        let result = unsafe {
            let cred = &*pcred;
            let bytes = if cred.credential_blob.is_null() || cred.credential_blob_size == 0 {
                &[][..]
            } else {
                std::slice::from_raw_parts(cred.credential_blob, cred.credential_blob_size as usize)
            };
            let text = String::from_utf8_lossy(bytes).into_owned();
            CredFree(pcred.cast());
            text
        };
        Ok(Some(result))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let target = target_wide(account);
        // SAFETY: `target` is NUL-terminated UTF-16.
        let ok = unsafe { CredDeleteW(target.as_ptr(), CRED_TYPE_GENERIC, 0) };
        if ok != 0 {
            return Ok(());
        }
        let code = unsafe { GetLastError() };
        if code == ERROR_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("Windows Credential Manager delete failed ({code})"))
        }
    }
}

/// Parses an OpenSSH `~/.ssh/config` text into `ConnectionProfile` entries.
pub fn parse_openssh_config(content: &str) -> Vec<ConnectionProfile> {
    #[derive(Default)]
    struct RawHost {
        aliases: Vec<String>,
        hostname: Option<String>,
        user: Option<String>,
        port: Option<u16>,
        identity_file: Option<String>,
        proxy_jump: Option<String>,
    }

    let mut blocks: Vec<RawHost> = Vec::new();
    let mut current: Option<RawHost> = None;

    for raw_line in content.lines() {
        let trimmed = raw_line.split('#').next().unwrap_or("").trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.splitn(2, |c: char| c.is_whitespace() || c == '=');
        let Some(key) = parts.next().map(|s| s.trim().to_ascii_lowercase()) else {
            continue;
        };
        let Some(val) = parts.next().map(|s| s.trim().trim_matches('"').to_string()) else {
            continue;
        };
        if val.is_empty() {
            continue;
        }
        if key == "host" {
            if let Some(prev) = current.take() {
                blocks.push(prev);
            }
            let aliases: Vec<String> = val
                .split_whitespace()
                .filter(|a| !a.contains('*') && !a.contains('?') && !a.starts_with('!'))
                .map(|s| s.to_string())
                .collect();
            if !aliases.is_empty() {
                current = Some(RawHost {
                    aliases,
                    ..Default::default()
                });
            }
        } else if let Some(cur) = current.as_mut() {
            match key.as_str() {
                "hostname" => cur.hostname = Some(val),
                "user" => cur.user = Some(val),
                "port" => cur.port = val.parse::<u16>().ok(),
                "identityfile" => cur.identity_file = Some(expand_tilde(&val)),
                "proxyjump" => cur.proxy_jump = Some(val),
                _ => {}
            }
        }
    }
    if let Some(prev) = current {
        blocks.push(prev);
    }

    let mut by_alias: BTreeMap<String, usize> = BTreeMap::new();
    for (idx, b) in blocks.iter().enumerate() {
        for a in &b.aliases {
            by_alias.insert(a.clone(), idx);
        }
    }

    let default_user = std::env::var("USERNAME")
        .or_else(|_| std::env::var("USER"))
        .unwrap_or_else(|_| "root".to_string());

    let mut out = Vec::new();
    for b in &blocks {
        for alias in &b.aliases {
            let host = b.hostname.clone().unwrap_or_else(|| alias.clone());
            let port = b.port.unwrap_or(22);
            let user = b.user.clone().unwrap_or_else(|| default_user.clone());
            let (auth_mode, key_path) = if let Some(ref kf) = b.identity_file {
                ("privateKey".to_string(), kf.clone())
            } else {
                ("password".to_string(), String::new())
            };

            let mut hops = Vec::new();
            if let Some(ref pj) = b.proxy_jump {
                for jump_spec in pj.split(',').take(2) {
                    let jump_spec = jump_spec.trim();
                    if jump_spec.is_empty() || jump_spec.eq_ignore_ascii_case("none") {
                        continue;
                    }
                    if let Some(&j_idx) = by_alias.get(jump_spec) {
                        let jb = &blocks[j_idx];
                        let j_host = jb.hostname.clone().unwrap_or_else(|| jump_spec.to_string());
                        let j_port = jb.port.unwrap_or(22);
                        let j_user = jb.user.clone().unwrap_or_else(|| default_user.clone());
                        let (j_auth, j_key) = if let Some(ref jkf) = jb.identity_file {
                            ("privateKey".to_string(), jkf.clone())
                        } else {
                            ("agent".to_string(), String::new())
                        };
                        hops.push(SshHopConfig {
                            host: j_host,
                            port: j_port,
                            user: j_user,
                            auth_type: j_auth,
                            private_key_path: j_key,
                            agent_path: String::new(),
                            secret_id: String::new(),
                        });
                    } else {
                        let (j_user, host_port) = jump_spec
                            .split_once('@')
                            .map(|(u, hp)| (u.to_string(), hp))
                            .unwrap_or_else(|| (default_user.clone(), jump_spec));
                        let (j_host, j_port) = host_port
                            .rsplit_once(':')
                            .and_then(|(h, p)| p.parse::<u16>().ok().map(|port| (h.to_string(), port)))
                            .unwrap_or_else(|| (host_port.to_string(), 22));
                        hops.push(SshHopConfig {
                            host: j_host,
                            port: j_port,
                            user: j_user,
                            auth_type: "agent".to_string(),
                            private_key_path: String::new(),
                            agent_path: String::new(),
                            secret_id: String::new(),
                        });
                    }
                }
            }

            out.push(ConnectionProfile {
                id: format!("ssh-import-{}", sanitize_id(alias)),
                name: alias.clone(),
                group: "SSH Config".to_string(),
                group_id: None,
                icon: "terminal".to_string(),
                kind: "ssh".to_string(),
                engine: String::new(),
                host,
                port,
                user,
                database: String::new(),
                file_path: key_path,
                tls_mode: "automatic".to_string(),
                ca_pem: String::new(),
                ssh_tunnel_profile_id: String::new(),
                ssh_hops: hops,
                auth_mode,
                options: BTreeMap::new(),
                pinned: false,
                tags: Vec::new(),
                updated_at: now_epoch_secs(),
            });
        }
    }
    out
}

/// Reads a UTF-8 (with or without BOM), UTF-16LE, or UTF-16BE text file cleanly.
pub fn read_import_file_lossless(path: &Path) -> Result<String, String> {
    let bytes = fs::read(path).map_err(|e| format!("Cannot read {}: {e}", path.display()))?;
    if bytes.len() > 8 * 1024 * 1024 {
        return Err("Import file exceeds 8 MiB safety limit".into());
    }
    if bytes.starts_with(&[0xFF, 0xFE]) {
        let (cow, _, had_errors) = encoding_rs::UTF_16LE.decode(&bytes[2..]);
        if had_errors {
            return Err("Invalid UTF-16LE encoding in import file".into());
        }
        return Ok(cow.into_owned());
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        let (cow, _, had_errors) = encoding_rs::UTF_16BE.decode(&bytes[2..]);
        if had_errors {
            return Err("Invalid UTF-16BE encoding in import file".into());
        }
        return Ok(cow.into_owned());
    }
    let slice = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&bytes);
    String::from_utf8(slice.to_vec())
        .map_err(|e| format!("Import file is not valid UTF-8 or UTF-16: {e}"))
}

fn normalize_ncx_key(raw: &str) -> String {
    let local = raw.rsplit(':').next().unwrap_or(raw);
    local
        .chars()
        .filter(|c| !matches!(*c, '_' | '-' | '.'))
        .flat_map(|c| c.to_lowercase())
        .collect()
}

fn is_ncx_truthy(val: &str) -> bool {
    !matches!(
        val.trim().to_ascii_lowercase().as_str(),
        "" | "false" | "0" | "no" | "off" | "disabled"
    )
}

/// Parses a Navicat `.ncx` XML export into `(ConnectionProfile, Option<String>)` pairs,
/// preserving & resolving SSH tunnel settings (matching an existing SSH profile or synthesizing
/// a companion SSH jump profile before the database profile) and supporting all SQL/Redis `ConnType`s.
pub fn parse_navicat_ncx_entries_with_existing(
    xml_text: &str,
    existing_profiles: &[ConnectionProfile],
) -> Result<Vec<(ConnectionProfile, Option<String>)>, String> {
    let lower_probe = xml_text.to_ascii_lowercase();
    if lower_probe.contains("<!doctype") || lower_probe.contains("<!entity") {
        return Err("Navicat NCX must not contain DTD or ENTITY declarations".into());
    }
    let doc = roxmltree::Document::parse(xml_text).map_err(|e| format!("Invalid NCX XML: {e}"))?;
    let mut out: Vec<(ConnectionProfile, Option<String>)> = Vec::new();
    let mut known_ssh: Vec<(String, u16, String, String)> = existing_profiles
        .iter()
        .filter(|p| p.kind == "ssh" && !p.host.trim().is_empty())
        .map(|p| {
            (
                p.host.trim().to_ascii_lowercase(),
                if p.port == 0 { 22 } else { p.port },
                p.user.trim().to_string(),
                p.id.clone(),
            )
        })
        .collect();

    for (idx, node) in doc
        .descendants()
        .filter(|n| n.tag_name().name().eq_ignore_ascii_case("Connection"))
        .enumerate()
    {
        let mut fields: BTreeMap<String, String> = BTreeMap::new();
        for attr in node.attributes() {
            let k = normalize_ncx_key(attr.name());
            if !k.is_empty() {
                fields.insert(k, attr.value().trim().to_string());
            }
        }
        for child in node.children().filter(|c| c.is_element()) {
            let k = normalize_ncx_key(child.tag_name().name());
            if !k.is_empty() && !fields.contains_key(&k) {
                if let Some(txt) = child.text() {
                    let t = txt.trim();
                    if !t.is_empty() {
                        fields.insert(k, t.to_string());
                    }
                }
            }
        }

        let get_f = |keys: &[&str]| -> String {
            for k in keys {
                if let Some(v) = fields.get(*k) {
                    if !v.is_empty() {
                        return v.clone();
                    }
                }
            }
            String::new()
        };

        let mut name = get_f(&["connectionname", "name"]);
        if name.is_empty() {
            let fallback_h = get_f(&["host", "databasefilename", "databasefile"]);
            if fallback_h.is_empty() {
                continue;
            }
            name = format!("Navicat {}", idx + 1);
        }

        let conn_type = get_f(&["conntype"]).to_ascii_uppercase();
        let (kind, engine, default_port) = match conn_type.as_str() {
            "MYSQL" | "" => ("database", "mysql", 3306u16),
            "MARIADB" => ("database", "mariadb", 3306),
            "PGSQL" | "POSTGRESQL" | "POSTGRES" => ("database", "postgres", 5432),
            "SQLITE" | "SQLITE3" => ("database", "sqlite", 0),
            "MSSQL" | "SQLSERVER" | "SQL SERVER" => ("database", "sqlserver", 1433),
            "ORACLE" | "ORA" => ("database", "oracle", 1521),
            "DM" | "DAMENG" => ("database", "dm", 5236),
            "KINGBASE" | "KINGBASEES" => ("database", "kingbase", 54321),
            "CLICKHOUSE" => ("database", "clickhouse", 8123),
            "REDIS" => ("redis", "", 6379),
            _ => ("database", "mysql", 3306),
        };

        let mut host = get_f(&["host"]);
        let mut raw_port = get_f(&["port"]);
        if engine == "sqlserver" {
            if !host.contains(':') {
                if let Some((h_part, p_part)) = host.split_once(',') {
                    let hp = h_part.trim().to_string();
                    let pp = p_part.trim().to_string();
                    host = hp;
                    if raw_port.is_empty() && !pp.is_empty() {
                        raw_port = pp;
                    }
                }
            }
            if let Some((h_part, _inst)) = host.split_once('\\') {
                host = h_part.trim().to_string();
            }
        }
        if host.is_empty() && engine != "sqlite" {
            host = "127.0.0.1".to_string();
        }
        let port = raw_port
            .parse::<u16>()
            .ok()
            .filter(|&p| p > 0 || engine == "sqlite")
            .unwrap_or(default_port);

        let mut user = get_f(&["username", "user"]);
        if user.is_empty() && engine == "sqlserver" {
            user = "sa".to_string();
        }

        let file_path = expand_tilde(&get_f(&[
            "databasefilename",
            "databasefile",
            "databasefilepath",
            "databasepath",
            "sqlitefile",
            "sqlitefilepath",
            "filepath",
        ]));
        let database = if engine == "oracle" {
            let ora = get_f(&[
                "servicename",
                "sid",
                "database",
                "databasename",
                "initialdatabase",
            ]);
            if ora.is_empty() {
                "ORCL".to_string()
            } else {
                ora
            }
        } else {
            get_f(&[
                "database",
                "databasename",
                "initialdatabase",
                "defaultdatabase",
                "dbname",
                "initialcatalog",
            ])
        };

        let tls_mode = if engine != "sqlite" && is_ncx_truthy(&get_f(&["ssl", "usessl", "sslenabled"])) {
            "verify".to_string()
        } else {
            "automatic".to_string()
        };

        let cipher_hex = {
            let c = get_f(&["encryptedpassword", "password"]);
            (!c.is_empty()).then_some(c)
        };

        let mut options = BTreeMap::new();
        if cipher_hex.is_some() {
            options.insert("ncxHasPassword".into(), "true".into());
        }

        // Parse Navicat SSH tunnel attributes/tags
        let ssh_toggle_raw = fields
            .get("ssh")
            .or_else(|| fields.get("usessh"))
            .or_else(|| fields.get("sshenabled"))
            .or_else(|| fields.get("sshtunnel"));
        let ssh_host = get_f(&["sshhost", "sshhostname"]);
        let ssh_enabled = match ssh_toggle_raw {
            Some(v) => is_ncx_truthy(v) && !ssh_host.is_empty(),
            None => !ssh_host.is_empty(),
        };

        let mut ssh_tunnel_profile_id = String::new();
        if ssh_enabled && engine != "sqlite" {
            let ssh_port = get_f(&["sshport"])
                .parse::<u16>()
                .ok()
                .filter(|&p| p > 0)
                .unwrap_or(22);
            let ssh_user = {
                let u = get_f(&["sshusername", "sshuser"]);
                if u.is_empty() {
                    "root".to_string()
                } else {
                    u
                }
            };
            let ssh_key = expand_tilde(&get_f(&[
                "sshprivatekey",
                "sshprivatekeyfile",
                "sshprivatekeypath",
            ]));
            let ssh_auth_raw = get_f(&[
                "sshauthenmethod",
                "sshauthmethod",
                "sshauthtype",
                "sshauthentication",
            ])
            .to_ascii_lowercase();
            let ssh_cipher = {
                let c = get_f(&["sshencryptedpassword", "sshpassword"]);
                (!c.is_empty()).then_some(c)
            };

            options.insert("ncxSshHost".into(), ssh_host.clone());
            options.insert("ncxSshPort".into(), ssh_port.to_string());
            options.insert("ncxSshUser".into(), ssh_user.clone());

            let host_lower = ssh_host.to_ascii_lowercase();
            if let Some((_, _, _, existing_id)) = known_ssh
                .iter()
                .find(|(h, p, u, _)| h == &host_lower && *p == ssh_port && u == &ssh_user)
            {
                ssh_tunnel_profile_id = existing_id.clone();
            } else {
                let jump_id = format!(
                    "ncx-ssh-{}",
                    sanitize_id(&format!("{ssh_user}-{host_lower}-{ssh_port}"))
                );
                let prefers_key =
                    !ssh_key.is_empty() || ssh_auth_raw.contains("key") || ssh_auth_raw == "1";
                let jump_auth = if prefers_key {
                    if !ssh_key.is_empty() {
                        "privateKey"
                    } else if ssh_cipher.is_some() {
                        "password"
                    } else {
                        "agent"
                    }
                } else {
                    "password"
                };
                let mut jump_opts = BTreeMap::new();
                if ssh_cipher.is_some() {
                    jump_opts.insert("ncxHasPassword".into(), "true".into());
                }
                let jump_profile = ConnectionProfile {
                    id: jump_id.clone(),
                    name: format!("{ssh_host} (Navicat SSH)"),
                    group: "Navicat".to_string(),
                    group_id: None,
                    icon: "bastion".to_string(),
                    kind: "ssh".to_string(),
                    engine: String::new(),
                    host: ssh_host.clone(),
                    port: ssh_port,
                    user: ssh_user.clone(),
                    database: String::new(),
                    file_path: ssh_key,
                    tls_mode: "automatic".to_string(),
                    ca_pem: String::new(),
                    ssh_tunnel_profile_id: String::new(),
                    ssh_hops: Vec::new(),
                    auth_mode: jump_auth.to_string(),
                    options: jump_opts,
                    pinned: false,
                    tags: Vec::new(),
                    updated_at: now_epoch_secs(),
                };
                known_ssh.push((host_lower, ssh_port, ssh_user, jump_id.clone()));
                out.push((jump_profile, ssh_cipher));
                ssh_tunnel_profile_id = jump_id;
            }
        }

        let id_tag = if engine.is_empty() { kind } else { engine };
        out.push((
            ConnectionProfile {
                id: format!("ncx-{}-{}", id_tag, sanitize_id(&name)),
                name,
                group: "Navicat".to_string(),
                group_id: None,
                icon: if kind == "redis" {
                    "layers".to_string()
                } else {
                    "database".to_string()
                },
                kind: kind.to_string(),
                engine: engine.to_string(),
                host,
                port,
                user,
                database,
                file_path: if engine == "sqlite" && file_path.is_empty() {
                    get_f(&["database", "databasename"])
                } else {
                    file_path
                },
                tls_mode,
                ca_pem: String::new(),
                ssh_tunnel_profile_id,
                ssh_hops: Vec::new(),
                auth_mode: "password".to_string(),
                options,
                pinned: false,
                tags: Vec::new(),
                updated_at: now_epoch_secs(),
            },
            cipher_hex,
        ));
    }
    Ok(out)
}

/// Parses a Navicat `.ncx` XML export into `(ConnectionProfile, Option<String>)` pairs
/// (the optional second item is the raw hex ciphertext when `Password` / `EncryptedPassword` is present).
#[allow(dead_code)]
pub fn parse_navicat_ncx_entries(
    xml_text: &str,
) -> Result<Vec<(ConnectionProfile, Option<String>)>, String> {
    parse_navicat_ncx_entries_with_existing(xml_text, &[])
}

#[allow(dead_code)]
pub fn parse_navicat_ncx(xml_text: &str) -> Result<Vec<ConnectionProfile>, String> {
    Ok(parse_navicat_ncx_entries(xml_text)?
        .into_iter()
        .map(|(p, _)| p)
        .collect())
}

fn expand_tilde(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
            return PathBuf::from(home).join(rest).to_string_lossy().into_owned();
        }
    }
    path.to_string()
}

fn sanitize_id(raw: &str) -> String {
    raw.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
        .collect()
}
