//! Persistent `fastshell-plugin-kafka --daemon` Multiplexed Connection Pool (`kafka_daemon.rs`):
//! - Spawns `fastshell-plugin-kafka --daemon` on demand and multiplexes concurrent JSON-Lines
//!   requests by `id` over `stdin` / `stdout`
//! - Automatically restarts on unexpected process exit and falls back to one-shot invocation if needed
//! - Caches SSH `EphemeralTunnel` forwards per `(ssh_tunnel_profile_id, broker_seed)` so tunneled
//!   Kafka profiles also enjoy persistent connection pooling across operations
//! - Parses lossless `KafkaHeaderItem` arrays, `decoded_json`, `schema_id`, `schema_format`,
//!   and forwards Schema Registry credentials (`schemaRegistryUsername`, `schemaRegistryPassword`,
//!   `schemaRegistryBearerToken`).

use crate::k8s_host::K8sHost;
use crate::plugin_manager::resolve_plugin_binary;
use crate::proc_util::configure_background_tokio_command;
use crate::services_host::{
    build_kafka_bootstrap_list, decode_kafka_payload_bytes, decode_kafka_record_rows,
    format_kafka_error, normalize_kafka_security_protocol, run_kafka_op, KafkaBrokerInfo,
    KafkaConfigEntry, KafkaGroupDetail, KafkaGroupSummary, KafkaHeaderItem, KafkaHealthSummary,
    KafkaPartitionInfo, KafkaReceiveResult, KafkaRecordItem, KafkaTopicSummary,
};
use crate::terminal_ssh::TerminalManager;
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{oneshot, Mutex};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct DaemonConnParams {
    bootstrap: String,
    protocol: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    mechanism: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    username: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    password: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    ca_pem: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pkcs12_path: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    tls_server_name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    socks5_proxy: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    schema_registry_url: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    schema_registry_username: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    schema_registry_password: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    schema_registry_bearer_token: String,
}

#[derive(Debug, Deserialize)]
struct DaemonWireError {
    #[serde(default)]
    code: String,
    #[serde(default)]
    message: String,
}

#[derive(Debug, Deserialize)]
struct DaemonWireResponse {
    #[serde(default)]
    id: String,
    ok: bool,
    #[serde(default)]
    data: serde_json::Value,
    #[serde(default)]
    error: Option<DaemonWireError>,
}

struct KafkaDaemonProcess {
    stdin: Mutex<ChildStdin>,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<Result<serde_json::Value, String>>>>>,
    next_req_id: AtomicU64,
    alive: Arc<AtomicBool>,
    _child: Mutex<Child>,
}

impl KafkaDaemonProcess {
    async fn spawn(bin_path: &Path) -> Result<Arc<Self>, String> {
        let mut cmd = Command::new(bin_path);
        cmd.arg("--daemon")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        configure_background_tokio_command(&mut cmd);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to launch Kafka daemon plugin: {e}"))?;
        let stdin = child.stdin.take().ok_or("Missing Kafka daemon stdin")?;
        let stdout = child.stdout.take().ok_or("Missing Kafka daemon stdout")?;

        let pending: Arc<
            Mutex<HashMap<String, oneshot::Sender<Result<serde_json::Value, String>>>>,
        > = Arc::new(Mutex::new(HashMap::new()));
        let alive = Arc::new(AtomicBool::new(true));

        let pending_reader = Arc::clone(&pending);
        let alive_reader = Arc::clone(&alive);
        tokio::spawn(async move {
            let mut lines = BufReader::with_capacity(64 * 1024, stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let Ok(resp) = serde_json::from_str::<DaemonWireResponse>(trimmed) else {
                    continue;
                };
                if resp.id.is_empty() {
                    continue;
                }
                if let Some(tx) = pending_reader.lock().await.remove(&resp.id) {
                    if resp.ok {
                        let _ = tx.send(Ok(resp.data));
                    } else {
                        let err_msg = match resp.error {
                            Some(err) => {
                                let base = format_kafka_error(&err.code);
                                if !err.message.is_empty() && err.message != err.code {
                                    format!("{base} ({})", err.message)
                                } else {
                                    base
                                }
                            }
                            None => "Kafka operation failed".to_string(),
                        };
                        let _ = tx.send(Err(err_msg));
                    }
                }
            }
            alive_reader.store(false, Ordering::SeqCst);
            let mut map = pending_reader.lock().await;
            for (_, tx) in map.drain() {
                let _ = tx.send(Err("KAFKA_DAEMON_EXITED".to_string()));
            }
        });

        Ok(Arc::new(Self {
            stdin: Mutex::new(stdin),
            pending,
            next_req_id: AtomicU64::new(1),
            alive,
            _child: Mutex::new(child),
        }))
    }

    fn is_alive(&self) -> bool {
        self.alive.load(Ordering::SeqCst)
    }

    async fn call(
        &self,
        op: &str,
        conn: &DaemonConnParams,
        params: Option<&serde_json::Value>,
    ) -> Result<serde_json::Value, String> {
        let seq = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let req_id = format!("kreq-{seq}");
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(req_id.clone(), tx);

        let mut payload = serde_json::json!({
            "id": req_id,
            "op": op,
            "conn": conn,
        });
        if let Some(p) = params {
            payload["params"] = p.clone();
        }
        let mut line = serde_json::to_vec(&payload).map_err(|e| e.to_string())?;
        line.push(b'\n');

        let write_res = {
            let mut stdin = self.stdin.lock().await;
            let r = stdin.write_all(&line).await;
            if r.is_ok() {
                let _ = stdin.flush().await;
            }
            r
        };
        if let Err(e) = write_res {
            self.pending.lock().await.remove(&req_id);
            self.alive.store(false, Ordering::SeqCst);
            return Err(format!("KAFKA_DAEMON_EXITED: {e}"));
        }

        let timeout_secs = if op == "searchRecords" { 65 } else { 25 };
        match tokio::time::timeout(Duration::from_secs(timeout_secs), rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("KAFKA_DAEMON_EXITED".to_string()),
            Err(_) => {
                self.pending.lock().await.remove(&req_id);
                Err("Kafka operation timed out".to_string())
            }
        }
    }
}

struct CachedSocks5Entry {
    ssh_session: u64,
    forward_id: i32,
    proxy_addr: String,
}

pub struct KafkaDaemonManager {
    proc: Mutex<Option<Arc<KafkaDaemonProcess>>>,
    socks_cache: Mutex<HashMap<String, CachedSocks5Entry>>,
}

impl KafkaDaemonManager {
    pub fn new() -> Self {
        Self {
            proc: Mutex::new(None),
            socks_cache: Mutex::new(HashMap::new()),
        }
    }

    async fn get_or_spawn(&self) -> Result<Arc<KafkaDaemonProcess>, String> {
        let mut guard = self.proc.lock().await;
        if let Some(ref existing) = *guard {
            if existing.is_alive() {
                return Ok(Arc::clone(existing));
            }
            *guard = None;
        }
        let (_, bin_path, _) = resolve_plugin_binary("kafka")?;
        let spawned = KafkaDaemonProcess::spawn(&bin_path).await?;
        *guard = Some(Arc::clone(&spawned));
        Ok(spawned)
    }

    async fn resolve_bootstrap_and_proxy(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<(String, String, String), String> {
        let seeds = build_kafka_bootstrap_list(profile);
        let first_host = seeds
            .first()
            .and_then(|s| s.rsplit_once(':').map(|(h, _)| h.trim_matches(['[', ']'])))
            .unwrap_or_else(|| profile.host.trim())
            .to_string();

        if let (Some(kh), Some(st)) = (k8s, store) {
            if let Some((kh_host, kh_port)) = kh
                .resolve_k8s_tunnel_for_profile(st, term_mgr, profile, 9092)
                .await?
            {
                return Ok((format!("{kh_host}:{kh_port}"), String::new(), first_host));
            }
        }

        let tunnel_pid = profile.ssh_tunnel_profile_id.trim();
        if tunnel_pid.is_empty() {
            return Ok((seeds.join(","), String::new(), String::new()));
        }

        let mut cache = self.socks_cache.lock().await;
        if let Some(existing) = cache.get(tunnel_pid) {
            let alive = term_mgr
                .list_forwards(existing.ssh_session)
                .iter()
                .any(|f| f.id == existing.forward_id && !f.stopping);
            if alive {
                return Ok((seeds.join(","), existing.proxy_addr.clone(), first_host));
            }
            cache.remove(tunnel_pid);
        }
        let (sid, fid, addr) = term_mgr.acquire_ssh_socks5_proxy(tunnel_pid).await?;
        cache.insert(
            tunnel_pid.to_string(),
            CachedSocks5Entry {
                ssh_session: sid,
                forward_id: fid,
                proxy_addr: addr.clone(),
            },
        );
        Ok((seeds.join(","), addr, first_host))
    }

    async fn build_conn_params(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<DaemonConnParams, String> {
        let (bootstrap, socks5_proxy, tun_sni) = self
            .resolve_bootstrap_and_proxy(profile, term_mgr, k8s, store)
            .await?;
        let vault_password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();
        let vault_passphrase = SecretVault::get(&format!("profile:{}:passphrase", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();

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

        let schema_registry_url = profile
            .options
            .get("kafkaSchemaRegistry")
            .or_else(|| profile.options.get("schemaRegistry"))
            .or_else(|| profile.options.get("schemaRegistryUrl"))
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let schema_registry_username = profile
            .options
            .get("schemaRegistryUsername")
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let schema_registry_password = profile
            .options
            .get("schemaRegistryPassword")
            .cloned()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                SecretVault::get(&format!("profile:{}:schemaRegistryPassword", profile.id))
                    .ok()
                    .flatten()
            })
            .unwrap_or_default();
        let schema_registry_bearer_token = profile
            .options
            .get("schemaRegistryBearerToken")
            .cloned()
            .filter(|s| !s.is_empty())
            .or_else(|| {
                SecretVault::get(&format!(
                    "profile:{}:schemaRegistryBearerToken",
                    profile.id
                ))
                .ok()
                .flatten()
            })
            .unwrap_or_default();

        let tls_server_name = if use_ssl {
            profile
                .options
                .get("tlsServerName")
                .cloned()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(tun_sni)
        } else {
            String::new()
        };

        Ok(DaemonConnParams {
            bootstrap,
            protocol,
            mechanism,
            username,
            password: effective_pw,
            ca_pem,
            pkcs12_path,
            tls_server_name,
            socks5_proxy,
            schema_registry_url,
            schema_registry_username,
            schema_registry_password,
            schema_registry_bearer_token,
        })
    }

    pub async fn request(
        &self,
        profile: &ConnectionProfile,
        op: &str,
        params: Option<serde_json::Value>,
        is_idempotent: bool,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<serde_json::Value, String> {
        self.request_with_k8s(profile, op, params, is_idempotent, term_mgr, None, None)
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn request_with_k8s(
        &self,
        profile: &ConnectionProfile,
        op: &str,
        params: Option<serde_json::Value>,
        is_idempotent: bool,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<serde_json::Value, String> {
        let conn = self.build_conn_params(profile, term_mgr, k8s, store).await?;
        let proc = self.get_or_spawn().await?;
        match proc.call(op, &conn, params.as_ref()).await {
            Ok(data) => Ok(data),
            Err(e) if e.starts_with("KAFKA_DAEMON_EXITED") && is_idempotent => {
                let restarted = self.get_or_spawn().await?;
                restarted.call(op, &conn, params.as_ref()).await
            }
            Err(e) => Err(e),
        }
    }

    pub async fn health(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<KafkaHealthSummary, String> {
        match self.request(profile, "health", None, true, term_mgr).await {
            Ok(val) => {
                let cluster_id = val
                    .get("clusterId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let controller_id = val
                    .get("controllerId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let brokers = val
                    .get("brokers")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .map(|b| KafkaBrokerInfo {
                                node_id: b
                                    .get("nodeId")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                host: b
                                    .get("host")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                port: b
                                    .get("port")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                rack: b
                                    .get("rack")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                Ok(KafkaHealthSummary {
                    cluster_id,
                    controller_id,
                    brokers,
                })
            }
            Err(e) if e.contains("Invalid Kafka request") || e.contains("KAFKA_DAEMON_EXITED") => {
                // Fallback to one-shot mode if binary is older without --daemon
                let rows = run_kafka_op(profile, "health", &[], term_mgr).await?;
                let mut cluster_id = String::new();
                let mut controller_id = String::new();
                let mut brokers = Vec::new();
                for (kind, cols) in rows {
                    if kind == "health" && cols.len() >= 2 {
                        cluster_id = String::from_utf8_lossy(&cols[0]).into_owned();
                        controller_id = String::from_utf8_lossy(&cols[1]).into_owned();
                    } else if kind == "broker" && cols.len() >= 4 {
                        brokers.push(KafkaBrokerInfo {
                            node_id: String::from_utf8_lossy(&cols[0]).into_owned(),
                            host: String::from_utf8_lossy(&cols[1]).into_owned(),
                            port: String::from_utf8_lossy(&cols[2]).into_owned(),
                            rack: String::from_utf8_lossy(&cols[3]).into_owned(),
                        });
                    }
                }
                Ok(KafkaHealthSummary {
                    cluster_id,
                    controller_id,
                    brokers,
                })
            }
            Err(e) => Err(e),
        }
    }

    pub async fn list_topics(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<Vec<KafkaTopicSummary>, String> {
        let val = self.request(profile, "topics", None, true, term_mgr).await?;
        let arr = val
            .get("topics")
            .or(Some(&val))
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        Ok(arr
            .into_iter()
            .filter_map(|t| {
                let name = t.get("name")?.as_str()?.to_string();
                let internal = t.get("internal").and_then(|b| b.as_bool()).unwrap_or(false);
                Some(KafkaTopicSummary { name, internal })
            })
            .collect())
    }

    pub async fn describe_topic(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(Vec<KafkaPartitionInfo>, Vec<KafkaConfigEntry>), String> {
        let p_param = Some(serde_json::json!({ "topic": topic }));
        let (p_val, c_val) = tokio::try_join!(
            self.request(profile, "topic", p_param.clone(), true, term_mgr),
            self.request(profile, "configs", p_param, true, term_mgr),
        )?;
        let parts = p_val
            .get("partitions")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|p| KafkaPartitionInfo {
                        partition: p.get("partition").and_then(|v| v.as_i64()).unwrap_or(0) as i32,
                        leader: p
                            .get("leader")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        replicas: p
                            .get("replicas")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        isr: p
                            .get("isr")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        start_offset: p.get("startOffset").and_then(|v| v.as_i64()).unwrap_or(0),
                        end_offset: p.get("endOffset").and_then(|v| v.as_i64()).unwrap_or(0),
                    })
                    .collect()
            })
            .unwrap_or_default();
        let configs = c_val
            .get("configs")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|c| KafkaConfigEntry {
                        key: c
                            .get("key")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        value: c
                            .get("value")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        source: c
                            .get("source")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        sensitive: c
                            .get("sensitive")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false),
                    })
                    .collect()
            })
            .unwrap_or_default();
        Ok((parts, configs))
    }

    pub async fn create_topic(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partitions: u32,
        replication_factor: u16,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(), String> {
        self.request(
            profile,
            "createTopic",
            Some(serde_json::json!({
                "topic": topic,
                "partitions": partitions,
                "replicationFactor": replication_factor,
            })),
            false,
            term_mgr,
        )
        .await
        .map(|_| ())
    }

    pub async fn delete_topic(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(), String> {
        self.request(
            profile,
            "deleteTopic",
            Some(serde_json::json!({ "topic": topic })),
            false,
            term_mgr,
        )
        .await
        .map(|_| ())
    }

    pub async fn list_groups(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<Vec<KafkaGroupSummary>, String> {
        let val = self.request(profile, "groups", None, true, term_mgr).await?;
        let arr = val
            .get("groups")
            .or(Some(&val))
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        Ok(arr
            .into_iter()
            .filter_map(|g| {
                let group_id = g.get("groupId")?.as_str()?.to_string();
                let state = g
                    .get("state")
                    .and_then(|s| s.as_str())
                    .unwrap_or("")
                    .to_string();
                Some(KafkaGroupSummary { group_id, state })
            })
            .collect())
    }

    pub async fn describe_group(
        &self,
        profile: &ConnectionProfile,
        group_id: &str,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<KafkaGroupDetail, String> {
        let val = self
            .request(
                profile,
                "group",
                Some(serde_json::json!({ "group": group_id })),
                true,
                term_mgr,
            )
            .await?;
        let members = val
            .get("members")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|m| {
                        (
                            m.get("memberId")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            m.get("clientId")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            m.get("clientHost")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            m.get("assigned")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                        )
                    })
                    .collect()
            })
            .unwrap_or_default();
        let offsets = val
            .get("offsets")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|o| {
                        (
                            o.get("topic")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            o.get("partition").and_then(|v| v.as_i64()).unwrap_or(0) as i32,
                            o.get("committed")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            o.get("endOffset")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            o.get("lag")
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                        )
                    })
                    .collect()
            })
            .unwrap_or_default();
        Ok(KafkaGroupDetail { members, offsets })
    }

    pub async fn delete_group(
        &self,
        profile: &ConnectionProfile,
        group_id: &str,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(), String> {
        self.request(
            profile,
            "deleteGroup",
            Some(serde_json::json!({ "group": group_id })),
            false,
            term_mgr,
        )
        .await
        .map(|_| ())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn receive(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partition: Option<i32>,
        mode: &str,
        position: &str,
        limit: u32,
        cursors_csv: &str,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<KafkaReceiveResult, String> {
        let point = if matches!(mode, "offset" | "time") {
            position.trim().parse::<i64>().unwrap_or(0)
        } else {
            0
        };
        let decode_fmt = profile
            .options
            .get("kafkaDecodeFormat")
            .cloned()
            .unwrap_or_else(|| "auto".into());
        let mut params = serde_json::json!({
            "topic": topic,
            "mode": mode,
            "point": point,
            "limit": limit.clamp(1, 500),
            "cursorCsv": cursors_csv,
            "decodeFormat": decode_fmt,
        });
        if let Some(p) = partition {
            params["partition"] = serde_json::Value::from(p);
        }
        inject_local_schema_options(profile, &mut params);
        match self
            .request(profile, "receive", Some(params), true, term_mgr)
            .await
        {
            Ok(val) => parse_daemon_consumer_result(&val),
            Err(e) if e.contains("KAFKA_DAEMON_EXITED") => {
                // Fallback to one-shot
                let p_str = partition.map(|p| p.to_string()).unwrap_or_default();
                let pos_str = if matches!(mode, "earliest" | "latest") {
                    ""
                } else {
                    position
                };
                let lim_str = limit.clamp(1, 500).to_string();
                let rows = run_kafka_op(
                    profile,
                    "receive",
                    &[
                        topic.as_bytes(),
                        p_str.as_bytes(),
                        mode.as_bytes(),
                        pos_str.as_bytes(),
                        lim_str.as_bytes(),
                        cursors_csv.as_bytes(),
                    ],
                    term_mgr,
                )
                .await?;
                let records = decode_kafka_record_rows(&rows);
                let mut next_cursors: BTreeMap<i32, i64> = BTreeMap::new();
                for (kind, cols) in &rows {
                    if kind == "cursor" && cols.len() >= 2 {
                        if let (Ok(p), Ok(o)) = (
                            String::from_utf8_lossy(&cols[0]).parse::<i32>(),
                            String::from_utf8_lossy(&cols[1]).parse::<i64>(),
                        ) {
                            next_cursors.insert(p, o);
                        }
                    }
                }
                let cursor_csv = next_cursors
                    .iter()
                    .map(|(p, o)| format!("{p}:{o}"))
                    .collect::<Vec<_>>()
                    .join(",");
                Ok(KafkaReceiveResult {
                    records,
                    cursors: next_cursors,
                    cursor_csv,
                })
            }
            Err(e) => Err(e),
        }
    }

    pub async fn fetch(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partition: Option<i32>,
        mode: &str,
        position: &str,
        limit: u32,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<Vec<KafkaRecordItem>, String> {
        let point = if matches!(mode, "offset" | "time") {
            position.trim().parse::<i64>().unwrap_or(0)
        } else {
            0
        };
        let decode_fmt = profile
            .options
            .get("kafkaDecodeFormat")
            .cloned()
            .unwrap_or_else(|| "auto".into());
        let mut params = serde_json::json!({
            "topic": topic,
            "mode": mode,
            "point": point,
            "limit": limit.clamp(1, 500),
            "decodeFormat": decode_fmt,
        });
        if let Some(p) = partition {
            params["partition"] = serde_json::Value::from(p);
        }
        inject_local_schema_options(profile, &mut params);
        let val = self
            .request(profile, "fetch", Some(params), true, term_mgr)
            .await?;
        Ok(parse_daemon_consumer_result(&val)?.records)
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn produce(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partition: Option<i32>,
        key: Option<String>,
        value: Option<String>,
        key_encoding: Option<String>,
        value_encoding: Option<String>,
        headers: Option<Vec<serde_json::Value>>,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(i32, i64), String> {
        // Validate encoding locally first for crisp errors
        let _ = decode_kafka_payload_bytes(key.clone(), key_encoding.as_deref())?;
        let _ = decode_kafka_payload_bytes(value.clone(), value_encoding.as_deref())?;

        let mut params = serde_json::json!({
            "topic": topic,
            "key": key,
            "value": value,
            "keyEncoding": key_encoding.unwrap_or_else(|| "utf-8".into()),
            "valueEncoding": value_encoding.unwrap_or_else(|| "utf-8".into()),
        });
        if let Some(p) = partition {
            params["partition"] = serde_json::Value::from(p);
        }
        if let Some(hdrs) = headers.filter(|h| !h.is_empty()) {
            params["headers"] = serde_json::Value::Array(hdrs);
        }

        let val = self
            .request(profile, "produce", Some(params), false, term_mgr)
            .await?;
        let part = val.get("partition").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
        let off = val.get("offset").and_then(|v| v.as_i64()).unwrap_or(0);
        Ok((part, off))
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn reset_group_offsets(
        &self,
        profile: &ConnectionProfile,
        group_id: &str,
        topic: &str,
        partitions: Option<Vec<i32>>,
        mode: &str,
        value: Option<i64>,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<serde_json::Value, String> {
        let norm_mode = match mode.trim().to_ascii_lowercase().as_str() {
            "timestamp" => "time".to_string(),
            other => other.to_string(),
        };
        let mut params = serde_json::json!({
            "group": group_id,
            "topic": topic,
            "mode": norm_mode,
            "value": value.unwrap_or(0),
        });
        if let Some(parts) = partitions.filter(|p| !p.is_empty()) {
            params["partitions"] = serde_json::json!(parts);
        }
        self.request(profile, "resetGroupOffsets", Some(params), false, term_mgr)
            .await
    }

    pub async fn alter_topic_configs(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        configs: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(), String> {
        self.request(
            profile,
            "alterTopicConfigs",
            Some(serde_json::json!({
                "topic": topic,
                "configs": configs,
            })),
            false,
            term_mgr,
        )
        .await
        .map(|_| ())
    }

    pub async fn create_partitions(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        total_partitions: i32,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<(), String> {
        self.request(
            profile,
            "createPartitions",
            Some(serde_json::json!({
                "topic": topic,
                "totalPartitions": total_partitions,
            })),
            false,
            term_mgr,
        )
        .await
        .map(|_| ())
    }

    pub async fn search_records(
        &self,
        profile: &ConnectionProfile,
        mut params: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<serde_json::Value, String> {
        inject_local_schema_options(profile, &mut params);
        let val = self
            .request_with_k8s(profile, "searchRecords", Some(params), true, term_mgr, k8s, store)
            .await?;
        let parsed = parse_daemon_consumer_result(&val)?;
        let mut out = val;
        if let Some(obj) = out.as_object_mut() {
            if let Ok(recs) = serde_json::to_value(&parsed.records) {
                obj.insert("records".into(), recs);
            }
        }
        Ok(out)
    }

    pub async fn replay_record(
        &self,
        profile: &ConnectionProfile,
        params: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<serde_json::Value, String> {
        self.request_with_k8s(profile, "replayRecord", Some(params), false, term_mgr, k8s, store)
            .await
    }

    pub async fn decode_payload(
        &self,
        profile: &ConnectionProfile,
        mut params: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<String, String> {
        inject_local_schema_options(profile, &mut params);
        let val = self
            .request_with_k8s(profile, "decodePayload", Some(params), true, term_mgr, k8s, store)
            .await?;
        if let Some(s) = val.get("decodedJson").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            return Ok(s.to_string());
        }
        if let Some(s) = val
            .get("decompressedValue")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            return Ok(s.to_string());
        }
        serde_json::to_string_pretty(&val).map_err(|e| e.to_string())
    }
}

fn inject_local_schema_options(profile: &ConnectionProfile, params: &mut serde_json::Value) {
    let Some(obj) = params.as_object_mut() else { return };
    for key in ["localSchemaKind", "localSchemaText", "protobufMessageType"] {
        if !obj.contains_key(key) {
            if let Some(v) = profile.options.get(key).filter(|s| !s.trim().is_empty()) {
                obj.insert(key.into(), serde_json::Value::String(v.clone()));
            }
        }
    }
}

fn parse_daemon_consumer_result(val: &serde_json::Value) -> Result<KafkaReceiveResult, String> {
    let mut records = Vec::new();
    if let Some(arr) = val.get("records").and_then(|r| r.as_array()) {
        for r in arr {
            let key_null = r.get("keyNull").and_then(|b| b.as_bool()).unwrap_or(false);
            let val_null = r.get("valueNull").and_then(|b| b.as_bool()).unwrap_or(false);
            let headers: Vec<KafkaHeaderItem> = r
                .get("headers")
                .cloned()
                .and_then(|h| serde_json::from_value(h).ok())
                .unwrap_or_default();
            let headers_summary = r
                .get("headersSummary")
                .and_then(|s| s.as_str())
                .unwrap_or("")
                .to_string();
            let decoded_json = r
                .get("decodedJson")
                .and_then(|s| s.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            let schema_id = r
                .get("schemaId")
                .and_then(|n| n.as_u64())
                .and_then(|n| u32::try_from(n).ok());
            let schema_format = r
                .get("schemaFormat")
                .and_then(|s| s.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned);

            records.push(KafkaRecordItem {
                partition: r.get("partition").and_then(|v| v.as_i64()).unwrap_or(0) as i32,
                offset: r.get("offset").and_then(|v| v.as_i64()).unwrap_or(0),
                timestamp_ms: r.get("timestampMs").and_then(|v| v.as_i64()).unwrap_or(0),
                key: (!key_null)
                    .then(|| r.get("key").and_then(|v| v.as_str()).map(str::to_owned))
                    .flatten(),
                value: (!val_null)
                    .then(|| r.get("value").and_then(|v| v.as_str()).map(str::to_owned))
                    .flatten(),
                key_base64: r
                    .get("keyBase64")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned),
                value_base64: r
                    .get("valueBase64")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned),
                headers,
                headers_summary,
                decoded_json,
                schema_id,
                schema_format,
            });
        }
    }

    let mut cursors: BTreeMap<i32, i64> = BTreeMap::new();
    if let Some(c_obj) = val.get("cursors").and_then(|c| c.as_object()) {
        for (k, v) in c_obj {
            if let (Ok(p), Some(off)) = (k.parse::<i32>(), v.as_i64()) {
                cursors.insert(p, off);
            }
        }
    }
    let cursor_csv = val
        .get("cursorCsv")
        .and_then(|s| s.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| {
            cursors
                .iter()
                .map(|(p, o)| format!("{p}:{o}"))
                .collect::<Vec<_>>()
                .join(",")
        });

    Ok(KafkaReceiveResult {
        records,
        cursors,
        cursor_csv,
    })
}
