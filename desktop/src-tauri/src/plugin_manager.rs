use crate::proc_util::configure_background_std_command;
use crate::vault::app_data_root;
use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

pub const APP_VERSION: &str = "1.0.0";
pub const SQL_REQUIRED_PROTOCOL: u32 = 4;
pub const KAFKA_REQUIRED_PROTOCOL: u32 = 1;
pub const MONGO_REQUIRED_PROTOCOL: u32 = 1;
pub const DUCKDB_REQUIRED_PROTOCOL: u32 = 1;
/// On-demand plugin ids managed by the Plugin Center (status listing order).
pub const MANAGED_PLUGIN_IDS: [&str; 4] = ["sql", "kafka", "mongo", "duckdb"];
/// DuckDB statically linked binaries are large (~60-90 MB), so allow up to 128 MB archives.
const MAX_ARCHIVE_BYTES: u64 = 128 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginManifest {
    pub id: String,
    #[serde(default)]
    pub plugin_version: String,
    #[serde(default)]
    pub version: serde_json::Value,
    pub protocol: u32,
    #[serde(default)]
    pub executable: String,
    #[serde(default)]
    pub entry: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default)]
    pub engines: Vec<String>,
    pub size: u64,
    pub sha256: String,
}

impl PluginManifest {
    pub fn display_version(&self) -> String {
        if !self.plugin_version.is_empty() {
            return self.plugin_version.clone();
        }
        if let Some(s) = self.version.as_str() {
            return s.to_string();
        }
        APP_VERSION.to_string()
    }

    pub fn entry_rel_path(&self) -> &str {
        if !self.executable.is_empty() {
            &self.executable
        } else {
            &self.entry
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginStatusItem {
    pub id: String,
    pub installed: bool,
    pub bundled: bool,
    pub version: String,
    pub protocol: u32,
    pub required_protocol: u32,
    pub engines: Vec<String>,
    pub binary_path: String,
    pub size_bytes: u64,
}

pub fn user_plugins_dir() -> PathBuf {
    let dir = app_data_root().join("Plugins");
    let _ = fs::create_dir_all(&dir);
    dir
}

pub fn required_protocol_for(id: &str) -> Result<u32, String> {
    match id {
        "sql" => Ok(SQL_REQUIRED_PROTOCOL),
        "kafka" => Ok(KAFKA_REQUIRED_PROTOCOL),
        "mongo" => Ok(MONGO_REQUIRED_PROTOCOL),
        "duckdb" => Ok(DUCKDB_REQUIRED_PROTOCOL),
        _ => Err(format!("Unsupported plugin id: {id}")),
    }
}

pub fn current_platform_asset_tag() -> &'static str {
    #[cfg(all(windows, target_arch = "x86_64"))]
    {
        "windows-amd64"
    }
    #[cfg(all(windows, target_arch = "aarch64"))]
    {
        "windows-arm64"
    }
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        "macos-arm64"
    }
    #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
    {
        "macos-x86_64"
    }
    #[cfg(all(
        not(windows),
        not(target_os = "macos"),
        target_arch = "x86_64"
    ))]
    {
        "linux-amd64"
    }
    #[cfg(all(
        not(windows),
        not(target_os = "macos"),
        not(target_arch = "x86_64")
    ))]
    {
        "linux-arm64"
    }
}

/// Candidate locations for `<id>.fsplugin`:
/// 1. User-installed plugins directory (`%APPDATA%\com.fastshell.workbench\Plugins` or `~/Library/Application Support/com.fastshell.workbench/Plugins`)
/// 2. Next to current executable (`<exe_dir>/Plugins` or `<exe_dir>/../PlugIns`)
/// 3. Repository dev build outputs (`build/windows-plugins/<arch>` on Windows, `build/plugins` on macOS/Linux)
fn candidate_bundle_dirs(id: &str) -> Vec<(PathBuf, bool)> {
    let bundle_name = format!("{id}.fsplugin");
    let mut out = vec![(user_plugins_dir().join(&bundle_name), false)];

    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            out.push((exe_dir.join("Plugins").join(&bundle_name), true));
            out.push((exe_dir.join("resources").join("Plugins").join(&bundle_name), true));
            if let Some(contents) = exe_dir.parent() {
                out.push((contents.join("PlugIns").join(&bundle_name), true));
                out.push((contents.join("Resources").join("Plugins").join(&bundle_name), true));
            }
        }
    }

    // Workspace dev build locations
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    if let Some(repo_root) = manifest_dir.parent().and_then(|p| p.parent()) {
        #[cfg(windows)]
        {
            let arch = if cfg!(target_arch = "aarch64") { "arm64" } else { "amd64" };
            out.push((
                repo_root
                    .join("build")
                    .join("windows-plugins")
                    .join(arch)
                    .join(&bundle_name),
                true,
            ));
            out.push((
                repo_root
                    .join("build")
                    .join(format!("plugins-windows-{arch}"))
                    .join("bundles")
                    .join(&bundle_name),
                true,
            ));
        }
        #[cfg(not(windows))]
        {
            out.push((repo_root.join("build").join("plugins").join(&bundle_name), true));
            out.push((
                repo_root
                    .join("build")
                    .join("plugins")
                    .join("bundles")
                    .join(&bundle_name),
                true,
            ));
        }
    }

    out
}

pub fn verify_bundle_dir(bundle_dir: &Path, expected_id: Option<&str>) -> Result<(PluginManifest, PathBuf), String> {
    let manifest_path = bundle_dir.join("manifest.json");
    if !manifest_path.is_file() {
        return Err("manifest.json not found in plugin bundle".to_string());
    }
    let manifest_bytes = fs::read(&manifest_path).map_err(|e| e.to_string())?;
    let manifest: PluginManifest =
        serde_json::from_slice(&manifest_bytes).map_err(|e| format!("Invalid plugin manifest: {e}"))?;

    if let Some(exp) = expected_id {
        if manifest.id != exp {
            return Err(format!("Plugin ID mismatch: expected {exp}, got {}", manifest.id));
        }
    }
    let required_proto = required_protocol_for(&manifest.id)?;
    if manifest.protocol < required_proto {
        return Err(format!(
            "Plugin '{}' protocol {} is older than required protocol {}",
            manifest.id, manifest.protocol, required_proto
        ));
    }

    let entry_path = manifest.entry_rel_path();
    // Validate relative entry path without parent traversal
    let rel = Path::new(entry_path);
    if entry_path.is_empty()
        || rel.is_absolute()
        || rel
            .components()
            .any(|c| !matches!(c, Component::Normal(_)))
    {
        return Err("Invalid plugin entry path".to_string());
    }

    #[cfg(windows)]
    if !entry_path.to_ascii_lowercase().ends_with(".exe") {
        return Err("Windows requires a Windows .exe plugin package".to_string());
    }
    #[cfg(not(windows))]
    if entry_path.to_ascii_lowercase().ends_with(".exe") {
        return Err("Cannot load a Windows .exe plugin on this operating system".to_string());
    }

    let bin_path = bundle_dir.join(rel);
    let meta = fs::symlink_metadata(&bin_path).map_err(|_| "Plugin binary missing".to_string())?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err("Plugin binary must be a regular file".to_string());
    }
    if meta.len() != manifest.size {
        return Err(format!(
            "Plugin binary size mismatch: expected {}, got {}",
            manifest.size,
            meta.len()
        ));
    }

    let mut file = fs::File::open(&bin_path).map_err(|e| e.to_string())?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    loop {
        let n = file.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let actual_sha = hex_encode(&hasher.finalize());
    if !actual_sha.eq_ignore_ascii_case(&manifest.sha256) {
        return Err("Plugin SHA-256 integrity check failed".to_string());
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = meta.permissions().mode();
        if mode & 0o111 == 0 {
            let _ = fs::set_permissions(&bin_path, fs::Permissions::from_mode(0o755));
        }
    }

    // Run `--plugin-info` handshake to ensure binary executes cleanly on the current CPU/OS
    let mut cmd = Command::new(&bin_path);
    cmd.arg("--plugin-info");
    configure_background_std_command(&mut cmd);
    let out = cmd
        .output()
        .map_err(|e| format!("Plugin executable handshake failed: {e}"))?;
    if !out.status.success() {
        return Err("Plugin --plugin-info handshake returned non-zero status".to_string());
    }

    Ok((manifest, bin_path))
}

/// Locates and verifies `<id>.fsplugin` (manifest + size + SHA-256 + `--plugin-info` handshake).
///
/// Errors:
/// - `Plugin '<id>' is not installed` when no candidate bundle directory exists.
/// - `Plugin '<id>' is invalid: <reason>` when a bundle exists but none passes verification.
pub fn resolve_plugin_binary(id: &str) -> Result<(PluginManifest, PathBuf, bool), String> {
    let mut first_invalid: Option<String> = None;
    for (dir, is_bundled) in candidate_bundle_dirs(id) {
        if dir.is_dir() {
            match verify_bundle_dir(&dir, Some(id)) {
                Ok((manifest, bin)) => return Ok((manifest, bin, is_bundled)),
                Err(e) => {
                    if first_invalid.is_none() {
                        first_invalid = Some(e);
                    }
                }
            }
        }
    }
    match first_invalid {
        Some(reason) => Err(format!("Plugin '{id}' is invalid: {reason}")),
        None => Err(format!("Plugin '{id}' is not installed")),
    }
}

pub fn list_plugin_statuses() -> Vec<PluginStatusItem> {
    MANAGED_PLUGIN_IDS
        .into_iter()
        .map(|id| {
            let req = required_protocol_for(id).unwrap_or(1);
            match resolve_plugin_binary(id) {
                Ok((m, bin, bundled)) => PluginStatusItem {
                    id: id.to_string(),
                    installed: true,
                    bundled,
                    version: m.display_version(),
                    protocol: m.protocol,
                    required_protocol: req,
                    engines: if m.engines.is_empty() {
                        default_engines_for(id)
                    } else {
                        m.engines
                    },
                    binary_path: bin.to_string_lossy().into_owned(),
                    size_bytes: m.size,
                },
                Err(_) => PluginStatusItem {
                    id: id.to_string(),
                    installed: false,
                    bundled: false,
                    version: String::new(),
                    protocol: 0,
                    required_protocol: req,
                    engines: default_engines_for(id),
                    binary_path: String::new(),
                    size_bytes: 0,
                },
            }
        })
        .collect()
}

/// Imports an offline `.tar.gz` plugin archive or `.fsplugin` folder into the user Plugins directory.
pub fn import_plugin_from_path(source_path: &Path, expected_id: Option<&str>) -> Result<PluginStatusItem, String> {
    if !source_path.exists() {
        return Err("Selected plugin package does not exist".to_string());
    }

    let staging_root = user_plugins_dir().join(format!(".staging-{}", now_nanos()));
    fs::create_dir_all(&staging_root).map_err(|e| e.to_string())?;
    let cleanup = StagingGuard(staging_root.clone());

    let bundle_candidate = if source_path.is_dir() {
        let target = staging_root.join("imported.fsplugin");
        copy_dir_safe(source_path, &target)?;
        target
    } else {
        let meta = fs::metadata(source_path).map_err(|e| e.to_string())?;
        if meta.len() == 0 || meta.len() > MAX_ARCHIVE_BYTES {
            return Err("Plugin archive size is out of range".to_string());
        }
        let file = fs::File::open(source_path).map_err(|e| e.to_string())?;
        extract_tar_gz_safe(file, &staging_root)?;
        find_extracted_fsplugin(&staging_root)?
    };

    let (manifest, _) = verify_bundle_dir(&bundle_candidate, expected_id)?;
    let final_dir = user_plugins_dir().join(format!("{}.fsplugin", manifest.id));
    if final_dir.exists() {
        fs::remove_dir_all(&final_dir).map_err(|e| e.to_string())?;
    }
    fs::rename(&bundle_candidate, &final_dir).map_err(|e| e.to_string())?;
    drop(cleanup);

    let (verified, bin) = verify_bundle_dir(&final_dir, Some(&manifest.id))?;
    Ok(PluginStatusItem {
        id: verified.id.clone(),
        installed: true,
        bundled: false,
        version: verified.display_version(),
        protocol: verified.protocol,
        required_protocol: required_protocol_for(&verified.id).unwrap_or(1),
        engines: if verified.engines.is_empty() {
            default_engines_for(&verified.id)
        } else {
            verified.engines
        },
        binary_path: bin.to_string_lossy().into_owned(),
        size_bytes: verified.size,
    })
}

fn default_engines_for(id: &str) -> Vec<String> {
    match id {
        "sql" => vec![
            "postgres".into(),
            "mysql".into(),
            "mariadb".into(),
            "sqlserver".into(),
            "oracle".into(),
            "dm".into(),
            "kingbase".into(),
        ],
        "mongo" => vec!["mongodb".into()],
        "duckdb" => vec![
            "duckdb".into(),
            "parquet".into(),
            "csv".into(),
            "json".into(),
            "excel".into(),
        ],
        _ => vec!["kafka".into()],
    }
}

/// Downloads and installs `<id>.fsplugin` from GitHub Releases (`LYX9527/fast-shell`).
pub async fn download_and_install_plugin(id: &str) -> Result<PluginStatusItem, String> {
    let _ = required_protocol_for(id)?;
    let tag = current_platform_asset_tag();
    let asset_versioned = format!("FastShell-Plugin-{id}-{APP_VERSION}-{tag}.tar.gz");
    let urls = [
        format!("https://github.com/LYX9527/fast-shell/releases/download/v{APP_VERSION}/{asset_versioned}"),
        format!("https://github.com/LYX9527/fast-shell/releases/latest/download/{asset_versioned}"),
    ];

    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(90))
        .user_agent(format!("FastShell/{APP_VERSION}"))
        .build()
        .map_err(|e| e.to_string())?;

    let mut downloaded: Option<Vec<u8>> = None;
    let mut last_err = String::new();
    for url in &urls {
        match client.get(url).send().await {
            Ok(resp) if resp.status().is_success() => match resp.bytes().await {
                Ok(bytes) if !bytes.is_empty() && (bytes.len() as u64) <= MAX_ARCHIVE_BYTES => {
                    downloaded = Some(bytes.to_vec());
                    break;
                }
                Ok(_) => last_err = "Downloaded plugin archive size invalid".to_string(),
                Err(e) => last_err = e.to_string(),
            },
            Ok(resp) => {
                last_err = format!("HTTP {}", resp.status());
            }
            Err(e) => {
                last_err = e.to_string();
            }
        }
    }

    let bytes = downloaded.ok_or_else(|| {
        format!("Plugin release asset not available ({last_err}). You can also import the offline .tar.gz package.")
    })?;

    let tmp_archive = user_plugins_dir().join(format!(".download-{id}-{}.tar.gz", now_nanos()));
    fs::write(&tmp_archive, &bytes).map_err(|e| e.to_string())?;
    let res = import_plugin_from_path(&tmp_archive, Some(id));
    let _ = fs::remove_file(&tmp_archive);
    res
}

pub fn remove_installed_plugin(id: &str) -> Result<(), String> {
    let _ = required_protocol_for(id)?;
    let dir = user_plugins_dir().join(format!("{id}.fsplugin"));
    if dir.exists() {
        fs::remove_dir_all(&dir).map_err(|e| e.to_string())?;
    }
    Ok(())
}

struct StagingGuard(PathBuf);
impl Drop for StagingGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn extract_tar_gz_safe<R: Read>(reader: R, dest: &Path) -> Result<(), String> {
    let gz = GzDecoder::new(reader);
    let mut archive = tar::Archive::new(gz);
    let mut total_bytes: u64 = 0;
    let entries = archive.entries().map_err(|e| format!("Invalid tar.gz archive: {e}"))?;
    for entry_res in entries {
        let mut entry = entry_res.map_err(|e| format!("Corrupt archive entry: {e}"))?;
        let entry_type = entry.header().entry_type();
        if entry_type.is_symlink() || entry_type.is_hard_link() {
            return Err("Plugin archive must not contain symlinks".to_string());
        }
        let path = entry.path().map_err(|e| e.to_string())?.into_owned();
        if path.is_absolute()
            || path
                .components()
                .any(|c| !matches!(c, Component::Normal(_) | Component::CurDir))
        {
            return Err("Invalid path inside plugin archive".to_string());
        }
        total_bytes = total_bytes.saturating_add(entry.size());
        if total_bytes > MAX_ARCHIVE_BYTES * 2 {
            return Err("Extracted plugin exceeds size limit".to_string());
        }
        let out_path = dest.join(&path);
        if entry_type.is_dir() {
            fs::create_dir_all(&out_path).map_err(|e| e.to_string())?;
        } else if entry_type.is_file() {
            if let Some(parent) = out_path.parent() {
                fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            entry.unpack(&out_path).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

fn find_extracted_fsplugin(root: &Path) -> Result<PathBuf, String> {
    if root.join("manifest.json").is_file() {
        return Ok(root.to_path_buf());
    }
    for entry in fs::read_dir(root).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let path = entry.path();
        if path.is_dir() && path.join("manifest.json").is_file() {
            return Ok(path);
        }
    }
    Err("No valid .fsplugin bundle found in archive".to_string())
}

fn copy_dir_safe(src: &Path, dst: &Path) -> Result<(), String> {
    fs::create_dir_all(dst).map_err(|e| e.to_string())?;
    for entry in fs::read_dir(src).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let ftype = entry.file_type().map_err(|e| e.to_string())?;
        if ftype.is_symlink() {
            return Err("Symlinks are not permitted inside .fsplugin directory".to_string());
        }
        let target = dst.join(entry.file_name());
        if ftype.is_dir() {
            copy_dir_safe(&entry.path(), &target)?;
        } else if ftype.is_file() {
            fs::copy(entry.path(), &target).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn now_nanos() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}
