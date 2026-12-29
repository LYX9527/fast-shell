use super::{locate_plugin_binary, PluginError, PluginErrorCode, DUCKDB_PLUGIN_PROTOCOL};
use serde::Deserialize;
use serde_json::value::RawValue;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DaemonReply {
    #[serde(default)]
    request_id: u64,
    ok: bool,
    #[serde(default)]
    data: Option<Box<RawValue>>,
    #[serde(default)]
    error: Option<String>,
    #[serde(default)]
    code: Option<String>,
}

pub(crate) enum RequestError {
    /// Transport failure: the daemon died / pipe broke. State in that process is gone.
    Transport(String),
    /// Daemon answered `ok:false`.
    Daemon { code: String, message: String },
}

pub(crate) struct Worker {
    pub(crate) child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    next_id: u64,
}

impl Worker {
    pub(crate) fn spawn() -> Result<Self, PluginError> {
        let bin = locate_plugin_binary()?;
        let mut cmd = Command::new(&bin);
        cmd.arg("--daemon")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        let mut child = cmd.spawn().map_err(|e| {
            PluginError::new(
                PluginErrorCode::Io,
                format!("无法启动 DuckDB 插件进程 {}: {e}", bin.display()),
            )
        })?;
        let stdin = child.stdin.take();
        let Some(stdout) = child.stdout.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(PluginError::new(
                PluginErrorCode::Io,
                "DuckDB plugin stdout unavailable",
            ));
        };
        let mut worker = Worker {
            child,
            stdin,
            stdout: BufReader::with_capacity(1 << 20, stdout),
            next_id: 0,
        };
        // Protocol handshake.
        match worker.request("ping", None, None) {
            Ok(Some(data)) => {
                let v: serde_json::Value = serde_json::from_str(data.get()).unwrap_or_default();
                let proto = v.get("protocol").and_then(|p| p.as_u64()).unwrap_or(0);
                if proto != u64::from(DUCKDB_PLUGIN_PROTOCOL) {
                    return Err(PluginError::new(
                        PluginErrorCode::Invalid,
                        format!(
                            "DuckDB 插件协议版本不兼容：插件 protocol {proto}，当前应用需要 {DUCKDB_PLUGIN_PROTOCOL}"
                        ),
                    ));
                }
                Ok(worker)
            }
            Ok(None) => Err(PluginError::new(
                PluginErrorCode::Io,
                "DuckDB plugin handshake returned no data",
            )),
            Err(RequestError::Transport(m)) => Err(PluginError::new(
                PluginErrorCode::Io,
                format!("DuckDB plugin handshake failed: {m}"),
            )),
            Err(RequestError::Daemon { code, message }) => Err(PluginError::new(
                PluginErrorCode::Io,
                format!("DuckDB plugin handshake rejected ({code}): {message}"),
            )),
        }
    }

    pub(crate) fn request(
        &mut self,
        op: &str,
        session_id: Option<&str>,
        payload_json: Option<&str>,
    ) -> Result<Option<Box<RawValue>>, RequestError> {
        self.next_id += 1;
        let rid = self.next_id;
        let mut line = String::with_capacity(64 + payload_json.map_or(0, str::len));
        line.push_str(&format!("{{\"requestId\":{rid},\"op\":\"{op}\""));
        if let Some(sid) = session_id {
            line.push_str(",\"sessionId\":");
            line.push_str(&serde_json::Value::String(sid.to_string()).to_string());
        }
        if let Some(p) = payload_json {
            line.push_str(",\"payload\":");
            line.push_str(p);
        }
        line.push_str("}\n");

        let Some(stdin) = self.stdin.as_mut() else {
            return Err(RequestError::Transport(
                "daemon stdin already closed".into(),
            ));
        };
        stdin
            .write_all(line.as_bytes())
            .and_then(|_| stdin.flush())
            .map_err(|e| RequestError::Transport(format!("write to DuckDB plugin failed: {e}")))?;

        loop {
            let mut resp = String::new();
            let n = self
                .stdout
                .read_line(&mut resp)
                .map_err(|e| RequestError::Transport(format!("read from DuckDB plugin failed: {e}")))?;
            if n == 0 {
                let status = self
                    .child
                    .try_wait()
                    .ok()
                    .flatten()
                    .map(|s| s.to_string())
                    .unwrap_or_else(|| "pipe closed".into());
                return Err(RequestError::Transport(format!(
                    "DuckDB plugin process exited ({status})"
                )));
            }
            let trimmed = resp.trim();
            if trimmed.is_empty() {
                continue;
            }
            let reply: DaemonReply = serde_json::from_str(trimmed).map_err(|e| {
                RequestError::Transport(format!("DuckDB plugin sent malformed response: {e}"))
            })?;
            if reply.request_id != rid && reply.request_id != 0 {
                // Stale reply from an abandoned request; skip.
                continue;
            }
            return if reply.ok {
                Ok(reply.data)
            } else {
                Err(RequestError::Daemon {
                    code: reply.code.unwrap_or_else(|| "DAEMON_ERROR".into()),
                    message: reply.error.unwrap_or_else(|| "DuckDB plugin error".into()),
                })
            };
        }
    }

    /// Graceful shutdown: close stdin (daemon exits on EOF), then reap; kill after a short grace.
    pub(crate) fn shutdown(mut self) {
        drop(self.stdin.take());
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(10))
                }
                _ => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }

    pub(crate) fn kill(mut self) {
        drop(self.stdin.take());
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub(crate) fn daemon_error_to_string(code: &str, message: &str) -> String {
    if code.is_empty() || code == "DAEMON_ERROR" || code == "QUERY_FAILED" {
        message.to_string()
    } else {
        format!("{code}: {message}")
    }
}
