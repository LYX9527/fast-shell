//! Messaging & Cache Services Host:
//! - Kafka (`fastshell-plugin-kafka(.exe)` with `CREATE_NO_WINDOW` on Windows + optional SSH tunnel)
//! - Redis (pure-Rust async RESP2/3 client + optional TLS + optional SSH tunnel)
//! - MQTT v3.1.1 (pure-Rust async broker client + live message streaming)

use crate::plugin_manager::resolve_plugin_binary;
use crate::proc_util::configure_background_tokio_command;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use tauri::{AppHandle, Emitter};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio::process::Command;
use tokio::sync::{mpsc, Mutex};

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
pub struct KafkaRecordItem {
    pub partition: i32,
    pub offset: i64,
    pub timestamp_ms: i64,
    pub key: Option<String>,
    pub value: Option<String>,
    pub headers: String,
}

pub async fn run_kafka_op(
    profile: &ConnectionProfile,
    op: &str,
    args: &[&[u8]],
    term_mgr: &Arc<TerminalManager>,
) -> Result<Vec<(String, Vec<Vec<u8>>)>, String> {
    let (_, bin_path, _) = resolve_plugin_binary("kafka")?;

    let password = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();

    let raw_bootstrap = if !profile.host.trim().is_empty() {
        if profile.host.contains(':') || profile.host.contains(',') {
            profile.host.trim().to_string()
        } else {
            let p = if profile.port == 0 { 9092 } else { profile.port };
            format!("{}:{p}", profile.host.trim())
        }
    } else {
        "127.0.0.1:9092".to_string()
    };

    let mut _tunnel: Option<EphemeralTunnel> = None;
    let bootstrap = if !profile.ssh_tunnel_profile_id.trim().is_empty() && !raw_bootstrap.contains(',') {
        let (h, p) = raw_bootstrap
            .rsplit_once(':')
            .and_then(|(host, port)| port.parse::<u16>().ok().map(|pt| (host, pt)))
            .unwrap_or((raw_bootstrap.as_str(), 9092));
        let t = term_mgr
            .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, h, p)
            .await?;
        let addr = format!("127.0.0.1:{}", t.local_port);
        _tunnel = Some(t);
        addr
    } else {
        raw_bootstrap
    };

    let protocol = profile
        .options
        .get("securityProtocol")
        .cloned()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "PLAINTEXT".to_string());
    let use_sasl = protocol == "SASL_PLAINTEXT" || protocol == "SASL_SSL";
    let use_ssl = protocol == "SSL" || protocol == "SASL_SSL";

    let mechanism = if use_sasl {
        profile
            .options
            .get("saslMechanism")
            .cloned()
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
        profile.file_path.trim().to_string()
    } else {
        String::new()
    };
    let effective_pw = if use_sasl || !pkcs12_path.is_empty() {
        password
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
        .get("schemaRegistry")
        .cloned()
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
            cols.push(b64.decode(p).map_err(|_| "Malformed Kafka plugin response".to_string())?);
        }
        rows.push((parts[0].to_string(), cols));
    }
    if !saw_ok {
        return Err("Kafka plugin exited before completing response".to_string());
    }
    Ok(rows)
}

fn format_kafka_error(code: &str) -> String {
    match code {
        "INVALID_REQUEST" => "Invalid Kafka request parameters".into(),
        "INVALID_SECURITY" => "Invalid Kafka TLS / SASL security configuration".into(),
        "INVALID_CLIENT_CERT" => "Invalid PKCS#12 client certificate or password".into(),
        "TLS_FAILED" => "Kafka TLS certificate handshake failed".into(),
        "AUTH_FAILED" => "Kafka SASL authentication failed".into(),
        "TOPIC_NOT_FOUND" => "Kafka topic does not exist".into(),
        "GROUP_NOT_FOUND" => "Kafka consumer group does not exist".into(),
        "TIMEOUT" => "Kafka broker connection timed out".into(),
        "WRITE_OUTCOME_UNKNOWN" => "Kafka write timed out; check broker state before retrying".into(),
        "RECORD_TOO_LARGE" => "Kafka record exceeds 1 MiB limit".into(),
        "LIMIT_EXCEEDED" => "Kafka response exceeds maximum size limit".into(),
        _ => format!("Kafka error: {code}"),
    }
}

// ============================================================================
// 2. PURE-RUST REDIS HOST (RESP2 / RESP3)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RedisKeySummary {
    pub key: String,
    pub key_type: String,
    pub ttl: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RedisScanPage {
    pub next_cursor: String,
    pub keys: Vec<RedisKeySummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RedisKeyDetail {
    pub key: String,
    pub key_type: String,
    pub ttl: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pttl_ms: Option<i64>,
    pub string_value: Option<String>,
    pub entries: Vec<(String, String)>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

trait AsyncReadWrite: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> AsyncReadWrite for T {}

struct RedisSession {
    stream: Mutex<BufReader<Box<dyn AsyncReadWrite>>>,
    _tunnel: Option<EphemeralTunnel>,
}

#[derive(Debug, Clone)]
pub enum RespValue {
    Simple(String),
    Error(String),
    Int(i64),
    Bulk(Option<Vec<u8>>),
    Array(Option<Vec<RespValue>>),
}

impl RespValue {
    pub fn as_str(&self) -> Option<String> {
        match self {
            Self::Simple(s) => Some(s.clone()),
            Self::Bulk(Some(b)) => Some(String::from_utf8_lossy(b).into_owned()),
            Self::Int(i) => Some(i.to_string()),
            _ => None,
        }
    }

    pub fn to_pretty_text(&self, indent: usize) -> String {
        let pad = "  ".repeat(indent);
        match self {
            Self::Simple(s) => s.clone(),
            Self::Error(e) => format!("(error) {e}"),
            Self::Int(i) => format!("(integer) {i}"),
            Self::Bulk(None) => "(nil)".into(),
            Self::Bulk(Some(b)) => String::from_utf8_lossy(b).into_owned(),
            Self::Array(None) => "(nil)".into(),
            Self::Array(Some(items)) if items.is_empty() => "(empty array)".into(),
            Self::Array(Some(items)) => items
                .iter()
                .enumerate()
                .map(|(idx, v)| format!("{pad}{}) {}", idx + 1, v.to_pretty_text(indent + 1)))
                .collect::<Vec<_>>()
                .join("\n"),
        }
    }
}

// ============================================================================
// 3. PURE-RUST MQTT v3.1.1 HOST
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MqttMessageEvent {
    pub session_id: u64,
    pub topic: String,
    pub payload: String,
    pub payload_base64: String,
    pub qos: u8,
    pub retain: bool,
    pub timestamp_ms: u64,
}

enum MqttCmd {
    Subscribe(String, u8),
    Unsubscribe(String),
    Publish {
        topic: String,
        payload: Vec<u8>,
        qos: u8,
        retain: bool,
    },
    Disconnect,
}

struct MqttSession {
    tx: mpsc::Sender<MqttCmd>,
    _tunnel: Option<EphemeralTunnel>,
}

pub struct ServicesHost {
    redis_sessions: Mutex<HashMap<u64, Arc<RedisSession>>>,
    mqtt_sessions: Mutex<HashMap<u64, MqttSession>>,
    next_id: AtomicU64,
}

impl ServicesHost {
    pub fn new() -> Self {
        Self {
            redis_sessions: Mutex::new(HashMap::new()),
            mqtt_sessions: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
        }
    }

    pub async fn redis_connect(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<u64, String> {
        let host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let port = if profile.port == 0 { 6379 } else { profile.port };
        let password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (host.clone(), port)
        };

        let tcp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| "Redis connection timed out".to_string())?
        .map_err(|e| format!("Redis connection failed: {e}"))?;

        let use_tls = matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly");
        let stream: Box<dyn AsyncReadWrite> = if use_tls {
            let tls_stream = wrap_tls_stream(tcp, &host, &profile.ca_pem).await?;
            Box::new(tls_stream)
        } else {
            Box::new(tcp)
        };

        let mut reader = BufReader::new(stream);
        if !password.is_empty() {
            let auth_args = if !profile.user.trim().is_empty() && profile.user.trim() != "default" {
                vec!["AUTH", profile.user.trim(), password.as_str()]
            } else {
                vec!["AUTH", password.as_str()]
            };
            match send_resp_cmd(&mut reader, &auth_args).await? {
                RespValue::Error(e) => return Err(format!("Redis AUTH failed: {e}")),
                _ => {}
            }
        }
        let db_idx = profile
            .database
            .trim()
            .parse::<u32>()
            .ok()
            .filter(|&d| d > 0);
        if let Some(db) = db_idx {
            let db_str = db.to_string();
            if let RespValue::Error(e) = send_resp_cmd(&mut reader, &["SELECT", &db_str]).await? {
                return Err(format!("Redis SELECT {db} failed: {e}"));
            }
        }
        if let RespValue::Error(e) = send_resp_cmd(&mut reader, &["PING"]).await? {
            return Err(format!("Redis PING failed: {e}"));
        }

        let sid = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.redis_sessions.lock().await.insert(
            sid,
            Arc::new(RedisSession {
                stream: Mutex::new(reader),
                _tunnel: tunnel,
            }),
        );
        Ok(sid)
    }

    pub async fn redis_disconnect(&self, session_id: u64) -> Result<(), String> {
        self.redis_sessions.lock().await.remove(&session_id);
        Ok(())
    }

    async fn get_redis(&self, session_id: u64) -> Result<Arc<RedisSession>, String> {
        self.redis_sessions
            .lock()
            .await
            .get(&session_id)
            .cloned()
            .ok_or_else(|| "Redis session is not connected".to_string())
    }

    pub async fn redis_scan(
        &self,
        session_id: u64,
        cursor: String,
        pattern: String,
        count: u32,
    ) -> Result<RedisScanPage, String> {
        let sess = self.get_redis(session_id).await?;
        let mut guard = sess.stream.lock().await;
        let cur = if cursor.trim().is_empty() { "0" } else { cursor.trim() };
        let pat = if pattern.trim().is_empty() { "*" } else { pattern.trim() };
        let cnt = count.clamp(10, 500).to_string();
        let reply = send_resp_cmd(&mut *guard, &["SCAN", cur, "MATCH", pat, "COUNT", &cnt]).await?;
        let RespValue::Array(Some(parts)) = reply else {
            return Err("Unexpected Redis SCAN response".into());
        };
        if parts.len() < 2 {
            return Err("Malformed Redis SCAN response".into());
        }
        let next_cursor = parts[0].as_str().unwrap_or_else(|| "0".into());
        let mut key_names = Vec::new();
        if let RespValue::Array(Some(ref items)) = parts[1] {
            for item in items {
                if let Some(k) = item.as_str() {
                    key_names.push(k);
                }
            }
        }

        let mut keys = Vec::with_capacity(key_names.len());
        for k in key_names {
            let kt = send_resp_cmd(&mut *guard, &["TYPE", &k])
                .await
                .ok()
                .and_then(|v| v.as_str())
                .unwrap_or_else(|| "string".into());
            let ttl = match send_resp_cmd(&mut *guard, &["TTL", &k]).await {
                Ok(RespValue::Int(t)) => t,
                _ => -1,
            };
            keys.push(RedisKeySummary {
                key: k,
                key_type: kt,
                ttl,
            });
        }
        Ok(RedisScanPage { next_cursor, keys })
    }

    pub async fn redis_get_key(
        &self,
        session_id: u64,
        key: String,
        cursor: Option<String>,
    ) -> Result<RedisKeyDetail, String> {
        let sess = self.get_redis(session_id).await?;
        let mut guard = sess.stream.lock().await;
        let key_type = send_resp_cmd(&mut *guard, &["TYPE", &key])
            .await?
            .as_str()
            .unwrap_or_else(|| "none".into());
        let pttl = match send_resp_cmd(&mut *guard, &["PTTL", &key]).await? {
            RespValue::Int(t) => t,
            _ => -1,
        };
        let ttl = if pttl >= 0 { (pttl + 500) / 1000 } else { pttl };
        let cur = cursor.filter(|c| !c.trim().is_empty()).unwrap_or_else(|| "0".into());

        let mut string_value = None;
        let mut entries = Vec::new();
        let mut next_cursor: Option<String> = None;

        match key_type.as_str() {
            "string" => {
                string_value = send_resp_cmd(&mut *guard, &["GET", &key]).await?.as_str();
            }
            "hash" => {
                if let RespValue::Array(Some(top)) =
                    send_resp_cmd(&mut *guard, &["HSCAN", &key, &cur, "COUNT", "200"]).await?
                {
                    if top.len() >= 2 {
                        let nc = top[0].as_str().unwrap_or_default();
                        if !nc.is_empty() && nc != "0" {
                            next_cursor = Some(nc);
                        }
                        if let RespValue::Array(Some(items)) = &top[1] {
                            for pair in items.chunks(2) {
                                if pair.len() == 2 {
                                    entries.push((
                                        pair[0].as_str().unwrap_or_default(),
                                        pair[1].as_str().unwrap_or_default(),
                                    ));
                                }
                            }
                        }
                    }
                }
            }
            "list" => {
                let start: usize = cur.parse().unwrap_or(0);
                let end = start + 199;
                let s_str = start.to_string();
                let e_str = end.to_string();
                if let RespValue::Array(Some(items)) =
                    send_resp_cmd(&mut *guard, &["LRANGE", &key, &s_str, &e_str]).await?
                {
                    if items.len() == 200 {
                        next_cursor = Some((start + 200).to_string());
                    }
                    for (idx, item) in items.into_iter().enumerate() {
                        entries.push(((start + idx).to_string(), item.as_str().unwrap_or_default()));
                    }
                }
            }
            "set" => {
                if let RespValue::Array(Some(top)) =
                    send_resp_cmd(&mut *guard, &["SSCAN", &key, &cur, "COUNT", "200"]).await?
                {
                    if top.len() >= 2 {
                        let nc = top[0].as_str().unwrap_or_default();
                        if !nc.is_empty() && nc != "0" {
                            next_cursor = Some(nc);
                        }
                        if let RespValue::Array(Some(items)) = &top[1] {
                            for (idx, item) in items.iter().enumerate() {
                                entries.push((idx.to_string(), item.as_str().unwrap_or_default()));
                            }
                        }
                    }
                }
            }
            "zset" => {
                let start: usize = cur.parse().unwrap_or(0);
                let end = start + 199;
                let s_str = start.to_string();
                let e_str = end.to_string();
                if let RespValue::Array(Some(items)) =
                    send_resp_cmd(&mut *guard, &["ZRANGE", &key, &s_str, &e_str, "WITHSCORES"]).await?
                {
                    if items.len() >= 400 {
                        next_cursor = Some((start + 200).to_string());
                    }
                    for pair in items.chunks(2) {
                        if pair.len() == 2 {
                            // pair[0] = member, pair[1] = score
                            entries.push((
                                pair[0].as_str().unwrap_or_default(),
                                pair[1].as_str().unwrap_or_default(),
                            ));
                        }
                    }
                }
            }
            "stream" => {
                let start_id = if cur == "0" { "-" } else { cur.as_str() };
                if let RespValue::Array(Some(items)) =
                    send_resp_cmd(&mut *guard, &["XRANGE", &key, start_id, "+", "COUNT", "200"]).await?
                {
                    let mut last_id = String::new();
                    let count = items.len();
                    for entry in items {
                        if let RespValue::Array(Some(parts)) = entry {
                            if parts.len() >= 2 {
                                let eid = parts[0].as_str().unwrap_or_default();
                                last_id = eid.clone();
                                let mut kv_map = serde_json::Map::new();
                                if let RespValue::Array(Some(kvs)) = &parts[1] {
                                    for pair in kvs.chunks(2) {
                                        if pair.len() == 2 {
                                            kv_map.insert(
                                                pair[0].as_str().unwrap_or_default(),
                                                serde_json::Value::String(
                                                    pair[1].as_str().unwrap_or_default(),
                                                ),
                                            );
                                        }
                                    }
                                }
                                entries.push((
                                    eid,
                                    serde_json::Value::Object(kv_map).to_string(),
                                ));
                            }
                        }
                    }
                    if count == 200 && !last_id.is_empty() {
                        next_cursor = Some(format!("({last_id}"));
                    }
                }
            }
            _ => {}
        }

        Ok(RedisKeyDetail {
            key,
            key_type,
            ttl,
            pttl_ms: Some(pttl),
            string_value,
            entries,
            next_cursor,
        })
    }

    pub async fn redis_mutate_entry(
        &self,
        session_id: u64,
        key: String,
        action: String,
        target: String,
        value: String,
    ) -> Result<(), String> {
        let sess = self.get_redis(session_id).await?;
        let mut guard = sess.stream.lock().await;
        let res = match action.as_str() {
            "hdel" => send_resp_cmd(&mut *guard, &["HDEL", &key, &target]).await?,
            "srem" => send_resp_cmd(&mut *guard, &["SREM", &key, &target]).await?,
            "zrem" => send_resp_cmd(&mut *guard, &["ZREM", &key, &target]).await?,
            "lset" => send_resp_cmd(&mut *guard, &["LSET", &key, &target, &value]).await?,
            "rpop" => send_resp_cmd(&mut *guard, &["RPOP", &key]).await?,
            "xdel" => send_resp_cmd(&mut *guard, &["XDEL", &key, &target]).await?,
            _ => return Err(format!("Unsupported Redis entry mutation: {action}")),
        };
        if let RespValue::Error(e) = res {
            return Err(e);
        }
        Ok(())
    }

    pub async fn redis_set_key(
        &self,
        session_id: u64,
        key: String,
        key_type: String,
        value: String,
        field_or_score: String,
        ttl_seconds: Option<i64>,
    ) -> Result<(), String> {
        let sess = self.get_redis(session_id).await?;
        let mut guard = sess.stream.lock().await;
        let res = match key_type.as_str() {
            "string" => send_resp_cmd(&mut *guard, &["SET", &key, &value]).await?,
            "hash" => send_resp_cmd(&mut *guard, &["HSET", &key, &field_or_score, &value]).await?,
            "list" => send_resp_cmd(&mut *guard, &["RPUSH", &key, &value]).await?,
            "set" => send_resp_cmd(&mut *guard, &["SADD", &key, &value]).await?,
            "zset" => {
                let sc = if field_or_score.trim().is_empty() {
                    "0"
                } else {
                    field_or_score.trim()
                };
                send_resp_cmd(&mut *guard, &["ZADD", &key, sc, &value]).await?
            }
            "stream" => {
                let f = if field_or_score.trim().is_empty() {
                    "payload"
                } else {
                    field_or_score.trim()
                };
                send_resp_cmd(&mut *guard, &["XADD", &key, "*", f, &value]).await?
            }
            _ => return Err(format!("Unsupported Redis key type: {key_type}")),
        };
        if let RespValue::Error(e) = res {
            return Err(e);
        }
        if let Some(ttl) = ttl_seconds {
            if ttl > 0 {
                let t = ttl.to_string();
                let _ = send_resp_cmd(&mut *guard, &["EXPIRE", &key, &t]).await;
            } else if ttl == -1 {
                let _ = send_resp_cmd(&mut *guard, &["PERSIST", &key]).await;
            }
        }
        Ok(())
    }

    pub async fn redis_delete_key(&self, session_id: u64, key: String) -> Result<(), String> {
        let sess = self.get_redis(session_id).await?;
        let mut guard = sess.stream.lock().await;
        if let RespValue::Error(e) = send_resp_cmd(&mut *guard, &["DEL", &key]).await? {
            return Err(e);
        }
        Ok(())
    }

    pub async fn redis_raw_command(&self, session_id: u64, command_line: String) -> Result<String, String> {
        let tokens = split_cli_tokens(&command_line);
        if tokens.is_empty() {
            return Err("Command is empty".into());
        }
        let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();
        let sess = self.get_redis(session_id).await?;
        let mut guard = sess.stream.lock().await;
        let reply = send_resp_cmd(&mut *guard, &refs).await?;
        Ok(reply.to_pretty_text(0))
    }

    // -------------------------------------------------------------------------
    // MQTT v3.1.1
    // -------------------------------------------------------------------------

    pub async fn mqtt_connect(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        app: AppHandle,
    ) -> Result<u64, String> {
        let host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let use_tls = matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly") || profile.port == 8883;
        let port = if profile.port == 0 {
            if use_tls { 8883 } else { 1883 }
        } else {
            profile.port
        };
        let password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (host.clone(), port)
        };

        let tcp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| "MQTT broker connection timed out".to_string())?
        .map_err(|e| format!("MQTT broker connection failed: {e}"))?;

        let mut stream: Box<dyn AsyncReadWrite> = if use_tls {
            Box::new(wrap_tls_stream(tcp, &host, &profile.ca_pem).await?)
        } else {
            Box::new(tcp)
        };

        let session_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let client_id = profile
            .options
            .get("clientId")
            .cloned()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("fastshell-{session_id}"));

        // Send MQTT 3.1.1 CONNECT packet
        let connect_pkt = build_mqtt_connect(&client_id, profile.user.trim(), &password);
        stream
            .write_all(&connect_pkt)
            .await
            .map_err(|e| e.to_string())?;
        stream.flush().await.map_err(|e| e.to_string())?;

        // Read CONNACK (4 bytes: 0x20, 0x02, flags, return_code)
        let mut connack = [0u8; 4];
        tokio::time::timeout(
            std::time::Duration::from_secs(8),
            stream.read_exact(&mut connack),
        )
        .await
        .map_err(|_| "MQTT CONNACK timed out".to_string())?
        .map_err(|e| format!("MQTT CONNACK read error: {e}"))?;
        if connack[0] != 0x20 || connack[3] != 0 {
            return Err(format!("MQTT broker rejected connection (code {})", connack[3]));
        }

        let (tx, mut rx) = mpsc::channel::<MqttCmd>(64);
        tokio::spawn(async move {
            let mut pkt_id: u16 = 1;
            let mut keepalive = tokio::time::interval(std::time::Duration::from_secs(25));
            keepalive.tick().await;
            loop {
                tokio::select! {
                    _ = keepalive.tick() => {
                        // PINGREQ
                        if stream.write_all(&[0xC0, 0x00]).await.is_err() {
                            break;
                        }
                    }
                    cmd = rx.recv() => {
                        let Some(cmd) = cmd else { break; };
                        match cmd {
                            MqttCmd::Subscribe(topic, qos) => {
                                pkt_id = pkt_id.wrapping_add(1).max(1);
                                let pkt = build_mqtt_subscribe(pkt_id, &topic, qos.min(1));
                                if stream.write_all(&pkt).await.is_err() { break; }
                            }
                            MqttCmd::Unsubscribe(topic) => {
                                pkt_id = pkt_id.wrapping_add(1).max(1);
                                let pkt = build_mqtt_unsubscribe(pkt_id, &topic);
                                if stream.write_all(&pkt).await.is_err() { break; }
                            }
                            MqttCmd::Publish { topic, payload, qos, retain } => {
                                pkt_id = pkt_id.wrapping_add(1).max(1);
                                let pkt = build_mqtt_publish(pkt_id, &topic, &payload, qos.min(1), retain);
                                if stream.write_all(&pkt).await.is_err() { break; }
                            }
                            MqttCmd::Disconnect => {
                                let _ = stream.write_all(&[0xE0, 0x00]).await;
                                break;
                            }
                        }
                        let _ = stream.flush().await;
                    }
                    incoming = read_mqtt_packet(&mut stream) => {
                        let Ok((header, body)) = incoming else { break; };
                        let packet_type = header >> 4;
                        if packet_type == 3 {
                            // PUBLISH
                            let qos = (header >> 1) & 0x03;
                            let retain = (header & 0x01) != 0;
                            if body.len() >= 2 {
                                let tlen = u16::from_be_bytes([body[0], body[1]]) as usize;
                                if body.len() >= 2 + tlen {
                                    let topic = String::from_utf8_lossy(&body[2..2 + tlen]).into_owned();
                                    let mut pos = 2 + tlen;
                                    if qos > 0 && body.len() >= pos + 2 {
                                        let pid = [body[pos], body[pos + 1]];
                                        pos += 2;
                                        if qos == 1 {
                                            let _ = stream.write_all(&[0x40, 0x02, pid[0], pid[1]]).await;
                                        }
                                    }
                                    let raw_payload = &body[pos..];
                                    let payload_b64 = base64::engine::general_purpose::STANDARD.encode(raw_payload);
                                    let payload_str = String::from_utf8_lossy(raw_payload).into_owned();
                                    let now_ms = std::time::SystemTime::now()
                                        .duration_since(std::time::UNIX_EPOCH)
                                        .map(|d| d.as_millis() as u64)
                                        .unwrap_or(0);
                                    let _ = app.emit(
                                        "mqtt://message",
                                        MqttMessageEvent {
                                            session_id,
                                            topic,
                                            payload: payload_str,
                                            payload_base64: payload_b64,
                                            qos,
                                            retain,
                                            timestamp_ms: now_ms,
                                        },
                                    );
                                }
                            }
                        }
                    }
                }
            }
        });

        self.mqtt_sessions.lock().await.insert(
            session_id,
            MqttSession {
                tx,
                _tunnel: tunnel,
            },
        );
        Ok(session_id)
    }

    pub async fn mqtt_subscribe(&self, session_id: u64, topic: String, qos: u8) -> Result<(), String> {
        let tx = self
            .mqtt_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("MQTT session not connected")?;
        tx.send(MqttCmd::Subscribe(topic, qos))
            .await
            .map_err(|_| "MQTT session closed".into())
    }

    pub async fn mqtt_unsubscribe(&self, session_id: u64, topic: String) -> Result<(), String> {
        let tx = self
            .mqtt_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("MQTT session not connected")?;
        tx.send(MqttCmd::Unsubscribe(topic))
            .await
            .map_err(|_| "MQTT session closed".into())
    }

    pub async fn mqtt_publish(
        &self,
        session_id: u64,
        topic: String,
        payload: String,
        payload_base64: Option<String>,
        qos: u8,
        retain: bool,
    ) -> Result<(), String> {
        let bytes = if let Some(b64) = payload_base64.filter(|s| !s.is_empty()) {
            base64::engine::general_purpose::STANDARD
                .decode(b64)
                .map_err(|e| format!("Invalid Base64 MQTT payload: {e}"))?
        } else {
            payload.into_bytes()
        };
        let tx = self
            .mqtt_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("MQTT session not connected")?;
        tx.send(MqttCmd::Publish {
            topic,
            payload: bytes,
            qos,
            retain,
        })
        .await
        .map_err(|_| "MQTT session closed".into())
    }

    pub async fn mqtt_disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(sess) = self.mqtt_sessions.lock().await.remove(&session_id) {
            let _ = sess.tx.send(MqttCmd::Disconnect).await;
        }
        Ok(())
    }
}

// ============================================================================
// TLS, RESP, and MQTT Wire Helpers
// ============================================================================

async fn wrap_tls_stream(
    tcp: TcpStream,
    server_name_str: &str,
    ca_pem: &str,
) -> Result<tokio_rustls::client::TlsStream<TcpStream>, String> {
    use tokio_rustls::rustls::{pki_types::CertificateDer, pki_types::ServerName, ClientConfig, RootCertStore};
    let mut roots = RootCertStore::empty();
    let native = rustls_native_certs::load_native_certs();
    for cert in native.certs {
        let _ = roots.add(cert);
    }
    if let Some(der) = crate::sql_wire::parse_first_pem_cert_der(ca_pem)? {
        roots
            .add(CertificateDer::from(der))
            .map_err(|e| format!("Invalid CA certificate: {e}"))?;
    }
    let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("TLS protocol config error: {e}"))?
        .with_root_certificates(roots)
        .with_no_client_auth();
    let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
    let sni = ServerName::try_from(server_name_str.to_string())
        .map_err(|_| format!("Invalid TLS server name: {server_name_str}"))?;
    connector
        .connect(sni, tcp)
        .await
        .map_err(|e| format!("TLS handshake failed: {e}"))
}

async fn send_resp_cmd<S: AsyncReadWrite + ?Sized>(
    stream: &mut BufReader<Box<S>>,
    args: &[&str],
) -> Result<RespValue, String> {
    let mut out = format!("*{}\r\n", args.len()).into_bytes();
    for a in args {
        let b = a.as_bytes();
        out.extend_from_slice(format!("${}\r\n", b.len()).as_bytes());
        out.extend_from_slice(b);
        out.extend_from_slice(b"\r\n");
    }
    stream
        .get_mut()
        .write_all(&out)
        .await
        .map_err(|e| format!("Redis write error: {e}"))?;
    stream
        .get_mut()
        .flush()
        .await
        .map_err(|e| format!("Redis flush error: {e}"))?;
    read_resp_value(stream).await
}

fn read_resp_value<'a, S: AsyncReadWrite + ?Sized>(
    stream: &'a mut BufReader<Box<S>>,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<RespValue, String>> + Send + 'a>> {
    Box::pin(async move {
        let mut line = String::new();
        let n = stream
            .read_line(&mut line)
            .await
            .map_err(|e| format!("Redis read error: {e}"))?;
        if n == 0 {
            return Err("Redis server closed connection".into());
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            return Ok(RespValue::Simple(String::new()));
        }
        let prefix = trimmed.as_bytes()[0];
        let body = &trimmed[1..];
        match prefix {
            b'+' => Ok(RespValue::Simple(body.to_string())),
            b'-' => Ok(RespValue::Error(body.to_string())),
            b':' => Ok(RespValue::Int(body.parse::<i64>().unwrap_or(0))),
            b'_' => Ok(RespValue::Bulk(None)),
            b'$' => {
                let len = body.parse::<isize>().unwrap_or(-1);
                if len < 0 {
                    return Ok(RespValue::Bulk(None));
                }
                let mut buf = vec![0u8; (len as usize) + 2];
                stream
                    .read_exact(&mut buf)
                    .await
                    .map_err(|e| format!("Redis bulk read error: {e}"))?;
                buf.truncate(len as usize);
                Ok(RespValue::Bulk(Some(buf)))
            }
            b'*' | b'~' => {
                let count = body.parse::<isize>().unwrap_or(-1);
                if count < 0 {
                    return Ok(RespValue::Array(None));
                }
                let mut items = Vec::with_capacity(count as usize);
                for _ in 0..(count as usize) {
                    items.push(read_resp_value(stream).await?);
                }
                Ok(RespValue::Array(Some(items)))
            }
            b'%' => {
                let count = body.parse::<isize>().unwrap_or(0).max(0) as usize;
                let mut items = Vec::with_capacity(count * 2);
                for _ in 0..(count * 2) {
                    items.push(read_resp_value(stream).await?);
                }
                Ok(RespValue::Array(Some(items)))
            }
            _ => Ok(RespValue::Simple(trimmed.to_string())),
        }
    })
}

fn split_cli_tokens(input: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == '\\' {
                if let Some(next) = chars.next() {
                    cur.push(next);
                }
            } else if c == q {
                quote = None;
            } else {
                cur.push(c);
            }
        } else if c == '"' || c == '\'' {
            quote = Some(c);
        } else if c.is_whitespace() {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(c);
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn write_mqtt_str(buf: &mut Vec<u8>, s: &str) {
    let b = s.as_bytes();
    buf.extend_from_slice(&(b.len() as u16).to_be_bytes());
    buf.extend_from_slice(b);
}

fn wrap_mqtt_packet(header: u8, body: &[u8]) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(5 + body.len());
    pkt.push(header);
    let mut rem = body.len();
    loop {
        let mut encoded = (rem % 128) as u8;
        rem /= 128;
        if rem > 0 {
            encoded |= 0x80;
        }
        pkt.push(encoded);
        if rem == 0 {
            break;
        }
    }
    pkt.extend_from_slice(body);
    pkt
}

fn build_mqtt_connect(client_id: &str, username: &str, password: &str) -> Vec<u8> {
    let mut body = Vec::new();
    write_mqtt_str(&mut body, "MQTT");
    body.push(4); // Protocol level 4 = MQTT 3.1.1
    let mut flags = 0x02u8; // Clean session
    if !username.is_empty() {
        flags |= 0x80;
    }
    if !password.is_empty() {
        flags |= 0x40;
    }
    body.push(flags);
    body.extend_from_slice(&60u16.to_be_bytes()); // Keepalive 60s
    write_mqtt_str(&mut body, client_id);
    if !username.is_empty() {
        write_mqtt_str(&mut body, username);
    }
    if !password.is_empty() {
        write_mqtt_str(&mut body, password);
    }
    wrap_mqtt_packet(0x10, &body)
}

fn build_mqtt_subscribe(packet_id: u16, topic: &str, qos: u8) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(&packet_id.to_be_bytes());
    write_mqtt_str(&mut body, topic);
    body.push(qos);
    wrap_mqtt_packet(0x82, &body)
}

fn build_mqtt_unsubscribe(packet_id: u16, topic: &str) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(&packet_id.to_be_bytes());
    write_mqtt_str(&mut body, topic);
    wrap_mqtt_packet(0xA2, &body)
}

fn build_mqtt_publish(packet_id: u16, topic: &str, payload: &[u8], qos: u8, retain: bool) -> Vec<u8> {
    let mut body = Vec::new();
    write_mqtt_str(&mut body, topic);
    if qos > 0 {
        body.extend_from_slice(&packet_id.to_be_bytes());
    }
    body.extend_from_slice(payload);
    let mut hdr = 0x30u8 | ((qos & 0x03) << 1);
    if retain {
        hdr |= 0x01;
    }
    wrap_mqtt_packet(hdr, &body)
}

async fn read_mqtt_packet<S: AsyncReadWrite + ?Sized>(stream: &mut Box<S>) -> Result<(u8, Vec<u8>), String> {
    let mut hdr = [0u8; 1];
    stream.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
    let mut multiplier: usize = 1;
    let mut value: usize = 0;
    loop {
        let mut b = [0u8; 1];
        stream.read_exact(&mut b).await.map_err(|e| e.to_string())?;
        value += ((b[0] & 0x7F) as usize) * multiplier;
        if (b[0] & 0x80) == 0 {
            break;
        }
        multiplier *= 128;
        if multiplier > 128 * 128 * 128 {
            return Err("Malformed MQTT remaining length".into());
        }
    }
    if value > 8 * 1024 * 1024 {
        return Err("MQTT packet exceeds 8 MiB".into());
    }
    let mut body = vec![0u8; value];
    if value > 0 {
        stream.read_exact(&mut body).await.map_err(|e| e.to_string())?;
    }
    Ok((hdr[0], body))
}
