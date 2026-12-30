//! Cross-platform In-App Software Updater (`app_updater.rs`):
//! - Discovers latest stable GitHub Release assets for Windows (`x86_64` / `aarch64` NSIS `-setup.exe`)
//!   and macOS (`arm64` / `x86_64` `.dmg`).
//! - Verifies exact 64-hex SHA-256 digests from official `SHA256SUMS*` manifests while streaming
//!   live `"app-update-progress"` events to the Tauri frontend.

use crate::plugin_manager::APP_VERSION;
pub use crate::release_verify::match_release_installer_for_target;
use crate::release_verify::{
    build_github_client, compare_semver, extract_release_assets, is_allowed_github_https_url,
    parse_sha256_for_asset,
};
use crate::vault::app_data_root;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter};

const RELEASES_API_URL: &str = "https://api.github.com/repos/LYX9527/fast-shell/releases";
const MAX_INSTALLER_BYTES: u64 = 512 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GithubReleaseEntry {
    pub tag_name: String,
    pub version: String,
    pub name: String,
    pub published_at: String,
    pub html_url: String,
    pub body: String,
    pub prerelease: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SoftwareUpdateStatus {
    pub current_version: String,
    pub latest_version: String,
    pub update_available: bool,
    #[serde(default)]
    pub can_in_app_update: bool,
    #[serde(default)]
    pub installer_asset_name: Option<String>,
    #[serde(default)]
    pub installer_size_bytes: Option<u64>,
    pub page: u32,
    pub has_more: bool,
    pub releases: Vec<GithubReleaseEntry>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppUpdateProgressPayload {
    pub phase: String,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub percent: f64,
    pub version: String,
}

pub async fn check_github_software_updates(page: u32) -> Result<SoftwareUpdateStatus, String> {
    let p = page.max(1);
    let client = build_github_client(15)?;
    let resp = client
        .get(format!("{RELEASES_API_URL}?per_page=10&page={p}"))
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| format!("Failed to reach GitHub Releases: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("GitHub API returned HTTP {}", resp.status()));
    }
    let arr: Vec<serde_json::Value> = resp.json().await.map_err(|e| e.to_string())?;
    let has_more = arr.len() >= 10;

    let mut latest_stable_json: Option<serde_json::Value> = None;
    let mut releases = Vec::with_capacity(arr.len());
    for item in arr {
        if item.get("draft").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        let prerelease = item.get("prerelease").and_then(|v| v.as_bool()).unwrap_or(false);
        let tag = item.get("tag_name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let ver = tag.strip_prefix('v').unwrap_or(&tag).to_string();
        if !prerelease && !ver.is_empty() && latest_stable_json.is_none() {
            latest_stable_json = Some(item.clone());
        }
        releases.push(GithubReleaseEntry {
            tag_name: tag,
            version: ver,
            name: item.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            published_at: item.get("published_at").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            html_url: item
                .get("html_url")
                .and_then(|v| v.as_str())
                .unwrap_or("https://github.com/LYX9527/fast-shell/releases")
                .to_string(),
            body: item.get("body").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            prerelease,
        });
    }

    if p > 1 {
        if let Ok(r) = client
            .get(format!("{RELEASES_API_URL}/latest"))
            .header("Accept", "application/vnd.github+json")
            .send()
            .await
        {
            if r.status().is_success() {
                if let Ok(val) = r.json::<serde_json::Value>().await {
                    latest_stable_json = Some(val);
                }
            }
        }
    }

    let (latest_version, matched) = match latest_stable_json {
        Some(ref rel_json) => {
            let tag = rel_json.get("tag_name").and_then(|v| v.as_str()).unwrap_or("");
            let ver = tag.strip_prefix('v').unwrap_or(tag).to_string();
            let assets = extract_release_assets(rel_json);
            let m = match_release_installer_for_target(
                &ver,
                &assets,
                std::env::consts::OS,
                std::env::consts::ARCH,
            );
            (if ver.is_empty() { APP_VERSION.to_string() } else { ver }, m)
        }
        None => (APP_VERSION.to_string(), None),
    };

    let update_available = compare_semver(&latest_version, APP_VERSION).is_gt();
    Ok(SoftwareUpdateStatus {
        current_version: APP_VERSION.to_string(),
        latest_version,
        update_available,
        can_in_app_update: matched.is_some(),
        installer_asset_name: matched.as_ref().map(|(i, _)| i.name.clone()),
        installer_size_bytes: matched.as_ref().map(|(i, _)| i.size),
        page: p,
        has_more,
        releases,
    })
}

fn emit_app_progress(app: &AppHandle, phase: &str, downloaded: u64, total: u64, version: &str) {
    let percent = if total > 0 {
        ((downloaded as f64 / total as f64) * 100.0).clamp(0.0, 100.0)
    } else if matches!(phase, "verifying" | "installing" | "saved") {
        100.0
    } else {
        0.0
    };
    let _ = app.emit(
        "app-update-progress",
        AppUpdateProgressPayload {
            phase: phase.to_string(),
            downloaded_bytes: downloaded,
            total_bytes: total,
            percent,
            version: version.to_string(),
        },
    );
}

async fn download_verified_installer(app: &AppHandle) -> Result<(PathBuf, PathBuf, String, u64), String> {
    let client = build_github_client(300)?;
    let resp = client
        .get(format!("{RELEASES_API_URL}/latest"))
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| format!("Failed to fetch latest GitHub release: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("GitHub Releases API returned HTTP {}", resp.status()));
    }
    let rel_json: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    let tag = rel_json.get("tag_name").and_then(|v| v.as_str()).unwrap_or("");
    let version = tag.strip_prefix('v').unwrap_or(tag).to_string();
    if version.is_empty() {
        return Err("Latest GitHub release is missing a version tag".into());
    }
    let assets = extract_release_assets(&rel_json);
    let (installer, sum_assets) = match_release_installer_for_target(
        &version,
        &assets,
        std::env::consts::OS,
        std::env::consts::ARCH,
    )
    .ok_or_else(|| "No compatible installer or SHA256SUMS manifest found for this OS/CPU".to_string())?;

    emit_app_progress(app, "manifest", 0, installer.size, &version);
    let mut expected_sha256: Option<String> = None;
    for sum_asset in &sum_assets {
        if !is_allowed_github_https_url(&sum_asset.download_url) {
            continue;
        }
        let sresp = client.get(&sum_asset.download_url).send().await.map_err(|e| e.to_string())?;
        if sresp.status().is_success() {
            let text = sresp.text().await.map_err(|e| e.to_string())?;
            if let Some(hex) = parse_sha256_for_asset(&text, &installer.name) {
                expected_sha256 = Some(hex);
                break;
            }
        }
    }
    let expected_sha = expected_sha256.ok_or_else(|| {
        format!("SHA-256 entry for '{}' not found in official SHA256SUMS manifest", installer.name)
    })?;
    if !is_allowed_github_https_url(&installer.download_url) {
        return Err("Installer URL failed HTTPS GitHub domain allowlist check".into());
    }

    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let updates_root = app_data_root().join("Updates");
    let stage_dir = updates_root.join(format!("stage-{nanos}"));
    fs::create_dir_all(&stage_dir).map_err(|e| format!("Failed to create secure update dir: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&updates_root, fs::Permissions::from_mode(0o700));
        let _ = fs::set_permissions(&stage_dir, fs::Permissions::from_mode(0o700));
    }

    let file_path = stage_dir.join(&installer.name);
    let dl_res: Result<u64, String> = async {
        let mut dl_resp = client
            .get(&installer.download_url)
            .send()
            .await
            .map_err(|e| format!("Failed to download installer: {e}"))?;
        if !dl_resp.status().is_success() {
            return Err(format!("Installer download returned HTTP {}", dl_resp.status()));
        }
        let total = dl_resp.content_length().filter(|&n| n > 0).unwrap_or(installer.size);
        let mut out = fs::File::create(&file_path).map_err(|e| e.to_string())?;
        let mut hasher = Sha256::new();
        let mut downloaded = 0u64;
        let mut last_emit = Instant::now();
        emit_app_progress(app, "downloading", 0, total, &version);

        while let Some(chunk) = dl_resp
            .chunk()
            .await
            .map_err(|e| format!("Download stream interrupted: {e}"))?
        {
            downloaded = downloaded.saturating_add(chunk.len() as u64);
            if downloaded > MAX_INSTALLER_BYTES {
                return Err("Installer exceeds 512 MiB safety limit".into());
            }
            hasher.update(&chunk);
            out.write_all(&chunk).map_err(|e| e.to_string())?;
            if last_emit.elapsed() >= Duration::from_millis(45) {
                emit_app_progress(app, "downloading", downloaded, total, &version);
                last_emit = Instant::now();
            }
        }
        out.sync_all().map_err(|e| e.to_string())?;
        emit_app_progress(app, "verifying", downloaded, total.max(downloaded), &version);

        if downloaded == 0 || (installer.size > 0 && downloaded != installer.size) {
            return Err(format!(
                "Installer size mismatch: expected {} bytes, got {} bytes",
                installer.size, downloaded
            ));
        }
        let actual_sha = hex::encode(hasher.finalize());
        if !actual_sha.eq_ignore_ascii_case(&expected_sha) {
            return Err(format!(
                "Installer SHA-256 verification failed (expected {expected_sha}, got {actual_sha})"
            ));
        }
        Ok(downloaded)
    }
    .await;

    match dl_res {
        Ok(bytes) => Ok((stage_dir, file_path, version, bytes)),
        Err(err) => {
            let _ = fs::remove_file(&file_path);
            let _ = fs::remove_dir_all(&stage_dir);
            Err(err)
        }
    }
}

#[tauri::command]
pub async fn download_and_install_app_update(app_handle: AppHandle) -> Result<String, String> {
    let (_stage_dir, installer_path, version, size) = download_verified_installer(&app_handle).await?;
    emit_app_progress(&app_handle, "installing", size, size, &version);
    #[cfg(windows)]
    {
        std::process::Command::new(&installer_path)
            .spawn()
            .map_err(|e| format!("Failed to launch verified NSIS installer: {e}"))?;
        let handle = app_handle.clone();
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(Duration::from_millis(400)).await;
            handle.exit(0);
        });
    }
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("/usr/bin/open")
            .arg(&installer_path)
            .spawn()
            .map_err(|e| format!("Failed to open verified macOS DMG: {e}"))?;
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        std::process::Command::new("xdg-open")
            .arg(&installer_path)
            .spawn()
            .map_err(|e| format!("Failed to open verified update package: {e}"))?;
    }
    Ok(installer_path.to_string_lossy().into_owned())
}

#[tauri::command]
pub async fn save_app_update_installer(app_handle: AppHandle, dest_path: String) -> Result<String, String> {
    let trimmed = dest_path.trim();
    if trimmed.is_empty() {
        return Err("Destination path is required".into());
    }
    let dest = PathBuf::from(trimmed);
    let parent = dest
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent).map_err(|e| format!("Failed to prepare destination folder: {e}"))?;

    let (stage_dir, verified_path, version, size) = download_verified_installer(&app_handle).await?;
    if fs::rename(&verified_path, &dest).is_err() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        let tmp_dest = parent.join(format!(".fastshell-installer-{nanos}.part"));
        if let Err(e) = fs::copy(&verified_path, &tmp_dest) {
            let _ = fs::remove_file(&tmp_dest);
            let _ = fs::remove_dir_all(&stage_dir);
            return Err(format!("Failed to copy verified installer: {e}"));
        }
        if let Err(e) = fs::rename(&tmp_dest, &dest) {
            let _ = fs::remove_file(&tmp_dest);
            let _ = fs::remove_dir_all(&stage_dir);
            return Err(format!("Failed to finalize installer at destination: {e}"));
        }
    }
    let _ = fs::remove_dir_all(&stage_dir);
    emit_app_progress(&app_handle, "saved", size, size, &version);
    Ok(dest.to_string_lossy().into_owned())
}
