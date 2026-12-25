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
}

fn is_zero_u16(v: &u16) -> bool {
    *v == 0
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

        if let Some((kh, kp)) = k8s
            .resolve_k8s_tunnel_for_profile(store, term_mgr, profile, 27017)
            .await?
        {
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

        Ok(MongoConnWire {
            uri,
            host,
            port,
            username: profile.user.trim().to_string(),
            password,
            database: profile.database.trim().to_string(),
            auth_source: profile.options.get("authSource").cloned().unwrap_or_default(),
            auth_mechanism: profile.options.get("authMechanism").cloned().unwrap_or_default(),
            tls_enabled,
            ca_pem: profile.ca_pem.clone(),
            insecure_skip_verify,
            tls_server_name,
            socks5_proxy,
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
