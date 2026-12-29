use super::{
    APP_IDENTIFIER, DUCKDB_PLUGIN_BIN_ENV, DUCKDB_PLUGIN_BIN_NAME, DUCKDB_PLUGIN_BUNDLE_DIR,
    DUCKDB_PLUGIN_ID, DUCKDB_PLUGIN_PROTOCOL,
};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fmt;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::SystemTime;

const MAX_MANIFEST_BYTES: u64 = 8 * 1024;
const MAX_BINARY_BYTES: u64 = 160 * 1024 * 1024;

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
    pub(crate) fn new(code: PluginErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub(crate) fn not_installed() -> Self {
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
            .or_else(|| {
                std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local").join("share"))
            })?;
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

pub(crate) fn sha256_file_hex(path: &Path) -> std::io::Result<String> {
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
        return Err(invalid(format!(
            "{}: manifest.json is not a regular small file",
            bundle_dir.display()
        )));
    }
    let raw = fs::read_to_string(&manifest_path).map_err(|e| {
        invalid(format!(
            "{}: unreadable manifest.json ({e})",
            bundle_dir.display()
        ))
    })?;
    let manifest: PluginManifest = serde_json::from_str(&raw).map_err(|e| {
        invalid(format!(
            "{}: malformed manifest.json ({e})",
            bundle_dir.display()
        ))
    })?;
    if manifest.id != DUCKDB_PLUGIN_ID {
        return Err(invalid(format!(
            "manifest id `{}` is not `{DUCKDB_PLUGIN_ID}`",
            manifest.id
        )));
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
        return Err(invalid(format!(
            "{}: plugin executable is not a regular file",
            bin.display()
        )));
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
            return Err(invalid(format!(
                "{}: plugin binary is not executable",
                bin.display()
            )));
        }
    }
    let key: VerifyCacheKey = (bin.clone(), bmeta.len(), bmeta.modified().ok());
    if verify_cache()
        .lock()
        .map(|g| g.contains(&key))
        .unwrap_or(false)
    {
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
                    format!(
                        "{DUCKDB_PLUGIN_BIN_ENV}={} does not point to a file",
                        p.display()
                    ),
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
