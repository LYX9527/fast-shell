//! AWS SigV4 Request Signing, Query-String Presigning & Tunnel Transport for S3/OSS/COS/R2/MinIO (`s3_sigv4.rs`).

use crate::k8s_host::K8sHost;
use crate::sync_migration::{
    format_utc_amz_timestamps, hmac_sha256, s3_uri_encode_segment,
};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use sha2::{Digest, Sha256};
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub(crate) struct S3ResolvedCtx {
    pub scheme: String,
    pub orig_host: String,
    pub orig_port: u16,
    pub region: String,
    pub access_key: String,
    pub secret_key: String,
    pub session_token: String,
    pub path_style: bool,
    pub default_bucket: String,
    pub ca_pem: String,
    pub skip_verify: bool,
}

pub(crate) fn resolve_s3_ctx(
    store: &WorkbenchStore,
    profile_id: &str,
) -> Result<(ConnectionProfile, S3ResolvedCtx), String> {
    let p = store
        .load_profiles()
        .into_iter()
        .find(|x| x.id == profile_id)
        .ok_or_else(|| format!("S3 profile '{profile_id}' not found"))?;
    let secret_override = SecretVault::get(&format!("profile:{}:password", p.id))
        .ok()
        .flatten()
        .filter(|s| !s.is_empty());
    let ctx = resolve_s3_ctx_from_profile(&p, secret_override)?;
    Ok((p, ctx))
}

pub(crate) fn resolve_s3_ctx_from_profile(
    p: &ConnectionProfile,
    vault_secret: Option<String>,
) -> Result<S3ResolvedCtx, String> {
    let secret_key = vault_secret
        .filter(|s| !s.is_empty())
        .or_else(|| p.options.get("secretKey").cloned())
        .unwrap_or_default();
    let access_key = p
        .options
        .get("accessKey")
        .or_else(|| p.options.get("accessKeyId"))
        .cloned()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| p.user.trim().to_string());
    if access_key.is_empty() || secret_key.is_empty() {
        return Err("S3 Access Key and Secret Key are required".into());
    }
    let region = p
        .options
        .get("s3Region")
        .filter(|s| !s.trim().is_empty())
        .or_else(|| p.options.get("region").filter(|s| !s.trim().is_empty()))
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|| {
            if p.host.contains("r2.cloudflarestorage.com") {
                "auto".into()
            } else {
                "us-east-1".into()
            }
        });
    let raw_ep = p
        .options
        .get("endpoint")
        .cloned()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| p.host.trim().to_string());
    let ep_url = if raw_ep.is_empty() {
        format!("https://s3.{region}.amazonaws.com")
    } else if raw_ep.contains("://") {
        raw_ep
    } else {
        let scheme = if p.tls_mode == "plain" { "http" } else { "https" };
        if p.port > 0 && !raw_ep.contains(':') {
            format!("{scheme}://{raw_ep}:{}", p.port)
        } else {
            format!("{scheme}://{raw_ep}")
        }
    };
    let u = url::Url::parse(&ep_url).map_err(|e| format!("Invalid S3 endpoint '{ep_url}': {e}"))?;
    let scheme = u.scheme().to_string();
    let orig_host = u.host_str().ok_or("S3 endpoint missing host")?.to_string();
    let orig_port = u.port_or_known_default().unwrap_or(if scheme == "http" { 80 } else { 443 });
    let is_cloud_vhost = orig_host.ends_with("amazonaws.com")
        || orig_host.ends_with("aliyuncs.com")
        || orig_host.ends_with("myqcloud.com")
        || orig_host.ends_with("r2.cloudflarestorage.com");
    let path_style = p
        .options
        .get("s3PathStyle")
        .filter(|s| !s.trim().is_empty())
        .or_else(|| p.options.get("pathStyle").filter(|s| !s.trim().is_empty()))
        .or_else(|| p.options.get("forcePathStyle").filter(|s| !s.trim().is_empty()))
        .map(|v| v == "true" || v == "1")
        .unwrap_or(!is_cloud_vhost);

    Ok(S3ResolvedCtx {
        scheme,
        orig_host,
        orig_port,
        region,
        access_key,
        secret_key,
        session_token: p.options.get("sessionToken").cloned().unwrap_or_default(),
        path_style,
        default_bucket: p
            .options
            .get("bucket")
            .cloned()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| p.database.trim().to_string()),
        ca_pem: p.ca_pem.clone(),
        skip_verify: p.tls_mode == "encryptOnly"
            || p.options.get("insecureSkipVerify").is_some_and(|v| v == "true"),
    })
}

pub(crate) fn format_s3_host_authority(ctx: &S3ResolvedCtx, bucket: Option<&str>) -> (String, String) {
    let base_host = match bucket.filter(|b| !b.is_empty() && !ctx.path_style) {
        Some(b) if !ctx.orig_host.starts_with(&format!("{b}.")) => format!("{b}.{}", ctx.orig_host),
        _ => ctx.orig_host.clone(),
    };
    let is_std = (ctx.scheme == "https" && ctx.orig_port == 443) || (ctx.scheme == "http" && ctx.orig_port == 80);
    let authority = if is_std {
        base_host.clone()
    } else {
        format!("{base_host}:{}", ctx.orig_port)
    };
    (base_host, authority)
}

pub(crate) fn build_s3_canonical_uri(ctx: &S3ResolvedCtx, bucket: Option<&str>, key: Option<&str>) -> String {
    let mut segs: Vec<String> = Vec::new();
    if ctx.path_style {
        if let Some(b) = bucket.filter(|s| !s.is_empty()) {
            segs.push(s3_uri_encode_segment(b));
        }
    }
    if let Some(k) = key.filter(|s| !s.is_empty()) {
        for part in k.trim_start_matches('/').split('/') {
            if !part.is_empty() {
                segs.push(s3_uri_encode_segment(part));
            }
        }
    }
    if segs.is_empty() {
        "/".into()
    } else {
        let mut p = format!("/{}", segs.join("/"));
        if key.is_some_and(|k| k.ends_with('/') && k.len() > 1) {
            p.push('/');
        }
        p
    }
}

pub(crate) fn derive_sigv4_signing_key(secret: &str, date_stamp: &str, region: &str) -> [u8; 32] {
    let k_date = hmac_sha256(format!("AWS4{secret}").as_bytes(), date_stamp.as_bytes());
    let k_region = hmac_sha256(&k_date, region.as_bytes());
    let k_service = hmac_sha256(&k_region, b"s3");
    hmac_sha256(&k_service, b"aws4_request")
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn execute_s3_signed(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile: &ConnectionProfile,
    ctx: &S3ResolvedCtx,
    method: &str,
    bucket: Option<&str>,
    key: Option<&str>,
    mut query_pairs: Vec<(String, String)>,
    extra_headers: &[(&str, &str)],
    body: Vec<u8>,
) -> Result<reqwest::Response, String> {
    let (connect_host, sig_host_hdr) = format_s3_host_authority(ctx, bucket);
    let canonical_uri = build_s3_canonical_uri(ctx, bucket, key);

    query_pairs.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let canonical_query = query_pairs
        .iter()
        .map(|(k, v)| format!("{}={}", s3_uri_encode_segment(k), s3_uri_encode_segment(v)))
        .collect::<Vec<_>>()
        .join("&");

    let payload_hash = hex::encode(Sha256::digest(&body));
    let now_secs = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let (amz_date, date_stamp) = format_utc_amz_timestamps(now_secs);

    let mut signed_map: Vec<(String, String)> = vec![
        ("host".into(), sig_host_hdr.clone()),
        ("x-amz-content-sha256".into(), payload_hash.clone()),
        ("x-amz-date".into(), amz_date.clone()),
    ];
    if !ctx.session_token.is_empty() {
        signed_map.push(("x-amz-security-token".into(), ctx.session_token.clone()));
    }
    signed_map.sort_by(|a, b| a.0.cmp(&b.0));
    let canonical_headers = signed_map.iter().map(|(k, v)| format!("{k}:{}\n", v.trim())).collect::<String>();
    let signed_headers = signed_map.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>().join(";");

    let canonical_req = format!(
        "{method}\n{canonical_uri}\n{canonical_query}\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    );
    let scope = format!("{date_stamp}/{}/s3/aws4_request", ctx.region);
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}",
        hex::encode(Sha256::digest(canonical_req.as_bytes()))
    );
    let sig_key = derive_sigv4_signing_key(&ctx.secret_key, &date_stamp, &ctx.region);
    let signature = hex::encode(hmac_sha256(&sig_key, string_to_sign.as_bytes()));
    let auth_hdr = format!(
        "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed_headers}, Signature={signature}",
        ctx.access_key
    );

    let timeout_secs = if body.len() > 4 * 1024 * 1024 { 300 } else { 60 };
    let mut b = reqwest::Client::builder().timeout(Duration::from_secs(timeout_secs));
    if ctx.skip_verify {
        b = b.danger_accept_invalid_certs(true);
    } else if !ctx.ca_pem.trim().is_empty() {
        for der in crate::services_host::parse_all_pem_cert_ders(&ctx.ca_pem)? {
            if let Ok(c) = reqwest::Certificate::from_der(&der) {
                b = b.add_root_certificate(c);
            }
        }
    }

    let mut _tun: Option<EphemeralTunnel> = None;
    let url_authority = if let Some((_, lp)) = k8s
        .resolve_k8s_tunnel_for_profile(store, term_mgr, profile, ctx.orig_port)
        .await?
    {
        if connect_host.parse::<IpAddr>().is_err() {
            b = b.resolve(&connect_host, SocketAddr::from(([127, 0, 0, 1], lp)));
            format!("{connect_host}:{lp}")
        } else {
            format!("127.0.0.1:{lp}")
        }
    } else if !profile.ssh_tunnel_profile_id.trim().is_empty() {
        let t = term_mgr
            .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &connect_host, ctx.orig_port)
            .await?;
        let lp = t.local_port;
        _tun = Some(t);
        if connect_host.parse::<IpAddr>().is_err() {
            b = b.resolve(&connect_host, SocketAddr::from(([127, 0, 0, 1], lp)));
            format!("{connect_host}:{lp}")
        } else {
            format!("127.0.0.1:{lp}")
        }
    } else {
        sig_host_hdr.clone()
    };

    let full_url = if canonical_query.is_empty() {
        format!("{}://{url_authority}{canonical_uri}", ctx.scheme)
    } else {
        format!("{}://{url_authority}{canonical_uri}?{canonical_query}", ctx.scheme)
    };
    let cl = b.build().map_err(|e| e.to_string())?;
    let m = reqwest::Method::from_bytes(method.as_bytes()).map_err(|e| e.to_string())?;
    let mut req = cl
        .request(m, &full_url)
        .header("Host", &sig_host_hdr)
        .header("x-amz-date", &amz_date)
        .header("x-amz-content-sha256", &payload_hash)
        .header("Authorization", auth_hdr);
    if !ctx.session_token.is_empty() {
        req = req.header("x-amz-security-token", &ctx.session_token);
    }
    for &(hk, hv) in extra_headers {
        req = req.header(hk, hv);
    }
    if !body.is_empty() {
        req = req.body(body);
    }
    let resp = req.send().await.map_err(|e| format!("S3 request failed: {e}"))?;
    if !resp.status().is_success() && resp.status().as_u16() != 206 {
        let code = resp.status();
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("S3 HTTP {code}: {}", &txt[..txt.len().min(360)]));
    }
    Ok(resp)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_s3_region_and_path_style_from_frontend_keys() {
        let mut p: ConnectionProfile = serde_json::from_value(serde_json::json!({
            "id": "oss-1",
            "name": "Aliyun OSS",
            "kind": "s3",
            "host": "https://oss-cn-hangzhou.aliyuncs.com",
            "user": "LTAI5tTestKey123456"
        }))
        .unwrap();
        p.options.insert("s3Region".into(), "cn-hangzhou".into());
        p.options.insert("s3PathStyle".into(), "false".into());

        let ctx = resolve_s3_ctx_from_profile(&p, Some("test-secret".into())).unwrap();
        assert_eq!(ctx.region, "cn-hangzhou");
        assert!(!ctx.path_style);

        p.options.insert("s3PathStyle".into(), "true".into());
        let ctx_ps = resolve_s3_ctx_from_profile(&p, Some("test-secret".into())).unwrap();
        assert!(ctx_ps.path_style);
    }
}
