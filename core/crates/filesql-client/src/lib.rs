//! `fastshell-filesql-client`: zero-C++ client for the on-demand DuckDB federated SQL plugin
//! (`duckdb.fsplugin`, protocol `1`, executable `bin/fastshell-plugin-duckdb`).
//!
//! The heavy DuckDB engine runs out-of-process as `fastshell-plugin-duckdb --daemon`, speaking
//! NDJSON over stdin/stdout. This crate locates + verifies the plugin bundle, lazily spawns a small
//! pool of daemon processes, pins every logical session to one daemon, transparently restarts a
//! daemon that died, and maps every failure to a structured error code:
//!
//! - `DUCKDB_PLUGIN_NOT_INSTALLED` — no plugin bundle found in any search location
//! - `DUCKDB_PLUGIN_INVALID`       — a bundle exists but its manifest / size / sha256 / protocol is wrong
//! - `DUCKDB_PLUGIN_CRASHED`       — the daemon exited mid-request (auto-restarted; session tables reset)
//! - `DUCKDB_PLUGIN_IO`            — the daemon could not be spawned or spoke garbage
//!
//! Plugin lookup order:
//! 1. `FASTSHELL_DUCKDB_PLUGIN_BIN` (direct path to an executable; used by tests / dev builds)
//! 2. App bundle / install dir: `<App>.app/Contents/Resources/Plugins/duckdb.fsplugin`,
//!    `<exe_dir>/Plugins/duckdb.fsplugin`, `<exe_dir>/resources/Plugins/duckdb.fsplugin`, plus any
//!    directory registered with [`register_plugin_search_dir`]
//! 3. User data dir: `$FASTSHELL_APP_DATA_DIR/Plugins`, then
//!    macOS `~/Library/Application Support/com.fastshell.workbench/Plugins`,
//!    Windows `%APPDATA%\com.fastshell.workbench\Plugins`,
//!    Linux `${XDG_DATA_HOME:-~/.local/share}/com.fastshell.workbench/Plugins`

use serde::Deserialize;
use serde_json::value::RawValue;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

pub const DUCKDB_PLUGIN_ID: &str = "duckdb";
pub const DUCKDB_PLUGIN_PROTOCOL: u32 = 1;
pub const DUCKDB_PLUGIN_BUNDLE_DIR: &str = "duckdb.fsplugin";
pub const DUCKDB_PLUGIN_BIN_ENV: &str = "FASTSHELL_DUCKDB_PLUGIN_BIN";
pub const DUCKDB_PLUGIN_WORKERS_ENV: &str = "FASTSHELL_DUCKDB_PLUGIN_WORKERS";
pub const APP_IDENTIFIER: &str = "com.fastshell.workbench";
/// Default number of UI preview rows (mirrors `fastshell_filesql::DEFAULT_PREVIEW_MAX_ROWS`).
pub const DEFAULT_PREVIEW_MAX_ROWS: usize = 5_000;

const MAX_MANIFEST_BYTES: u64 = 8 * 1024;
const MAX_BINARY_BYTES: u64 = 160 * 1024 * 1024;

#[cfg(windows)]
pub const DUCKDB_PLUGIN_BIN_NAME: &str = "fastshell-plugin-duckdb.exe";
#[cfg(not(windows))]
pub const DUCKDB_PLUGIN_BIN_NAME: &str = "fastshell-plugin-duckdb";

// ============================================================================
// Errors
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PluginErrorCode {
    NotInstalled,
    Invalid,
    Crashed,
    Io,
}

impl PluginErrorCode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NotInstalled => "DUCKDB_PLUGIN_NOT_INSTALLED",
            Self::Invalid => "DUCKDB_PLUGIN_INVALID",
            Self::Crashed => "DUCKDB_PLUGIN_CRASHED",
            Self::Io => "DUCKDB_PLUGIN_IO",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginError {
    pub code: PluginErrorCode,
    pub message: String,
}

impl PluginError {
    fn new(code: PluginErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    fn not_installed() -> Self {
        Self::new(
            PluginErrorCode::NotInstalled,
            "DuckDB 跨源联邦 SQL 插件 (duckdb.fsplugin) 未安装：请在「插件/驱动中心」在线安装或离线导入 \
             FastShell-Plugin-duckdb 插件包后重试。(DuckDB federated SQL plugin is not installed.)",
        )
    }

    /// Structured JSON envelope used by the C-FFI / Tauri layers:
    /// `{"ok":false,"code":"DUCKDB_PLUGIN_NOT_INSTALLED","error":"..."}`.
    pub fn to_envelope_json(&self) -> String {
        serde_json::json!({
            "ok": false,
            "code": self.code.as_str(),
            "error": self.message,
        })
        .to_string()
    }
}

impl fmt::Display for PluginError {
    /// `"<CODE>: <message>"` — hosts surface this string verbatim so UIs can match the code prefix.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}

impl std::error::Error for PluginError {}

impl From<PluginError> for String {
    fn from(e: PluginError) -> Self {
        e.to_string()
    }
}

// ============================================================================
// Plugin discovery & verification
// ============================================================================

#[derive(Debug, Deserialize)]
struct PluginManifest {
    id: String,
    #[serde(rename = "protocol")]
    protocol: u32,
    executable: String,
    size: u64,
    sha256: String,
}

fn extra_dirs() -> &'static Mutex<Vec<PathBuf>> {
    static EXTRA: OnceLock<Mutex<Vec<PathBuf>>> = OnceLock::new();
    EXTRA.get_or_init(|| Mutex::new(Vec::new()))
}

/// Registers an additional `Plugins` root (e.g. the Tauri resource dir) searched after the
/// built-in app bundle locations and before the user data directory.
pub fn register_plugin_search_dir(plugins_root: impl Into<PathBuf>) {
    let root = plugins_root.into();
    if let Ok(mut g) = extra_dirs().lock() {
        if !g.contains(&root) {
            g.push(root);
        }
    }
}

fn push_unique(out: &mut Vec<PathBuf>, p: PathBuf) {
    if !out.contains(&p) {
        out.push(p);
    }
}

/// Bundled (`Contents/Resources/Plugins`, `<exe_dir>/Plugins`, ...) plugin roots.
pub fn bundled_plugin_roots() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        let exe = fs::canonicalize(&exe).unwrap_or(exe);
        // `X.app/Contents/{MacOS,Helpers}/<bin>` -> `X.app/Contents/Resources/Plugins`
        for anc in exe.ancestors().skip(1) {
            if anc.file_name().is_some_and(|n| n == "Contents")
                && anc
                    .parent()
                    .and_then(|p| p.extension())
                    .is_some_and(|e| e == "app")
            {
                push_unique(&mut out, anc.join("Resources").join("Plugins"));
                break;
            }
        }
        if let Some(exe_dir) = exe.parent() {
            push_unique(&mut out, exe_dir.join("Plugins"));
            push_unique(&mut out, exe_dir.join("resources").join("Plugins"));
        }
    }
    if let Ok(g) = extra_dirs().lock() {
        for d in g.iter() {
            push_unique(&mut out, d.clone());
        }
    }
    out
}

/// User-installed plugin roots (`.../com.fastshell.workbench/Plugins`).
pub fn user_plugin_roots() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Ok(dir) = std::env::var("FASTSHELL_APP_DATA_DIR") {
        if !dir.trim().is_empty() {
            push_unique(&mut out, PathBuf::from(dir.trim()).join("Plugins"));
        }
    }
    if let Some(default_root) = default_user_plugins_root() {
        push_unique(&mut out, default_root);
    }
    out
}

/// Platform default user plugin root (ignores `FASTSHELL_APP_DATA_DIR`).
pub fn default_user_plugins_root() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let home = std::env::var_os("HOME")?;
        Some(
            PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join(APP_IDENTIFIER)
                .join("Plugins"),
        )
    }
    #[cfg(windows)]
    {
        let appdata = std::env::var_os("APPDATA")?;
        Some(PathBuf::from(appdata).join(APP_IDENTIFIER).join("Plugins"))
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let base = std::env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local").join("share")))?;
        Some(base.join(APP_IDENTIFIER).join("Plugins"))
    }
}

/// Every candidate `duckdb.fsplugin` bundle directory, in lookup priority order.
pub fn candidate_bundle_dirs() -> Vec<PathBuf> {
    bundled_plugin_roots()
        .into_iter()
        .chain(user_plugin_roots())
        .map(|root| root.join(DUCKDB_PLUGIN_BUNDLE_DIR))
        .collect()
}

fn sha256_file_hex(path: &Path) -> std::io::Result<String> {
    let mut f = fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest.iter() {
        hex.push_str(&format!("{b:02x}"));
    }
    Ok(hex)
}

type VerifyCacheKey = (PathBuf, u64, Option<SystemTime>);

fn verify_cache() -> &'static Mutex<HashSet<VerifyCacheKey>> {
    static CACHE: OnceLock<Mutex<HashSet<VerifyCacheKey>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashSet::new()))
}

/// Verifies a `duckdb.fsplugin` bundle (`manifest.json` id / protocol / executable / size / sha256)
/// and returns the verified executable path.
pub fn verify_bundle_dir(bundle_dir: &Path) -> Result<PathBuf, PluginError> {
    let invalid = |m: String| PluginError::new(PluginErrorCode::Invalid, m);
    let manifest_path = bundle_dir.join("manifest.json");
    let mmeta = fs::symlink_metadata(&manifest_path)
        .map_err(|e| invalid(format!("{}: missing manifest.json ({e})", bundle_dir.display())))?;
    if !mmeta.is_file() || mmeta.len() > MAX_MANIFEST_BYTES {
        return Err(invalid(format!("{}: manifest.json is not a regular small file", bundle_dir.display())));
    }
    let raw = fs::read_to_string(&manifest_path)
        .map_err(|e| invalid(format!("{}: unreadable manifest.json ({e})", bundle_dir.display())))?;
    let manifest: PluginManifest = serde_json::from_str(&raw)
        .map_err(|e| invalid(format!("{}: malformed manifest.json ({e})", bundle_dir.display())))?;
    if manifest.id != DUCKDB_PLUGIN_ID {
        return Err(invalid(format!("manifest id `{}` is not `{DUCKDB_PLUGIN_ID}`", manifest.id)));
    }
    if manifest.protocol != DUCKDB_PLUGIN_PROTOCOL {
        return Err(invalid(format!(
            "DuckDB 插件协议版本不兼容：插件 protocol {}，当前应用需要 {DUCKDB_PLUGIN_PROTOCOL}，请更新插件。",
            manifest.protocol
        )));
    }
    let expected_exec = format!("bin/{DUCKDB_PLUGIN_BIN_NAME}");
    if manifest.executable.replace('\\', "/") != expected_exec {
        return Err(invalid(format!(
            "manifest executable `{}` (expected `{expected_exec}`)",
            manifest.executable
        )));
    }
    let bin = bundle_dir.join("bin").join(DUCKDB_PLUGIN_BIN_NAME);
    let bmeta = fs::symlink_metadata(&bin)
        .map_err(|e| invalid(format!("{}: missing plugin executable ({e})", bin.display())))?;
    if !bmeta.is_file() {
        return Err(invalid(format!("{}: plugin executable is not a regular file", bin.display())));
    }
    if bmeta.len() == 0 || bmeta.len() > MAX_BINARY_BYTES || bmeta.len() != manifest.size {
        return Err(invalid(format!(
            "{}: size {} does not match manifest size {}",
            bin.display(),
            bmeta.len(),
            manifest.size
        )));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if bmeta.permissions().mode() & 0o111 == 0 {
            return Err(invalid(format!("{}: plugin binary is not executable", bin.display())));
        }
    }
    let key: VerifyCacheKey = (bin.clone(), bmeta.len(), bmeta.modified().ok());
    if verify_cache().lock().map(|g| g.contains(&key)).unwrap_or(false) {
        return Ok(bin);
    }
    let actual = sha256_file_hex(&bin)
        .map_err(|e| invalid(format!("{}: cannot hash plugin binary ({e})", bin.display())))?;
    if !actual.eq_ignore_ascii_case(manifest.sha256.trim()) {
        return Err(invalid(format!(
            "{}: sha256 mismatch (manifest {}, actual {actual})",
            bin.display(),
            manifest.sha256.trim()
        )));
    }
    if let Ok(mut g) = verify_cache().lock() {
        g.insert(key);
    }
    Ok(bin)
}

/// Resolves the verified `fastshell-plugin-duckdb` executable (re-evaluated on every spawn so a
/// freshly installed / imported plugin works immediately without restarting the host).
pub fn locate_plugin_binary() -> Result<PathBuf, PluginError> {
    if let Ok(raw) = std::env::var(DUCKDB_PLUGIN_BIN_ENV) {
        let p = PathBuf::from(raw.trim());
        if !raw.trim().is_empty() {
            return if p.is_file() {
                Ok(p)
            } else {
                Err(PluginError::new(
                    PluginErrorCode::NotInstalled,
                    format!("{DUCKDB_PLUGIN_BIN_ENV}={} does not point to a file", p.display()),
                ))
            };
        }
    }
    let mut first_invalid: Option<PluginError> = None;
    for dir in candidate_bundle_dirs() {
        if !dir.exists() {
            continue;
        }
        match verify_bundle_dir(&dir) {
            Ok(bin) => return Ok(bin),
            Err(e) => {
                if first_invalid.is_none() {
                    first_invalid = Some(e);
                }
            }
        }
    }
    Err(first_invalid.unwrap_or_else(PluginError::not_installed))
}

/// Lightweight status probe for UIs / `fs status` (no process is spawned).
#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DuckdbPluginStatus {
    pub installed: bool,
    pub path: Option<String>,
    pub code: Option<String>,
    pub error: Option<String>,
    pub protocol: u32,
}

pub fn plugin_status() -> DuckdbPluginStatus {
    match locate_plugin_binary() {
        Ok(p) => DuckdbPluginStatus {
            installed: true,
            path: Some(p.to_string_lossy().into_owned()),
            code: None,
            error: None,
            protocol: DUCKDB_PLUGIN_PROTOCOL,
        },
        Err(e) => DuckdbPluginStatus {
            installed: false,
            path: None,
            code: Some(e.code.as_str().to_string()),
            error: Some(e.message),
            protocol: DUCKDB_PLUGIN_PROTOCOL,
        },
    }
}

// ============================================================================
// Daemon process wrapper
// ============================================================================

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

enum RequestError {
    /// Transport failure: the daemon died / pipe broke. State in that process is gone.
    Transport(String),
    /// Daemon answered `ok:false`.
    Daemon { code: String, message: String },
}

struct Worker {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    next_id: u64,
}

impl Worker {
    fn spawn() -> Result<Self, PluginError> {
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
            return Err(PluginError::new(PluginErrorCode::Io, "DuckDB plugin stdout unavailable"));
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
            Ok(None) => Err(PluginError::new(PluginErrorCode::Io, "DuckDB plugin handshake returned no data")),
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

    fn request(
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
            return Err(RequestError::Transport("daemon stdin already closed".into()));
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
                return Err(RequestError::Transport(format!("DuckDB plugin process exited ({status})")));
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
    fn shutdown(mut self) {
        drop(self.stdin.take());
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            match self.child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
                _ => break,
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }

    fn kill(mut self) {
        drop(self.stdin.take());
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn daemon_error_to_string(code: &str, message: &str) -> String {
    if code.is_empty() || code == "DAEMON_ERROR" || code == "QUERY_FAILED" {
        message.to_string()
    } else {
        format!("{code}: {message}")
    }
}

// ============================================================================
// Pooled client
// ============================================================================

#[derive(Default)]
struct Slot {
    worker: Option<Worker>,
    /// Sessions actually opened inside the current `worker` process.
    opened: HashSet<String>,
}

impl Slot {
    fn ensure_worker(&mut self) -> Result<&mut Worker, PluginError> {
        if self.worker.is_none() {
            self.opened.clear();
            self.worker = Some(Worker::spawn()?);
        }
        Ok(self.worker.as_mut().expect("worker just ensured"))
    }

    fn drop_worker(&mut self, graceful: bool) {
        self.opened.clear();
        if let Some(w) = self.worker.take() {
            if graceful {
                w.shutdown();
            } else {
                w.kill();
            }
        }
    }
}

#[derive(Default)]
struct PoolState {
    slots: Vec<Arc<Mutex<Slot>>>,
    /// Number of logical sessions assigned to each slot.
    counts: Vec<usize>,
    assignment: HashMap<String, usize>,
}

/// Pooled, auto-restarting client for `fastshell-plugin-duckdb --daemon` processes.
pub struct DuckdbPluginClient {
    state: Mutex<PoolState>,
    max_workers: usize,
}

static SESSION_SEQ: AtomicU64 = AtomicU64::new(1);

impl Default for DuckdbPluginClient {
    fn default() -> Self {
        Self::new()
    }
}

impl DuckdbPluginClient {
    pub fn new() -> Self {
        let max_workers = std::env::var(DUCKDB_PLUGIN_WORKERS_ENV)
            .ok()
            .and_then(|v| v.trim().parse::<usize>().ok())
            .unwrap_or(2)
            .clamp(1, 8);
        Self {
            state: Mutex::new(PoolState::default()),
            max_workers,
        }
    }

    pub fn global() -> &'static DuckdbPluginClient {
        static GLOBAL: OnceLock<DuckdbPluginClient> = OnceLock::new();
        GLOBAL.get_or_init(DuckdbPluginClient::new)
    }

    /// Generates a fresh unique logical session id (no process is spawned yet).
    pub fn new_session_id(prefix: &str) -> String {
        format!(
            "{prefix}-{}-{}",
            std::process::id(),
            SESSION_SEQ.fetch_add(1, Ordering::Relaxed)
        )
    }

    fn slot_for(&self, key: &str) -> Arc<Mutex<Slot>> {
        let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(&idx) = st.assignment.get(key) {
            return Arc::clone(&st.slots[idx]);
        }
        let idx = match st
            .counts
            .iter()
            .enumerate()
            .min_by_key(|(_, c)| **c)
            .map(|(i, c)| (i, *c))
        {
            Some((i, 0)) => i,
            Some((i, _)) if st.slots.len() >= self.max_workers => i,
            _ => {
                st.slots.push(Arc::new(Mutex::new(Slot::default())));
                st.counts.push(0);
                st.slots.len() - 1
            }
        };
        st.counts[idx] += 1;
        st.assignment.insert(key.to_string(), idx);
        Arc::clone(&st.slots[idx])
    }

    fn assigned_count_for_slot(&self, slot: &Arc<Mutex<Slot>>) -> usize {
        let st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        st.slots
            .iter()
            .position(|s| Arc::ptr_eq(s, slot))
            .map(|i| st.counts[i])
            .unwrap_or(0)
    }

    /// Ensures logical session `key` exists inside a running daemon (spawning one if needed).
    pub fn ensure_session(&self, key: &str) -> Result<(), PluginError> {
        let slot = self.slot_for(key);
        let mut g = slot.lock().unwrap_or_else(|p| p.into_inner());
        Self::open_in_slot(&mut g, key, true)
    }

    fn open_in_slot(g: &mut Slot, key: &str, allow_retry: bool) -> Result<(), PluginError> {
        if g.worker.is_some() && g.opened.contains(key) {
            return Ok(());
        }
        let worker = g.ensure_worker()?;
        match worker.request("session_open", Some(key), None) {
            Ok(_) => {
                g.opened.insert(key.to_string());
                Ok(())
            }
            Err(RequestError::Transport(m)) => {
                g.drop_worker(false);
                if allow_retry {
                    Self::open_in_slot(g, key, false)
                } else {
                    Err(PluginError::new(PluginErrorCode::Crashed, m))
                }
            }
            Err(RequestError::Daemon { code, message }) => Err(PluginError::new(
                PluginErrorCode::Io,
                daemon_error_to_string(&code, &message),
            )),
        }
    }

    /// Executes one session RPC (`{"op":"mountFile",...}` / `query` / `listTables` / ...) and returns
    /// the inner session envelope JSON (`{"ok":true,"data":...}` or `{"ok":false,"error":"..."}`).
    pub fn session_call_raw(&self, key: &str, request_json: &str) -> Result<String, PluginError> {
        // Validate + normalize so the request can never break NDJSON framing.
        let payload: &RawValue = serde_json::from_str(request_json).map_err(|e| {
            PluginError::new(PluginErrorCode::Io, format!("Invalid FileSQL RPC payload: {e}"))
        })?;
        let payload_str = if payload.get().contains(['\n', '\r']) {
            payload.get().replace(['\n', '\r'], " ")
        } else {
            payload.get().to_string()
        };

        let slot = self.slot_for(key);
        let mut g = slot.lock().unwrap_or_else(|p| p.into_inner());
        let mut attempt = 0;
        loop {
            attempt += 1;
            let had_state = g.worker.is_some() && g.opened.contains(key);
            Self::open_in_slot(&mut g, key, true)?;
            let worker = g.worker.as_mut().expect("worker ensured by open_in_slot");
            match worker.request("session_call", Some(key), Some(&payload_str)) {
                Ok(Some(raw)) => return Ok(raw.get().to_string()),
                Ok(None) => {
                    return Err(PluginError::new(PluginErrorCode::Io, "DuckDB plugin returned an empty reply"))
                }
                Err(RequestError::Transport(m)) => {
                    g.drop_worker(false);
                    if !had_state && attempt == 1 {
                        // Nothing was lost (e.g. idle daemon exited): respawn transparently once.
                        continue;
                    }
                    return Err(PluginError::new(
                        PluginErrorCode::Crashed,
                        format!(
                            "DuckDB 插件进程异常退出，已自动重启；本会话已挂载的表已重置，请重新挂载数据源后重试。({m})"
                        ),
                    ));
                }
                Err(RequestError::Daemon { code, message }) if code == "UNKNOWN_SESSION" && attempt == 1 => {
                    g.opened.remove(key);
                    let _ = message;
                    continue;
                }
                Err(RequestError::Daemon { code, message }) => {
                    return Err(PluginError::new(
                        PluginErrorCode::Io,
                        daemon_error_to_string(&code, &message),
                    ))
                }
            }
        }
    }

    /// Convenience wrapper returning the envelope's `data` (or `Err("<msg>")` / `Err("<CODE>: <msg>")`).
    pub fn session_call_value(
        &self,
        key: &str,
        request: &serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        let raw = self.session_call_raw(key, &request.to_string())?;
        let mut env: serde_json::Value =
            serde_json::from_str(&raw).map_err(|e| format!("Malformed DuckDB plugin envelope: {e}"))?;
        if env.get("ok").and_then(|v| v.as_bool()) == Some(true) {
            Ok(env
                .get_mut("data")
                .map(serde_json::Value::take)
                .unwrap_or(serde_json::Value::Null))
        } else {
            Err(env
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("DuckDB plugin error")
                .to_string())
        }
    }

    /// Closes logical session `key`. When its daemon has no sessions left, the daemon exits and
    /// returns all of its memory to the OS. Returns whether the session existed.
    pub fn close_session(&self, key: &str) -> bool {
        let slot = {
            let mut st = self.state.lock().unwrap_or_else(|p| p.into_inner());
            let Some(idx) = st.assignment.remove(key) else {
                return false;
            };
            st.counts[idx] = st.counts[idx].saturating_sub(1);
            Arc::clone(&st.slots[idx])
        };
        let mut g = slot.lock().unwrap_or_else(|p| p.into_inner());
        if g.opened.remove(key) {
            if let Some(w) = g.worker.as_mut() {
                if w.request("session_close", Some(key), None).is_err() {
                    g.drop_worker(false);
                }
            }
        }
        if self.assigned_count_for_slot(&slot) == 0 {
            g.drop_worker(true);
        }
        true
    }

    /// Ad-hoc read-only query over local files in a short-lived dedicated daemon
    /// (used by `fs filesql query` / MCP `filesql.query`).
    pub fn one_shot_query(
        &self,
        files: &[String],
        sql: &str,
        max_rows: Option<usize>,
    ) -> Result<serde_json::Value, String> {
        let payload = serde_json::json!({ "files": files, "sql": sql, "maxRows": max_rows }).to_string();
        let mut worker = Worker::spawn()?;
        let res = worker.request("one_shot_query", None, Some(&payload));
        match res {
            Ok(Some(raw)) => {
                worker.shutdown();
                serde_json::from_str(raw.get()).map_err(|e| format!("Malformed DuckDB result: {e}"))
            }
            Ok(None) => {
                worker.shutdown();
                Err("DuckDB plugin returned an empty result".into())
            }
            Err(RequestError::Daemon { code, message }) => {
                worker.shutdown();
                Err(daemon_error_to_string(&code, &message))
            }
            Err(RequestError::Transport(m)) => {
                worker.kill();
                Err(PluginError::new(PluginErrorCode::Crashed, m).to_string())
            }
        }
    }

    /// Spawns a throwaway daemon and returns its `ping` handshake JSON.
    pub fn ping(&self) -> Result<serde_json::Value, PluginError> {
        let mut worker = Worker::spawn()?;
        let res = worker.request("ping", None, None);
        worker.shutdown();
        match res {
            Ok(Some(raw)) => serde_json::from_str(raw.get())
                .map_err(|e| PluginError::new(PluginErrorCode::Io, e.to_string())),
            Ok(None) => Ok(serde_json::Value::Null),
            Err(RequestError::Transport(m)) => Err(PluginError::new(PluginErrorCode::Crashed, m)),
            Err(RequestError::Daemon { code, message }) => Err(PluginError::new(
                PluginErrorCode::Io,
                daemon_error_to_string(&code, &message),
            )),
        }
    }

    /// Number of live daemon processes currently held by the pool (diagnostics / tests).
    pub fn live_worker_count(&self) -> usize {
        let slots: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|p| p.into_inner());
            st.slots.iter().map(Arc::clone).collect()
        };
        slots
            .iter()
            .filter(|s| s.lock().map(|g| g.worker.is_some()).unwrap_or(false))
            .count()
    }

    /// Gracefully stops every pooled daemon (e.g. before uninstalling / replacing the plugin binary).
    /// Logical sessions stay registered; the next call respawns a daemon with empty session state.
    pub fn shutdown_all(&self) {
        let slots: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|p| p.into_inner());
            st.slots.iter().map(Arc::clone).collect()
        };
        for s in slots {
            let mut g = s.lock().unwrap_or_else(|p| p.into_inner());
            g.drop_worker(true);
        }
    }

    /// Test hook: forcibly kills every daemon (simulates a crash) without touching session bookkeeping.
    #[doc(hidden)]
    pub fn debug_kill_all_workers(&self) {
        let slots: Vec<_> = {
            let st = self.state.lock().unwrap_or_else(|p| p.into_inner());
            st.slots.iter().map(Arc::clone).collect()
        };
        for s in slots {
            if let Ok(mut g) = s.lock() {
                if let Some(w) = g.worker.as_mut() {
                    let _ = w.child.kill();
                    let _ = w.child.wait();
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "fastshell-filesql-client-{tag}-{}-{}",
            std::process::id(),
            SESSION_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn write_bundle(root: &Path, id: &str, protocol: u32, tamper: bool) -> PathBuf {
        let bundle = root.join(DUCKDB_PLUGIN_BUNDLE_DIR);
        fs::create_dir_all(bundle.join("bin")).unwrap();
        let bin = bundle.join("bin").join(DUCKDB_PLUGIN_BIN_NAME);
        let body = b"#!/bin/sh\necho fake\n";
        fs::write(&bin, body).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&bin, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let sha = sha256_file_hex(&bin).unwrap();
        let sha = if tamper { "00".repeat(32) } else { sha };
        fs::write(
            bundle.join("manifest.json"),
            serde_json::json!({
                "version": 1, "id": id, "pluginVersion": "1.0.0", "protocol": protocol,
                "executable": format!("bin/{DUCKDB_PLUGIN_BIN_NAME}"),
                "size": body.len(), "sha256": sha,
            })
            .to_string(),
        )
        .unwrap();
        bundle
    }

    #[test]
    fn verifies_good_bundle_and_rejects_bad_ones() {
        let root = temp_dir("verify");
        let good = write_bundle(&root.join("good"), "duckdb", 1, false);
        assert!(verify_bundle_dir(&good).is_ok());

        let wrong_id = write_bundle(&root.join("wrongid"), "sql", 1, false);
        assert_eq!(verify_bundle_dir(&wrong_id).unwrap_err().code, PluginErrorCode::Invalid);

        let wrong_proto = write_bundle(&root.join("proto"), "duckdb", 2, false);
        assert_eq!(verify_bundle_dir(&wrong_proto).unwrap_err().code, PluginErrorCode::Invalid);

        let tampered = write_bundle(&root.join("tamper"), "duckdb", 1, true);
        let err = verify_bundle_dir(&tampered).unwrap_err();
        assert_eq!(err.code, PluginErrorCode::Invalid);
        assert!(err.message.contains("sha256"));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn error_envelope_and_display_carry_structured_code() {
        let e = PluginError::not_installed();
        assert!(e.to_string().starts_with("DUCKDB_PLUGIN_NOT_INSTALLED: "));
        let v: serde_json::Value = serde_json::from_str(&e.to_envelope_json()).unwrap();
        assert_eq!(v["ok"], serde_json::json!(false));
        assert_eq!(v["code"], serde_json::json!("DUCKDB_PLUGIN_NOT_INSTALLED"));
    }

    #[test]
    fn candidate_dirs_include_user_plugins_root() {
        let dirs = candidate_bundle_dirs();
        assert!(dirs.iter().all(|d| d.ends_with(DUCKDB_PLUGIN_BUNDLE_DIR)));
        if let Some(root) = default_user_plugins_root() {
            assert!(dirs.contains(&root.join(DUCKDB_PLUGIN_BUNDLE_DIR)));
        }
    }
}
