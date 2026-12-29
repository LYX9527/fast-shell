//! Messaging & Cache Services Host:
//! - Kafka (`fastshell-plugin-kafka(.exe)` with full security/SASL/PKCS#12/Schema Registry options, lossless binary & incremental cursor `receive`)
//! - Redis (pure-Rust async RESP2/3 client with pipelined `SCAN`, `KEEPTTL`, `UNLINK`, `rawBase64`, custom CA & `encryptOnly` TLS)
//! - MQTT v3.1 / v3.1.1 / v5.0 (pure-Rust async broker client over TCP / TLS / WebSocket `ws://` / `wss://` + full QoS 0/1/2 handshake)

mod kafka_cli;
mod mqtt_host;
mod redis_host;
mod redis_mutations_pubsub;
mod tls_ws_wire;

pub use kafka_cli::{
    decode_kafka_payload_bytes, decode_kafka_record_rows, run_kafka_op, KafkaConfigEntry,
    KafkaGroupDetail, KafkaGroupSummary, KafkaHealthSummary, KafkaPartitionInfo,
    KafkaReceiveResult, KafkaRecordItem, KafkaTopicSummary,
};
#[allow(unused_imports)]
pub use kafka_cli::{KafkaBrokerInfo, KafkaHeaderItem};
pub(crate) use kafka_cli::{
    build_kafka_bootstrap_list, format_kafka_error, normalize_kafka_security_protocol,
};
pub(crate) use tls_ws_wire::{
    parse_all_pem_cert_ders, wrap_tls_stream, AsyncReadWrite, NoVerifyTlsCert,
};

use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::ConnectionProfile;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::AtomicU64;
use std::sync::Arc;
use tls_ws_wire::{send_resp_bytes, send_resp_cmd};
use tokio::io::BufReader;
use tokio::net::TcpStream;
use tokio::sync::{mpsc, Mutex};

// ============================================================================
// 2. PURE-RUST REDIS HOST (RESP2 / RESP3 + PIPELINE SCAN + KEEPTTL + UNLINK)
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
    pub raw_base64: Option<String>,
    #[serde(default)]
    pub decompressed_text: Option<String>,
    #[serde(default)]
    pub compression_format: Option<String>,
    pub entries: Vec<(String, String)>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RedisSlowlogEntry {
    pub id: i64,
    pub timestamp: i64,
    pub timestamp_sec: i64,
    pub duration_micros: i64,
    pub command: String,
    pub args: Vec<String>,
    pub client_addr: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub client_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RedisPubSubEventPayload {
    pub sub_id: String,
    pub channel: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pattern: Option<String>,
    pub payload: String,
    pub timestamp_ms: u64,
}

struct RedisDialSpec {
    profile_id: String,
    primary_host: String,
    primary_port: u16,
    user: String,
    password: String,
    use_tls: bool,
    skip_verify: bool,
    ca_pem: String,
    ssh_tunnel_profile_id: String,
    is_cluster: bool,
    term_mgr: Arc<TerminalManager>,
}

struct RedisSession {
    spec: RedisDialSpec,
    stream: Mutex<BufReader<Box<dyn AsyncReadWrite>>>,
    _tunnel: Option<EphemeralTunnel>,
    peers: Mutex<HashMap<String, BufReader<Box<dyn AsyncReadWrite>>>>,
    peer_tunnels: Mutex<Vec<EphemeralTunnel>>,
    slot_map: Mutex<Vec<Option<String>>>,
}

fn redis_crc16_slot(key: &[u8]) -> usize {
    let slice = if let Some(l) = key.iter().position(|&b| b == b'{') {
        if let Some(r_rel) = key[l + 1..].iter().position(|&b| b == b'}') {
            if r_rel > 0 {
                &key[l + 1..l + 1 + r_rel]
            } else {
                key
            }
        } else {
            key
        }
    } else {
        key
    };
    let mut crc: u16 = 0;
    for &b in slice {
        crc ^= u16::from(b) << 8;
        for _ in 0..8 {
            if (crc & 0x8000) != 0 {
                crc = (crc << 1) ^ 0x1021;
            } else {
                crc <<= 1;
            }
        }
    }
    (crc & 0x3FFF) as usize
}

fn extract_redis_cmd_slot(args: &[&[u8]]) -> Option<usize> {
    let cmd = args.first()?;
    if cmd.eq_ignore_ascii_case(b"MEMORY") {
        if args.get(1).is_some_and(|s| s.eq_ignore_ascii_case(b"USAGE")) {
            return args.get(2).map(|k| redis_crc16_slot(k));
        }
        return None;
    }
    const SINGLE_KEY_CMDS: &[&[u8]] = &[
        b"GET", b"SET", b"TYPE", b"TTL", b"PTTL", b"EXPIRE", b"PEXPIRE", b"PERSIST", b"DEL",
        b"UNLINK", b"DUMP", b"EXISTS", b"STRLEN", b"INCR", b"DECR", b"HGET", b"HSET", b"HDEL",
        b"HGETALL", b"HLEN", b"HSCAN", b"LPUSH", b"RPUSH", b"LPOP", b"RPOP", b"LLEN", b"LRANGE",
        b"LSET", b"SADD", b"SREM", b"SCARD", b"SMEMBERS", b"SSCAN", b"ZADD", b"ZREM", b"ZCARD",
        b"ZRANGE", b"XADD", b"XLEN", b"XRANGE", b"XDEL", b"JSON.GET", b"JSON.SET", b"JSON.DEL",
        b"JSON.TYPE",
    ];
    if SINGLE_KEY_CMDS.iter().any(|c| cmd.eq_ignore_ascii_case(c)) {
        return args.get(1).map(|k| redis_crc16_slot(k));
    }
    None
}

impl RedisSession {
    async fn dial_peer_node(
        &self,
        host: &str,
        port: u16,
    ) -> Result<(BufReader<Box<dyn AsyncReadWrite>>, Option<EphemeralTunnel>), String> {
        let eff_host = if host.trim().is_empty() {
            self.spec.primary_host.as_str()
        } else {
            host.trim().trim_matches(['[', ']'])
        };
        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !self.spec.ssh_tunnel_profile_id.trim().is_empty() {
            let t = self
                .spec
                .term_mgr
                .open_ephemeral_tunnel(&self.spec.ssh_tunnel_profile_id, eff_host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (eff_host.to_string(), port)
        };

        let tcp = tokio::time::timeout(
            std::time::Duration::from_secs(8),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| format!("Redis shard {eff_host}:{port} connection timed out"))?
        .map_err(|e| format!("Redis shard {eff_host}:{port} connection failed: {e}"))?;
        let _ = tcp.set_nodelay(true);

        let stream: Box<dyn AsyncReadWrite> = if self.spec.use_tls {
            let tls = wrap_tls_stream(tcp, eff_host, &self.spec.ca_pem, self.spec.skip_verify).await?;
            Box::new(tls)
        } else {
            Box::new(tcp)
        };
        let mut reader = BufReader::new(stream);
        if !self.spec.password.is_empty() {
            let auth_args = if !self.spec.user.is_empty() && self.spec.user != "default" {
                vec!["AUTH", self.spec.user.as_str(), self.spec.password.as_str()]
            } else {
                vec!["AUTH", self.spec.password.as_str()]
            };
            if let RespValue::Error(e) = send_resp_cmd(&mut reader, &auth_args).await? {
                return Err(format!("Redis shard AUTH failed: {e}"));
            }
        }
        Ok((reader, tunnel))
    }

    async fn ensure_peer_connected(&self, addr_key: &str) -> Result<(), String> {
        if self.peers.lock().await.contains_key(addr_key) {
            return Ok(());
        }
        let (h, p) = parse_host_port_pair(addr_key, &self.spec.primary_host, 6379);
        let (reader, tun) = self.dial_peer_node(&h, p).await?;
        if let Some(t) = tun {
            self.peer_tunnels.lock().await.push(t);
        }
        self.peers.lock().await.insert(addr_key.to_string(), reader);
        Ok(())
    }

    /// Executes a RESP command, using cached CRC16 `[0..16384]` slot routing for 1-RTT cluster commands
    /// and transparently following `-MOVED` / `-ASK` redirects up to 5 hops.
    async fn exec_bytes(&self, args: &[&[u8]]) -> Result<RespValue, String> {
        let primary_addr = format!("{}:{}", self.spec.primary_host, self.spec.primary_port);
        let mut first_reply = None;

        if self.spec.is_cluster {
            if let Some(slot) = extract_redis_cmd_slot(args) {
                let cached_addr = self
                    .slot_map
                    .lock()
                    .await
                    .get(slot)
                    .and_then(|o| o.clone());
                if let Some(ref addr) = cached_addr {
                    if addr != &primary_addr && self.ensure_peer_connected(addr).await.is_ok() {
                        let mut peers = self.peers.lock().await;
                        if let Some(peer_stream) = peers.get_mut(addr) {
                            if let Ok(r) = send_resp_bytes(peer_stream, args).await {
                                first_reply = Some(r);
                            } else {
                                peers.remove(addr);
                            }
                        }
                    }
                }
            }
        }

        let first_reply = match first_reply {
            Some(r) => r,
            None => {
                let mut primary = self.stream.lock().await;
                send_resp_bytes(&mut *primary, args).await?
            }
        };
        if !self.spec.is_cluster {
            return Ok(first_reply);
        }
        let mut cur_reply = first_reply;
        for _ in 0..5 {
            let Some((is_ask, slot_opt, target_addr)) =
                parse_cluster_redirect_with_slot(&cur_reply, &self.spec.primary_host)
            else {
                return Ok(cur_reply);
            };
            if !is_ask {
                if let Some(sl) = slot_opt.filter(|&s| s < 16384) {
                    let mut sm = self.slot_map.lock().await;
                    if sm.len() < 16384 {
                        sm.resize(16384, None);
                    }
                    sm[sl] = Some(target_addr.clone());
                }
            }
            self.ensure_peer_connected(&target_addr).await?;
            let next_res = {
                let mut peers = self.peers.lock().await;
                let Some(peer_stream) = peers.get_mut(&target_addr) else {
                    return Err("Redis cluster shard stream missing".into());
                };
                if is_ask {
                    let _ = send_resp_cmd(peer_stream, &["ASKING"]).await?;
                }
                send_resp_bytes(peer_stream, args).await
            };
            match next_res {
                Ok(val) => cur_reply = val,
                Err(e) => {
                    self.peers.lock().await.remove(&target_addr);
                    return Err(e);
                }
            }
        }
        Ok(cur_reply)
    }

    async fn exec_cmd(&self, args: &[&str]) -> Result<RespValue, String> {
        let slices: Vec<&[u8]> = args.iter().map(|s| s.as_bytes()).collect();
        self.exec_bytes(&slices).await
    }

    async fn populate_slot_cache(&self) {
        if !self.spec.is_cluster {
            return;
        }
        let _ = self.discover_cluster_master_shards().await;
    }

    async fn discover_cluster_master_shards(&self) -> Vec<String> {
        let primary_addr = format!("{}:{}", self.spec.primary_host, self.spec.primary_port);
        if !self.spec.is_cluster {
            return vec![primary_addr];
        }
        let reply = {
            let mut guard = self.stream.lock().await;
            send_resp_cmd(&mut *guard, &["CLUSTER", "SLOTS"]).await.ok()
        };
        let mut addrs: Vec<String> = Vec::new();
        let mut new_slots: Vec<Option<String>> = vec![None; 16384];
        let mut saw_slots = false;
        if let Some(RespValue::Array(Some(ranges))) = reply {
            for range in ranges {
                if let RespValue::Array(Some(items)) = range {
                    let start_slot = items.first().and_then(RespValue::as_str).and_then(|s| s.parse::<usize>().ok());
                    let end_slot = items.get(1).and_then(RespValue::as_str).and_then(|s| s.parse::<usize>().ok());
                    if let Some(RespValue::Array(Some(master))) = items.get(2) {
                        if master.len() >= 2 {
                            let h = master[0]
                                .as_str()
                                .filter(|s| !s.trim().is_empty())
                                .unwrap_or_else(|| self.spec.primary_host.clone());
                            let p = master[1]
                                .as_str()
                                .and_then(|s| s.parse::<u16>().ok())
                                .unwrap_or(self.spec.primary_port);
                            let key = format!("{}:{p}", h.trim_matches(['[', ']']));
                            if let (Some(st), Some(en)) = (start_slot, end_slot) {
                                for slot_entry in new_slots.iter_mut().take(en.min(16383) + 1).skip(st.min(16383)) {
                                    *slot_entry = Some(key.clone());
                                }
                                saw_slots = true;
                            }
                            if !addrs.contains(&key) {
                                addrs.push(key);
                            }
                        }
                    }
                }
            }
        }
        if saw_slots {
            *self.slot_map.lock().await = new_slots;
        }
        addrs.sort();
        if addrs.is_empty() {
            vec![primary_addr]
        } else {
            addrs
        }
    }
}

fn parse_host_port_pair(raw: &str, fallback_host: &str, fallback_port: u16) -> (String, u16) {
    let trimmed = raw.trim();
    if let Some((h, p_str)) = trimmed.rsplit_once(':') {
        if let Ok(port) = p_str.trim().parse::<u16>() {
            let host_clean = h.trim().trim_matches(['[', ']']);
            let host = if host_clean.is_empty() {
                fallback_host.to_string()
            } else {
                host_clean.to_string()
            };
            return (host, port);
        }
    }
    (
        if trimmed.is_empty() {
            fallback_host.to_string()
        } else {
            trimmed.to_string()
        },
        fallback_port,
    )
}

fn parse_cluster_redirect_with_slot(
    reply: &RespValue,
    fallback_host: &str,
) -> Option<(bool, Option<usize>, String)> {
    let RespValue::Error(msg) = reply else {
        return None;
    };
    let mut parts = msg.split_whitespace();
    let kind = parts.next()?;
    let is_ask = match kind {
        "MOVED" => false,
        "ASK" => true,
        _ => return None,
    };
    let slot = parts.next()?.parse::<usize>().ok();
    let raw_addr = parts.next()?;
    let (h, p) = parse_host_port_pair(raw_addr, fallback_host, 6379);
    Some((is_ask, slot, format!("{h}:{p}")))
}

fn try_decompress_redis_preview(raw_bytes: &[u8]) -> (Option<String>, Option<String>) {
    use std::io::Read as _;
    const MAX_PREVIEW_BYTES: u64 = 512 * 1024;
    if raw_bytes.len() < 2 {
        return (None, None);
    }
    if raw_bytes[0] == 0x1f && raw_bytes[1] == 0x8b {
        let dec = flate2::read::GzDecoder::new(raw_bytes);
        let mut out = Vec::new();
        if dec.take(MAX_PREVIEW_BYTES).read_to_end(&mut out).is_ok() && !out.is_empty() {
            return (
                Some(String::from_utf8_lossy(&out).into_owned()),
                Some("gzip".to_string()),
            );
        }
    } else if raw_bytes[0] == 0x78
        && matches!(raw_bytes[1], 0x01 | 0x5e | 0x9c | 0xda)
        && (((0x7800u16 | (raw_bytes[1] as u16)) % 31) == 0)
    {
        let dec = flate2::read::ZlibDecoder::new(raw_bytes);
        let mut out = Vec::new();
        if dec.take(MAX_PREVIEW_BYTES).read_to_end(&mut out).is_ok() && !out.is_empty() {
            return (
                Some(String::from_utf8_lossy(&out).into_owned()),
                Some("zlib".to_string()),
            );
        }
    }
    (None, None)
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

    pub fn into_bytes(self) -> Option<Vec<u8>> {
        match self {
            Self::Bulk(Some(b)) => Some(b),
            Self::Simple(s) => Some(s.into_bytes()),
            Self::Int(i) => Some(i.to_string().into_bytes()),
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
// 3. PURE-RUST MQTT v3.1 / v3.1.1 / v5.0 + WebSocket (ws:// / wss://) HOST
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
    #[serde(default)]
    pub user_properties: Vec<(String, String)>,
}

enum MqttCmd {
    Subscribe(String, u8),
    Unsubscribe(String),
    Publish {
        topic: String,
        payload: Vec<u8>,
        qos: u8,
        retain: bool,
        user_properties: Vec<(String, String)>,
    },
    Disconnect,
}

struct MqttSession {
    tx: mpsc::Sender<MqttCmd>,
    _tunnel: Option<EphemeralTunnel>,
}

pub struct ServicesHost {
    redis_sessions: Mutex<HashMap<u64, Arc<RedisSession>>>,
    redis_pubsubs: Mutex<HashMap<String, tokio::task::AbortHandle>>,
    mqtt_sessions: Arc<Mutex<HashMap<u64, MqttSession>>>,
    kafka_daemon: crate::kafka_daemon::KafkaDaemonManager,
    next_id: AtomicU64,
}

impl ServicesHost {
    pub fn new() -> Self {
        Self {
            redis_sessions: Mutex::new(HashMap::new()),
            redis_pubsubs: Mutex::new(HashMap::new()),
            mqtt_sessions: Arc::new(Mutex::new(HashMap::new())),
            kafka_daemon: crate::kafka_daemon::KafkaDaemonManager::new(),
            next_id: AtomicU64::new(1),
        }
    }

    pub fn kafka_daemon(&self) -> &crate::kafka_daemon::KafkaDaemonManager {
        &self.kafka_daemon
    }

    async fn get_redis(&self, session_id: u64) -> Result<Arc<RedisSession>, String> {
        self.redis_sessions
            .lock()
            .await
            .get(&session_id)
            .cloned()
            .ok_or_else(|| "Redis session is not connected".to_string())
    }

    pub async fn find_redis_session_by_profile(&self, profile_id: &str) -> Option<u64> {
        let guard = self.redis_sessions.lock().await;
        for (&sid, sess) in guard.iter() {
            if sess.spec.profile_id == profile_id {
                return Some(sid);
            }
        }
        None
    }

    pub async fn redis_prefix_stats_and_batch(
        &self,
        session_id: u64,
        prefix: String,
        action: String,
        ttl_seconds: Option<i64>,
        sample_limit: Option<usize>,
        output_path: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let sess = self.get_redis(session_id).await?;
        let pfx = prefix.trim();
        let pat = if pfx.is_empty() || pfx == "*" {
            "*".to_string()
        } else if pfx.contains('*') {
            pfx.to_string()
        } else {
            format!("{pfx}*")
        };
        let cap = sample_limit.unwrap_or(500).clamp(1, 5000);
        let mut keys: Vec<RedisKeySummary> = Vec::new();
        let mut cur = "0".to_string();
        loop {
            let page = self.redis_scan(session_id, cur, pat.clone(), 250).await?;
            keys.extend(page.keys);
            if page.next_cursor == "0" || keys.len() >= cap {
                keys.truncate(cap);
                break;
            }
            cur = page.next_cursor;
        }

        let act = action.trim().to_ascii_lowercase();
        match act.as_str() {
            "" | "stats" | "analyze" => {
                let mut total_sampled_bytes = 0u64;
                let mut by_group: BTreeMap<String, (usize, u64, i64, usize)> = BTreeMap::new();
                let mut samples = Vec::new();
                for item in keys.iter().take(250) {
                    let mem = match sess.exec_cmd(&["MEMORY", "USAGE", &item.key]).await {
                        Ok(RespValue::Int(b)) if b > 0 => b as u64,
                        _ => item.key.len() as u64,
                    };
                    total_sampled_bytes += mem;
                    let grp = item
                        .key
                        .split_once(':')
                        .or_else(|| item.key.split_once('/'))
                        .map(|(g, _)| format!("{g}:*"))
                        .unwrap_or_else(|| "(root)".into());
                    let entry = by_group.entry(grp).or_insert((0, 0, 0, 0));
                    entry.0 += 1;
                    entry.1 += mem;
                    if item.ttl >= 0 {
                        entry.2 += item.ttl;
                        entry.3 += 1;
                    }
                    if samples.len() < 50 {
                        samples.push(serde_json::json!({
                            "key": item.key,
                            "keyType": item.key_type,
                            "ttl": item.ttl,
                            "memoryBytes": mem,
                        }));
                    }
                }
                let prefixes: Vec<serde_json::Value> = by_group
                    .into_iter()
                    .map(|(p, (cnt, bytes, ttl_sum, ttl_cnt))| {
                        serde_json::json!({
                            "prefix": p,
                            "keyCount": cnt,
                            "sampledBytes": bytes,
                            "avgTtl": if ttl_cnt > 0 { Some(ttl_sum / (ttl_cnt as i64)) } else { None },
                        })
                    })
                    .collect();
                Ok(serde_json::json!({
                    "pattern": pat,
                    "matchedCount": keys.len(),
                    "sampledCount": keys.len().min(250),
                    "sampledBytes": total_sampled_bytes,
                    "prefixes": prefixes,
                    "sampleKeys": samples,
                }))
            }
            "batchttl" | "ttl" | "expire" => {
                let ttl = ttl_seconds.unwrap_or(-1);
                let mut updated = 0usize;
                for item in &keys {
                    let res = if ttl > 0 {
                        let ts = ttl.to_string();
                        sess.exec_cmd(&["EXPIRE", &item.key, &ts]).await
                    } else {
                        sess.exec_cmd(&["PERSIST", &item.key]).await
                    };
                    if matches!(res, Ok(RespValue::Int(1))) {
                        updated += 1;
                    }
                }
                Ok(serde_json::json!({ "ok": true, "affected": updated, "matchedCount": keys.len() }))
            }
            "batchunlink" | "unlink" | "delete" | "del" => {
                let mut deleted = 0usize;
                for item in &keys {
                    let r = sess.exec_cmd(&["UNLINK", &item.key]).await;
                    let ok = match r {
                        Ok(RespValue::Int(n)) => n > 0,
                        Ok(RespValue::Error(_)) => matches!(sess.exec_cmd(&["DEL", &item.key]).await, Ok(RespValue::Int(n)) if n > 0),
                        _ => false,
                    };
                    if ok {
                        deleted += 1;
                    }
                }
                Ok(serde_json::json!({ "ok": true, "deleted": deleted, "matchedCount": keys.len() }))
            }
            "export" | "exportjson" => {
                let mut exported = Vec::with_capacity(keys.len());
                for item in &keys {
                    if let Ok(detail) = self.redis_get_key(session_id, item.key.clone(), None).await {
                        exported.push(detail);
                    }
                }
                let json_str = serde_json::to_string_pretty(&exported).map_err(|e| e.to_string())?;
                if let Some(ref out_p) = output_path.as_ref().map(|s| s.trim()).filter(|s| !s.is_empty()) {
                    std::fs::write(out_p, json_str.as_bytes()).map_err(|e| e.to_string())?;
                    Ok(serde_json::json!({ "ok": true, "exportedCount": exported.len(), "outputPath": out_p }))
                } else {
                    Ok(serde_json::json!({ "ok": true, "exportedCount": exported.len(), "json": json_str }))
                }
            }
            _ => Err(format!("Unsupported Redis prefix batch action '{action}'")),
        }
    }

    pub async fn redis_e2e_assert_key(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        key: &str,
    ) -> Result<serde_json::Value, String> {
        let (sid, owns_session) = match self.find_redis_session_by_profile(&profile.id).await {
            Some(existing) => (existing, false),
            None => (self.redis_connect(profile, term_mgr).await?, true),
        };
        let res = async {
            let sess = self.get_redis(sid).await?;
            let ktype = sess
                .exec_cmd(&["TYPE", key])
                .await?
                .as_str()
                .unwrap_or_else(|| "none".into());
            if ktype == "none" {
                return Ok(serde_json::json!({
                    "exists": false,
                    "value": serde_json::Value::Null,
                }));
            }
            let val_opt = if ktype == "string" {
                sess.exec_cmd(&["GET", key]).await?.as_str()
            } else {
                let detail = self.redis_get_key(sid, key.to_string(), None).await?;
                if let Some(sv) = detail.string_value {
                    Some(sv)
                } else {
                    Some(
                        serde_json::to_string(&detail.entries)
                            .unwrap_or_else(|_| format!("<{ktype}>")),
                    )
                }
            };
            Ok(serde_json::json!({
                "exists": true,
                "value": val_opt,
            }))
        }
        .await;
        if owns_session {
            let _ = self.redis_disconnect(sid).await;
        }
        res
    }
}
