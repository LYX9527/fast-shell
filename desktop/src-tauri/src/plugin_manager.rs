use crate::plugin_updater::{
    compute_plugin_update_fields, remote_plugin_cache, DiscoveredPluginRelease,
};
pub use crate::plugin_updater::{check_plugin_updates_remote, download_and_stage_plugin};
use crate::proc_util::configure_background_std_command;
use crate::release_verify::parse_semver_tuple;
use crate::vault::app_data_root;
use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::cmp::Ordering;
use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

pub const APP_VERSION: &str = "1.1.1";
pub const SQL_REQUIRED_PROTOCOL: u32 = 4;
pub const KAFKA_REQUIRED_PROTOCOL: u32 = 1;
pub const MONGO_REQUIRED_PROTOCOL: u32 = 1;
pub const DUCKDB_REQUIRED_PROTOCOL: u32 = 1;
/// On-demand plugin ids managed by the Plugin Center (status listing order).
pub const MANAGED_PLUGIN_IDS: [&str; 4] = ["sql", "kafka", "mongo", "duckdb"];
/// DuckDB statically linked binaries are large (~60-90 MB), so allow up to 128 MB archives.
pub(crate) const MAX_ARCHIVE_BYTES: u64 = 128 * 1024 * 1024;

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
    #[serde(default)]
    pub latest_version: String,
    #[serde(default)]
    pub update_available: bool,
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
    #[cfg(all(not(windows), not(target_os = "macos"), target_arch = "x86_64"))]
    {
        "linux-amd64"
    }
    #[cfg(all(not(windows), not(target_os = "macos"), not(target_arch = "x86_64")))]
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

pub fn verify_bundle_dir(
    bundle_dir: &Path,
    expected_id: Option<&str>,
) -> Result<(PluginManifest, PathBuf), String> {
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
    let rel = Path::new(entry_path);
    if entry_path.is_empty()
        || rel.is_absolute()
        || rel.components().any(|c| !matches!(c, Component::Normal(_)))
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
    let actual_sha = hex::encode(hasher.finalize());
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

/// Selects the verified candidate bundle with the highest semantic version `(major, minor, patch)`.
/// Prefers `user_plugins_dir` (`is_bundled == false`) on a semantic version tie so user updates win,
/// and prefers bundled (`is_bundled == true`) whenever bundled has a strictly higher version than
/// a stale `%APPDATA%` install.
pub fn select_best_verified_bundle<T>(
    candidates: Vec<(PluginManifest, T, bool)>,
) -> Option<(PluginManifest, T, bool)> {
    let mut best: Option<(PluginManifest, T, bool)> = None;
    for cand in candidates {
        let cand_ver = parse_semver_tuple(&cand.0.display_version());
        let replace = match &best {
            None => true,
            Some(cur) => {
                let cur_ver = parse_semver_tuple(&cur.0.display_version());
                match cand_ver.cmp(&cur_ver) {
                    Ordering::Greater => true,
                    Ordering::Equal => cur.2 && !cand.2,
                    Ordering::Less => false,
                }
            }
        };
        if replace {
            best = Some(cand);
        }
    }
    best
}

pub fn resolve_plugin_binary_from_candidates(
    id: &str,
    candidates: &[(PathBuf, bool)],
) -> Result<(PluginManifest, PathBuf, bool), String> {
    let mut first_invalid: Option<String> = None;
    let mut verified: Vec<(PluginManifest, PathBuf, bool)> = Vec::new();
    for (dir, is_bundled) in candidates {
        if dir.is_dir() {
            match verify_bundle_dir(dir, Some(id)) {
                Ok((manifest, bin)) => verified.push((manifest, bin, *is_bundled)),
                Err(e) => {
                    if first_invalid.is_none() {
                        first_invalid = Some(e);
                    }
                }
            }
        }
    }
    if let Some(best) = select_best_verified_bundle(verified) {
        return Ok(best);
    }
    match first_invalid {
        Some(reason) => Err(format!("Plugin '{id}' is invalid: {reason}")),
        None => Err(format!("Plugin '{id}' is not installed")),
    }
}

/// Locates and verifies `<id>.fsplugin` across all candidate directories, selecting the highest SemVer.
pub fn resolve_plugin_binary(id: &str) -> Result<(PluginManifest, PathBuf, bool), String> {
    let candidates = candidate_bundle_dirs(id);
    resolve_plugin_binary_from_candidates(id, &candidates)
}

pub(crate) fn build_status_item_for(
    id: &str,
    cached_map: &HashMap<String, DiscoveredPluginRelease>,
) -> PluginStatusItem {
    let req = required_protocol_for(id).unwrap_or(1);
    let remote_ver = cached_map.get(id).map(|r| r.version.as_str());
    match resolve_plugin_binary(id) {
        Ok((m, bin, bundled)) => {
            let ver = m.display_version();
            let (latest_version, update_available) =
                compute_plugin_update_fields(true, &ver, remote_ver);
            PluginStatusItem {
                id: id.to_string(),
                installed: true,
                bundled,
                version: ver,
                latest_version,
                update_available,
                protocol: m.protocol,
                required_protocol: req,
                engines: if m.engines.is_empty() {
                    default_engines_for(id)
                } else {
                    m.engines
                },
                binary_path: bin.to_string_lossy().into_owned(),
                size_bytes: m.size,
            }
        }
        Err(_) => {
            let (latest_version, update_available) =
                compute_plugin_update_fields(false, "", remote_ver);
            PluginStatusItem {
                id: id.to_string(),
                installed: false,
                bundled: false,
                version: String::new(),
                latest_version,
                update_available,
                protocol: 0,
                required_protocol: req,
                engines: default_engines_for(id),
                binary_path: String::new(),
                size_bytes: 0,
            }
        }
    }
}

pub fn list_plugin_statuses() -> Vec<PluginStatusItem> {
    let cached = remote_plugin_cache()
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    MANAGED_PLUGIN_IDS
        .into_iter()
        .map(|id| build_status_item_for(id, &cached))
        .collect()
}

pub struct StagedPluginBundle {
    pub id: String,
    bundle_candidate: PathBuf,
    _cleanup: StagingGuard,
}

pub fn stage_plugin_from_path(
    source_path: &Path,
    expected_id: Option<&str>,
) -> Result<StagedPluginBundle, String> {
    if !source_path.exists() {
        return Err("Selected plugin package does not exist".to_string());
    }
    sweep_stale_plugin_dirs();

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
    Ok(StagedPluginBundle {
        id: manifest.id,
        bundle_candidate,
        _cleanup: cleanup,
    })
}

pub fn commit_staged_plugin(staged: StagedPluginBundle) -> Result<PluginStatusItem, String> {
    let final_dir = user_plugins_dir().join(format!("{}.fsplugin", staged.id));
    let backup_dir = user_plugins_dir().join(format!(".old-{}-{}", staged.id, now_nanos()));
    if final_dir.exists() {
        if let Err(rename_err) = fs::rename(&final_dir, &backup_dir) {
            fs::remove_dir_all(&final_dir).map_err(|e| {
                format!(
                    "Failed to replace existing plugin '{}' (close active sessions and retry): {rename_err} / {e}",
                    staged.id
                )
            })?;
        }
    }

    if let Err(e) = fs::rename(&staged.bundle_candidate, &final_dir) {
        if backup_dir.exists() {
            let _ = fs::rename(&backup_dir, &final_dir);
        }
        return Err(format!("Failed to activate plugin '{}': {e}", staged.id));
    }
    if backup_dir.exists() {
        let _ = fs::remove_dir_all(&backup_dir);
    }
    drop(staged._cleanup);

    let cached = remote_plugin_cache()
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    Ok(build_status_item_for(&staged.id, &cached))
}

pub fn remove_installed_plugin(id: &str) -> Result<(), String> {
    let _ = required_protocol_for(id)?;
    sweep_stale_plugin_dirs();
    let dir = user_plugins_dir().join(format!("{id}.fsplugin"));
    if dir.exists() {
        fs::remove_dir_all(&dir).map_err(|e| e.to_string())?;
    }
    Ok(())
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

fn sweep_stale_plugin_dirs() {
    if let Ok(entries) = fs::read_dir(user_plugins_dir()) {
        for entry in entries.flatten() {
            if entry.file_name().to_string_lossy().starts_with(".old-") {
                let _ = fs::remove_dir_all(entry.path());
            }
        }
    }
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
    let entries = archive
        .entries()
        .map_err(|e| format!("Invalid tar.gz archive: {e}"))?;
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

pub(crate) fn now_nanos() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dummy_manifest(id: &str, ver: &str) -> PluginManifest {
        PluginManifest {
            id: id.to_string(),
            plugin_version: ver.to_string(),
            version: serde_json::Value::Null,
            protocol: 4,
            executable: "bin/fastshell-plugin-sql".to_string(),
            entry: String::new(),
            platform: String::new(),
            engines: vec![],
            size: 128,
            sha256: "0".repeat(64),
        }
    }

    #[test]
    fn bundled_higher_version_beats_stale_appdata_plugin_and_user_wins_on_tie() {
        let picked = select_best_verified_bundle(vec![
            (dummy_manifest("sql", "1.0.0"), "appdata-1.0.0", false),
            (dummy_manifest("sql", "1.1.0"), "bundled-1.1.0", true),
        ])
        .unwrap();
        assert_eq!(picked.0.display_version(), "1.1.0");
        assert_eq!(picked.1, "bundled-1.1.0");
        assert!(picked.2);

        let tie_a = select_best_verified_bundle(vec![
            (dummy_manifest("sql", "1.1.0"), "appdata-1.1.0", false),
            (dummy_manifest("sql", "1.1.0"), "bundled-1.1.0", true),
        ])
        .unwrap();
        assert_eq!(tie_a.1, "appdata-1.1.0");
        assert!(!tie_a.2);

        let tie_b = select_best_verified_bundle(vec![
            (dummy_manifest("sql", "1.1.0"), "bundled-1.1.0", true),
            (dummy_manifest("sql", "1.1.0"), "appdata-1.1.0", false),
        ])
        .unwrap();
        assert_eq!(tie_b.1, "appdata-1.1.0");
        assert!(!tie_b.2);

        let upgraded = select_best_verified_bundle(vec![
            (dummy_manifest("sql", "1.2.0"), "appdata-1.2.0", false),
            (dummy_manifest("sql", "1.1.0"), "bundled-1.1.0", true),
        ])
        .unwrap();
        assert_eq!(upgraded.1, "appdata-1.2.0");
    }

    #[cfg(unix)]
    #[test]
    fn resolve_plugin_binary_from_candidates_verifies_real_bundles_and_prefers_higher_semver() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("fs-plugin-semver-test-{}", now_nanos()));
        let write_bundle = |dir: &Path, ver: &str, corrupt_sha: bool| {
            fs::create_dir_all(dir).unwrap();
            let bin = dir.join("fastshell-plugin-mongo");
            let script = format!("#!/bin/sh\necho '{{\"version\":\"{ver}\"}}'\n");
            fs::write(&bin, script.as_bytes()).unwrap();
            fs::set_permissions(&bin, fs::Permissions::from_mode(0o755)).unwrap();
            let mut hasher = Sha256::new();
            hasher.update(script.as_bytes());
            let sha = if corrupt_sha {
                "f".repeat(64)
            } else {
                hex::encode(hasher.finalize())
            };
            let manifest = serde_json::json!({
                "id": "mongo",
                "pluginVersion": ver,
                "protocol": MONGO_REQUIRED_PROTOCOL,
                "executable": "fastshell-plugin-mongo",
                "size": script.len(),
                "sha256": sha,
            });
            fs::write(dir.join("manifest.json"), serde_json::to_vec(&manifest).unwrap()).unwrap();
        };

        let user_dir = root.join("user").join("mongo.fsplugin");
        let bundled_dir = root.join("bundled").join("mongo.fsplugin");
        let corrupt_dir = root.join("corrupt").join("mongo.fsplugin");
        write_bundle(&user_dir, "1.0.0", false);
        write_bundle(&bundled_dir, "1.1.0", false);
        write_bundle(&corrupt_dir, "9.9.9", true);

        let candidates = vec![
            (corrupt_dir, false),
            (user_dir.clone(), false),
            (bundled_dir.clone(), true),
        ];
        let (manifest, _, is_bundled) =
            resolve_plugin_binary_from_candidates("mongo", &candidates).unwrap();
        assert_eq!(manifest.display_version(), "1.1.0");
        assert!(is_bundled);

        // Now simulate user upgrading to 1.2.0 in user_plugins_dir -> user 1.2.0 wins!
        write_bundle(&user_dir, "1.2.0", false);
        let (manifest2, _, is_bundled2) =
            resolve_plugin_binary_from_candidates("mongo", &candidates).unwrap();
        assert_eq!(manifest2.display_version(), "1.2.0");
        assert!(!is_bundled2);

        let _ = fs::remove_dir_all(&root);
    }
}
