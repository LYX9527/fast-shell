//! Subprocess Wire Framing & Multiplexed JSON-Lines Transport for `fastshell-plugin-kafka --daemon`.

use crate::proc_util::configure_background_tokio_command;
use crate::services_host::format_kafka_error;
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
pub(super) struct DaemonConnParams {
    pub bootstrap: String,
    pub protocol: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub mechanism: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub username: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub password: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub ca_pem: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub pkcs12_path: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub tls_server_name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub socks5_proxy: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub schema_registry_url: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub schema_registry_username: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub schema_registry_password: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub schema_registry_bearer_token: String,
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

pub(super) struct KafkaDaemonProcess {
    stdin: Mutex<ChildStdin>,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<Result<serde_json::Value, String>>>>>,
    next_req_id: AtomicU64,
    alive: Arc<AtomicBool>,
    _child: Mutex<Child>,
}

impl KafkaDaemonProcess {
    pub(super) async fn spawn(bin_path: &Path) -> Result<Arc<Self>, String> {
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

    pub(super) fn is_alive(&self) -> bool {
        self.alive.load(Ordering::SeqCst)
    }

    pub(super) async fn shutdown(&self) {
        self.alive.store(false, Ordering::SeqCst);
        let _ = self._child.lock().await.kill().await;
    }

    pub(super) async fn call(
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
