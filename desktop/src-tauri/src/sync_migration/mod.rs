//! Competitor Migration Hub & Zero-Knowledge E2EE Backup / Cloud Sync (`sync_migration.rs`):
//! 1. **Competitor Migration Hub** (`xshell`, `finalshell`, `termius`, `securecrt`, `dbeaver`, `ardm`):
//!    - Parses individual files or recursive directory trees into `ConnectionProfile`s, hierarchical
//!      `ConnectionGroup`s, companion SSH jump-host profiles, port-forwarding rules, and vault secrets.
//! 2. **Master-Password Encrypted Backup (`.fsbackup`) & Cloud Sync (`folder` / `webdav` / `s3`)**:
//!    - Universal `FSBK1` envelope (`Argon2id` + `AES-256-GCM`) packing connections, groups, settings,
//!      workspaces, snippets, API library, SQLite `kv`, managed SSH private keys, `SecretVault` secrets,
//!      and frontend `extra_state_json`.
//!    - Pure-Rust AWS Signature Version 4 (`s3` service) HMAC-SHA256 client supporting AWS S3,
//!      Cloudflare R2, Aliyun OSS, Tencent COS, and MinIO alongside WebDAV and local/cloud folders.

mod db_redis_importers;
mod fsbk_sync;
mod terminal_importers;
mod termius_securecrt_importers;

pub use fsbk_sync::{export_encrypted_backup_file, import_encrypted_backup_file};
#[allow(unused_imports)]
pub use fsbk_sync::{FsBackupSshVaultKey, Fsbk1Envelope, DEFAULT_SYNC_FILENAME, FSBK1_MAGIC};

use crate::vault::{ConnectionGroup, ConnectionProfile, SecretVault, WorkbenchStore};
use db_redis_importers::{parse_ardm_import, parse_dbeaver_import};
use fsbk_sync::{build_encrypted_fsbackup_bytes, decrypt_and_restore_fsbackup_bytes};
use hmac::{Hmac, KeyInit as HmacKeyInit, Mac};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use terminal_importers::{
    parse_finalshell_import, parse_securecrt_import, parse_termius_import, parse_xshell_import,
};

type HmacSha256 = Hmac<Sha256>;

// ============================================================================
// 1. COMPETITOR MIGRATION HUB (6 Mainstream Formats)
// ============================================================================

#[derive(Debug, Default)]
pub struct CompetitorImportResult {
    pub profiles: Vec<ConnectionProfile>,
    pub groups: Vec<ConnectionGroup>,
    /// `(account_key, secret_value)` pairs for `SecretVault::set` (e.g. `("profile:<id>:password", "...")`)
    pub secrets: Vec<(String, String)>,
    pub forwards: Vec<serde_json::Value>,
}

fn now_epoch_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn next_import_id(prefix: &str) -> String {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    format!("{prefix}-{ts:x}-{n:x}")
}

fn default_imported_profile(name: String, kind: &str, host: String, port: u16) -> ConnectionProfile {
    ConnectionProfile {
        id: next_import_id(kind),
        name,
        group: String::new(),
        group_id: None,
        icon: String::new(),
        kind: kind.to_string(),
        engine: String::new(),
        host,
        port,
        user: String::new(),
        database: String::new(),
        file_path: String::new(),
        tls_mode: "automatic".to_string(),
        ca_pem: String::new(),
        ssh_tunnel_profile_id: String::new(),
        ssh_hops: Vec::new(),
        auth_mode: "password".to_string(),
        options: BTreeMap::new(),
        pinned: false,
        tags: Vec::new(),
        updated_at: now_epoch_secs(),
    }
}

/// Maintains deduplicated hierarchical `ConnectionGroup` trees while importing directory structures.
struct GroupTreeBuilder {
    groups: Vec<ConnectionGroup>,
}

impl GroupTreeBuilder {
    fn new(existing: &[ConnectionGroup]) -> Self {
        Self {
            groups: existing.to_vec(),
        }
    }

    fn ensure_path(&mut self, segments: &[String]) -> Option<(String, String)> {
        let clean: Vec<&str> = segments
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty() && *s != ".")
            .collect();
        if clean.is_empty() {
            return None;
        }
        let mut parent_id: Option<String> = None;
        let mut display_parts = Vec::with_capacity(clean.len());
        for seg in clean {
            display_parts.push(seg);
            if let Some(found) = self
                .groups
                .iter()
                .find(|g| g.name.eq_ignore_ascii_case(seg) && g.parent_id == parent_id)
            {
                parent_id = Some(found.id.clone());
            } else {
                let id = next_import_id("grp");
                self.groups.push(ConnectionGroup {
                    id: id.clone(),
                    name: seg.to_string(),
                    parent_id: parent_id.clone(),
                    icon: "folder".to_string(),
                    env_tier: String::new(),
                    linked_api_env_id: None,
                    is_project_group: false,
                    updated_at: now_epoch_secs(),
                });
                parent_id = Some(id);
            }
        }
        parent_id.map(|id| (id, display_parts.join(" / ")))
    }

    fn into_new_groups(self, existing: &[ConnectionGroup]) -> Vec<ConnectionGroup> {
        let existing_ids: HashSet<&str> = existing.iter().map(|g| g.id.as_str()).collect();
        self.groups
            .into_iter()
            .filter(|g| !existing_ids.contains(g.id.as_str()))
            .collect()
    }
}

fn collect_files_recursive(
    root: &Path,
    max_files: usize,
    predicate: &dyn Fn(&Path) -> bool,
) -> Result<Vec<PathBuf>, String> {
    if !root.exists() {
        return Err(format!("Import path does not exist: {}", root.display()));
    }
    if root.is_file() {
        return Ok(vec![root.to_path_buf()]);
    }
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let entries = match fs::read_dir(&dir) {
            Ok(rd) => rd,
            Err(_) => continue,
        };
        let mut children: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
        children.sort();
        for p in children {
            if p.is_dir() {
                let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
                if !name.starts_with('.') || name == ".dbeaver" {
                    stack.push(p);
                }
            } else if p.is_file() && predicate(&p) {
                out.push(p);
                if out.len() >= max_files {
                    return Ok(out);
                }
            }
        }
    }
    Ok(out)
}

fn relative_parent_segments(root: &Path, file: &Path) -> Vec<String> {
    if !root.is_dir() {
        return Vec::new();
    }
    let Ok(rel) = file.strip_prefix(root) else {
        return Vec::new();
    };
    let Some(parent) = rel.parent() else {
        return Vec::new();
    };
    parent
        .components()
        .filter_map(|c| c.as_os_str().to_str().map(|s| s.to_string()))
        .filter(|s| !s.is_empty())
        .collect()
}

pub fn parse_competitor_connections(
    kind: &str,
    path: &Path,
    existing_profiles: &[ConnectionProfile],
    existing_groups: &[ConnectionGroup],
) -> Result<CompetitorImportResult, String> {
    match kind.trim().to_ascii_lowercase().as_str() {
        "xshell" => parse_xshell_import(path, existing_groups),
        "finalshell" => parse_finalshell_import(path, existing_groups),
        "termius" => parse_termius_import(path, existing_groups),
        "securecrt" => parse_securecrt_import(path, existing_groups),
        "dbeaver" => parse_dbeaver_import(path, existing_profiles, existing_groups),
        "ardm" => parse_ardm_import(path, existing_profiles, existing_groups),
        other => Err(format!("Unsupported competitor import kind: {other}")),
    }
}

fn json_str(val: &serde_json::Value, keys: &[&str]) -> Option<String> {
    for k in keys {
        if let Some(v) = val.get(*k) {
            if let Some(s) = v.as_str() {
                return Some(s.trim().to_string());
            }
        }
    }
    None
}

fn json_id_str(val: &serde_json::Value, keys: &[&str]) -> Option<String> {
    for k in keys {
        if let Some(v) = val.get(*k) {
            match v {
                serde_json::Value::String(s) if !s.trim().is_empty() => {
                    return Some(s.trim().to_string());
                }
                serde_json::Value::Number(n) => return Some(n.to_string()),
                _ => {}
            }
        }
    }
    None
}

fn json_u16(val: &serde_json::Value, keys: &[&str]) -> Option<u16> {
    for k in keys {
        if let Some(v) = val.get(*k) {
            if let Some(n) = v.as_u64().and_then(|x| u16::try_from(x).ok()) {
                return Some(n);
            }
            if let Some(s) = v.as_str().and_then(|s| s.trim().parse::<u16>().ok()) {
                return Some(s);
            }
        }
    }
    None
}

fn write_bytes_atomic(dest: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = dest.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create directory '{}': {e}", parent.display()))?;
        }
    }
    let tmp = dest.with_extension("fsbackup.tmp");
    fs::write(&tmp, bytes).map_err(|e| format!("Failed to write backup file: {e}"))?;
    fs::rename(&tmp, dest).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("Failed to finalize backup file: {e}")
    })
}


// ============================================================================
// 3. CLOUD SYNC PROVIDERS (`folder` / `webdav` / `s3` AWS SigV4)
// ============================================================================

fn build_sync_http_client(insecure_skip_verify: bool) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(60))
        .connect_timeout(Duration::from_secs(15))
        .danger_accept_invalid_certs(insecure_skip_verify)
        .user_agent(format!("FastShell/{}", crate::plugin_manager::APP_VERSION))
        .build()
        .map_err(|e| format!("Failed to build HTTP sync client: {e}"))
}

fn resolve_folder_sync_path(config: &serde_json::Value) -> Result<PathBuf, String> {
    let folder = json_str(config, &["folderPath", "path", "dir", "directory"])
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Sync folder path ('config.folderPath' or 'config.path') is required".to_string())?;
    let file_name = json_str(config, &["fileName", "filename"])
        .filter(|s| !s.is_empty() && !s.contains(['/', '\\']))
        .unwrap_or_else(|| DEFAULT_SYNC_FILENAME.to_string());
    let p = PathBuf::from(&folder);
    if p.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("fsbackup"))
    {
        Ok(p)
    } else {
        Ok(p.join(file_name))
    }
}

fn resolve_webdav_target_url(config: &serde_json::Value) -> Result<String, String> {
    let raw_url = json_str(config, &["url", "endpoint", "webdavUrl"])
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "WebDAV URL ('config.url') is required".to_string())?;
    let file_name = json_str(config, &["fileName", "filename"])
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_SYNC_FILENAME.to_string());
    if raw_url.ends_with('/') {
        Ok(format!("{raw_url}{}", file_name.trim_start_matches('/')))
    } else if raw_url.to_ascii_lowercase().ends_with(".fsbackup") {
        Ok(raw_url)
    } else if config.get("fileName").is_some() || config.get("filename").is_some() {
        Ok(format!("{raw_url}/{}", file_name.trim_start_matches('/')))
    } else {
        Ok(raw_url)
    }
}

fn apply_webdav_auth(
    req: reqwest::RequestBuilder,
    config: &serde_json::Value,
) -> reqwest::RequestBuilder {
    if let Some(token) = json_str(config, &["bearerToken", "token"])
        .filter(|s| !s.is_empty())
        .or_else(|| {
            SecretVault::get("api_secret:sync_webdav_token")
                .ok()
                .flatten()
                .filter(|s| !s.is_empty())
        })
    {
        req.bearer_auth(token)
    } else if let Some(user) = json_str(config, &["username", "user"]).filter(|s| !s.is_empty()) {
        let pw = json_str(config, &["password"])
            .filter(|s| !s.is_empty())
            .or_else(|| {
                SecretVault::get("api_secret:sync_webdav_password")
                    .ok()
                    .flatten()
                    .filter(|s| !s.is_empty())
            });
        req.basic_auth(user, pw)
    } else {
        req
    }
}

// --- Pure-Rust AWS Signature Version 4 (`s3` service) ---

pub(crate) fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut mac =
        <HmacSha256 as HmacKeyInit>::new_from_slice(key).expect("HMAC accepts any key length");
    mac.update(data);
    mac.finalize().into_bytes().into()
}

/// Converts UNIX epoch seconds into `(YYYYMMDD, YYYYMMDDTHHMMSSZ)` UTC strings without external date crates.
pub(crate) fn format_utc_amz_timestamps(epoch_secs: u64) -> (String, String) {
    let days = (epoch_secs / 86_400) as i64;
    let rem = epoch_secs % 86_400;
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;

    // Howard Hinnant's civil_from_days algorithm (proleptic Gregorian UTC)
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };

    let date_stamp = format!("{year:04}{m:02}{d:02}");
    let amz_date = format!("{date_stamp}T{hour:02}{min:02}{sec:02}Z");
    (date_stamp, amz_date)
}

pub(crate) fn s3_uri_encode_segment(seg: &str) -> String {
    let mut out = String::with_capacity(seg.len());
    for &b in seg.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

pub(crate) fn s3_canonical_uri_path(segments: &[&str]) -> String {
    let encoded: Vec<String> = segments
        .iter()
        .filter(|s| !s.is_empty())
        .map(|s| s3_uri_encode_segment(s))
        .collect();
    format!("/{}", encoded.join("/"))
}

struct PreparedS3Request {
    url: String,
    headers: Vec<(String, String)>,
    display_target: String,
}

fn build_signed_s3_request(
    method: &str,
    config: &serde_json::Value,
    body: &[u8],
) -> Result<PreparedS3Request, String> {
    let bucket = json_str(config, &["bucket", "bucketName"])
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "S3 bucket ('config.bucket') is required".to_string())?;
    let object_key = json_str(config, &["key", "objectKey", "path", "fileName"])
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_SYNC_FILENAME.to_string());
    let access_key = json_str(config, &["accessKeyId", "accessKey"])
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "S3 accessKeyId ('config.accessKeyId') is required".to_string())?;
    let secret_key = json_str(config, &["secretAccessKey", "secretKey"])
        .filter(|s| !s.is_empty())
        .or_else(|| {
            SecretVault::get("api_secret:sync_s3_secret_key")
                .ok()
                .flatten()
                .filter(|s| !s.is_empty())
        })
        .ok_or_else(|| "S3 secretAccessKey ('config.secretKey' or SecretVault) is required".to_string())?;
    let session_token = json_str(config, &["sessionToken", "securityToken"]).unwrap_or_default();

    let raw_endpoint = json_str(config, &["endpoint", "endpointUrl"]).unwrap_or_default();
    let region = json_str(config, &["region"])
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if raw_endpoint.contains("r2.cloudflarestorage.com") {
                "auto".to_string()
            } else {
                "us-east-1".to_string()
            }
        });

    let endpoint_str = if raw_endpoint.is_empty() {
        format!("https://s3.{region}.amazonaws.com")
    } else if raw_endpoint.starts_with("http://") || raw_endpoint.starts_with("https://") {
        raw_endpoint
    } else {
        format!("https://{raw_endpoint}")
    };

    let parsed = url::Url::parse(&endpoint_str)
        .map_err(|e| format!("Invalid S3 endpoint URL '{endpoint_str}': {e}"))?;
    let scheme = parsed.scheme();
    let raw_host = parsed
        .host_str()
        .ok_or_else(|| "S3 endpoint URL is missing hostname".to_string())?;
    let port_opt = parsed.port();

    let force_path_style = config
        .get("forcePathStyle")
        .or_else(|| config.get("pathStyle"))
        .and_then(|v| v.as_bool());

    let host_already_has_bucket =
        raw_host.to_ascii_lowercase().starts_with(&format!("{}.", bucket.to_ascii_lowercase()));
    let is_ip_or_local = raw_host == "localhost"
        || raw_host.parse::<std::net::IpAddr>().is_ok()
        || port_opt.is_some_and(|p| p != 80 && p != 443);
    let is_r2_or_minio = raw_host.contains("r2.cloudflarestorage.com") || raw_host.contains("minio");

    let use_path_style = if host_already_has_bucket {
        false
    } else if let Some(explicit) = force_path_style {
        explicit
    } else {
        is_ip_or_local || is_r2_or_minio
    };

    let final_host = if host_already_has_bucket || use_path_style {
        raw_host.to_string()
    } else {
        format!("{bucket}.{raw_host}")
    };

    let host_header = match port_opt {
        Some(p) if !((scheme == "https" && p == 443) || (scheme == "http" && p == 80)) => {
            format!("{final_host}:{p}")
        }
        _ => final_host.clone(),
    };

    let mut path_segments: Vec<&str> = parsed
        .path()
        .split('/')
        .filter(|s| !s.is_empty())
        .collect();
    if use_path_style && path_segments.first().copied() != Some(bucket.as_str()) {
        path_segments.push(&bucket);
    }
    for seg in object_key.split('/').filter(|s| !s.is_empty()) {
        path_segments.push(seg);
    }

    let canonical_uri = s3_canonical_uri_path(&path_segments);
    let full_url = format!("{scheme}://{host_header}{canonical_uri}");

    let payload_hash = hex::encode(Sha256::digest(body));
    let (date_stamp, amz_date) = format_utc_amz_timestamps(now_epoch_secs());

    let mut canon_hdrs = Vec::new();
    canon_hdrs.push(("host", host_header.clone()));
    canon_hdrs.push(("x-amz-content-sha256", payload_hash.clone()));
    canon_hdrs.push(("x-amz-date", amz_date.clone()));
    if !session_token.is_empty() {
        canon_hdrs.push(("x-amz-security-token", session_token.clone()));
    }
    canon_hdrs.sort_by(|a, b| a.0.cmp(b.0));

    let canonical_headers_str: String = canon_hdrs
        .iter()
        .map(|(k, v)| format!("{k}:{}\n", v.trim()))
        .collect();
    let signed_headers_str: String = canon_hdrs
        .iter()
        .map(|(k, _)| *k)
        .collect::<Vec<_>>()
        .join(";");

    let canonical_request = format!(
        "{method}\n{canonical_uri}\n\n{canonical_headers_str}\n{signed_headers_str}\n{payload_hash}"
    );
    let canonical_req_hash = hex::encode(Sha256::digest(canonical_request.as_bytes()));
    let credential_scope = format!("{date_stamp}/{region}/s3/aws4_request");
    let string_to_sign =
        format!("AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n{canonical_req_hash}");

    let k_date = hmac_sha256(format!("AWS4{secret_key}").as_bytes(), date_stamp.as_bytes());
    let k_region = hmac_sha256(&k_date, region.as_bytes());
    let k_service = hmac_sha256(&k_region, b"s3");
    let k_signing = hmac_sha256(&k_service, b"aws4_request");
    let signature = hex::encode(hmac_sha256(&k_signing, string_to_sign.as_bytes()));

    let auth_header = format!(
        "AWS4-HMAC-SHA256 Credential={access_key}/{credential_scope}, SignedHeaders={signed_headers_str}, Signature={signature}"
    );

    let mut out_headers = vec![
        ("Host".to_string(), host_header),
        ("x-amz-content-sha256".to_string(), payload_hash),
        ("x-amz-date".to_string(), amz_date),
        ("Authorization".to_string(), auth_header),
    ];
    if !session_token.is_empty() {
        out_headers.push(("x-amz-security-token".to_string(), session_token));
    }
    if method == "PUT" {
        out_headers.push(("Content-Type".to_string(), "application/octet-stream".to_string()));
    }

    Ok(PreparedS3Request {
        url: full_url,
        headers: out_headers,
        display_target: format!("s3://{bucket}/{}", object_key.trim_start_matches('/')),
    })
}

fn extract_http_etag(headers: &reqwest::header::HeaderMap) -> Option<String> {
    headers
        .get(reqwest::header::ETAG)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn norm_etag(s: &str) -> &str {
    let t = s.trim();
    t.strip_prefix("W/").unwrap_or(t).trim_matches('"')
}

fn etags_match(a: &str, b: &str) -> bool {
    norm_etag(a) == norm_etag(b)
}

pub async fn sync_e2ee_push_snapshot(
    store: &WorkbenchStore,
    config: serde_json::Value,
    master_password: String,
    extra_state_json: Option<String>,
) -> Result<serde_json::Value, String> {
    let provider = json_str(&config, &["provider"])
        .unwrap_or_default()
        .to_ascii_lowercase();
    let bytes = build_encrypted_fsbackup_bytes(store, &master_password, extra_state_json)?;
    let insecure = config
        .get("insecureSkipVerify")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let force_push = config
        .get("force")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let expected_etag = if force_push {
        None
    } else {
        json_str(&config, &["expectedEtag", "ifMatch"])
            .filter(|s| !s.is_empty())
            .or_else(|| {
                let st = store.get_sync_status();
                if st.last_provider.as_deref() == Some(provider.as_str()) {
                    st.last_etag.filter(|s| !s.is_empty())
                } else {
                    None
                }
            })
    };

    let mut new_etag: Option<String> = None;
    let push_res: Result<String, String> = async {
        match provider.as_str() {
            "folder" | "local" | "git" => {
                let dest = resolve_folder_sync_path(&config)?;
                write_bytes_atomic(&dest, &bytes)?;
                Ok(dest.to_string_lossy().into_owned())
            }
            "webdav" => {
                let url = resolve_webdav_target_url(&config)?;
                let client = build_sync_http_client(insecure)?;
                if let Some(ref exp) = expected_etag {
                    if let Ok(head_resp) = apply_webdav_auth(client.head(&url), &config).send().await {
                        if head_resp.status().is_success() {
                            if let Some(remote_etag) = extract_http_etag(head_resp.headers()) {
                                if !etags_match(&remote_etag, exp) {
                                    return Err(format!(
                                        "SYNC_ETAG_CONFLICT: Remote WebDAV snapshot was updated by another device (remote ETag {remote_etag} != local {exp}); pull first to merge changes"
                                    ));
                                }
                            }
                        }
                    }
                }
                let req = apply_webdav_auth(
                    client
                        .put(&url)
                        .header("Content-Type", "application/octet-stream")
                        .body(bytes.clone()),
                    &config,
                );
                let resp = req
                    .send()
                    .await
                    .map_err(|e| format!("WebDAV PUT failed: {e}"))?;
                if !resp.status().is_success() {
                    let status = resp.status();
                    let body_txt = resp.text().await.unwrap_or_default();
                    return Err(format!("WebDAV PUT returned HTTP {status}: {body_txt}"));
                }
                new_etag = extract_http_etag(resp.headers());
                if new_etag.is_none() {
                    if let Ok(hr) = apply_webdav_auth(client.head(&url), &config).send().await {
                        new_etag = extract_http_etag(hr.headers());
                    }
                }
                Ok(url)
            }
            "s3" => {
                let client = build_sync_http_client(insecure)?;
                if let Some(ref exp) = expected_etag {
                    if let Ok(head_prep) = build_signed_s3_request("HEAD", &config, &[]) {
                        let mut hreq = client.head(&head_prep.url);
                        for (k, v) in head_prep.headers {
                            hreq = hreq.header(k, v);
                        }
                        if let Ok(head_resp) = hreq.send().await {
                            if head_resp.status().is_success() {
                                if let Some(remote_etag) = extract_http_etag(head_resp.headers()) {
                                    if !etags_match(&remote_etag, exp) {
                                        return Err(format!(
                                            "SYNC_ETAG_CONFLICT: Remote S3 snapshot was updated by another device (remote ETag {remote_etag} != local {exp}); pull first to merge changes"
                                        ));
                                    }
                                }
                            }
                        }
                    }
                }
                let prepared = build_signed_s3_request("PUT", &config, &bytes)?;
                let mut req = client.put(&prepared.url).body(bytes.clone());
                for (k, v) in prepared.headers {
                    req = req.header(k, v);
                }
                let resp = req
                    .send()
                    .await
                    .map_err(|e| format!("S3 PUT failed: {e}"))?;
                if !resp.status().is_success() {
                    let status = resp.status();
                    let body_txt = resp.text().await.unwrap_or_default();
                    return Err(format!("S3 PUT returned HTTP {status}: {body_txt}"));
                }
                new_etag = extract_http_etag(resp.headers());
                Ok(prepared.display_target)
            }
            other => Err(format!(
                "Unsupported E2EE sync provider '{other}' (expected 'folder', 'webdav', or 's3')"
            )),
        }
    }
    .await;

    let target_desc = match push_res {
        Ok(t) => t,
        Err(err) => {
            let _ = store.update_sync_status(|st| {
                st.last_error = Some(err.clone());
            });
            return Err(err);
        }
    };

    let synced_at = now_epoch_secs();
    let _ = store.update_sync_status(|st| {
        st.last_push_at = Some(synced_at);
        st.last_provider = Some(provider.clone());
        st.last_error = None;
        if let Some(ref et) = new_etag {
            st.last_etag = Some(et.clone());
        }
    });

    Ok(serde_json::json!({
        "ok": true,
        "version": 2,
        "provider": provider,
        "target": target_desc,
        "etag": new_etag,
        "bytesSynced": bytes.len(),
        "syncedAt": synced_at,
    }))
}

pub async fn sync_e2ee_pull_snapshot(
    store: &WorkbenchStore,
    config: serde_json::Value,
    master_password: String,
) -> Result<serde_json::Value, String> {
    let provider = json_str(&config, &["provider"])
        .unwrap_or_default()
        .to_ascii_lowercase();
    let insecure = config
        .get("insecureSkipVerify")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    let mut pulled_etag: Option<String> = None;
    let pull_res: Result<(Vec<u8>, String), String> = async {
        match provider.as_str() {
            "folder" | "local" | "git" => {
                let src = resolve_folder_sync_path(&config)?;
                let data = fs::read(&src).map_err(|e| {
                    format!(
                        "Failed to read sync snapshot '{}': {e}",
                        src.display()
                    )
                })?;
                Ok((data, src.to_string_lossy().into_owned()))
            }
            "webdav" => {
                let url = resolve_webdav_target_url(&config)?;
                let client = build_sync_http_client(insecure)?;
                let req = apply_webdav_auth(client.get(&url), &config);
                let resp = req
                    .send()
                    .await
                    .map_err(|e| format!("WebDAV GET failed: {e}"))?;
                if !resp.status().is_success() {
                    let status = resp.status();
                    let body_txt = resp.text().await.unwrap_or_default();
                    return Err(format!("WebDAV GET returned HTTP {status}: {body_txt}"));
                }
                pulled_etag = extract_http_etag(resp.headers());
                let data = resp
                    .bytes()
                    .await
                    .map_err(|e| format!("Failed to read WebDAV response body: {e}"))?
                    .to_vec();
                Ok((data, url))
            }
            "s3" => {
                let prepared = build_signed_s3_request("GET", &config, &[])?;
                let client = build_sync_http_client(insecure)?;
                let mut req = client.get(&prepared.url);
                for (k, v) in prepared.headers {
                    req = req.header(k, v);
                }
                let resp = req
                    .send()
                    .await
                    .map_err(|e| format!("S3 GET failed: {e}"))?;
                if !resp.status().is_success() {
                    let status = resp.status();
                    let body_txt = resp.text().await.unwrap_or_default();
                    return Err(format!("S3 GET returned HTTP {status}: {body_txt}"));
                }
                pulled_etag = extract_http_etag(resp.headers());
                let data = resp
                    .bytes()
                    .await
                    .map_err(|e| format!("Failed to read S3 response body: {e}"))?
                    .to_vec();
                Ok((data, prepared.display_target))
            }
            other => Err(format!(
                "Unsupported E2EE sync provider '{other}' (expected 'folder', 'webdav', or 's3')"
            )),
        }
    }
    .await;

    let (bytes, target_desc) = match pull_res {
        Ok(pair) => pair,
        Err(err) => {
            let _ = store.update_sync_status(|st| {
                st.last_error = Some(err.clone());
            });
            return Err(err);
        }
    };

    let bytes_len = bytes.len();
    let mut restored = match decrypt_and_restore_fsbackup_bytes(store, &bytes, &master_password) {
        Ok(val) => val,
        Err(err) => {
            let _ = store.update_sync_status(|st| {
                st.last_error = Some(err.clone());
            });
            return Err(err);
        }
    };

    let synced_at = now_epoch_secs();
    let _ = store.update_sync_status(|st| {
        st.last_pull_at = Some(synced_at);
        st.last_provider = Some(provider.clone());
        st.last_error = None;
        if let Some(ref et) = pulled_etag {
            st.last_etag = Some(et.clone());
        }
    });

    if let Some(obj) = restored.as_object_mut() {
        obj.insert("provider".into(), serde_json::Value::String(provider));
        obj.insert("target".into(), serde_json::Value::String(target_desc));
        if let Some(et) = pulled_etag {
            obj.insert("etag".into(), serde_json::Value::String(et));
        }
        obj.insert("bytesSynced".into(), serde_json::Value::from(bytes_len));
        obj.insert("syncedAt".into(), serde_json::Value::from(synced_at));
    }
    Ok(restored)
}
