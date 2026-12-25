//! Kafka Host (`fastshell-plugin-kafka` subprocess bridge, SASL/TLS/Schema Registry & Binary Cursor Decode).

use crate::plugin_manager::resolve_plugin_binary;
use crate::proc_util::configure_background_tokio_command;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::sync::Arc;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

// ============================================================================
// 1. KAFKA HOST (`fastshell-plugin-kafka`)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaBrokerInfo {
    pub node_id: String,
    pub host: String,
    pub port: String,
    pub rack: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaHealthSummary {
    pub cluster_id: String,
    pub controller_id: String,
    pub brokers: Vec<KafkaBrokerInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaTopicSummary {
    pub name: String,
    pub internal: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaPartitionInfo {
    pub partition: i32,
    pub leader: String,
    pub replicas: String,
    pub isr: String,
    pub start_offset: i64,
    pub end_offset: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaConfigEntry {
    pub key: String,
    pub value: String,
    pub source: String,
    pub sensitive: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaGroupSummary {
    pub group_id: String,
    pub state: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaGroupDetail {
    pub members: Vec<(String, String, String, String)>,
    pub offsets: Vec<(String, i32, String, String, String)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaHeaderItem {
    pub key: String,
    #[serde(default)]
    pub value_base64: String,
    #[serde(default)]
    pub value_utf8: String,
    #[serde(default)]
    pub is_null: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaRecordItem {
    pub partition: i32,
    pub offset: i64,
    pub timestamp_ms: i64,
    pub key: Option<String>,
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key_base64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value_base64: Option<String>,
    #[serde(default)]
    pub headers: Vec<KafkaHeaderItem>,
    #[serde(default)]
    pub headers_summary: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decoded_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema_id: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema_format: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KafkaReceiveResult {
    pub records: Vec<KafkaRecordItem>,
    pub cursors: BTreeMap<i32, i64>,
    pub cursor_csv: String,
}

pub fn decode_kafka_record_rows(rows: &[(String, Vec<Vec<u8>>)]) -> Vec<KafkaRecordItem> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut out = Vec::new();
    for (kind, cols) in rows {
        if kind == "record" && cols.len() >= 8 {
            let key_null = String::from_utf8_lossy(&cols[5]) == "true";
            let val_null = String::from_utf8_lossy(&cols[6]) == "true";
            let headers_summary = String::from_utf8_lossy(&cols[7]).into_owned();
            let headers: Vec<KafkaHeaderItem> = cols
                .get(8)
                .and_then(|raw| serde_json::from_slice(raw).ok())
                .unwrap_or_default();
            let decoded_json = cols
                .get(9)
                .map(|raw| String::from_utf8_lossy(raw).into_owned())
                .filter(|s| !s.is_empty());
            let schema_id = cols
                .get(10)
                .and_then(|raw| String::from_utf8_lossy(raw).trim().parse::<u32>().ok());
            let schema_format = cols
                .get(11)
                .map(|raw| String::from_utf8_lossy(raw).into_owned())
                .filter(|s| !s.is_empty());
            out.push(KafkaRecordItem {
                partition: String::from_utf8_lossy(&cols[0]).parse().unwrap_or(0),
                offset: String::from_utf8_lossy(&cols[1]).parse().unwrap_or(0),
                timestamp_ms: String::from_utf8_lossy(&cols[2]).parse().unwrap_or(0),
                key: (!key_null).then(|| String::from_utf8_lossy(&cols[3]).into_owned()),
                value: (!val_null).then(|| String::from_utf8_lossy(&cols[4]).into_owned()),
                key_base64: (!key_null).then(|| b64.encode(&cols[3])),
                value_base64: (!val_null).then(|| b64.encode(&cols[4])),
                headers,
                headers_summary,
                decoded_json,
                schema_id,
                schema_format,
            });
        }
    }
    out
}

pub fn decode_kafka_payload_bytes(
    raw: Option<String>,
    encoding: Option<&str>,
) -> Result<Option<Vec<u8>>, String> {
    let Some(text) = raw else {
        return Ok(None);
    };
    let enc = encoding
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "utf-8".to_string());
    match enc.as_str() {
        "hex" => {
            let stripped = text
                .trim()
                .strip_prefix("0x")
                .or_else(|| text.trim().strip_prefix("0X"))
                .unwrap_or(text.trim());
            let clean: Vec<u8> = stripped
                .bytes()
                .filter(|b| !b.is_ascii_whitespace() && !matches!(*b, b':' | b'-'))
                .collect();
            if clean.len() % 2 != 0 {
                return Err("Hex payload must contain an even number of hex digits".into());
            }
            let mut out = Vec::with_capacity(clean.len() / 2);
            for pair in clean.chunks_exact(2) {
                let hi = (pair[0] as char)
                    .to_digit(16)
                    .ok_or_else(|| "Invalid hexadecimal character in Kafka payload".to_string())?;
                let lo = (pair[1] as char)
                    .to_digit(16)
                    .ok_or_else(|| "Invalid hexadecimal character in Kafka payload".to_string())?;
                out.push(((hi << 4) | lo) as u8);
            }
            Ok(Some(out))
        }
        "base64" | "b64" => {
            let clean: String = text.chars().filter(|c| !c.is_whitespace()).collect();
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(&clean)
                .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(&clean))
                .map_err(|e| format!("Invalid Base64 Kafka payload: {e}"))?;
            Ok(Some(bytes))
        }
        _ => Ok(Some(text.into_bytes())),
    }
}

pub(crate) fn normalize_kafka_security_protocol(profile: &ConnectionProfile) -> String {
    let raw = profile
        .options
        .get("kafkaSecurity")
        .or_else(|| profile.options.get("securityProtocol"))
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("PLAINTEXT");
    match raw.to_ascii_lowercase().as_str() {
        "plaintext" | "plain" => "PLAINTEXT".into(),
        "tls" | "ssl" => "SSL".into(),
        "sasl_plaintext" | "sasl-plaintext" => "SASL_PLAINTEXT".into(),
        "sasl_ssl" | "sasl_tls" | "sasl-ssl" | "sasl-tls" => "SASL_SSL".into(),
        _ => raw.to_ascii_uppercase(),
    }
}

pub(crate) fn build_kafka_bootstrap_list(profile: &ConnectionProfile) -> Vec<String> {
    let default_port = if profile.port == 0 { 9092 } else { profile.port };
    let mut seeds: Vec<String> = Vec::new();
    let push_broker = |entry: &str, seeds: &mut Vec<String>| {
        let e = entry.trim();
        if e.is_empty() {
            return;
        }
        let formatted = if e.starts_with('[') {
            if e.contains("]:") {
                e.to_string()
            } else {
                format!("{e}:{default_port}")
            }
        } else if e.contains(':') {
            e.to_string()
        } else {
            format!("{e}:{default_port}")
        };
        if !seeds.iter().any(|x| x.eq_ignore_ascii_case(&formatted)) {
            seeds.push(formatted);
        }
    };

    if !profile.host.trim().is_empty() {
        for part in profile.host.split([',', ';']) {
            push_broker(part, &mut seeds);
        }
    }
    if let Some(extra) = profile
        .options
        .get("kafkaAdditionalBootstrap")
        .or_else(|| profile.options.get("additionalBootstrap"))
    {
        for part in extra.split([',', ';', '\n', '\r']) {
            push_broker(part, &mut seeds);
        }
    }
    if seeds.is_empty() {
        seeds.push(format!("127.0.0.1:{default_port}"));
    }
    seeds
}

pub async fn run_kafka_op(
    profile: &ConnectionProfile,
    op: &str,
    args: &[&[u8]],
    term_mgr: &Arc<TerminalManager>,
) -> Result<Vec<(String, Vec<Vec<u8>>)>, String> {
    let (_, bin_path, _) = resolve_plugin_binary("kafka")?;

    let vault_password = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let vault_passphrase = SecretVault::get(&format!("profile:{}:passphrase", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();

    let seeds = build_kafka_bootstrap_list(profile);
    let mut tunnels: Vec<EphemeralTunnel> = Vec::new();
    let bootstrap = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
        let mut tunneled_addrs = Vec::new();
        for seed in seeds.iter().take(4) {
            let (h, p) = seed
                .rsplit_once(':')
                .and_then(|(host, port)| port.parse::<u16>().ok().map(|pt| (host.trim_matches(['[', ']']), pt)))
                .unwrap_or((seed.as_str(), 9092));
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, h, p)
                .await?;
            tunneled_addrs.push(format!("127.0.0.1:{}", t.local_port));
            tunnels.push(t);
        }
        tunneled_addrs.join(",")
    } else {
        seeds.join(",")
    };

    let protocol = normalize_kafka_security_protocol(profile);
    let use_sasl = protocol == "SASL_PLAINTEXT" || protocol == "SASL_SSL";
    let use_ssl = protocol == "SSL" || protocol == "SASL_SSL";

    let mechanism = if use_sasl {
        profile
            .options
            .get("kafkaMechanism")
            .or_else(|| profile.options.get("saslMechanism"))
            .map(|s| s.trim().to_ascii_uppercase())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "PLAIN".to_string())
    } else {
        String::new()
    };
    let username = if use_sasl {
        profile.user.trim().to_string()
    } else {
        String::new()
    };
    let pkcs12_path = if use_ssl && !use_sasl {
        profile
            .options
            .get("kafkaClientP12")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| profile.file_path.trim().to_string())
    } else {
        String::new()
    };
    let p12_password = profile
        .options
        .get("kafkaClientP12Password")
        .cloned()
        .filter(|s| !s.is_empty())
        .or_else(|| (!vault_passphrase.is_empty()).then_some(vault_passphrase))
        .unwrap_or_else(|| vault_password.clone());

    let effective_pw = if use_sasl {
        vault_password
    } else if !pkcs12_path.is_empty() {
        p12_password
    } else {
        String::new()
    };
    let ca_pem = if use_ssl {
        profile.ca_pem.clone()
    } else {
        String::new()
    };
    let schema_registry = profile
        .options
        .get("kafkaSchemaRegistry")
        .or_else(|| profile.options.get("schemaRegistry"))
        .map(|s| s.trim().to_string())
        .unwrap_or_default();

    let mut line = String::from(op);
    let b64 = base64::engine::general_purpose::STANDARD;
    for conn_field in [
        bootstrap.as_bytes(),
        protocol.as_bytes(),
        mechanism.as_bytes(),
        username.as_bytes(),
        effective_pw.as_bytes(),
        ca_pem.as_bytes(),
        pkcs12_path.as_bytes(),
        schema_registry.as_bytes(),
    ] {
        line.push('\t');
        line.push_str(&b64.encode(conn_field));
    }
    for arg in args {
        line.push('\t');
        line.push_str(&b64.encode(arg));
    }
    line.push('\n');

    let mut cmd = Command::new(&bin_path);
    cmd.stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    configure_background_tokio_command(&mut cmd);

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Failed to start Kafka plugin: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| e.to_string())?;
        let _ = stdin.shutdown().await;
    }
    let out = tokio::time::timeout(std::time::Duration::from_secs(20), child.wait_with_output())
        .await
        .map_err(|_| "Kafka operation timed out".to_string())?
        .map_err(|e| e.to_string())?;
    drop(tunnels);

    let text = String::from_utf8_lossy(&out.stdout);
    let mut rows = Vec::new();
    let mut saw_ok = false;
    for raw_line in text.lines() {
        if raw_line == "OK" {
            saw_ok = true;
            break;
        }
        let parts: Vec<&str> = raw_line.split('\t').collect();
        if parts.is_empty() {
            continue;
        }
        if parts[0] == "ERROR" {
            let code = parts
                .get(1)
                .and_then(|s| b64.decode(s).ok())
                .map(|b| String::from_utf8_lossy(&b).into_owned())
                .unwrap_or_else(|| "KAFKA_ERROR".to_string());
            return Err(format_kafka_error(&code));
        }
        let mut cols = Vec::with_capacity(parts.len().saturating_sub(1));
        for p in &parts[1..] {
            cols.push(
                b64.decode(p)
                    .map_err(|_| "Malformed Kafka plugin response".to_string())?,
            );
        }
        rows.push((parts[0].to_string(), cols));
    }
    if !saw_ok {
        return Err("Kafka plugin exited before completing response".to_string());
    }
    Ok(rows)
}

pub(crate) fn format_kafka_error(code: &str) -> String {
    match code {
        "INVALID_REQUEST" => "Invalid Kafka request parameters".into(),
        "INVALID_SECURITY" => "Invalid Kafka TLS / SASL security configuration".into(),
        "INVALID_CLIENT_CERT" => "Invalid PKCS#12 client certificate or password".into(),
        "TLS_FAILED" => "Kafka TLS certificate handshake failed".into(),
        "AUTH_FAILED" | "AUTHENTICATION_FAILED" => "Kafka SASL authentication failed".into(),
        "AUTHORIZATION_FAILED" => "Kafka ACL authorization denied".into(),
        "TOPIC_NOT_FOUND" => "Kafka topic does not exist".into(),
        "TOPIC_EXISTS" => "Kafka topic already exists".into(),
        "GROUP_NOT_FOUND" => "Kafka consumer group does not exist".into(),
        "GROUP_NOT_EMPTY" => "Kafka consumer group has active members and cannot be deleted".into(),
        "OFFSET_OUT_OF_RANGE" => "Kafka partition offset out of range".into(),
        "BROKER_UNAVAILABLE" => "Kafka broker is unreachable or unavailable".into(),
        "TIMEOUT" => "Kafka broker connection timed out".into(),
        "WRITE_OUTCOME_UNKNOWN" => "Kafka write timed out; check broker state before retrying".into(),
        "RECORD_TOO_LARGE" => "Kafka record exceeds 1 MiB limit".into(),
        "LIMIT_EXCEEDED" => "Kafka response exceeds maximum size limit".into(),
        _ => format!("Kafka error: {code}"),
    }
}
