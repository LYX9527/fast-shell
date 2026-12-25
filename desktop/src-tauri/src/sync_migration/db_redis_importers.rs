//! Competitor Database & Redis Importers: DBeaver (`data-sources.json` + AES-128-CBC) & ARDM.

use super::{
    default_imported_profile, json_str, json_u16, CompetitorImportResult, GroupTreeBuilder,
};
use crate::vault::{
    read_import_file_lossless, ConnectionGroup, ConnectionProfile,
};
use aes::Aes128;
use base64::Engine as _;
use cbc::Decryptor as CbcDecryptor;
use cipher::{BlockModeDecrypt, KeyIvInit as CbcKeyIvInit};
use std::fs;
use std::path::Path;

// ----------------------------------------------------------------------------
// 1.5 DBeaver (`data-sources.json` + JDBC URL parser + `ssh_tunnel` handler)
// ----------------------------------------------------------------------------

struct ParsedJdbcEndpoint {
    host: String,
    port: u16,
    database: String,
    file_path: String,
}

fn default_db_port(engine: &str) -> u16 {
    match engine {
        "mysql" | "mariadb" => 3306,
        "postgres" => 5432,
        "sqlserver" => 1433,
        "oracle" => 1521,
        "clickhouse" => 8123,
        "dm" => 5236,
        "kingbase" => 54321,
        _ => 0,
    }
}

fn map_dbeaver_engine(provider: &str, driver: &str, jdbc_url: &str) -> Option<String> {
    let combined = format!(
        "{} {} {}",
        provider.to_ascii_lowercase(),
        driver.to_ascii_lowercase(),
        jdbc_url.to_ascii_lowercase()
    );
    if combined.contains("mariadb") {
        Some("mariadb".into())
    } else if combined.contains("kingbase") {
        Some("kingbase".into())
    } else if combined.contains("dameng") || combined.contains("jdbc:dm:") || driver.eq_ignore_ascii_case("dm") {
        Some("dm".into())
    } else if combined.contains("clickhouse") {
        Some("clickhouse".into())
    } else if combined.contains("sqlite") {
        Some("sqlite".into())
    } else if combined.contains("mssql") || combined.contains("sqlserver") || combined.contains("jtds") {
        Some("sqlserver".into())
    } else if combined.contains("oracle") {
        Some("oracle".into())
    } else if combined.contains("postgres") || combined.contains("pgsql") {
        Some("postgres".into())
    } else if combined.contains("mysql") {
        Some("mysql".into())
    } else if combined.contains("redis") {
        Some("redis".into())
    } else {
        None
    }
}

fn parse_jdbc_url(engine: &str, raw_url: &str) -> ParsedJdbcEndpoint {
    let mut out = ParsedJdbcEndpoint {
        host: String::new(),
        port: default_db_port(engine),
        database: String::new(),
        file_path: String::new(),
    };
    let s = raw_url.trim();
    let Some(rest) = s.strip_prefix("jdbc:") else {
        return out;
    };

    if engine == "sqlite" {
        if let Some(fp) = rest.strip_prefix("sqlite:") {
            out.file_path = fp.trim().to_string();
        }
        return out;
    }

    if engine == "oracle" {
        // Formats: `jdbc:oracle:thin:@//host:1521/service` or `jdbc:oracle:thin:@host:1521:sid`
        if let Some((_, after_at)) = rest.split_once('@') {
            let clean = after_at.trim_start_matches("//");
            let (host_port, db_part) = if let Some((hp, svc)) = clean.split_once('/') {
                (hp, svc)
            } else {
                let parts: Vec<&str> = clean.split(':').collect();
                if parts.len() >= 3 {
                    out.host = parts[0].to_string();
                    out.port = parts[1].parse().unwrap_or(1521);
                    out.database = parts[2].split('?').next().unwrap_or("").to_string();
                    return out;
                }
                (clean, "")
            };
            if let Some((h, p)) = host_port.rsplit_once(':') {
                out.host = h.to_string();
                out.port = p.parse().unwrap_or(1521);
            } else {
                out.host = host_port.to_string();
            }
            out.database = db_part.split(['?', ';']).next().unwrap_or("").to_string();
        }
        return out;
    }

    if let Some((_, after_slashes)) = rest.split_once("://") {
        // SQL Server uses `;databaseName=...` after host:port
        let (authority_and_path, semi_params) = after_slashes
            .split_once(';')
            .unwrap_or((after_slashes, ""));
        let (authority, path_part) = authority_and_path
            .split_once('/')
            .unwrap_or((authority_and_path, ""));
        let host_port = authority.rsplit_once('@').map(|(_, hp)| hp).unwrap_or(authority);
        if let Some((h, p)) = host_port.rsplit_once(':') {
            if !h.contains(']') || host_port.ends_with(p) {
                out.host = h.trim_matches(['[', ']']).to_string();
                if let Ok(port_num) = p.parse::<u16>() {
                    out.port = port_num;
                }
            } else {
                out.host = host_port.trim_matches(['[', ']']).to_string();
            }
        } else {
            out.host = host_port.trim_matches(['[', ']']).to_string();
        }
        let db_from_path = path_part.split('?').next().unwrap_or("").trim();
        if !db_from_path.is_empty() {
            out.database = db_from_path.to_string();
        } else {
            for kv in semi_params.split(';') {
                if let Some((k, v)) = kv.split_once('=') {
                    let kl = k.trim().to_ascii_lowercase();
                    if kl == "databasename" || kl == "database" {
                        out.database = v.trim().to_string();
                        break;
                    }
                }
            }
        }
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn find_or_create_ssh_jump_profile(
    existing_profiles: &[ConnectionProfile],
    created_ssh: &mut Vec<ConnectionProfile>,
    secrets: &mut Vec<(String, String)>,
    ssh_host: &str,
    ssh_port: u16,
    ssh_user: &str,
    key_path: &str,
    password: Option<String>,
    passphrase: Option<String>,
) -> String {
    let host_trim = ssh_host.trim();
    let port_eff = if ssh_port == 0 { 22 } else { ssh_port };
    let user_trim = ssh_user.trim();

    for p in existing_profiles.iter().chain(created_ssh.iter()) {
        if p.kind == "ssh"
            && p.host.eq_ignore_ascii_case(host_trim)
            && p.port == port_eff
            && (user_trim.is_empty() || p.user == user_trim)
        {
            return p.id.clone();
        }
    }

    let label = if user_trim.is_empty() {
        format!("SSH Jump ({host_trim}:{port_eff})")
    } else {
        format!("SSH Jump ({user_trim}@{host_trim})")
    };
    let mut ssh_prof = default_imported_profile(label, "ssh", host_trim.to_string(), port_eff);
    ssh_prof.user = user_trim.to_string();
    if !key_path.trim().is_empty() {
        ssh_prof.auth_mode = "privateKey".into();
        ssh_prof.file_path = key_path.trim().to_string();
    }
    if let Some(pw) = password.filter(|s| !s.is_empty()) {
        secrets.push((format!("profile:{}:password", ssh_prof.id), pw));
    }
    if let Some(pp) = passphrase.filter(|s| !s.is_empty()) {
        secrets.push((format!("profile:{}:passphrase", ssh_prof.id), pp));
    }
    let id = ssh_prof.id.clone();
    created_ssh.push(ssh_prof);
    id
}

/// Decrypts DBeaver's `credentials-config.json` (`AES-128-CBC` with DBeaver's fixed 16-byte local
/// preference key `[0xba, 0xbb, 0x4a, 0x9f, 0x77, 0x4a, 0xb8, 0x53, 0xc9, 0x6c, 0x2d, 0x65, 0x3d, 0xfe, 0x54, 0x4a]`
/// and 16-byte file-prefix IV).
pub(crate) fn decrypt_dbeaver_credentials_bytes(bytes: &[u8]) -> Option<serde_json::Map<String, serde_json::Value>> {
    const DBEAVER_KEY: [u8; 16] = [
        0xba, 0xbb, 0x4a, 0x9f, 0x77, 0x4a, 0xb8, 0x53, 0xc9, 0x6c, 0x2d, 0x65, 0x3d, 0xfe, 0x54,
        0x4a,
    ];
    if bytes.len() <= 16 || (bytes.len() - 16) % 16 != 0 {
        return None;
    }
    let iv: [u8; 16] = bytes[..16].try_into().ok()?;
    let mut buf = bytes[16..].to_vec();
    let plain = CbcDecryptor::<Aes128>::new((&DBEAVER_KEY).into(), (&iv).into())
        .decrypt_padded::<cipher::block_padding::Pkcs7>(&mut buf)
        .ok()?;
    let start = plain.iter().position(|&b| b == b'{')?;
    let val: serde_json::Value = serde_json::from_slice(&plain[start..]).ok()?;
    val.as_object().cloned()
}

fn load_sibling_dbeaver_credentials(data_sources_file: &Path) -> serde_json::Map<String, serde_json::Value> {
    let Some(parent) = data_sources_file.parent() else {
        return serde_json::Map::new();
    };
    let cred_path = parent.join("credentials-config.json");
    let Ok(bytes) = fs::read(cred_path) else {
        return serde_json::Map::new();
    };
    decrypt_dbeaver_credentials_bytes(&bytes).unwrap_or_default()
}

pub(super) fn parse_dbeaver_import(
    path: &Path,
    existing_profiles: &[ConnectionProfile],
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let target_file = if path.is_dir() {
        let direct = path.join("data-sources.json");
        let nested = path.join(".dbeaver").join("data-sources.json");
        if direct.is_file() {
            direct
        } else if nested.is_file() {
            nested
        } else {
            return Err("Could not find data-sources.json in the selected DBeaver directory".into());
        }
    } else {
        path.to_path_buf()
    };

    let text = read_import_file_lossless(&target_file)?;
    let root: serde_json::Value =
        serde_json::from_str(&text).map_err(|e| format!("Invalid DBeaver data-sources.json: {e}"))?;
    let dbeaver_creds = load_sibling_dbeaver_credentials(&target_file);

    let conns_obj = root
        .get("connections")
        .and_then(|v| v.as_object())
        .ok_or_else(|| "DBeaver data-sources.json does not contain a 'connections' object".to_string())?;

    let mut group_builder = GroupTreeBuilder::new(existing_groups);
    if let Some(folders_obj) = root.get("folders").and_then(|v| v.as_object()) {
        let mut folder_keys: Vec<&String> = folders_obj.keys().collect();
        folder_keys.sort();
        for fk in folder_keys {
            let segs: Vec<String> = fk
                .split('/')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            let _ = group_builder.ensure_path(&segs);
        }
    }

    let mut result = CompetitorImportResult::default();
    let mut created_ssh: Vec<ConnectionProfile> = Vec::new();

    let mut conn_entries: Vec<(&String, &serde_json::Value)> = conns_obj.iter().collect();
    conn_entries.sort_by_key(|(k, _)| *k);

    for (conn_id, conn) in conn_entries {
        let provider = json_str(conn, &["provider"]).unwrap_or_default();
        let driver = json_str(conn, &["driver"]).unwrap_or_default();
        let cfg = conn.get("configuration").unwrap_or(conn);
        let jdbc_url = json_str(cfg, &["url"]).unwrap_or_default();

        let Some(engine) = map_dbeaver_engine(&provider, &driver, &jdbc_url) else {
            continue;
        };

        let parsed_url = parse_jdbc_url(&engine, &jdbc_url);
        let host = json_str(cfg, &["host"])
            .filter(|s| !s.is_empty())
            .unwrap_or(parsed_url.host);
        let port = json_u16(cfg, &["port"])
            .filter(|&p| p > 0)
            .unwrap_or_else(|| {
                if parsed_url.port > 0 {
                    parsed_url.port
                } else {
                    default_db_port(&engine)
                }
            });
        let database = json_str(cfg, &["database", "server"])
            .filter(|s| !s.is_empty())
            .unwrap_or(parsed_url.database);

        let name = json_str(conn, &["name"])
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| conn_id.clone());

        let is_redis = engine == "redis";
        let mut prof = default_imported_profile(
            name,
            if is_redis { "redis" } else { "database" },
            host,
            if is_redis && port == 0 { 6379 } else { port },
        );
        if !is_redis {
            prof.engine = engine.clone();
        }
        let cred_entry = dbeaver_creds.get(conn_id);
        let cred_conn = cred_entry.and_then(|v| v.get("#connection"));
        prof.user = json_str(cfg, &["user", "username"])
            .filter(|s| !s.is_empty())
            .or_else(|| cred_conn.and_then(|c| json_str(c, &["user", "userName", "username"])))
            .unwrap_or_default();
        prof.database = database.clone();

        if engine == "sqlite" {
            let fp = if !parsed_url.file_path.is_empty() {
                parsed_url.file_path
            } else {
                database
            };
            if fp.trim().is_empty() {
                continue;
            }
            prof.file_path = fp;
            prof.options.insert("readWrite".into(), "true".into());
        } else if prof.host.trim().is_empty() {
            continue;
        }

        if let Some(folder) = json_str(conn, &["folder"]).filter(|s| !s.is_empty()) {
            let segs: Vec<String> = folder
                .split('/')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            if let Some((gid, gname)) = group_builder.ensure_path(&segs) {
                prof.group_id = Some(gid);
                prof.group = gname;
            }
        }

        // Inspect DBeaver `handlers.ssh_tunnel` / `handlers["ssh-tunnel"]`
        if let Some(handlers) = cfg.get("handlers").and_then(|v| v.as_object()) {
            if let Some(ssh_h) = handlers
                .get("ssh_tunnel")
                .or_else(|| handlers.get("ssh-tunnel"))
            {
                let enabled = ssh_h
                    .get("enabled")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                if enabled {
                    let props = ssh_h.get("properties").unwrap_or(ssh_h);
                    let ssh_host = json_str(props, &["host", "hostname"])
                        .or_else(|| json_str(ssh_h, &["host"]))
                        .unwrap_or_default();
                    if !ssh_host.is_empty() {
                        let ssh_port = json_u16(props, &["port"])
                            .or_else(|| json_u16(ssh_h, &["port"]))
                            .unwrap_or(22);
                        let ssh_user = json_str(ssh_h, &["user", "userName", "username"])
                            .or_else(|| json_str(props, &["user", "username"]))
                            .unwrap_or_default();
                        let auth_type = json_str(props, &["authType", "auth_type"])
                            .unwrap_or_default()
                            .to_ascii_uppercase();
                        let key_path = if auth_type.contains("KEY") {
                            json_str(props, &["keyPath", "privateKey", "key_path"])
                                .unwrap_or_default()
                        } else {
                            json_str(props, &["keyPath"]).unwrap_or_default()
                        };
                        let ssh_cred = cred_entry.and_then(|v| {
                            v.get("ssh_tunnel")
                                .or_else(|| v.get("ssh-tunnel"))
                                .or_else(|| v.get("network-handler"))
                        });
                        let ssh_user_eff = if !ssh_user.is_empty() {
                            ssh_user
                        } else {
                            ssh_cred
                                .and_then(|c| json_str(c, &["user", "userName", "username"]))
                                .unwrap_or_default()
                        };
                        let ssh_pw = json_str(ssh_h, &["password"])
                            .filter(|s| !s.is_empty())
                            .or_else(|| ssh_cred.and_then(|c| json_str(c, &["password"])));
                        let ssh_pp = ssh_cred
                            .and_then(|c| json_str(c, &["keyPassphrase", "passphrase"]));
                        let ssh_id = find_or_create_ssh_jump_profile(
                            existing_profiles,
                            &mut created_ssh,
                            &mut result.secrets,
                            &ssh_host,
                            ssh_port,
                            &ssh_user_eff,
                            &key_path,
                            ssh_pw,
                            ssh_pp,
                        );
                        prof.ssh_tunnel_profile_id = ssh_id;
                    }
                }
            }
        }

        if let Some(pw) = json_str(cfg, &["password"])
            .filter(|s| !s.is_empty())
            .or_else(|| {
                cred_conn
                    .and_then(|c| json_str(c, &["password"]))
                    .filter(|s| !s.is_empty())
            })
        {
            result
                .secrets
                .push((format!("profile:{}:password", prof.id), pw));
        }

        result.profiles.push(prof);
    }

    if result.profiles.is_empty() {
        return Err("No supported SQL/Redis data sources found in DBeaver data-sources.json".into());
    }
    // Prepend synthesized SSH jump profiles so tunnel dependencies exist immediately
    created_ssh.extend(result.profiles);
    result.profiles = created_ssh;
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}

// ----------------------------------------------------------------------------
// 1.6 AnotherRedisDesktopManager (`ardm` JSON or Base64-encoded JSON lines)
// ----------------------------------------------------------------------------

fn decode_ardm_json_items(raw_text: &str) -> Result<Vec<serde_json::Value>, String> {
    let trimmed = raw_text.trim();
    if trimmed.is_empty() {
        return Err("ARDM export file is empty".into());
    }
    if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
        return match val {
            serde_json::Value::Array(arr) => Ok(arr),
            serde_json::Value::Object(mut map) => {
                if let Some(serde_json::Value::Array(conns)) =
                    map.remove("connections").or_else(|| map.remove("list"))
                {
                    Ok(conns)
                } else {
                    Ok(vec![serde_json::Value::Object(map)])
                }
            }
            _ => Err("Unsupported ARDM JSON value".into()),
        };
    }

    // ARDM also exports Base64-encoded JSON (whole payload or one Base64 connection per line)
    let compact: String = trimmed.chars().filter(|c| !c.is_whitespace()).collect();
    if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(&compact) {
        if let Ok(s) = String::from_utf8(bytes) {
            if let Ok(items) = decode_ardm_json_items(&s) {
                return Ok(items);
            }
        }
    }

    let mut out = Vec::new();
    for line in trimmed.lines() {
        let lt = line.trim();
        if lt.is_empty() {
            continue;
        }
        if lt.starts_with('{') {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(lt) {
                out.push(v);
                continue;
            }
        }
        if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(lt) {
            if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&bytes) {
                out.push(v);
            }
        }
    }
    if out.is_empty() {
        Err("Failed to parse AnotherRedisDesktopManager connection JSON".into())
    } else {
        Ok(out)
    }
}

pub(super) fn parse_ardm_import(
    path: &Path,
    existing_profiles: &[ConnectionProfile],
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    let text = read_import_file_lossless(path)?;
    let items = decode_ardm_json_items(&text)?;

    let group_builder = GroupTreeBuilder::new(existing_groups);
    let mut result = CompetitorImportResult::default();
    let mut created_ssh: Vec<ConnectionProfile> = Vec::new();

    for obj in items {
        let Some(host) = json_str(&obj, &["host", "address"]).filter(|s| !s.is_empty()) else {
            continue;
        };
        let port = json_u16(&obj, &["port"]).unwrap_or(6379);
        let name = json_str(&obj, &["name", "title", "connectionName"])
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("{host}:{port}"));

        let mut prof = default_imported_profile(name, "redis", host, port);
        prof.user = json_str(&obj, &["username", "user"]).unwrap_or_default();
        if let Some(db_idx) = obj.get("db").and_then(|v| {
            v.as_u64()
                .map(|n| n.to_string())
                .or_else(|| v.as_str().map(|s| s.trim().to_string()))
        }) {
            if !db_idx.is_empty() {
                prof.database = db_idx;
            }
        }

        // TLS / SSL options
        let ssl_enabled = obj
            .get("ssl")
            .and_then(|v| v.as_bool().or_else(|| v.as_object().map(|_| true)))
            .unwrap_or(false);
        if ssl_enabled {
            let ca = obj
                .get("sslOptions")
                .or_else(|| obj.get("ssl"))
                .and_then(|s| json_str(s, &["ca", "caPem", "cert"]))
                .unwrap_or_default();
            if !ca.is_empty() && ca.contains("BEGIN CERTIFICATE") {
                prof.tls_mode = "verify".into();
                prof.ca_pem = ca;
            } else {
                prof.tls_mode = "encryptOnly".into();
            }
        } else {
            prof.tls_mode = "plain".into();
        }

        // Cluster / Sentinel options
        if obj.get("cluster").and_then(|v| v.as_bool()).unwrap_or(false) {
            prof.options.insert("redisMode".into(), "cluster".into());
        } else if let Some(sent) = obj.get("sentinelOptions").and_then(|v| v.as_object()) {
            if let Some(master_name) = sent
                .get("masterName")
                .or_else(|| sent.get("name"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                prof.options.insert("redisMode".into(), "sentinel".into());
                prof.options
                    .insert("masterName".into(), master_name.to_string());
                if let Some(node_pw) = sent
                    .get("nodePassword")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    prof.options
                        .insert("sentinelMasterPassword".into(), node_pw.to_string());
                }
            }
        }

        if let Some(sep) = json_str(&obj, &["separator"]).filter(|s| !s.is_empty()) {
            prof.options.insert("keySeparator".into(), sep);
        }

        // `sshOptions` jump host -> automatically synthesize & link associated SSH Profile!
        if let Some(ssh_opt) = obj
            .get("sshOptions")
            .or_else(|| obj.get("ssh"))
            .and_then(|v| v.as_object())
        {
            let ssh_enabled = obj
                .get("ssh")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            if ssh_enabled {
                if let Some(ssh_host) = ssh_opt
                    .get("host")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let ssh_port = ssh_opt
                        .get("port")
                        .and_then(|v| {
                            v.as_u64()
                                .and_then(|n| u16::try_from(n).ok())
                                .or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
                        })
                        .unwrap_or(22);
                    let ssh_user = ssh_opt
                        .get("username")
                        .or_else(|| ssh_opt.get("user"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim();
                    let key_path = ssh_opt
                        .get("privatekey")
                        .or_else(|| ssh_opt.get("privateKey"))
                        .or_else(|| ssh_opt.get("keyPath"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim();
                    let ssh_pw = ssh_opt
                        .get("password")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string());
                    let ssh_pp = ssh_opt
                        .get("passphrase")
                        .and_then(|v| v.as_str())
                        .map(|s| s.to_string());

                    let ssh_id = find_or_create_ssh_jump_profile(
                        existing_profiles,
                        &mut created_ssh,
                        &mut result.secrets,
                        ssh_host,
                        ssh_port,
                        ssh_user,
                        key_path,
                        ssh_pw,
                        ssh_pp,
                    );
                    prof.ssh_tunnel_profile_id = ssh_id;
                }
            }
        }

        if let Some(auth_pw) = json_str(&obj, &["auth", "password"]).filter(|s| !s.is_empty()) {
            result
                .secrets
                .push((format!("profile:{}:password", prof.id), auth_pw));
        }

        result.profiles.push(prof);
    }

    if result.profiles.is_empty() {
        return Err("No valid Redis connections found in AnotherRedisDesktopManager export".into());
    }
    created_ssh.extend(result.profiles);
    result.profiles = created_ssh;
    result.groups = group_builder.into_new_groups(existing_groups);
    Ok(result)
}
