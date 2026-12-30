//! Shared Release Security Policy, SemVer Precedence, Asset Matching, and `SHA256SUMS` Verification.

use crate::plugin_manager::APP_VERSION;
use std::cmp::Ordering;
use std::time::Duration;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReleaseAssetMeta {
    pub name: String,
    pub download_url: String,
    pub size: u64,
}

pub fn parse_semver_tuple(raw: &str) -> (u64, u64, u64) {
    let trimmed = raw.trim().trim_start_matches(['v', 'V']);
    let core = trimmed.split(['-', '+']).next().unwrap_or("");
    let mut parts = core.split('.');
    let major = parts.next().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
    let minor = parts.next().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
    let patch = parts.next().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
    (major, minor, patch)
}

pub fn compare_semver(a: &str, b: &str) -> Ordering {
    parse_semver_tuple(a).cmp(&parse_semver_tuple(b))
}

/// Enforces strict HTTPS GitHub release & CDN domain allowlist:
/// `api.github.com`, `github.com`, `release-assets.githubusercontent.com`,
/// `objects.githubusercontent.com`, `*.githubusercontent.com`, `*.blob.core.windows.net`.
pub fn is_allowed_github_https_url(raw_url: &str) -> bool {
    let Ok(parsed) = url::Url::parse(raw_url.trim()) else {
        return false;
    };
    if parsed.scheme() != "https" || !parsed.username().is_empty() || parsed.password().is_some() {
        return false;
    }
    let Some(host_raw) = parsed.host_str() else {
        return false;
    };
    let host = host_raw.trim_end_matches('.').to_ascii_lowercase();
    host == "api.github.com"
        || host == "github.com"
        || host == "release-assets.githubusercontent.com"
        || host == "objects.githubusercontent.com"
        || (host.ends_with(".githubusercontent.com") && host.len() > ".githubusercontent.com".len())
        || (host.ends_with(".blob.core.windows.net") && host.len() > ".blob.core.windows.net".len())
}

pub fn build_github_client(timeout_secs: u64) -> Result<reqwest::Client, String> {
    let policy = reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 10 {
            return attempt.error("Exceeded maximum redirect depth");
        }
        if is_allowed_github_https_url(attempt.url().as_str()) {
            attempt.follow()
        } else {
            attempt.error("Blocked redirect outside allowed HTTPS GitHub domains")
        }
    });
    reqwest::Client::builder()
        .timeout(Duration::from_secs(timeout_secs))
        .redirect(policy)
        .user_agent(format!("FastShell/{APP_VERSION}"))
        .build()
        .map_err(|e| e.to_string())
}

/// Parses an exact 64-hex SHA-256 digest for `target_filename` from a `SHA256SUMS*` manifest.
pub fn parse_sha256_for_asset(manifest_text: &str, target_filename: &str) -> Option<String> {
    let target = target_filename.trim();
    if target.is_empty() {
        return None;
    }
    let is_valid_hex64 = |s: &str| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit());
    for raw_line in manifest_text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(rest) = line.strip_prefix("SHA256 (") {
            if let Some((fname, hex_part)) = rest.rsplit_once(") = ") {
                let base = fname.rsplit(['/', '\\']).next().unwrap_or(fname).trim();
                let hex = hex_part.trim();
                if base == target && is_valid_hex64(hex) {
                    return Some(hex.to_ascii_lowercase());
                }
            }
            continue;
        }
        let mut cols = line.split_whitespace();
        let Some(digest) = cols.next() else {
            continue;
        };
        if !is_valid_hex64(digest) {
            continue;
        }
        let tail = line[digest.len()..].trim().trim_start_matches('*').trim();
        let base = tail.rsplit(['/', '\\']).next().unwrap_or(tail);
        if tail == target || base == target {
            return Some(digest.to_ascii_lowercase());
        }
    }
    None
}

pub fn extract_release_assets(release_json: &serde_json::Value) -> Vec<ReleaseAssetMeta> {
    let Some(arr) = release_json.get("assets").and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|a| {
            let name = a.get("name")?.as_str()?.trim().to_string();
            let download_url = a.get("browser_download_url")?.as_str()?.trim().to_string();
            let size = a.get("size").and_then(|v| v.as_u64()).unwrap_or(0);
            if name.is_empty() || !is_allowed_github_https_url(&download_url) {
                return None;
            }
            Some(ReleaseAssetMeta {
                name,
                download_url,
                size,
            })
        })
        .collect()
}

/// Matches the installer asset and ordered `SHA256SUMS*` assets for `(os, arch)`.
pub fn match_release_installer_for_target(
    version: &str,
    assets: &[ReleaseAssetMeta],
    os: &str,
    arch: &str,
) -> Option<(ReleaseAssetMeta, Vec<ReleaseAssetMeta>)> {
    let ver = version.trim().trim_start_matches(['v', 'V']);
    let valid: Vec<&ReleaseAssetMeta> = assets
        .iter()
        .filter(|a| is_allowed_github_https_url(&a.download_url))
        .collect();

    let (installer, sum_names): (Option<ReleaseAssetMeta>, Vec<String>) = match (os, arch) {
        ("windows", "x86_64") => {
            let exact = format!("FastShell_{ver}_x64-setup.exe");
            let found = valid
                .iter()
                .find(|a| a.name == exact)
                .or_else(|| {
                    valid
                        .iter()
                        .find(|a| a.name.starts_with("FastShell_") && a.name.ends_with("_x64-setup.exe"))
                })
                .map(|a| (*a).clone());
            (found, vec!["SHA256SUMS-windows-amd64.txt".into(), "SHA256SUMS-windows.txt".into()])
        }
        ("windows", "aarch64") => {
            let exact = format!("FastShell_{ver}_arm64-setup.exe");
            let found = valid
                .iter()
                .find(|a| a.name == exact)
                .or_else(|| {
                    valid
                        .iter()
                        .find(|a| a.name.starts_with("FastShell_") && a.name.ends_with("_arm64-setup.exe"))
                })
                .map(|a| (*a).clone());
            (found, vec!["SHA256SUMS-windows-arm64.txt".into(), "SHA256SUMS-windows.txt".into()])
        }
        ("macos", "aarch64" | "arm64" | "x86_64") => {
            let mac_arch = if arch == "x86_64" { "x86_64" } else { "arm64" };
            let prefix = format!("FastShell-{ver}-build");
            let suffix = format!("-macos-{mac_arch}.dmg");
            let found = valid
                .iter()
                .find(|a| a.name.starts_with(&prefix) && a.name.ends_with(&suffix))
                .or_else(|| {
                    valid
                        .iter()
                        .find(|a| a.name.starts_with("FastShell-") && a.name.ends_with(&suffix))
                })
                .map(|a| (*a).clone());
            (found, vec![format!("SHA256SUMS-macos-{mac_arch}.txt"), "SHA256SUMS.txt".into()])
        }
        _ => return None,
    };

    let inst = installer?;
    let sums: Vec<ReleaseAssetMeta> = sum_names
        .iter()
        .filter_map(|sname| valid.iter().find(|a| &a.name == sname).map(|a| (*a).clone()))
        .collect();
    (!sums.is_empty()).then_some((inst, sums))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_asset(name: &str, size: u64) -> ReleaseAssetMeta {
        ReleaseAssetMeta {
            name: name.to_string(),
            download_url: format!("https://github.com/LYX9527/fast-shell/releases/download/v1.1.0/{name}"),
            size,
        }
    }

    #[test]
    fn strict_github_https_allowlist_blocks_untrusted_domains_and_http() {
        assert!(is_allowed_github_https_url("https://api.github.com/repos/LYX9527/fast-shell/releases"));
        assert!(is_allowed_github_https_url(
            "https://github.com/LYX9527/fast-shell/releases/download/v1.1.0/FastShell_1.1.0_x64-setup.exe"
        ));
        assert!(is_allowed_github_https_url("https://objects.githubusercontent.com/asset/123"));
        assert!(is_allowed_github_https_url("https://release-assets.githubusercontent.com/asset/456"));
        assert!(is_allowed_github_https_url("https://githubprod.blob.core.windows.net/releases/789"));

        assert!(!is_allowed_github_https_url("http://github.com/LYX9527/fast-shell"));
        assert!(!is_allowed_github_https_url("https://user:pw@github.com/LYX9527/fast-shell"));
        assert!(!is_allowed_github_https_url("https://evil-github.com/payload.exe"));
        assert!(!is_allowed_github_https_url("https://githubusercontent.com/payload.exe"));
        assert!(!is_allowed_github_https_url("https://attacker.example.com/github.com/payload.exe"));
    }

    #[test]
    fn parses_sha256sums_across_gnu_binary_path_and_bsd_formats() {
        let d_win = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let d_plug = "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789";
        let d_mac = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
        let manifest = format!(
            "# Release checksums\r\n\
             {d_win}  FastShell_1.1.0_x64-setup.exe\r\n\
             {d_plug} *dist/FastShell-Plugin-sql-1.1.0-windows-amd64.tar.gz\r\n\
             SHA256 (FastShell-1.1.0-build110-macos-arm64.dmg) = {d_mac}\r\n\
             shorthex  corrupt.exe\r\n"
        );
        assert_eq!(parse_sha256_for_asset(&manifest, "FastShell_1.1.0_x64-setup.exe").as_deref(), Some(d_win));
        assert_eq!(
            parse_sha256_for_asset(&manifest, "FastShell-Plugin-sql-1.1.0-windows-amd64.tar.gz").as_deref(),
            Some(d_plug.to_ascii_lowercase()).as_deref()
        );
        assert_eq!(
            parse_sha256_for_asset(&manifest, "FastShell-1.1.0-build110-macos-arm64.dmg").as_deref(),
            Some(d_mac)
        );
        assert_eq!(parse_sha256_for_asset(&manifest, "corrupt.exe"), None);
    }

    #[test]
    fn matches_windows_and_macos_release_installers_and_checksum_fallbacks() {
        let assets = vec![
            mk_asset("FastShell_1.1.0_x64-setup.exe", 22_313_984),
            mk_asset("FastShell_1.1.0_arm64-setup.exe", 19_005_440),
            mk_asset("FastShell-1.1.0-build110-macos-arm64.dmg", 26_204_160),
            mk_asset("FastShell-1.1.0-build110-macos-x86_64.dmg", 29_087_744),
            mk_asset("SHA256SUMS-windows-amd64.txt", 512),
            mk_asset("SHA256SUMS-windows.txt", 1024),
            mk_asset("SHA256SUMS.txt", 2048),
        ];
        let (win64, win64_sums) = match_release_installer_for_target("1.1.0", &assets, "windows", "x86_64").unwrap();
        assert_eq!(win64.name, "FastShell_1.1.0_x64-setup.exe");
        assert_eq!(win64_sums[0].name, "SHA256SUMS-windows-amd64.txt");
        let (win_arm, win_arm_sums) = match_release_installer_for_target("1.1.0", &assets, "windows", "aarch64").unwrap();
        assert_eq!(win_arm.name, "FastShell_1.1.0_arm64-setup.exe");
        assert_eq!(win_arm_sums[0].name, "SHA256SUMS-windows.txt");
        let (mac_arm, mac_sums) = match_release_installer_for_target("1.1.0", &assets, "macos", "aarch64").unwrap();
        assert_eq!(mac_arm.name, "FastShell-1.1.0-build110-macos-arm64.dmg");
        assert_eq!(mac_sums[0].name, "SHA256SUMS.txt");
        let (mac_x64, _) = match_release_installer_for_target("1.1.0", &assets, "macos", "x86_64").unwrap();
        assert_eq!(mac_x64.name, "FastShell-1.1.0-build110-macos-x86_64.dmg");
    }

    #[test]
    fn compares_semantic_versions_accurately() {
        assert_eq!(compare_semver("1.1.0", "1.0.0"), Ordering::Greater);
        assert_eq!(compare_semver("v1.1.0", "1.1.0-rc1"), Ordering::Equal);
        assert_eq!(compare_semver("1.0.9", "1.1.0"), Ordering::Less);
        assert_eq!(compare_semver("2.0.0", "1.99.99"), Ordering::Greater);
    }
}
