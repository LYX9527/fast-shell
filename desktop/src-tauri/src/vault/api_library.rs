//! Unified & macOS Connection Archive Importer (`ParsedConnectionsArchive`, `import_connections_archive`).

use super::{now_epoch_secs, ConnectionGroup, ConnectionProfile};
use std::collections::BTreeMap;

#[derive(Debug, Clone)]
pub struct ParsedConnectionsArchive {
    pub version: u64,
    pub groups: Vec<ConnectionGroup>,
    pub profiles: Vec<ConnectionProfile>,
    pub forwards: Vec<serde_json::Value>,
}

fn normalize_icon_name(raw: &str, fallback: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return fallback.to_string();
    }
    match trimmed {
        "radio-tower" => "radioTower".into(),
        "satellite-dish" => "satelliteDish".into(),
        "hard-drive" => "hardDrive".into(),
        "shield-check" => "shieldCheck".into(),
        "key-round" => "keyRound".into(),
        "lock-keyhole" => "lockKeyhole".into(),
        "square-code" => "squareCode".into(),
        other => other.to_string(),
    }
}

fn map_macos_ssh_auth(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "key" | "privatekey" => "privateKey".into(),
        "interactive" | "keyboardinteractive" => "keyboardInteractive".into(),
        "agent" => "agent".into(),
        _ => "password".into(),
    }
}

fn normalize_ca_pem_or_der_b64(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.contains("-----BEGIN CERTIFICATE-----") {
        return trimmed.to_string();
    }
    use base64::Engine as _;
    let compact: String = trimmed.chars().filter(|c| !c.is_whitespace()).collect();
    if base64::engine::general_purpose::STANDARD
        .decode(&compact)
        .is_ok()
    {
        let mut pem = String::from("-----BEGIN CERTIFICATE-----\n");
        for chunk in compact.as_bytes().chunks(64) {
            if let Ok(line) = std::str::from_utf8(chunk) {
                pem.push_str(line);
                pem.push('\n');
            }
        }
        pem.push_str("-----END CERTIFICATE-----");
        return pem;
    }
    trimmed.to_string()
}

fn val_str<'a>(obj: &'a serde_json::Map<String, serde_json::Value>, keys: &[&str]) -> &'a str {
    for k in keys {
        if let Some(s) = obj.get(*k).and_then(|v| v.as_str()) {
            let t = s.trim();
            if !t.is_empty() {
                return t;
            }
        }
    }
    ""
}

fn val_u16(obj: &serde_json::Map<String, serde_json::Value>, keys: &[&str], default: u16) -> u16 {
    for k in keys {
        if let Some(v) = obj.get(*k) {
            if let Some(n) = v.as_u64() {
                if let Ok(p) = u16::try_from(n) {
                    if p > 0 || default == 0 {
                        return p;
                    }
                }
            } else if let Some(s) = v.as_str() {
                if let Ok(p) = s.trim().parse::<u16>() {
                    if p > 0 || default == 0 {
                        return p;
                    }
                }
            }
        }
    }
    default
}

fn resolve_imported_group(
    obj: &serde_json::Map<String, serde_json::Value>,
    group_names: &BTreeMap<String, String>,
) -> (String, Option<String>) {
    let gid = val_str(obj, &["groupId", "groupID"]);
    let explicit_name = val_str(obj, &["group"]);
    if !gid.is_empty() {
        let gname = if !explicit_name.is_empty() {
            explicit_name.to_string()
        } else {
            group_names.get(gid).cloned().unwrap_or_default()
        };
        (gname, Some(gid.to_string()))
    } else {
        (explicit_name.to_string(), None)
    }
}

/// Parses both Windows `FastShell.connections` JSON and macOS `ConnectionArchive` JSON
/// (supporting `groups`, `profiles`, `connections`, `databases`, `services`,
/// `vectorDBs` / `vectorDatabases`, `rdpProfiles` / `remoteDesktops`,
/// `externalProfiles` / `externalConnections` / `nativeProfiles`, and `forwards`).
pub fn import_connections_archive(text: &str) -> Result<ParsedConnectionsArchive, String> {
    let root_val: serde_json::Value =
        serde_json::from_str(text).map_err(|e| format!("Invalid FastShell JSON: {e}"))?;

    if let Some(arr) = root_val.as_array() {
        let mut profiles = Vec::with_capacity(arr.len());
        let empty_groups = BTreeMap::new();
        for (idx, item) in arr.iter().enumerate() {
            if let Some(p) = parse_unified_or_macos_ssh_item(item, idx, &empty_groups)? {
                profiles.push(p);
            }
        }
        return Ok(ParsedConnectionsArchive {
            version: 2,
            groups: Vec::new(),
            profiles,
            forwards: Vec::new(),
        });
    }

    let obj = root_val
        .as_object()
        .ok_or_else(|| "FastShell JSON must be an object or array".to_string())?;
    if let Some(fmt) = obj.get("format").and_then(|v| v.as_str()) {
        if !fmt.trim().is_empty() && fmt != "FastShell.connections" {
            return Err(format!("Unsupported archive format: {fmt}"));
        }
    }
    let version = obj.get("version").and_then(|v| v.as_u64()).unwrap_or(2);

    // 1. Groups (Windows `parentId` & macOS `parentID`)
    let mut groups: Vec<ConnectionGroup> = Vec::new();
    let mut group_names: BTreeMap<String, String> = BTreeMap::new();
    if let Some(g_arr) = obj.get("groups").and_then(|v| v.as_array()) {
        for item in g_arr {
            let Some(g_obj) = item.as_object() else {
                continue;
            };
            let id = val_str(g_obj, &["id"]).to_string();
            let name = val_str(g_obj, &["name"]).to_string();
            if id.is_empty() || name.is_empty() {
                continue;
            }
            let parent_raw = val_str(g_obj, &["parentId", "parentID"]);
            let parent_id = if parent_raw.is_empty() || parent_raw == id {
                None
            } else {
                Some(parent_raw.to_string())
            };
            let icon = normalize_icon_name(val_str(g_obj, &["icon"]), "folder");
            let env_tier = val_str(g_obj, &["envTier"]).to_string();
            let linked_api_env_id = {
                let raw = val_str(g_obj, &["linkedApiEnvId"]);
                (!raw.is_empty()).then(|| raw.to_string())
            };
            let is_project_group = g_obj
                .get("isProjectGroup")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let updated_at = g_obj
                .get("updatedAt")
                .and_then(|v| v.as_u64())
                .unwrap_or_else(now_epoch_secs);
            group_names.insert(id.clone(), name.clone());
            if !groups.iter().any(|g| g.id == id) {
                groups.push(ConnectionGroup {
                    id,
                    name,
                    parent_id,
                    icon,
                    env_tier,
                    linked_api_env_id,
                    is_project_group,
                    updated_at,
                });
            }
        }
    }

    let mut profiles: Vec<ConnectionProfile> = Vec::new();
    let mut push_unique = |mut prof: ConnectionProfile| {
        if prof.updated_at == 0 {
            prof.updated_at = now_epoch_secs();
        }
        if let Some(existing) = profiles.iter_mut().find(|p| p.id == prof.id) {
            *existing = prof;
        } else {
            profiles.push(prof);
        }
    };

    // 2. `profiles` & `connections` (Windows unified ConnectionProfile OR macOS SSH ConnectionProfile)
    for key in ["profiles", "connections"] {
        if let Some(arr) = obj.get(key).and_then(|v| v.as_array()) {
            for (idx, item) in arr.iter().enumerate() {
                if let Some(prof) = parse_unified_or_macos_ssh_item(item, idx, &group_names)? {
                    push_unique(prof);
                }
            }
        }
    }

    // 3. `databases` (macOS `JDBCProfile`)
    if let Some(arr) = obj.get("databases").and_then(|v| v.as_array()) {
        for (idx, item) in arr.iter().enumerate() {
            let Some(m) = item.as_object() else { continue };
            let engine_raw = val_str(m, &["engine"]).to_ascii_lowercase();
            let engine = match engine_raw.as_str() {
                "postgres" | "postgresql" | "pgsql" => "postgres",
                "mysql" => "mysql",
                "mariadb" => "mariadb",
                "sqlite" | "sqlite3" => "sqlite",
                "sqlserver" | "mssql" | "sql_server" => "sqlserver",
                "oracle" | "ora" => "oracle",
                "clickhouse" => "clickhouse",
                "dm" | "dameng" => "dm",
                "kingbase" | "kingbasees" => "kingbase",
                "" => continue,
                other => other,
            };
            let id = {
                let raw = val_str(m, &["id"]);
                if raw.is_empty() {
                    format!("mac-db-{engine}-{idx}")
                } else {
                    raw.to_string()
                }
            };
            let name = {
                let raw = val_str(m, &["name"]);
                if raw.is_empty() {
                    format!("{engine} ({})", val_str(m, &["host", "database"]))
                } else {
                    raw.to_string()
                }
            };
            let (group, group_id) = resolve_imported_group(m, &group_names);
            let icon = normalize_icon_name(val_str(m, &["icon"]), "database");
            let tls_mode = match m.get("tls").or_else(|| m.get("tlsMode")) {
                Some(serde_json::Value::Number(n)) => match n.as_i64().unwrap_or(4) {
                    1 => "verify",
                    2 => "plain",
                    3 => "encryptOnly",
                    _ => "automatic",
                },
                Some(serde_json::Value::String(s)) => match s.trim().to_ascii_lowercase().as_str() {
                    "verify" | "1" => "verify",
                    "plain" | "local" | "2" => "plain",
                    "encryptonly" | "3" => "encryptOnly",
                    _ => "automatic",
                },
                _ => "automatic",
            }
            .to_string();

            let raw_db = val_str(m, &["database"]).to_string();
            let raw_fp = val_str(m, &["filePath"]).to_string();
            let (database, file_path) = if engine == "sqlite" {
                let fp = if !raw_fp.is_empty() { raw_fp } else { raw_db };
                (String::new(), fp)
            } else {
                (raw_db, raw_fp)
            };
            let default_port = match engine {
                "postgres" => 5432,
                "sqlite" => 0,
                "sqlserver" => 1433,
                "oracle" => 1521,
                "clickhouse" => 8123,
                "dm" => 5236,
                "kingbase" => 54321,
                _ => 3306,
            };
            let mut options = BTreeMap::new();
            if engine == "sqlite"
                && m.get("sqliteWritable")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false)
            {
                options.insert("readWrite".into(), "true".into());
            }
            let ca_raw = val_str(m, &["caPem", "caPEM", "trustedCA"]);
            let ca_pem = normalize_ca_pem_or_der_b64(ca_raw);
            let tunnel_id = val_str(m, &["sshTunnelProfileId", "sshProfileID", "jumpID"]).to_string();

            push_unique(ConnectionProfile {
                id,
                name,
                group,
                group_id,
                icon,
                kind: "database".into(),
                engine: engine.to_string(),
                host: val_str(m, &["host"]).to_string(),
                port: val_u16(m, &["port"], default_port),
                user: val_str(m, &["user", "username"]).to_string(),
                database,
                file_path,
                tls_mode,
                ca_pem,
                ssh_tunnel_profile_id: tunnel_id,
                ssh_hops: Vec::new(),
                auth_mode: "password".into(),
                options,
                pinned: false,
                tags: Vec::new(),
                updated_at: now_epoch_secs(),
            });
        }
    }

    // 4. `services` (macOS `ServiceProfile`: redis / mqtt / kafka)
    if let Some(arr) = obj.get("services").and_then(|v| v.as_array()) {
        for (idx, item) in arr.iter().enumerate() {
            let Some(m) = item.as_object() else { continue };
            let kind = val_str(m, &["kind"]).to_ascii_lowercase();
            if !matches!(kind.as_str(), "redis" | "mqtt" | "kafka") {
                continue;
            }
            let id = {
                let raw = val_str(m, &["id"]);
                if raw.is_empty() {
                    format!("mac-svc-{kind}-{idx}")
                } else {
                    raw.to_string()
                }
            };
            let host = val_str(m, &["host"]).to_string();
            let name = {
                let raw = val_str(m, &["name"]);
                if raw.is_empty() {
                    format!("{kind} ({host})")
                } else {
                    raw.to_string()
                }
            };
            let (group, group_id) = resolve_imported_group(m, &group_names);
            let default_icon = match kind.as_str() {
                "redis" => "layers",
                "mqtt" => "satelliteDish",
                _ => "workflow",
            };
            let icon = normalize_icon_name(val_str(m, &["icon"]), default_icon);
            let transport = {
                let t = val_str(m, &["transport"]).to_ascii_lowercase();
                if t.is_empty() {
                    "tcp".to_string()
                } else {
                    t
                }
            };
            let default_port = match (kind.as_str(), transport.as_str()) {
                ("redis", "tls") => 6380,
                ("redis", _) => 6379,
                ("kafka", _) => 9092,
                ("mqtt", "tls") => 8883,
                ("mqtt", "ws") => 8083,
                ("mqtt", "wss") => 8084,
                _ => 1883,
            };
            let port = val_u16(m, &["port"], default_port);
            let mut tls_mode = if matches!(transport.as_str(), "tls" | "wss") {
                "verify".to_string()
            } else {
                "plain".to_string()
            };
            let mut file_path = val_str(m, &["filePath"]).to_string();
            let mut options = BTreeMap::new();
            options.insert("transport".into(), transport.clone());
            let ws_path = val_str(m, &["webSocketPath", "wsPath"]);
            if !ws_path.is_empty() {
                options.insert("wsPath".into(), ws_path.to_string());
            }

            if kind == "mqtt" {
                let ver = match val_str(m, &["mqttVersion"]).to_ascii_lowercase().as_str() {
                    "v31" | "3.1" => "3.1",
                    "v311" | "3.1.1" => "3.1.1",
                    _ => "5.0",
                };
                options.insert("mqttVersion".into(), ver.into());
                options.insert("mqttProtocol".into(), ver.into());
                let cid = val_str(m, &["mqttClientID", "mqttClientId"]);
                if !cid.is_empty() {
                    options.insert("mqttClientId".into(), cid.to_string());
                }
                if let Some(clean) = m.get("mqttCleanStart").and_then(|v| v.as_bool()) {
                    options.insert("mqttCleanStart".into(), clean.to_string());
                }
                if let Some(ka) = m.get("mqttKeepAlive").and_then(|v| v.as_u64()) {
                    options.insert("mqttKeepAlive".into(), ka.to_string());
                }
                if let Some(exp) = m.get("mqttSessionExpiry").and_then(|v| v.as_u64()) {
                    options.insert("mqttExpiry".into(), exp.to_string());
                }
                if let Some(will) = m.get("mqttWill").and_then(|v| v.as_object()) {
                    let topic = val_str(will, &["topic"]);
                    if !topic.is_empty() {
                        options.insert("mqttUseWill".into(), "true".into());
                        options.insert("mqttWillTopic".into(), topic.to_string());
                        if let Some(raw_pl) = will.get("payload").and_then(|v| v.as_str()) {
                            use base64::Engine as _;
                            let decoded = base64::engine::general_purpose::STANDARD
                                .decode(raw_pl)
                                .ok()
                                .and_then(|b| String::from_utf8(b).ok())
                                .unwrap_or_else(|| raw_pl.to_string());
                            options.insert("mqttWillPayload".into(), decoded);
                        }
                        if let Some(qos) = will.get("qos").and_then(|v| v.as_u64()) {
                            options.insert("mqttWillQos".into(), qos.min(2).to_string());
                        }
                        if let Some(ret) = will.get("retain").and_then(|v| v.as_bool()) {
                            options.insert("mqttWillRetain".into(), ret.to_string());
                        }
                    }
                }
            } else if kind == "kafka" {
                if let Some(kobj) = m.get("kafka").and_then(|v| v.as_object()) {
                    let sec_raw = val_str(kobj, &["security"]);
                    let sec = match sec_raw.to_ascii_uppercase().as_str() {
                        "SSL" | "TLS" => {
                            tls_mode = "verify".into();
                            "tls"
                        }
                        "SASL_PLAINTEXT" => "sasl_plaintext",
                        "SASL_SSL" | "SASL_TLS" => {
                            tls_mode = "verify".into();
                            "sasl_ssl"
                        }
                        _ => "plaintext",
                    };
                    options.insert("kafkaSecurity".into(), sec.into());
                    let mech = val_str(kobj, &["mechanism"]);
                    if !mech.is_empty() {
                        options.insert("kafkaMechanism".into(), mech.to_string());
                    }
                    if let Some(extra_arr) = kobj.get("additionalBootstrap").and_then(|v| v.as_array()) {
                        let joined: Vec<&str> = extra_arr
                            .iter()
                            .filter_map(|x| x.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .collect();
                        if !joined.is_empty() {
                            options.insert("kafkaAdditionalBootstrap".into(), joined.join(","));
                        }
                    } else {
                        let extra_s = val_str(kobj, &["additionalBootstrap"]);
                        if !extra_s.is_empty() {
                            options.insert("kafkaAdditionalBootstrap".into(), extra_s.to_string());
                        }
                    }
                    let p12 = val_str(kobj, &["clientPKCS12", "kafkaClientP12"]);
                    if !p12.is_empty() {
                        file_path = p12.to_string();
                        options.insert("kafkaClientP12".into(), p12.to_string());
                    }
                    let reg = val_str(kobj, &["schemaRegistry"]);
                    if !reg.is_empty() {
                        options.insert("kafkaSchemaRegistry".into(), reg.to_string());
                    }
                }
            }

            let ca_pem = normalize_ca_pem_or_der_b64(val_str(m, &["caPEM", "caPem"]));
            let tunnel_id = val_str(m, &["sshTunnelProfileId", "sshProfileID", "jumpID"]).to_string();

            push_unique(ConnectionProfile {
                id,
                name,
                group,
                group_id,
                icon,
                kind,
                engine: String::new(),
                host,
                port,
                user: val_str(m, &["user", "username"]).to_string(),
                database: val_str(m, &["database"]).to_string(),
                file_path,
                tls_mode,
                ca_pem,
                ssh_tunnel_profile_id: tunnel_id,
                ssh_hops: Vec::new(),
                auth_mode: "password".into(),
                options,
                pinned: false,
                tags: Vec::new(),
                updated_at: now_epoch_secs(),
            });
        }
    }

    // 5. `vectorDBs` / `vectorDatabases` (macOS `VectorDBProfile`)
    for vdb_key in ["vectorDBs", "vectorDatabases"] {
        if let Some(arr) = obj.get(vdb_key).and_then(|v| v.as_array()) {
            for (idx, item) in arr.iter().enumerate() {
                let Some(m) = item.as_object() else { continue };
                let engine = match val_str(m, &["engine"]).to_ascii_lowercase().as_str() {
                    "milvus" => "milvus",
                    "qdrant" => "qdrant",
                    "weaviate" => "weaviate",
                    "pgvector" => "pgvector",
                    "elasticsearch" | "es" => "elasticsearch",
                    "" => continue,
                    other => other,
                }
                .to_string();
                let id = {
                    let raw = val_str(m, &["id"]);
                    if raw.is_empty() {
                        format!("mac-vdb-{engine}-{idx}")
                    } else {
                        raw.to_string()
                    }
                };
                let host = val_str(m, &["host"]).to_string();
                let name = {
                    let raw = val_str(m, &["name"]);
                    if raw.is_empty() {
                        format!("{engine} ({host})")
                    } else {
                        raw.to_string()
                    }
                };
                let (group, group_id) = resolve_imported_group(m, &group_names);
                let icon = normalize_icon_name(val_str(m, &["icon"]), "layers");
                let scheme_raw = val_str(m, &["scheme"]).to_ascii_lowercase();
                let (vdb_scheme, tls_mode) = match scheme_raw.as_str() {
                    "https" => ("https", "verify"),
                    "https-insecure" | "httpsinsecure" => ("httpsInsecure", "encryptOnly"),
                    _ => ("http", "plain"),
                };
                let default_port = match engine.as_str() {
                    "milvus" => if vdb_scheme == "http" { 19530 } else { 443 },
                    "qdrant" => 6333,
                    "weaviate" => if vdb_scheme == "http" { 8080 } else { 443 },
                    "pgvector" => 5432,
                    "elasticsearch" => 9200,
                    _ => 6333,
                };
                let mut options = BTreeMap::new();
                options.insert("vdbScheme".into(), vdb_scheme.into());
                let ca_pem =
                    normalize_ca_pem_or_der_b64(val_str(m, &["trustedCA", "caPEM", "caPem"]));
                let tunnel_id =
                    val_str(m, &["sshTunnelProfileId", "sshProfileID", "jumpID"]).to_string();

                push_unique(ConnectionProfile {
                    id,
                    name,
                    group,
                    group_id,
                    icon,
                    kind: "vectordb".into(),
                    engine,
                    host,
                    port: val_u16(m, &["port"], default_port),
                    user: val_str(m, &["username", "user"]).to_string(),
                    database: val_str(m, &["database"]).to_string(),
                    file_path: String::new(),
                    tls_mode: tls_mode.into(),
                    ca_pem,
                    ssh_tunnel_profile_id: tunnel_id,
                    ssh_hops: Vec::new(),
                    auth_mode: "password".into(),
                    options,
                    pinned: false,
                    tags: Vec::new(),
                    updated_at: now_epoch_secs(),
                });
            }
        }
    }

    // 6. `rdpProfiles` / `remoteDesktops` (macOS `RDPProfile`)
    for rdp_key in ["rdpProfiles", "remoteDesktops"] {
        if let Some(arr) = obj.get(rdp_key).and_then(|v| v.as_array()) {
            for (idx, item) in arr.iter().enumerate() {
                let Some(m) = item.as_object() else { continue };
                let id = {
                    let raw = val_str(m, &["id"]);
                    if raw.is_empty() {
                        format!("mac-rdp-{idx}")
                    } else {
                        raw.to_string()
                    }
                };
                let host = val_str(m, &["host"]).to_string();
                let name = {
                    let raw = val_str(m, &["name"]);
                    if raw.is_empty() {
                        format!("RDP ({host})")
                    } else {
                        raw.to_string()
                    }
                };
                let (group, group_id) = resolve_imported_group(m, &group_names);
                let icon = normalize_icon_name(val_str(m, &["icon"]), "desktop");
                let strict_ca = match m.get("trustMode") {
                    Some(serde_json::Value::Number(n)) => n.as_i64() == Some(0),
                    Some(serde_json::Value::String(s)) => {
                        matches!(s.trim().to_ascii_lowercase().as_str(), "0" | "strictca" | "verify")
                    }
                    _ => false,
                };
                let mut options = BTreeMap::new();
                let domain = val_str(m, &["domain"]);
                if !domain.is_empty() {
                    options.insert("domain".into(), domain.to_string());
                }
                let ca_pem = normalize_ca_pem_or_der_b64(val_str(m, &["caPEM", "caPem"]));
                let tls_mode = if strict_ca || !ca_pem.is_empty() {
                    "verify"
                } else {
                    "automatic"
                };
                let tunnel_id =
                    val_str(m, &["sshTunnelProfileId", "sshProfileID", "jumpID"]).to_string();

                push_unique(ConnectionProfile {
                    id,
                    name,
                    group,
                    group_id,
                    icon,
                    kind: "rdp".into(),
                    engine: String::new(),
                    host,
                    port: val_u16(m, &["port"], 3389),
                    user: val_str(m, &["user", "username"]).to_string(),
                    database: String::new(),
                    file_path: String::new(),
                    tls_mode: tls_mode.into(),
                    ca_pem,
                    ssh_tunnel_profile_id: tunnel_id,
                    ssh_hops: Vec::new(),
                    auth_mode: "password".into(),
                    options,
                    pinned: false,
                    tags: Vec::new(),
                    updated_at: now_epoch_secs(),
                });
            }
        }
    }

    // 7. `externalProfiles` / `externalConnections` / `nativeProfiles` (macOS `ExternalConnectionProfile`: telnet/serial/mosh/vnc)
    for ext_key in ["externalProfiles", "externalConnections", "nativeProfiles"] {
        if let Some(arr) = obj.get(ext_key).and_then(|v| v.as_array()) {
            for (idx, item) in arr.iter().enumerate() {
                let Some(m) = item.as_object() else { continue };
                let kind = val_str(m, &["kind"]).to_ascii_lowercase();
                if !matches!(kind.as_str(), "telnet" | "serial" | "mosh" | "vnc") {
                    continue;
                }
                let id = {
                    let raw = val_str(m, &["id"]);
                    if raw.is_empty() {
                        format!("mac-{kind}-{idx}")
                    } else {
                        raw.to_string()
                    }
                };
                let host = val_str(m, &["host"]).to_string();
                let device = val_str(m, &["device", "filePath"]).to_string();
                let name = {
                    let raw = val_str(m, &["name"]);
                    if !raw.is_empty() {
                        raw.to_string()
                    } else if kind == "serial" && !device.is_empty() {
                        device.clone()
                    } else {
                        format!("{kind} ({host})")
                    }
                };
                let (group, group_id) = resolve_imported_group(m, &group_names);
                let default_icon = if kind == "vnc" { "desktop" } else { "terminal" };
                let icon = normalize_icon_name(val_str(m, &["icon"]), default_icon);
                let default_port = match kind.as_str() {
                    "telnet" => 23,
                    "mosh" => 22,
                    "vnc" => 5900,
                    _ => 0,
                };
                let port = val_u16(m, &["port"], default_port);
                let mut options = BTreeMap::new();
                let mut auth_mode = "password".to_string();
                let mut tls_mode = "automatic".to_string();
                let mut file_path = String::new();

                if kind == "serial" {
                    file_path = device.clone();
                    if !device.is_empty() {
                        options.insert("serialDevice".into(), device);
                    }
                    let baud = m
                        .get("baud")
                        .and_then(|v| v.as_u64())
                        .filter(|&b| b > 0)
                        .unwrap_or(115_200);
                    options.insert("baud".into(), baud.to_string());
                    if let Some(ss) = m.get("serialSettings").and_then(|v| v.as_object()) {
                        if let Some(db) = ss.get("dataBits").and_then(|v| v.as_u64()) {
                            options.insert("dataBits".into(), db.to_string());
                        }
                        let par = val_str(ss, &["parity"]);
                        if !par.is_empty() {
                            options.insert("parity".into(), par.to_ascii_lowercase());
                        }
                        if let Some(sb) = ss.get("stopBits").and_then(|v| v.as_u64()) {
                            options.insert("stopBits".into(), sb.to_string());
                        }
                        let fc = val_str(ss, &["flowControl"]);
                        if !fc.is_empty() {
                            options.insert("flowControl".into(), fc.to_ascii_lowercase());
                        }
                    }
                } else if kind == "mosh" {
                    let ma = val_str(m, &["moshAuthentication", "authMode"]);
                    if !ma.is_empty() {
                        auth_mode = map_macos_ssh_auth(ma);
                    }
                } else if kind == "vnc" {
                    let req_tls = m
                        .get("vncRequiresTLS")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    options.insert(
                        "vncRequiresTLS".into(),
                        if req_tls { "true" } else { "false" }.into(),
                    );
                    tls_mode = if req_tls { "verify".into() } else { "plain".into() };
                }

                let tunnel_id = val_str(
                    m,
                    &["sshTunnelProfileId", "moshJumpID", "sshProfileID", "jumpID"],
                )
                .to_string();

                push_unique(ConnectionProfile {
                    id,
                    name,
                    group,
                    group_id,
                    icon,
                    kind,
                    engine: String::new(),
                    host,
                    port,
                    user: val_str(m, &["user", "username"]).to_string(),
                    database: String::new(),
                    file_path,
                    tls_mode,
                    ca_pem: String::new(),
                    ssh_tunnel_profile_id: tunnel_id,
                    ssh_hops: Vec::new(),
                    auth_mode,
                    options,
                    pinned: false,
                    tags: Vec::new(),
                    updated_at: now_epoch_secs(),
                });
            }
        }
    }

    let forwards = obj
        .get("forwards")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    Ok(ParsedConnectionsArchive {
        version,
        groups,
        profiles,
        forwards,
    })
}

fn parse_unified_or_macos_ssh_item(
    item: &serde_json::Value,
    idx: usize,
    group_names: &BTreeMap<String, String>,
) -> Result<Option<ConnectionProfile>, String> {
    let Some(m) = item.as_object() else {
        return Ok(None);
    };
    let has_kind = !val_str(m, &["kind"]).is_empty();
    if has_kind {
        let mut prof: ConnectionProfile = serde_json::from_value(item.clone())
            .map_err(|e| format!("Invalid profile at index {idx}: {e}"))?;
        prof.icon = normalize_icon_name(&prof.icon, "terminal");
        if prof.group_id.is_none() {
            let gid = val_str(m, &["groupID"]);
            if !gid.is_empty() {
                prof.group_id = Some(gid.to_string());
            }
        }
        if prof.group.trim().is_empty() {
            if let Some(ref gid) = prof.group_id {
                if let Some(gn) = group_names.get(gid) {
                    prof.group = gn.clone();
                }
            }
        }
        if prof.ssh_tunnel_profile_id.trim().is_empty() {
            let jid = val_str(m, &["jumpID", "jumpId", "sshProfileID"]);
            if !jid.is_empty() {
                prof.ssh_tunnel_profile_id = jid.to_string();
            }
        }
        if prof.auth_mode.trim().is_empty() {
            let auth = val_str(m, &["authentication"]);
            if !auth.is_empty() {
                prof.auth_mode = map_macos_ssh_auth(auth);
            }
        }
        return Ok(Some(prof));
    }

    // Native macOS `ConnectionProfile` (SSH connection without `kind`)
    let host = val_str(m, &["host"]).to_string();
    if host.is_empty() {
        return Ok(None);
    }
    let id = {
        let raw = val_str(m, &["id"]);
        if raw.is_empty() {
            format!("mac-ssh-{idx}")
        } else {
            raw.to_string()
        }
    };
    let name = {
        let raw = val_str(m, &["name"]);
        if raw.is_empty() {
            host.clone()
        } else {
            raw.to_string()
        }
    };
    let (group, group_id) = resolve_imported_group(m, group_names);
    let icon = normalize_icon_name(val_str(m, &["icon"]), "terminal");
    let auth_mode = map_macos_ssh_auth(val_str(m, &["authentication", "authMode"]));
    let jump_id = val_str(m, &["jumpID", "jumpId", "sshTunnelProfileId"]).to_string();
    let user = {
        let u = val_str(m, &["user", "username"]);
        if u.is_empty() {
            "root".to_string()
        } else {
            u.to_string()
        }
    };

    Ok(Some(ConnectionProfile {
        id,
        name,
        group,
        group_id,
        icon,
        kind: "ssh".into(),
        engine: String::new(),
        host,
        port: val_u16(m, &["port"], 22),
        user,
        database: String::new(),
        file_path: val_str(m, &["filePath", "privateKeyPath"]).to_string(),
        tls_mode: "automatic".into(),
        ca_pem: String::new(),
        ssh_tunnel_profile_id: jump_id,
        ssh_hops: Vec::new(),
        auth_mode,
        options: BTreeMap::new(),
        pinned: false,
        tags: Vec::new(),
        updated_at: now_epoch_secs(),
    }))
}

