//! Pure-Rust Async Redis Session Lifecycle, Pipelined `SCAN`, and Key Inspection.

use super::tls_ws_wire::{scan_and_pipeline_on_stream, send_resp_cmd};
use super::{
    parse_host_port_pair, try_decompress_redis_preview, wrap_tls_stream, AsyncReadWrite,
    RedisDialSpec, RedisKeyDetail, RedisScanPage, RedisSession, RespValue, ServicesHost,
};
use crate::k8s_host::K8sHost;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use base64::Engine as _;
use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tokio::io::BufReader;
use tokio::net::TcpStream;
use tokio::sync::Mutex;

impl ServicesHost {
    pub(super) async fn resolve_redis_endpoint_and_stream(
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
                if let RespValue::Error(e) = send_resp_cmd(&mut reader, &["SELECT", &db_str]).await?
                {
                    return Err(format!("Redis SELECT {db} failed: {e}"));
                }
            }
        }
        if let RespValue::Error(e) = send_resp_cmd(&mut reader, &["PING"]).await? {
            return Err(format!("Redis PING failed: {e}"));
        }

        // Auto-detect Redis Cluster mode via `INFO cluster`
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
        self.redis_connect_with_k8s(profile, term_mgr, None, None)
            .await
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
            let (mut shard_idx, mut inner_cur) = if raw_cur.is_empty() || raw_cur == "0" {
                (0usize, "0".to_string())
            } else if let Some((s_str, c_str)) = raw_cur.split_once(':') {
                (
                    s_str.parse::<usize>().unwrap_or(0),
                    if c_str.is_empty() {
                        "0".into()
                    } else {
                        c_str.to_string()
                    },
                )
            } else {
                (0usize, raw_cur.to_string())
            };

            let mut collected_keys = Vec::new();
            while shard_idx < shards.len() {
                let shard_addr = &shards[shard_idx];
                let primary_addr = format!("{}:{}", sess.spec.primary_host, sess.spec.primary_port);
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
                    raw_base64 = Some(base64::engine::general_purpose::STANDARD.encode(&raw_bytes));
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
                    raw_base64 = Some(
                        base64::engine::general_purpose::STANDARD.encode(normalized.as_bytes()),
                    );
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
}
