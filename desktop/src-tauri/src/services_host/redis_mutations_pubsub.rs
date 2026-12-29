//! Redis Key Mutations, Inline Console Guardrails, Slowlog, and Pub/Sub Streaming.

use super::tls_ws_wire::{encode_resp_bytes_into, read_resp_value, split_cli_tokens};
use super::{RedisPubSubEventPayload, RedisSlowlogEntry, RespValue, ServicesHost};
use crate::k8s_host::K8sHost;
use crate::terminal_ssh::TerminalManager;
use crate::vault::{ConnectionProfile, WorkbenchStore};
use base64::Engine as _;
use std::sync::Arc;
use tauri::{AppHandle, Emitter};
use tokio::io::AsyncWriteExt;

impl ServicesHost {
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

    #[allow(clippy::too_many_arguments)]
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
                            sess.exec_bytes(&[b"SET", kb, &val_bytes, b"PX", ms_str.as_bytes()])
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
                            (
                                if s.is_empty() {
                                    Vec::new()
                                } else {
                                    vec![s.clone()]
                                },
                                s,
                            )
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
        assert!(validate_redis_console_command(&[
            "xreadgroup",
            "GROUP",
            "g",
            "c",
            "block",
            "0",
            "STREAMS",
            "s",
            ">"
        ])
        .is_err());
    }
}
