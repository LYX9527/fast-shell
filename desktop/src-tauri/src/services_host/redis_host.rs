//! Pure-Rust Async Redis Session Lifecycle, Pipelined `SCAN`, Key CRUD, Slowlog & Pub/Sub.

use super::{
    parse_host_port_pair, try_decompress_redis_preview, wrap_tls_stream, AsyncReadWrite,
    RedisDialSpec, RedisKeyDetail, RedisPubSubEventPayload, RedisScanPage, RedisSession,
    RedisSlowlogEntry, RespValue, ServicesHost,
};
use crate::k8s_host::K8sHost;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use base64::Engine as _;
use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tauri::{AppHandle, Emitter};
use tls_ws_wire::{
    encode_resp_bytes_into, read_resp_value, scan_and_pipeline_on_stream, send_resp_cmd,
    split_cli_tokens,
};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio::sync::Mutex;

use super::tls_ws_wire;

impl ServicesHost {
    async fn resolve_redis_endpoint_and_stream(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<
        (
            RedisDialSpec,
            BufReader<Box<dyn AsyncReadWrite>>,
            Option<EphemeralTunnel>,
        ),
        String,
    > {
        let redis_mode = profile
            .options
            .get("redisMode")
            .map(|s| s.trim().to_ascii_lowercase())
            .unwrap_or_else(|| "standalone".to_string());
        let is_cluster = redis_mode == "cluster";
        let is_sentinel = redis_mode == "sentinel";

        let raw_host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();

        let use_tls = matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly")
            || profile
                .options
                .get("transport")
                .map(|s| s.trim().eq_ignore_ascii_case("tls"))
                .unwrap_or(false);
        let skip_verify = profile.tls_mode == "encryptOnly";

        // Discover live Master address via Sentinel if redisMode == "sentinel"
        let (target_host, target_port) = if is_sentinel {
            let master_name = profile
                .options
                .get("sentinelMasterName")
                .or_else(|| profile.options.get("masterName"))
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or("mymaster");
            let sentinel_pw = profile
                .options
                .get("sentinelPassword")
                .cloned()
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    SecretVault::get(&format!("profile:{}:sentinelPassword", profile.id))
                        .ok()
                        .flatten()
                })
                .unwrap_or_default();
            let def_sentinel_port = if profile.port == 0 { 26379 } else { profile.port };
            let mut discovered: Option<(String, u16)> = None;
            let mut last_err = String::new();

            for seed in raw_host.split([',', ';']) {
                let s = seed.trim();
                if s.is_empty() {
                    continue;
                }
                let (sh, sp) = parse_host_port_pair(s, "127.0.0.1", def_sentinel_port);
                let mut s_tun: Option<EphemeralTunnel> = None;
                let (dh, dp) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
                    match term_mgr
                        .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &sh, sp)
                        .await
                    {
                        Ok(t) => {
                            let lp = t.local_port;
                            s_tun = Some(t);
                            ("127.0.0.1".to_string(), lp)
                        }
                        Err(e) => {
                            last_err = e;
                            continue;
                        }
                    }
                } else {
                    (sh.clone(), sp)
                };

                let Ok(Ok(tcp)) = tokio::time::timeout(
                    std::time::Duration::from_secs(6),
                    TcpStream::connect((dh.as_str(), dp)),
                )
                .await
                else {
                    last_err = format!("Sentinel {sh}:{sp} unreachable");
                    continue;
                };
                let sentinel_tls = profile
                    .options
                    .get("sentinelTls")
                    .map(|v| v == "true" || v == "1")
                    .unwrap_or(false);
                let s_stream: Box<dyn AsyncReadWrite> = if sentinel_tls {
                    match wrap_tls_stream(tcp, &sh, &profile.ca_pem, skip_verify).await {
                        Ok(ts) => Box::new(ts),
                        Err(e) => {
                            last_err = e;
                            continue;
                        }
                    }
                } else {
                    Box::new(tcp)
                };
                let mut s_reader = BufReader::new(s_stream);
                if !sentinel_pw.is_empty() {
                    let _ = send_resp_cmd(&mut s_reader, &["AUTH", &sentinel_pw]).await;
                }
                match send_resp_cmd(
                    &mut s_reader,
                    &["SENTINEL", "get-master-addr-by-name", master_name],
                )
                .await
                {
                    Ok(RespValue::Array(Some(addr_pair))) if addr_pair.len() >= 2 => {
                        if let (Some(mh), Some(mp_str)) =
                            (addr_pair[0].as_str(), addr_pair[1].as_str())
                        {
                            if let Ok(mp) = mp_str.parse::<u16>() {
                                discovered = Some((mh, mp));
                                drop(s_tun);
                                break;
                            }
                        }
                    }
                    Ok(RespValue::Bulk(None) | RespValue::Array(None)) => {
                        last_err =
                            format!("Sentinel master '{master_name}' not found on {sh}:{sp}");
                    }
                    Ok(RespValue::Error(e)) => {
                        last_err = format!("Sentinel error: {e}");
                    }
                    Err(e) => {
                        last_err = e;
                    }
                    _ => {}
                }
                drop(s_tun);
            }
            discovered.ok_or_else(|| {
                if last_err.is_empty() {
                    format!("Unable to discover Redis master '{master_name}' from Sentinel")
                } else {
                    last_err
                }
            })?
        } else {
            let first_seed = raw_host
                .split([',', ';'])
                .map(str::trim)
                .find(|s| !s.is_empty())
                .unwrap_or("127.0.0.1");
            let def_port = if profile.port == 0 { 6379 } else { profile.port };
            parse_host_port_pair(first_seed, "127.0.0.1", def_port)
        };

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &target_host, target_port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (target_host.clone(), target_port)
        };

        let tcp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| "Redis connection timed out".to_string())?
        .map_err(|e| format!("Redis connection failed: {e}"))?;
        let _ = tcp.set_nodelay(true);

        let stream: Box<dyn AsyncReadWrite> = if use_tls {
            let tls_stream =
                wrap_tls_stream(tcp, &target_host, &profile.ca_pem, skip_verify).await?;
            Box::new(tls_stream)
        } else {
            Box::new(tcp)
        };

        let mut reader = BufReader::new(stream);
        if !password.is_empty() {
            let auth_args = if !profile.user.trim().is_empty() && profile.user.trim() != "default"
            {
                vec!["AUTH", profile.user.trim(), password.as_str()]
            } else {
                vec!["AUTH", password.as_str()]
            };
            if let RespValue::Error(e) = send_resp_cmd(&mut reader, &auth_args).await? {
                return Err(format!("Redis AUTH failed: {e}"));
            }
        }
        if !is_cluster {
            let db_idx = profile
                .database
                .trim()
                .parse::<u32>()
                .ok()
                .filter(|&d| d > 0);
            if let Some(db) = db_idx {
                let db_str = db.to_string();
                if let RespValue::Error(e) =
                    send_resp_cmd(&mut reader, &["SELECT", &db_str]).await?
                {
                    return Err(format!("Redis SELECT {db} failed: {e}"));
                }
            }
        }
        if let RespValue::Error(e) = send_resp_cmd(&mut reader, &["PING"]).await? {
            return Err(format!("Redis PING failed: {e}"));
        }

        // Auto-detect Redis Cluster mode via `INFO cluster` (matching macOS!)
        let mut effective_cluster = is_cluster;
        if !effective_cluster && !is_sentinel {
            if let Ok(info_reply) = send_resp_cmd(&mut reader, &["INFO", "cluster"]).await {
                if let Some(info_txt) = info_reply.as_str() {
                    if info_txt.lines().any(|l| l.trim() == "cluster_enabled:1") {
                        effective_cluster = true;
                    }
                }
            }
        }

        let spec = RedisDialSpec {
            profile_id: profile.id.clone(),
            primary_host: target_host,
            primary_port: target_port,
            user: profile.user.trim().to_string(),
            password,
            use_tls,
            skip_verify,
            ca_pem: profile.ca_pem.clone(),
            ssh_tunnel_profile_id: profile.ssh_tunnel_profile_id.trim().to_string(),
            is_cluster: effective_cluster,
            term_mgr: Arc::clone(term_mgr),
        };
        Ok((spec, reader, tunnel))
    }

    pub async fn redis_connect(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<u64, String> {
        self.redis_connect_with_k8s(profile, term_mgr, None, None).await
    }

    pub async fn redis_connect_with_k8s(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<u64, String> {
        let mut effective_profile = profile.clone();
        if let (Some(kh), Some(st)) = (k8s, store) {
            if let Some((kh_host, kh_port)) = kh
                .resolve_k8s_tunnel_for_profile(st, term_mgr, profile, 6379)
                .await?
            {
                effective_profile.host = kh_host;
                effective_profile.port = kh_port;
                effective_profile.ssh_tunnel_profile_id.clear();
            }
        }
        let (spec, reader, tunnel) = self
            .resolve_redis_endpoint_and_stream(&effective_profile, term_mgr)
            .await?;
        let sid = self.next_id.fetch_add(1, Ordering::Relaxed);
        let session = Arc::new(RedisSession {
            spec,
            stream: Mutex::new(reader),
            _tunnel: tunnel,
            peers: Mutex::new(HashMap::new()),
            peer_tunnels: Mutex::new(Vec::new()),
            slot_map: Mutex::new(vec![None; 16384]),
        });
        session.populate_slot_cache().await;
        self.redis_sessions.lock().await.insert(sid, session);
        Ok(sid)
    }

    pub async fn redis_disconnect(&self, session_id: u64) -> Result<(), String> {
        self.redis_sessions.lock().await.remove(&session_id);
        Ok(())
    }


    pub async fn redis_scan(
        &self,
        session_id: u64,
        cursor: String,
        pattern: String,
        count: u32,
    ) -> Result<RedisScanPage, String> {
        let sess = self.get_redis(session_id).await?;
        let pat = if pattern.trim().is_empty() {
            "*"
        } else {
            pattern.trim()
        };
        let cnt = count.clamp(10, 500).to_string();

        if sess.spec.is_cluster {
            let shards = sess.discover_cluster_master_shards().await;
            let raw_cur = cursor.trim();
            let (mut shard_idx, mut inner_cur) =
                if raw_cur.is_empty() || raw_cur == "0" {
                    (0usize, "0".to_string())
                } else if let Some((s_str, c_str)) = raw_cur.split_once(':') {
                    (
                        s_str.parse::<usize>().unwrap_or(0),
                        if c_str.is_empty() { "0".into() } else { c_str.to_string() },
                    )
                } else {
                    (0usize, raw_cur.to_string())
                };

            let mut collected_keys = Vec::new();
            while shard_idx < shards.len() {
                let shard_addr = &shards[shard_idx];
                let primary_addr =
                    format!("{}:{}", sess.spec.primary_host, sess.spec.primary_port);
                let (shard_next, page_keys) = if shard_addr == &primary_addr {
                    let mut guard = sess.stream.lock().await;
                    scan_and_pipeline_on_stream(&mut *guard, &inner_cur, pat, &cnt).await?
                } else {
                    sess.ensure_peer_connected(shard_addr).await?;
                    let mut peers = sess.peers.lock().await;
                    let peer = peers
                        .get_mut(shard_addr)
                        .ok_or_else(|| "Cluster shard stream disconnected".to_string())?;
                    scan_and_pipeline_on_stream(peer, &inner_cur, pat, &cnt).await?
                };
                collected_keys.extend(page_keys);

                if shard_next != "0" {
                    return Ok(RedisScanPage {
                        next_cursor: format!("{shard_idx}:{shard_next}"),
                        keys: collected_keys,
                    });
                }
                shard_idx += 1;
                inner_cur = "0".to_string();
                if !collected_keys.is_empty() && shard_idx < shards.len() {
                    return Ok(RedisScanPage {
                        next_cursor: format!("{shard_idx}:0"),
                        keys: collected_keys,
                    });
                }
            }
            return Ok(RedisScanPage {
                next_cursor: "0".to_string(),
                keys: collected_keys,
            });
        }

        let cur = if cursor.trim().is_empty() {
            "0"
        } else {
            cursor.trim()
        };
        let mut guard = sess.stream.lock().await;
        let (next_cursor, keys) = scan_and_pipeline_on_stream(&mut *guard, cur, pat, &cnt).await?;
        Ok(RedisScanPage { next_cursor, keys })
    }

    pub async fn redis_get_key(
        &self,
        session_id: u64,
        key: String,
        cursor: Option<String>,
    ) -> Result<RedisKeyDetail, String> {
        let sess = self.get_redis(session_id).await?;
        let key_type = sess
            .exec_cmd(&["TYPE", &key])
            .await?
            .as_str()
            .unwrap_or_else(|| "none".into());
        let pttl = match sess.exec_cmd(&["PTTL", &key]).await? {
            RespValue::Int(t) => t,
            _ => -1,
        };
        let ttl = if pttl >= 0 { (pttl + 500) / 1000 } else { pttl };
        let cur = cursor
            .filter(|c| !c.trim().is_empty())
            .unwrap_or_else(|| "0".into());

        let mut string_value = None;
        let mut raw_base64 = None;
        let mut decompressed_text = None;
        let mut compression_format = None;
        let mut entries = Vec::new();
        let mut next_cursor: Option<String> = None;

        match key_type.as_str() {
            "string" => {
                if let Some(raw_bytes) = sess.exec_cmd(&["GET", &key]).await?.into_bytes() {
                    let (decomp, fmt) = try_decompress_redis_preview(&raw_bytes);
                    decompressed_text = decomp;
                    compression_format = fmt;
                    raw_base64 =
                        Some(base64::engine::general_purpose::STANDARD.encode(&raw_bytes));
                    string_value = Some(String::from_utf8_lossy(&raw_bytes).into_owned());
                }
            }
            "hash" => {
                if let RespValue::Array(Some(top)) =
                    sess.exec_cmd(&["HSCAN", &key, &cur, "COUNT", "200"]).await?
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
                    sess.exec_cmd(&["LRANGE", &key, &s_str, &e_str]).await?
                {
                    if items.len() == 200 {
                        next_cursor = Some((start + 200).to_string());
                    }
                    for (idx, item) in items.into_iter().enumerate() {
                        entries.push((
                            (start + idx).to_string(),
                            item.as_str().unwrap_or_default(),
                        ));
                    }
                }
            }
            "set" => {
                if let RespValue::Array(Some(top)) =
                    sess.exec_cmd(&["SSCAN", &key, &cur, "COUNT", "200"]).await?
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
                if let RespValue::Array(Some(items)) = sess
                    .exec_cmd(&["ZRANGE", &key, &s_str, &e_str, "WITHSCORES"])
                    .await?
                {
                    if items.len() >= 400 {
                        next_cursor = Some((start + 200).to_string());
                    }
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
            "stream" => {
                let start_id = if cur == "0" { "-" } else { cur.as_str() };
                if let RespValue::Array(Some(items)) = sess
                    .exec_cmd(&["XRANGE", &key, start_id, "+", "COUNT", "200"])
                    .await?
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
                                entries.push((eid, serde_json::Value::Object(kv_map).to_string()));
                            }
                        }
                    }
                    if count == 200 && !last_id.is_empty() {
                        next_cursor = Some(format!("({last_id}"));
                    }
                }
            }
            t if t.eq_ignore_ascii_case("ReJSON-RL") || t.eq_ignore_ascii_case("json") => {
                let reply = match sess.exec_cmd(&["JSON.GET", &key, "$"]).await? {
                    RespValue::Error(_) | RespValue::Bulk(None) => {
                        sess.exec_cmd(&["JSON.GET", &key]).await?
                    }
                    ok_reply => ok_reply,
                };
                if let Some(raw_bytes) = reply.into_bytes() {
                    let raw_txt = String::from_utf8_lossy(&raw_bytes).into_owned();
                    let normalized = match serde_json::from_str::<serde_json::Value>(&raw_txt) {
                        Ok(serde_json::Value::Array(mut arr)) if arr.len() == 1 => {
                            serde_json::to_string_pretty(&arr.remove(0)).unwrap_or(raw_txt)
                        }
                        Ok(v) => serde_json::to_string_pretty(&v).unwrap_or(raw_txt),
                        Err(_) => raw_txt,
                    };
                    raw_base64 = Some(base64::engine::general_purpose::STANDARD.encode(
                        normalized.as_bytes(),
                    ));
                    string_value = Some(normalized);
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
            raw_base64,
            decompressed_text,
            compression_format,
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
        let res = match action.as_str() {
            "hdel" => sess.exec_cmd(&["HDEL", &key, &target]).await?,
            "srem" => sess.exec_cmd(&["SREM", &key, &target]).await?,
            "zrem" => sess.exec_cmd(&["ZREM", &key, &target]).await?,
            "lset" => sess.exec_cmd(&["LSET", &key, &target, &value]).await?,
            "rpop" => sess.exec_cmd(&["RPOP", &key]).await?,
            "lpop" => sess.exec_cmd(&["LPOP", &key]).await?,
            "xdel" => sess.exec_cmd(&["XDEL", &key, &target]).await?,
            "rename" => sess.exec_cmd(&["RENAME", &key, &target]).await?,
            "renamenx" => {
                let r = sess.exec_cmd(&["RENAMENX", &key, &target]).await?;
                if matches!(r, RespValue::Int(0)) {
                    return Err(format!("Destination key '{target}' already exists"));
                }
                r
            }
            "expire" => sess.exec_cmd(&["EXPIRE", &key, target.trim()]).await?,
            "pexpire" => sess.exec_cmd(&["PEXPIRE", &key, target.trim()]).await?,
            "persist" => sess.exec_cmd(&["PERSIST", &key]).await?,
            "unlink" | "del" => {
                let r = sess.exec_cmd(&["UNLINK", &key]).await?;
                if matches!(r, RespValue::Error(_)) {
                    sess.exec_cmd(&["DEL", &key]).await?
                } else {
                    r
                }
            }
            _ => return Err(format!("Unsupported Redis entry mutation: {action}")),
        };
        if let RespValue::Error(e) = res {
            return Err(e);
        }
        Ok(())
    }

    pub async fn redis_rename_key(
        &self,
        session_id: u64,
        key: String,
        new_key: String,
        overwrite: bool,
    ) -> Result<(), String> {
        let sess = self.get_redis(session_id).await?;
        let cmd = if overwrite { "RENAME" } else { "RENAMENX" };
        match sess.exec_cmd(&[cmd, &key, &new_key]).await? {
            RespValue::Error(e) => Err(e),
            RespValue::Int(0) if !overwrite => {
                Err(format!("Destination key '{new_key}' already exists"))
            }
            _ => Ok(()),
        }
    }

    pub async fn redis_expire_key(
        &self,
        session_id: u64,
        key: String,
        ttl_seconds: i64,
    ) -> Result<(), String> {
        let sess = self.get_redis(session_id).await?;
        let res = if ttl_seconds > 0 {
            let t = ttl_seconds.to_string();
            sess.exec_cmd(&["EXPIRE", &key, &t]).await?
        } else {
            sess.exec_cmd(&["PERSIST", &key]).await?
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
        value_base64: Option<String>,
        field_or_score: String,
        ttl_seconds: Option<i64>,
    ) -> Result<(), String> {
        let val_bytes = if let Some(b64) = value_base64.filter(|s| !s.trim().is_empty()) {
            base64::engine::general_purpose::STANDARD
                .decode(b64.trim())
                .map_err(|e| format!("Invalid Base64 value: {e}"))?
        } else {
            value.into_bytes()
        };

        let sess = self.get_redis(session_id).await?;
        let kb = key.as_bytes();
        let res = match key_type.as_str() {
            "string" => match ttl_seconds {
                Some(ttl) if ttl > 0 => {
                    let t = ttl.to_string();
                    sess.exec_bytes(&[b"SET", kb, &val_bytes, b"EX", t.as_bytes()])
                        .await?
                }
                Some(-1) => sess.exec_bytes(&[b"SET", kb, &val_bytes]).await?,
                _ => {
                    let prev_pttl = match sess.exec_bytes(&[b"PTTL", kb]).await? {
                        RespValue::Int(ms) => ms,
                        _ => -2,
                    };
                    if prev_pttl > 0 {
                        let r = sess
                            .exec_bytes(&[b"SET", kb, &val_bytes, b"KEEPTTL"])
                            .await?;
                        if matches!(r, RespValue::Error(_)) {
                            let ms_str = prev_pttl.to_string();
                            sess.exec_bytes(&[
                                b"SET",
                                kb,
                                &val_bytes,
                                b"PX",
                                ms_str.as_bytes(),
                            ])
                            .await?
                        } else {
                            r
                        }
                    } else {
                        sess.exec_bytes(&[b"SET", kb, &val_bytes]).await?
                    }
                }
            },
            "hash" => {
                sess.exec_bytes(&[b"HSET", kb, field_or_score.as_bytes(), &val_bytes])
                    .await?
            }
            "list" => sess.exec_bytes(&[b"RPUSH", kb, &val_bytes]).await?,
            "set" => sess.exec_bytes(&[b"SADD", kb, &val_bytes]).await?,
            "zset" => {
                let sc = if field_or_score.trim().is_empty() {
                    "0"
                } else {
                    field_or_score.trim()
                };
                sess.exec_bytes(&[b"ZADD", kb, sc.as_bytes(), &val_bytes])
                    .await?
            }
            "stream" => {
                let f = if field_or_score.trim().is_empty() {
                    "payload"
                } else {
                    field_or_score.trim()
                };
                sess.exec_bytes(&[b"XADD", kb, b"*", f.as_bytes(), &val_bytes])
                    .await?
            }
            t if t.eq_ignore_ascii_case("ReJSON-RL") || t.eq_ignore_ascii_case("json") => {
                let path = if field_or_score.trim().is_empty() {
                    "$"
                } else {
                    field_or_score.trim()
                };
                let r = sess
                    .exec_bytes(&[b"JSON.SET", kb, path.as_bytes(), &val_bytes])
                    .await?;
                if matches!(&r, RespValue::Error(_)) && path == "$" {
                    sess.exec_bytes(&[b"JSON.SET", kb, b".", &val_bytes]).await?
                } else {
                    r
                }
            }
            _ => return Err(format!("Unsupported Redis key type: {key_type}")),
        };
        if let RespValue::Error(e) = res {
            return Err(e);
        }
        if key_type != "string" {
            if let Some(ttl) = ttl_seconds {
                if ttl > 0 {
                    let t = ttl.to_string();
                    let _ = sess.exec_cmd(&["EXPIRE", &key, &t]).await;
                } else if ttl == -1 {
                    let _ = sess.exec_cmd(&["PERSIST", &key]).await;
                }
            }
        }
        Ok(())
    }

    pub async fn redis_delete_key(&self, session_id: u64, key: String) -> Result<(), String> {
        let sess = self.get_redis(session_id).await?;
        match sess.exec_cmd(&["UNLINK", &key]).await? {
            RespValue::Error(e) if e.to_ascii_lowercase().contains("unknown command") => {
                if let RespValue::Error(e2) = sess.exec_cmd(&["DEL", &key]).await? {
                    return Err(e2);
                }
            }
            RespValue::Error(e) => return Err(e),
            _ => {}
        }
        Ok(())
    }

    pub async fn redis_raw_command(
        &self,
        session_id: u64,
        command_line: String,
    ) -> Result<String, String> {
        let tokens = split_cli_tokens(&command_line);
        if tokens.is_empty() {
            return Err("Command is empty".into());
        }
        let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();
        validate_redis_console_command(&refs)?;
        let sess = self.get_redis(session_id).await?;
        let reply = sess.exec_cmd(&refs).await?;
        Ok(reply.to_pretty_text(0))
    }

    pub async fn redis_slowlog(
        &self,
        session_id: u64,
        count: Option<u32>,
    ) -> Result<Vec<RedisSlowlogEntry>, String> {
        let cnt = count.unwrap_or(50).clamp(1, 500).to_string();
        let sess = self.get_redis(session_id).await?;
        let reply = sess.exec_cmd(&["SLOWLOG", "GET", &cnt]).await?;
        match reply {
            RespValue::Error(e) => Err(format!("Redis SLOWLOG failed: {e}")),
            RespValue::Array(Some(items)) => {
                let mut out = Vec::with_capacity(items.len());
                for item in items {
                    let RespValue::Array(Some(fields)) = item else {
                        continue;
                    };
                    if fields.len() < 4 {
                        continue;
                    }
                    let id = match fields[0] {
                        RespValue::Int(i) => i,
                        _ => fields[0].as_str().and_then(|s| s.parse().ok()).unwrap_or(0),
                    };
                    let timestamp = match fields[1] {
                        RespValue::Int(i) => i,
                        _ => fields[1].as_str().and_then(|s| s.parse().ok()).unwrap_or(0),
                    };
                    let duration_micros = match fields[2] {
                        RespValue::Int(i) => i,
                        _ => fields[2].as_str().and_then(|s| s.parse().ok()).unwrap_or(0),
                    };
                    let (args, command) = match &fields[3] {
                        RespValue::Array(Some(cmd_parts)) => {
                            let parts: Vec<String> =
                                cmd_parts.iter().filter_map(RespValue::as_str).collect();
                            let joined = parts.join(" ");
                            (parts, joined)
                        }
                        other => {
                            let s = other.as_str().unwrap_or_default();
                            (if s.is_empty() { Vec::new() } else { vec![s.clone()] }, s)
                        }
                    };
                    let client_addr = fields
                        .get(4)
                        .and_then(RespValue::as_str)
                        .unwrap_or_default();
                    let client_name = fields
                        .get(5)
                        .and_then(RespValue::as_str)
                        .unwrap_or_default();
                    out.push(RedisSlowlogEntry {
                        id,
                        timestamp,
                        timestamp_sec: timestamp,
                        duration_micros,
                        command,
                        args,
                        client_addr,
                        client_name,
                    });
                }
                Ok(out)
            }
            _ => Ok(Vec::new()),
        }
    }

    pub async fn redis_publish(
        &self,
        session_id: u64,
        channel: String,
        message: String,
    ) -> Result<i64, String> {
        let sess = self.get_redis(session_id).await?;
        match sess.exec_cmd(&["PUBLISH", &channel, &message]).await? {
            RespValue::Int(count) => Ok(count),
            RespValue::Error(e) => Err(format!("Redis PUBLISH failed: {e}")),
            other => Ok(other
                .as_str()
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(0)),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn redis_pubsub_start(
        &self,
        app: AppHandle,
        sub_id: String,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
        pattern: String,
    ) -> Result<(), String> {
        let sid_trimmed = sub_id.trim().to_string();
        let pat_trimmed = pattern.trim().to_string();
        if sid_trimmed.is_empty() || pat_trimmed.is_empty() {
            return Err("subId and subscription channel/pattern are required".into());
        }
        self.redis_pubsub_stop(&sid_trimmed).await?;

        let mut effective_profile = profile.clone();
        if let (Some(kh), Some(st)) = (k8s, store) {
            if let Some((kh_host, kh_port)) = kh
                .resolve_k8s_tunnel_for_profile(st, term_mgr, profile, 6379)
                .await?
            {
                effective_profile.host = kh_host;
                effective_profile.port = kh_port;
                effective_profile.ssh_tunnel_profile_id.clear();
            }
        }

        let (_spec, mut reader, tunnel) = self
            .resolve_redis_endpoint_and_stream(&effective_profile, term_mgr)
            .await?;

        let is_pattern = pat_trimmed.contains(['*', '?', '[']);
        let sub_cmd = if is_pattern { "PSUBSCRIBE" } else { "SUBSCRIBE" };
        let mut wire = Vec::with_capacity(64);
        encode_resp_bytes_into(&mut wire, &[sub_cmd.as_bytes(), pat_trimmed.as_bytes()]);
        reader
            .get_mut()
            .write_all(&wire)
            .await
            .map_err(|e| format!("Redis SUBSCRIBE write failed: {e}"))?;
        reader
            .get_mut()
            .flush()
            .await
            .map_err(|e| format!("Redis SUBSCRIBE flush failed: {e}"))?;

        let sub_id_for_task = sid_trimmed.clone();
        let task = tokio::spawn(async move {
            let _keep_tunnel = tunnel;
            while let Ok(frame) = read_resp_value(&mut reader).await {
                let RespValue::Array(Some(items)) = frame else {
                    continue;
                };
                if items.len() < 3 {
                    continue;
                }
                let kind = items[0].as_str().unwrap_or_default().to_ascii_lowercase();
                if kind == "message" && items.len() >= 3 {
                    let channel = items[1].as_str().unwrap_or_default();
                    let payload = items[2].as_str().unwrap_or_default();
                    let ts_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis() as u64)
                        .unwrap_or(0);
                    let _ = app.emit(
                        "redis_pubsub://message",
                        RedisPubSubEventPayload {
                            sub_id: sub_id_for_task.clone(),
                            channel,
                            pattern: None,
                            payload,
                            timestamp_ms: ts_ms,
                        },
                    );
                } else if kind == "pmessage" && items.len() >= 4 {
                    let pat = items[1].as_str();
                    let channel = items[2].as_str().unwrap_or_default();
                    let payload = items[3].as_str().unwrap_or_default();
                    let ts_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis() as u64)
                        .unwrap_or(0);
                    let _ = app.emit(
                        "redis_pubsub://message",
                        RedisPubSubEventPayload {
                            sub_id: sub_id_for_task.clone(),
                            channel,
                            pattern: pat,
                            payload,
                            timestamp_ms: ts_ms,
                        },
                    );
                }
            }
        });

        self.redis_pubsubs
            .lock()
            .await
            .insert(sid_trimmed, task.abort_handle());
        Ok(())
    }

    pub async fn redis_pubsub_stop(&self, sub_id: &str) -> Result<(), String> {
        if let Some(handle) = self.redis_pubsubs.lock().await.remove(sub_id.trim()) {
            handle.abort();
        }
        Ok(())
    }
}

fn validate_redis_console_command(tokens: &[&str]) -> Result<(), String> {
    let Some(first) = tokens.first() else {
        return Err("Command is empty".into());
    };
    let upper = first.trim().to_ascii_uppercase();
    match upper.as_str() {
        "SUBSCRIBE" | "PSUBSCRIBE" | "SSUBSCRIBE" | "UNSUBSCRIBE" | "PUNSUBSCRIBE"
        | "SUNSUBSCRIBE" => Err(format!(
            "'{upper}' switches the shared session into push mode and is blocked in the inline console. Please use the dedicated Pub/Sub tab instead."
        )),
        "MONITOR" | "SYNC" | "PSYNC" => Err(format!(
            "'{upper}' hijacks the shared Redis connection stream and is blocked in the inline console."
        )),
        "QUIT" | "RESET" => Err(format!(
            "'{upper}' would tear down or reset the shared workbench connection; use the Disconnect button instead."
        )),
        "BLPOP" | "BRPOP" | "BRPOPLPUSH" | "BLMOVE" | "BLMPOP" | "BZPOPMIN" | "BZPOPMAX"
        | "BZMPOP" | "WAIT" | "WAITAOF" => Err(format!(
            "Blocking command '{upper}' would stall the shared Redis session mutex. Use non-blocking equivalents (LPOP, RPOP, ZPOPMIN, etc.)."
        )),
        "XREAD" | "XREADGROUP"
            if tokens.iter().skip(1).any(|t| t.eq_ignore_ascii_case("BLOCK")) =>
        {
            Err(format!(
                "'{upper} ... BLOCK' would block the shared Redis session mutex. Omit BLOCK when running '{upper}' in the inline console."
            ))
        }
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_stateful_and_blocking_redis_cli_commands() {
        assert!(validate_redis_console_command(&["GET", "foo"]).is_ok());
        assert!(validate_redis_console_command(&["JSON.GET", "doc:1", "$"]).is_ok());
        assert!(validate_redis_console_command(&["XREAD", "COUNT", "10", "STREAMS", "s", "0"]).is_ok());

        assert!(validate_redis_console_command(&["SUBSCRIBE", "ch"]).is_err());
        assert!(validate_redis_console_command(&["psubscribe", "ch:*"]).is_err());
        assert!(validate_redis_console_command(&["MONITOR"]).is_err());
        assert!(validate_redis_console_command(&["BLPOP", "queue", "0"]).is_err());
        assert!(validate_redis_console_command(&["BZPOPMIN", "z", "5"]).is_err());
        assert!(validate_redis_console_command(&["XREAD", "BLOCK", "5000", "STREAMS", "s", "$"]).is_err());
        assert!(validate_redis_console_command(&["xreadgroup", "GROUP", "g", "c", "block", "0", "STREAMS", "s", ">"]).is_err());
    }
}
