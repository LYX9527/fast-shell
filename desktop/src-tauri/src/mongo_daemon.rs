//! Persistent `mongo.fsplugin --daemon` Multiplexed Process Host (`mongo_daemon.rs`):
//! - Spawns `fastshell-plugin-mongo --daemon` on demand and multiplexes concurrent NDJSON
//!   requests `{ id, op, conn, params }` -> `{ id, ok, result, error }` over `stdin` / `stdout`
//! - Wires `SecretVault` password, SSH dynamic `socks5Proxy`, and K8s auto-bridged port-forward
//! - Exposes `mongo_execute(profile_id, op, params)`.

use crate::k8s_host::K8sHost;
use crate::plugin_manager::resolve_plugin_binary;
use crate::proc_util::configure_background_tokio_command;
use crate::terminal_ssh::TerminalManager;
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{oneshot, Mutex};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct MongoConnWire {
    #[serde(skip_serializing_if = "String::is_empty")]
    uri: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    host: String,
    #[serde(skip_serializing_if = "is_zero_u16")]
    port: u16,
    #[serde(skip_serializing_if = "String::is_empty")]
    username: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    password: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    database: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    auth_source: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    auth_mechanism: String,
    tls_enabled: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    ca_pem: String,
    insecure_skip_verify: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    tls_server_name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    socks5_proxy: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    direct_connection: Option<bool>,
}

fn is_zero_u16(v: &u16) -> bool {
    *v == 0
}

fn percent_encode_query_val(raw: &str) -> String {
    url::form_urlencoded::byte_serialize(raw.as_bytes()).collect()
}

fn format_mongo_hosts_for_uri(raw_host: &str, default_port: u16) -> String {
    let port = if default_port == 0 { 27017 } else { default_port };
    raw_host
        .split(',')
        .map(str::trim)
        .filter(|h| !h.is_empty())
        .map(|h| {
            if h.starts_with('[') {
                if h.contains("]:") {
                    h.to_string()
                } else {
                    format!("{h}:{port}")
                }
            } else if h.matches(':').count() == 1 {
                h.to_string()
            } else if h.contains(':') {
                format!("[{h}]:{port}")
            } else {
                format!("{h}:{port}")
            }
        })
        .collect::<Vec<_>>()
        .join(",")
}

fn apply_replica_set_to_uri_or_host(
    uri: &str,
    host: &str,
    port: u16,
    database: &str,
    replica_set: &str,
) -> (String, String) {
    let rs = replica_set.trim();
    if rs.is_empty() {
        return (uri.to_string(), host.to_string());
    }
    let encoded_rs = percent_encode_query_val(rs);
    if !uri.trim().is_empty() {
        let u = uri.trim();
        let has_rs_param = u
            .split_once('?')
            .map(|(_, q)| {
                q.split('&').any(|kv| {
                    kv.split_once('=')
                        .map(|(k, _)| k.trim().eq_ignore_ascii_case("replicaSet"))
                        .unwrap_or(false)
                })
            })
            .unwrap_or(false);
        if has_rs_param {
            return (u.to_string(), String::new());
        }
        if u.contains('?') {
            let sep = if u.ends_with('?') || u.ends_with('&') {
                ""
            } else {
                "&"
            };
            return (format!("{u}{sep}replicaSet={encoded_rs}"), String::new());
        }
        let after_scheme = u.split_once("://").map(|(_, r)| r).unwrap_or(u);
        if after_scheme.contains('/') {
            return (format!("{u}?replicaSet={encoded_rs}"), String::new());
        }
        return (format!("{u}/?replicaSet={encoded_rs}"), String::new());
    }

    if !host.trim().is_empty() {
        let hosts_part = format_mongo_hosts_for_uri(host.trim(), port);
        let db_part = database.trim();
        let built = if db_part.is_empty() {
            format!("mongodb://{hosts_part}/?replicaSet={encoded_rs}")
        } else {
            format!(
                "mongodb://{hosts_part}/{}?replicaSet={encoded_rs}",
                percent_encode_query_val(db_part)
            )
        };
        return (built, String::new());
    }

    (uri.to_string(), host.to_string())
}

#[derive(Debug, Deserialize)]
struct MongoWireError {
    #[serde(default)]
    code: String,
    #[serde(default)]
    message: String,
}

#[derive(Debug, Deserialize)]
struct MongoWireResponse {
    #[serde(default)]
    id: String,
    ok: bool,
    #[serde(default)]
    result: serde_json::Value,
    #[serde(default)]
    error: Option<MongoWireError>,
}

struct MongoDaemonProcess {
    stdin: Mutex<ChildStdin>,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<Result<serde_json::Value, String>>>>>,
    next_req_id: AtomicU64,
    alive: Arc<AtomicBool>,
    _child: Mutex<Child>,
}

impl MongoDaemonProcess {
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
            .map_err(|e| format!("Failed to launch MongoDB daemon plugin: {e}"))?;
        let stdin = child.stdin.take().ok_or("Missing MongoDB daemon stdin")?;
        let stdout = child.stdout.take().ok_or("Missing MongoDB daemon stdout")?;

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
                let Ok(resp) = serde_json::from_str::<MongoWireResponse>(trimmed) else {
                    continue;
                };
                if resp.id.is_empty() {
                    continue;
                }
                if let Some(tx) = pending_reader.lock().await.remove(&resp.id) {
                    if resp.ok {
                        let _ = tx.send(Ok(resp.result));
                    } else {
                        let msg = match resp.error {
                            Some(err) if !err.message.is_empty() => {
                                if err.code.is_empty() {
                                    err.message
                                } else {
                                    format!("[{}] {}", err.code, err.message)
                                }
                            }
                            Some(err) if !err.code.is_empty() => err.code,
                            _ => "MongoDB operation failed".to_string(),
                        };
                        let _ = tx.send(Err(msg));
                    }
                }
            }
            alive_reader.store(false, Ordering::SeqCst);
            for (_, tx) in pending_reader.lock().await.drain() {
                let _ = tx.send(Err("MONGO_DAEMON_EXITED".into()));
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

    async fn shutdown(&self) {
        self.alive.store(false, Ordering::SeqCst);
        let _ = self._child.lock().await.kill().await;
    }

    async fn call(
        &self,
        op: &str,
        conn: &MongoConnWire,
        params: &serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        let seq = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let req_id = format!("mreq-{seq}");
        let (tx, rx) = oneshot::channel();
        self.pending.lock().await.insert(req_id.clone(), tx);

        let payload = serde_json::json!({
            "id": req_id,
            "op": op,
            "conn": conn,
            "params": params,
        });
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
            return Err(format!("MONGO_DAEMON_EXITED: {e}"));
        }

        match tokio::time::timeout(Duration::from_secs(30), rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => Err("MONGO_DAEMON_EXITED".into()),
            Err(_) => {
                self.pending.lock().await.remove(&req_id);
                Err("MongoDB operation timed out".into())
            }
        }
    }
}

struct CachedMongoSocks {
    ssh_session: u64,
    forward_id: i32,
    proxy_addr: String,
}

pub struct MongoDaemonManager {
    proc: Mutex<Option<Arc<MongoDaemonProcess>>>,
    socks_cache: Mutex<HashMap<String, CachedMongoSocks>>,
}

impl MongoDaemonManager {
    pub fn new() -> Self {
        Self {
            proc: Mutex::new(None),
            socks_cache: Mutex::new(HashMap::new()),
        }
    }

    pub async fn shutdown(&self) {
        if let Some(proc) = self.proc.lock().await.take() {
            proc.shutdown().await;
        }
    }

    async fn get_or_spawn(&self) -> Result<Arc<MongoDaemonProcess>, String> {
        let mut guard = self.proc.lock().await;
        if let Some(ref existing) = *guard {
            if existing.is_alive() {
                return Ok(Arc::clone(existing));
            }
            *guard = None;
        }
        let (_, bin_path, _) = resolve_plugin_binary("mongo")?;
        let spawned = MongoDaemonProcess::spawn(&bin_path).await?;
        *guard = Some(Arc::clone(&spawned));
        Ok(spawned)
    }

    async fn build_conn_wire(
        &self,
        profile: &ConnectionProfile,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        k8s: &Arc<K8sHost>,
    ) -> Result<MongoConnWire, String> {
        let password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();
        let raw_host = profile.host.trim();
        let mut uri = profile
            .options
            .get("mongoUri")
            .or_else(|| profile.options.get("uri"))
            .cloned()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                if raw_host.starts_with("mongodb://") || raw_host.starts_with("mongodb+srv://") {
                    raw_host.to_string()
                } else {
                    String::new()
                }
            });
        let mut host = if uri.is_empty() { raw_host.to_string() } else { String::new() };
        let mut port = if profile.port == 0 { 27017 } else { profile.port };
        let mut socks5_proxy = String::new();
        let mut tun_sni = String::new();

        let mut is_k8s_tunnel = false;
        if let Some((kh, kp)) = k8s
            .resolve_k8s_tunnel_for_profile(store, term_mgr, profile, 27017)
            .await?
        {
            is_k8s_tunnel = true;
            tun_sni = raw_host.to_string();
            uri.clear();
            host = kh;
            port = kp;
        } else if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let tid = profile.ssh_tunnel_profile_id.trim();
            let mut cache = self.socks_cache.lock().await;
            if let Some(existing) = cache.get(tid) {
                let alive = term_mgr
                    .list_forwards(existing.ssh_session)
                    .iter()
                    .any(|f| f.id == existing.forward_id && !f.stopping);
                if alive {
                    socks5_proxy = existing.proxy_addr.clone();
                } else {
                    cache.remove(tid);
                }
            }
            if socks5_proxy.is_empty() {
                let (sid, fid, addr) = term_mgr.acquire_ssh_socks5_proxy(tid).await?;
                cache.insert(
                    tid.to_string(),
                    CachedMongoSocks {
                        ssh_session: sid,
                        forward_id: fid,
                        proxy_addr: addr.clone(),
                    },
                );
                socks5_proxy = addr;
            }
        }

        let replica_set = profile
            .options
            .get("mongoReplicaSet")
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                profile
                    .options
                    .get("replicaSet")
                    .filter(|s| !s.trim().is_empty())
            })
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let mut direct_connection = None;
        if !is_k8s_tunnel && !replica_set.is_empty() {
            let (next_uri, next_host) = apply_replica_set_to_uri_or_host(
                &uri,
                &host,
                port,
                profile.database.trim(),
                &replica_set,
            );
            uri = next_uri;
            host = next_host;
            direct_connection = Some(false);
        }

        let tls_enabled = matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly" | "tls")
            || profile.options.get("tlsEnabled").is_some_and(|v| v == "true")
            || uri.starts_with("mongodb+srv://")
            || uri.contains("tls=true")
            || uri.contains("ssl=true");
        let insecure_skip_verify = profile.tls_mode == "encryptOnly"
            || profile
                .options
                .get("insecureSkipVerify")
                .is_some_and(|v| v == "true");
        let tls_server_name = profile
            .options
            .get("tlsServerName")
            .cloned()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(tun_sni);

        let auth_source = profile
            .options
            .get("mongoAuthSource")
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                profile
                    .options
                    .get("authSource")
                    .filter(|s| !s.trim().is_empty())
            })
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let auth_mechanism = profile
            .options
            .get("mongoAuthMechanism")
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                profile
                    .options
                    .get("authMechanism")
                    .filter(|s| !s.trim().is_empty())
            })
            .map(|s| s.trim().to_string())
            .unwrap_or_default();

        Ok(MongoConnWire {
            uri,
            host,
            port,
            username: profile.user.trim().to_string(),
            password,
            database: profile.database.trim().to_string(),
            auth_source,
            auth_mechanism,
            tls_enabled,
            ca_pem: profile.ca_pem.clone(),
            insecure_skip_verify,
            tls_server_name,
            socks5_proxy,
            direct_connection,
        })
    }

    pub async fn execute(
        &self,
        profile: &ConnectionProfile,
        op: &str,
        params: serde_json::Value,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        k8s: &Arc<K8sHost>,
    ) -> Result<serde_json::Value, String> {
        let conn = self.build_conn_wire(profile, store, term_mgr, k8s).await?;
        let is_read = matches!(
            op.trim(),
            "ping"
                | "serverStatus"
                | "serverOverview"
                | "listDatabases"
                | "listCollections"
                | "find"
                | "count"
                | "aggregate"
                | "listIndexes"
                | "collectionStats"
                | "explainFind"
        );
        let proc = self.get_or_spawn().await?;
        match proc.call(op.trim(), &conn, &params).await {
            Ok(res) => Ok(res),
            Err(e) if e.starts_with("MONGO_DAEMON_EXITED") && is_read => {
                let restarted = self.get_or_spawn().await?;
                restarted.call(op.trim(), &conn, &params).await
            }
            Err(e) => Err(e),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_apply_replica_set_to_uri_or_host() {
        // 1. Existing URI without query params -> appends ?replicaSet=rs0
        let (u1, h1) = apply_replica_set_to_uri_or_host(
            "mongodb://n1:27017,n2:27017/appdb",
            "",
            27017,
            "appdb",
            "rs0",
        );
        assert_eq!(u1, "mongodb://n1:27017,n2:27017/appdb?replicaSet=rs0");
        assert!(h1.is_empty());

        // 2. Existing URI with query params -> appends &replicaSet=rs-prod
        let (u2, _) = apply_replica_set_to_uri_or_host(
            "mongodb://n1:27017/admin?authSource=admin",
            "",
            27017,
            "admin",
            "rs-prod",
        );
        assert_eq!(
            u2,
            "mongodb://n1:27017/admin?authSource=admin&replicaSet=rs-prod"
        );

        // 3. Existing URI already has replicaSet= -> does not duplicate
        let (u3, _) = apply_replica_set_to_uri_or_host(
            "mongodb://n1:27017/admin?replicaSet=existingRs",
            "",
            27017,
            "admin",
            "rs0",
        );
        assert_eq!(u3, "mongodb://n1:27017/admin?replicaSet=existingRs");

        // 4. Host + port + replicaSet without explicit URI -> builds URI
        let (u4, h4) =
            apply_replica_set_to_uri_or_host("", "10.0.0.1, 10.0.0.2:27018", 27017, "orders", "rs0");
        assert_eq!(
            u4,
            "mongodb://10.0.0.1:27017,10.0.0.2:27018/orders?replicaSet=rs0"
        );
        assert!(h4.is_empty());
    }
}
