//! Remote Plugin Update Discovery, `SHA256SUMS` Verification, and Streaming Chunk Download (`plugin_updater.rs`).

use crate::plugin_manager::{
    current_platform_asset_tag, list_plugin_statuses, now_nanos, required_protocol_for,
    stage_plugin_from_path, user_plugins_dir, PluginStatusItem, StagedPluginBundle, APP_VERSION,
    MANAGED_PLUGIN_IDS, MAX_ARCHIVE_BYTES,
};
use crate::release_verify::{
    build_github_client, compare_semver, extract_release_assets, is_allowed_github_https_url,
    parse_sha256_for_asset,
};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter};

const RELEASES_API_URL: &str = "https://api.github.com/repos/LYX9527/fast-shell/releases";

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginDownloadProgressPayload {
    pub id: String,
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
    pub percent: f64,
}

#[derive(Debug, Clone)]
pub struct DiscoveredPluginRelease {
    pub version: String,
    pub asset_name: String,
    pub download_url: String,
    pub size_bytes: u64,
    pub checksum_urls: Vec<String>,
}

pub(crate) fn remote_plugin_cache() -> &'static Mutex<HashMap<String, DiscoveredPluginRelease>> {
    static CACHE: OnceLock<Mutex<HashMap<String, DiscoveredPluginRelease>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn checksum_manifest_names_for_tag(platform_tag: &str) -> Vec<&'static str> {
    match platform_tag {
        "windows-amd64" => vec![
            "SHA256SUMS-windows-amd64.txt",
            "SHA256SUMS-windows.txt",
            "SHA256SUMS.txt",
        ],
        "windows-arm64" => vec![
            "SHA256SUMS-windows-arm64.txt",
            "SHA256SUMS-windows.txt",
            "SHA256SUMS.txt",
        ],
        "macos-arm64" => vec!["SHA256SUMS-macos-arm64.txt", "SHA256SUMS.txt"],
        "macos-x86_64" => vec!["SHA256SUMS-macos-x86_64.txt", "SHA256SUMS.txt"],
        _ => vec!["SHA256SUMS.txt"],
    }
}

pub fn parse_plugin_asset_version<'a>(
    asset_name: &'a str,
    id: &str,
    platform_tag: &str,
) -> Option<&'a str> {
    let prefix = format!("FastShell-Plugin-{id}-");
    let suffix = format!("-{platform_tag}.tar.gz");
    let mid = asset_name.strip_prefix(&prefix)?.strip_suffix(&suffix)?;
    if mid.is_empty() || !mid.bytes().next().is_some_and(|b| b.is_ascii_digit()) {
        return None;
    }
    Some(mid)
}

pub fn discover_best_plugins_from_releases(
    releases_json: &[serde_json::Value],
    platform_tag: &str,
) -> HashMap<String, DiscoveredPluginRelease> {
    let mut best: HashMap<String, DiscoveredPluginRelease> = HashMap::new();
    let sum_names = checksum_manifest_names_for_tag(platform_tag);

    for rel in releases_json {
        if rel.get("draft").and_then(|v| v.as_bool()) == Some(true)
            || rel.get("prerelease").and_then(|v| v.as_bool()) == Some(true)
        {
            continue;
        }
        let assets = extract_release_assets(rel);
        if assets.is_empty() {
            continue;
        }
        let checksum_urls: Vec<String> = sum_names
            .iter()
            .filter_map(|sname| {
                assets
                    .iter()
                    .find(|a| a.name == *sname)
                    .map(|a| a.download_url.clone())
            })
            .collect();

        for id in MANAGED_PLUGIN_IDS {
            for asset in &assets {
                let Some(ver) = parse_plugin_asset_version(&asset.name, id, platform_tag) else {
                    continue;
                };
                let replace = match best.get(id) {
                    None => true,
                    Some(cur) => compare_semver(ver, &cur.version).is_gt(),
                };
                if replace {
                    best.insert(
                        id.to_string(),
                        DiscoveredPluginRelease {
                            version: ver.to_string(),
                            asset_name: asset.name.clone(),
                            download_url: asset.download_url.clone(),
                            size_bytes: asset.size,
                            checksum_urls: checksum_urls.clone(),
                        },
                    );
                }
            }
        }
    }
    best
}

pub fn compute_plugin_update_fields(
    installed: bool,
    installed_version: &str,
    remote_version: Option<&str>,
) -> (String, bool) {
    if let Some(rv) = remote_version.map(str::trim).filter(|s| !s.is_empty()) {
        if installed {
            let has_update = compare_semver(rv, installed_version).is_gt();
            let latest = if has_update {
                rv.to_string()
            } else {
                installed_version.to_string()
            };
            return (latest, has_update);
        }
        return (rv.to_string(), false);
    }
    if installed {
        if compare_semver(APP_VERSION, installed_version).is_gt() {
            return (APP_VERSION.to_string(), true);
        }
        return (installed_version.to_string(), false);
    }
    (String::new(), false)
}

async fn fetch_remote_plugin_catalog(
    client: &reqwest::Client,
) -> Result<HashMap<String, DiscoveredPluginRelease>, String> {
    let mut releases_vec: Vec<serde_json::Value> = Vec::new();
    let list_resp = client
        .get(format!("{RELEASES_API_URL}?per_page=10&page=1"))
        .header("Accept", "application/vnd.github+json")
        .send()
        .await;
    match list_resp {
        Ok(resp) if resp.status().is_success() => {
            if let Ok(arr) = resp.json::<Vec<serde_json::Value>>().await {
                releases_vec.extend(arr);
            }
        }
        _ => {
            if let Ok(resp) = client
                .get(format!("{RELEASES_API_URL}/latest"))
                .header("Accept", "application/vnd.github+json")
                .send()
                .await
            {
                if resp.status().is_success() {
                    if let Ok(val) = resp.json::<serde_json::Value>().await {
                        releases_vec.push(val);
                    }
                }
            }
        }
    }

    let app_tag = format!("v{APP_VERSION}");
    let has_app_tag = releases_vec
        .iter()
        .any(|r| r.get("tag_name").and_then(|v| v.as_str()) == Some(app_tag.as_str()));
    if !has_app_tag {
        if let Ok(resp) = client
            .get(format!("{RELEASES_API_URL}/tags/{app_tag}"))
            .header("Accept", "application/vnd.github+json")
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(val) = resp.json::<serde_json::Value>().await {
                    releases_vec.push(val);
                }
            }
        }
    }

    if releases_vec.is_empty() {
        return Err("Unable to query GitHub Releases for plugin updates".to_string());
    }
    let found = discover_best_plugins_from_releases(&releases_vec, current_platform_asset_tag());
    if let Ok(mut guard) = remote_plugin_cache().lock() {
        for (k, v) in &found {
            guard.insert(k.clone(), v.clone());
        }
    }
    Ok(found)
}

pub async fn check_plugin_updates_remote() -> Result<Vec<PluginStatusItem>, String> {
    let client = build_github_client(20)?;
    let _ = fetch_remote_plugin_catalog(&client).await?;
    Ok(list_plugin_statuses())
}

fn emit_plugin_progress(app: Option<&AppHandle>, id: &str, downloaded: u64, total: u64) {
    let Some(handle) = app else {
        return;
    };
    let percent = if total > 0 {
        ((downloaded as f64 / total as f64) * 100.0).clamp(0.0, 100.0)
    } else {
        0.0
    };
    let _ = handle.emit(
        "plugin-download-progress",
        PluginDownloadProgressPayload {
            id: id.to_string(),
            downloaded_bytes: downloaded,
            total_bytes: total,
            percent,
        },
    );
}

/// Downloads, checksum-verifies, and stages `<id>.fsplugin` from GitHub Releases (`LYX9527/fast-shell`).
pub async fn download_and_stage_plugin(
    app: Option<&AppHandle>,
    id: &str,
) -> Result<StagedPluginBundle, String> {
    let _ = required_protocol_for(id)?;
    let tag = current_platform_asset_tag();
    let client = build_github_client(180)?;

    let discovered = {
        let existing = remote_plugin_cache().lock().ok().and_then(|g| g.get(id).cloned());
        match existing {
            Some(d) => Some(d),
            None => fetch_remote_plugin_catalog(&client)
                .await
                .ok()
                .and_then(|mut m| m.remove(id)),
        }
    };

    let candidates: Vec<DiscoveredPluginRelease> = if let Some(d) = discovered {
        vec![d]
    } else {
        let asset_name = format!("FastShell-Plugin-{id}-{APP_VERSION}-{tag}.tar.gz");
        let sum_names = checksum_manifest_names_for_tag(tag);
        vec![
            DiscoveredPluginRelease {
                version: APP_VERSION.to_string(),
                asset_name: asset_name.clone(),
                download_url: format!(
                    "https://github.com/LYX9527/fast-shell/releases/latest/download/{asset_name}"
                ),
                size_bytes: 0,
                checksum_urls: sum_names
                    .iter()
                    .map(|s| format!("https://github.com/LYX9527/fast-shell/releases/latest/download/{s}"))
                    .collect(),
            },
            DiscoveredPluginRelease {
                version: APP_VERSION.to_string(),
                asset_name: asset_name.clone(),
                download_url: format!(
                    "https://github.com/LYX9527/fast-shell/releases/download/v{APP_VERSION}/{asset_name}"
                ),
                size_bytes: 0,
                checksum_urls: sum_names
                    .iter()
                    .map(|s| {
                        format!("https://github.com/LYX9527/fast-shell/releases/download/v{APP_VERSION}/{s}")
                    })
                    .collect(),
            },
        ]
    };

    let mut last_err = String::new();
    for cand in &candidates {
        if !is_allowed_github_https_url(&cand.download_url) {
            last_err = "Blocked plugin URL outside allowed HTTPS GitHub domains".to_string();
            continue;
        }
        let mut expected_sha256: Option<String> = None;
        for sum_url in &cand.checksum_urls {
            if !is_allowed_github_https_url(sum_url) {
                continue;
            }
            if let Ok(sresp) = client.get(sum_url).send().await {
                if sresp.status().is_success() {
                    if let Ok(text) = sresp.text().await {
                        if let Some(hex) = parse_sha256_for_asset(&text, &cand.asset_name) {
                            expected_sha256 = Some(hex);
                            break;
                        }
                    }
                }
            }
        }

        let tmp_archive = user_plugins_dir().join(format!(".download-{id}-{}.tar.gz", now_nanos()));
        let attempt: Result<(), String> = async {
            let mut resp = client.get(&cand.download_url).send().await.map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("HTTP {}", resp.status()));
            }
            let total = resp.content_length().filter(|&n| n > 0).unwrap_or(cand.size_bytes);
            if total > MAX_ARCHIVE_BYTES {
                return Err("Plugin archive exceeds maximum allowed size".to_string());
            }
            let mut out = fs::File::create(&tmp_archive).map_err(|e| e.to_string())?;
            let mut hasher = Sha256::new();
            let mut downloaded = 0u64;
            let mut last_emit = Instant::now();
            emit_plugin_progress(app, id, 0, total);

            while let Some(chunk) = resp.chunk().await.map_err(|e| e.to_string())? {
                downloaded = downloaded.saturating_add(chunk.len() as u64);
                if downloaded > MAX_ARCHIVE_BYTES {
                    return Err("Downloaded plugin archive exceeds size limit".to_string());
                }
                hasher.update(&chunk);
                out.write_all(&chunk).map_err(|e| e.to_string())?;
                if last_emit.elapsed() >= Duration::from_millis(45) {
                    emit_plugin_progress(app, id, downloaded, total);
                    last_emit = Instant::now();
                }
            }
            out.sync_all().map_err(|e| e.to_string())?;
            if downloaded == 0 || (cand.size_bytes > 0 && downloaded != cand.size_bytes) {
                return Err("Downloaded plugin archive size mismatch".to_string());
            }
            if let Some(ref exp_sha) = expected_sha256 {
                let actual_sha = hex::encode(hasher.finalize());
                if !actual_sha.eq_ignore_ascii_case(exp_sha) {
                    return Err(format!(
                        "Plugin archive SHA-256 mismatch (expected {exp_sha}, got {actual_sha})"
                    ));
                }
            }
            emit_plugin_progress(app, id, downloaded, total.max(downloaded));
            Ok(())
        }
        .await;

        match attempt {
            Ok(()) => {
                let staged_res = stage_plugin_from_path(&tmp_archive, Some(id));
                let _ = fs::remove_file(&tmp_archive);
                return staged_res;
            }
            Err(e) => {
                let _ = fs::remove_file(&tmp_archive);
                last_err = e;
            }
        }
    }

    Err(format!(
        "Plugin release asset not available ({last_err}). You can also import the offline .tar.gz package."
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discovers_highest_compatible_plugin_assets_and_detects_updates() {
        let releases = vec![
            serde_json::json!({
                "tag_name": "v1.0.0",
                "draft": false,
                "prerelease": false,
                "assets": [
                    {
                        "name": "FastShell-Plugin-mongo-1.0.0-windows-amd64.tar.gz",
                        "browser_download_url": "https://github.com/LYX9527/fast-shell/releases/download/v1.0.0/FastShell-Plugin-mongo-1.0.0-windows-amd64.tar.gz",
                        "size": 2000000
                    }
                ]
            }),
            serde_json::json!({
                "tag_name": "v1.2.0",
                "draft": false,
                "prerelease": false,
                "assets": [
                    {
                        "name": "FastShell-Plugin-mongo-1.2.0-windows-amd64.tar.gz",
                        "browser_download_url": "https://github.com/LYX9527/fast-shell/releases/download/v1.2.0/FastShell-Plugin-mongo-1.2.0-windows-amd64.tar.gz",
                        "size": 2280000
                    },
                    {
                        "name": "SHA256SUMS-windows-amd64.txt",
                        "browser_download_url": "https://github.com/LYX9527/fast-shell/releases/download/v1.2.0/SHA256SUMS-windows-amd64.txt",
                        "size": 512
                    }
                ]
            }),
        ];

        let catalog = discover_best_plugins_from_releases(&releases, "windows-amd64");
        let mongo = catalog.get("mongo").expect("mongo asset discovered");
        assert_eq!(mongo.version, "1.2.0");
        assert_eq!(mongo.checksum_urls.len(), 1);

        assert_eq!(
            compute_plugin_update_fields(true, "1.1.0", Some(&mongo.version)),
            ("1.2.0".to_string(), true)
        );
        assert_eq!(
            compute_plugin_update_fields(true, "1.2.0", Some(&mongo.version)),
            ("1.2.0".to_string(), false)
        );
        assert_eq!(
            compute_plugin_update_fields(false, "", Some(&mongo.version)),
            ("1.2.0".to_string(), false)
        );
    }
}
