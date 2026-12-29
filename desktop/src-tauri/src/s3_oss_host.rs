//! Pure-Rust S3 / Aliyun OSS / Tencent COS / Cloudflare R2 / MinIO Object Storage Host (`s3_oss_host.rs`).

use crate::k8s_host::K8sHost;
use crate::s3_sigv4::{
    build_s3_canonical_uri, derive_sigv4_signing_key, execute_s3_signed, format_s3_host_authority,
    resolve_s3_ctx,
};
use crate::sync_migration::{
    format_utc_amz_timestamps, hmac_sha256, s3_uri_encode_segment,
};
use crate::terminal_ssh::TerminalManager;
use crate::vault::WorkbenchStore;
use base64::Engine as _;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::Path;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct S3BucketItem {
    pub name: String,
    pub creation_date: Option<String>,
    pub region: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct S3ObjectItem {
    pub key: String,
    pub name: String,
    pub is_prefix: bool,
    pub size_bytes: u64,
    pub last_modified: Option<String>,
    pub etag: Option<String>,
    pub storage_class: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct S3ListObjectsResult {
    pub bucket: String,
    pub prefix: String,
    pub items: Vec<S3ObjectItem>,
    pub next_continuation_token: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct S3ObjectPreviewResult {
    pub key: String,
    pub content_type: String,
    pub size_bytes: u64,
    pub kind: String,
    pub text: Option<String>,
    pub base64: Option<String>,
    pub truncated: bool,
}

pub async fn list_buckets(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile_id: &str,
) -> Result<Vec<S3BucketItem>, String> {
    let (profile, ctx) = resolve_s3_ctx(store, profile_id)?;
    match execute_s3_signed(store, term_mgr, k8s, &profile, &ctx, "GET", None, None, Vec::new(), &[], Vec::new()).await {
        Ok(resp) => {
            let xml = resp.text().await.map_err(|e| e.to_string())?;
            let doc = roxmltree::Document::parse(&xml).map_err(|e| format!("Invalid S3 XML: {e}"))?;
            let mut out = Vec::new();
            for node in doc.descendants().filter(|n| n.has_tag_name("Bucket")) {
                let name = node.children().find(|c| c.has_tag_name("Name")).and_then(|c| c.text()).unwrap_or("").trim();
                if !name.is_empty() {
                    let cdate = node.children().find(|c| c.has_tag_name("CreationDate")).and_then(|c| c.text()).map(|s| s.trim().to_string());
                    out.push(S3BucketItem {
                        name: name.to_string(),
                        creation_date: cdate,
                        region: Some(ctx.region.clone()),
                    });
                }
            }
            if out.is_empty() && !ctx.default_bucket.is_empty() {
                out.push(S3BucketItem { name: ctx.default_bucket, creation_date: None, region: Some(ctx.region) });
            }
            Ok(out)
        }
        Err(_) if !ctx.default_bucket.is_empty() => Ok(vec![S3BucketItem {
            name: ctx.default_bucket,
            creation_date: None,
            region: Some(ctx.region),
        }]),
        Err(e) => Err(e),
    }
}

pub async fn list_objects(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile_id: &str,
    bucket: &str,
    prefix: Option<String>,
    continuation_token: Option<String>,
) -> Result<S3ListObjectsResult, String> {
    let (profile, ctx) = resolve_s3_ctx(store, profile_id)?;
    let pfx = prefix.unwrap_or_default();
    let mut qp = vec![
        ("delimiter".into(), "/".into()),
        ("list-type".into(), "2".into()),
        ("max-keys".into(), "500".into()),
    ];
    if !pfx.is_empty() {
        qp.push(("prefix".into(), pfx.clone()));
    }
    if let Some(ct) = continuation_token.filter(|s| !s.is_empty()) {
        qp.push(("continuation-token".into(), ct));
    }
    let resp = execute_s3_signed(store, term_mgr, k8s, &profile, &ctx, "GET", Some(bucket.trim()), None, qp, &[], Vec::new()).await?;
    let xml = resp.text().await.map_err(|e| e.to_string())?;
    let doc = roxmltree::Document::parse(&xml).map_err(|e| format!("Invalid S3 ListObjectsV2 XML: {e}"))?;

    let mut items = Vec::new();
    for cp in doc.descendants().filter(|n| n.has_tag_name("CommonPrefixes")) {
        if let Some(p_str) = cp.children().find(|c| c.has_tag_name("Prefix")).and_then(|c| c.text()) {
            let name = p_str.strip_prefix(&pfx).unwrap_or(p_str).trim_end_matches('/').to_string();
            items.push(S3ObjectItem {
                key: p_str.to_string(),
                name: if name.is_empty() { p_str.to_string() } else { name },
                is_prefix: true,
                size_bytes: 0,
                last_modified: None,
                etag: None,
                storage_class: None,
            });
        }
    }
    for cnt in doc.descendants().filter(|n| n.has_tag_name("Contents")) {
        let Some(k) = cnt.children().find(|c| c.has_tag_name("Key")).and_then(|c| c.text()) else { continue };
        if k == pfx {
            continue;
        }
        let child_txt = |tag: &str| cnt.children().find(|c| c.has_tag_name(tag)).and_then(|c| c.text());
        let sz = child_txt("Size").and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
        let name = k.strip_prefix(&pfx).unwrap_or(k).to_string();
        items.push(S3ObjectItem {
            key: k.to_string(),
            name: if name.is_empty() { k.to_string() } else { name },
            is_prefix: false,
            size_bytes: sz,
            last_modified: child_txt("LastModified").map(str::to_owned),
            etag: child_txt("ETag").map(|s| s.trim_matches('"').to_string()),
            storage_class: child_txt("StorageClass").map(str::to_owned),
        });
    }
    let is_trunc = doc.descendants().find(|n| n.has_tag_name("IsTruncated")).and_then(|n| n.text()).is_some_and(|t| t.eq_ignore_ascii_case("true"));
    let next_ct = is_trunc.then(|| doc.descendants().find(|n| n.has_tag_name("NextContinuationToken")).and_then(|n| n.text()).map(str::to_owned)).flatten();

    Ok(S3ListObjectsResult {
        bucket: bucket.trim().to_string(),
        prefix: pfx,
        items,
        next_continuation_token: next_ct,
    })
}

pub async fn get_object_preview(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile_id: &str,
    bucket: &str,
    key: &str,
) -> Result<S3ObjectPreviewResult, String> {
    const MAX_PREVIEW: usize = 512 * 1024;
    let (profile, ctx) = resolve_s3_ctx(store, profile_id)?;
    let resp = execute_s3_signed(
        store, term_mgr, k8s, &profile, &ctx, "GET", Some(bucket.trim()), Some(key),
        Vec::new(), &[("Range", "bytes=0-524287")], Vec::new(),
    ).await?;
    let ct = resp.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("application/octet-stream").to_string();
    let total_from_range = resp.headers().get("content-range").and_then(|v| v.to_str().ok()).and_then(|s| s.rsplit_once('/').and_then(|(_, tot)| tot.parse::<u64>().ok()));
    let bytes = resp.bytes().await.map_err(|e| e.to_string())?;
    let total_sz = total_from_range.unwrap_or(bytes.len() as u64);
    let truncated = total_sz > (bytes.len() as u64) || bytes.len() > MAX_PREVIEW;
    let slice = &bytes[..bytes.len().min(MAX_PREVIEW)];

    let ct_low = ct.to_ascii_lowercase();
    let k_low = key.to_ascii_lowercase();
    if ct_low.starts_with("image/") || [".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg"].iter().any(|e| k_low.ends_with(e)) {
        return Ok(S3ObjectPreviewResult {
            key: key.to_string(), content_type: ct, size_bytes: total_sz, kind: "image".into(),
            text: None, base64: Some(base64::engine::general_purpose::STANDARD.encode(slice)), truncated,
        });
    }
    if let Ok(txt) = std::str::from_utf8(slice) {
        if !slice.contains(&0) {
            let is_json = ct_low.contains("json") || k_low.ends_with(".json");
            let formatted = if is_json {
                serde_json::from_str::<serde_json::Value>(txt).ok().and_then(|v| serde_json::to_string_pretty(&v).ok()).unwrap_or_else(|| txt.to_string())
            } else {
                txt.to_string()
            };
            return Ok(S3ObjectPreviewResult {
                key: key.to_string(), content_type: ct, size_bytes: total_sz,
                kind: if is_json { "json".into() } else { "text".into() },
                text: Some(formatted), base64: None, truncated,
            });
        }
    }
    Ok(S3ObjectPreviewResult {
        key: key.to_string(), content_type: ct, size_bytes: total_sz, kind: "binary".into(),
        text: None, base64: Some(base64::engine::general_purpose::STANDARD.encode(&slice[..slice.len().min(65536)])), truncated,
    })
}

const S3_MULTIPART_THRESHOLD_BYTES: u64 = 16 * 1024 * 1024;
const S3_MIN_PART_SIZE_BYTES: usize = 8 * 1024 * 1024;

fn xml_escape_text(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

#[allow(clippy::too_many_arguments)]
async fn put_object_multipart_streaming(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile: &crate::vault::ConnectionProfile,
    ctx: &crate::s3_sigv4::S3ResolvedCtx,
    bucket: &str,
    key: &str,
    file_path: &str,
    file_len: u64,
    content_type: &str,
) -> Result<u64, String> {
    use tokio::io::AsyncReadExt as _;

    // 1. Initiate Multipart Upload: POST /{key}?uploads=
    let init_resp = execute_s3_signed(
        store,
        term_mgr,
        k8s,
        profile,
        ctx,
        "POST",
        Some(bucket),
        Some(key),
        vec![("uploads".into(), String::new())],
        &[("Content-Type", content_type)],
        Vec::new(),
    )
    .await?;
    let init_xml = init_resp.text().await.map_err(|e| e.to_string())?;
    let init_doc = roxmltree::Document::parse(&init_xml)
        .map_err(|e| format!("Invalid S3 CreateMultipartUpload XML: {e}"))?;
    let upload_id = init_doc
        .descendants()
        .find(|n| n.has_tag_name("UploadId"))
        .and_then(|n| n.text())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "S3 CreateMultipartUpload response missing UploadId".to_string())?
        .to_string();

    // Scale part size so total parts always stay well below S3's 10,000-part limit
    let scaled_part = ((file_len / 9000) as usize).max(S3_MIN_PART_SIZE_BYTES);
    let part_size = scaled_part.div_ceil(1024 * 1024) * (1024 * 1024);

    let upload_res: Result<u64, String> = async {
        let mut file = tokio::fs::File::open(file_path)
            .await
            .map_err(|e| format!("Failed to open local file for multipart upload: {e}"))?;
        let mut part_num = 1u32;
        let mut uploaded_total = 0u64;
        let mut completed_parts: Vec<(u32, String)> = Vec::new();

        loop {
            let mut chunk = Vec::with_capacity(part_size);
            while chunk.len() < part_size {
                let mut tmp = [0u8; 64 * 1024];
                let max_read = (part_size - chunk.len()).min(tmp.len());
                let n = file
                    .read(&mut tmp[..max_read])
                    .await
                    .map_err(|e| format!("Failed while reading file chunk: {e}"))?;
                if n == 0 {
                    break;
                }
                chunk.extend_from_slice(&tmp[..n]);
            }
            if chunk.is_empty() {
                break;
            }
            let chunk_len = chunk.len() as u64;
            let part_resp = execute_s3_signed(
                store,
                term_mgr,
                k8s,
                profile,
                ctx,
                "PUT",
                Some(bucket),
                Some(key),
                vec![
                    ("partNumber".into(), part_num.to_string()),
                    ("uploadId".into(), upload_id.clone()),
                ],
                &[],
                chunk,
            )
            .await?;
            let etag = part_resp
                .headers()
                .get("etag")
                .and_then(|v| v.to_str().ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| format!("S3 UploadPart #{part_num} response missing ETag header"))?;
            let quoted_etag = if etag.starts_with('"') {
                etag
            } else {
                format!("\"{etag}\"")
            };
            completed_parts.push((part_num, quoted_etag));
            uploaded_total += chunk_len;
            part_num += 1;
        }

        if completed_parts.is_empty() {
            return Err("Multipart upload aborted: local file produced 0 parts".into());
        }

        let mut complete_xml = String::from("<CompleteMultipartUpload>");
        for (pn, etag) in &completed_parts {
            complete_xml.push_str(&format!(
                "<Part><PartNumber>{pn}</PartNumber><ETag>{}</ETag></Part>",
                xml_escape_text(etag)
            ));
        }
        complete_xml.push_str("</CompleteMultipartUpload>");

        let done_resp = execute_s3_signed(
            store,
            term_mgr,
            k8s,
            profile,
            ctx,
            "POST",
            Some(bucket),
            Some(key),
            vec![("uploadId".into(), upload_id.clone())],
            &[("Content-Type", "application/xml")],
            complete_xml.into_bytes(),
        )
        .await?;
        let done_txt = done_resp.text().await.unwrap_or_default();
        if let Ok(done_doc) = roxmltree::Document::parse(&done_txt) {
            if done_doc.root_element().has_tag_name("Error") {
                let msg = done_doc
                    .descendants()
                    .find(|n| n.has_tag_name("Message"))
                    .and_then(|n| n.text())
                    .unwrap_or("CompleteMultipartUpload error");
                return Err(format!("S3 CompleteMultipartUpload failed: {msg}"));
            }
        }
        Ok(uploaded_total)
    }
    .await;

    if upload_res.is_err() {
        let _ = execute_s3_signed(
            store,
            term_mgr,
            k8s,
            profile,
            ctx,
            "DELETE",
            Some(bucket),
            Some(key),
            vec![("uploadId".into(), upload_id)],
            &[],
            Vec::new(),
        )
        .await;
    }
    upload_res
}

#[allow(clippy::too_many_arguments)]
pub async fn put_object(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile_id: &str,
    bucket: &str,
    key: &str,
    local_path: Option<String>,
    inline_text: Option<String>,
    content_type: Option<String>,
) -> Result<u64, String> {
    let (profile, ctx) = resolve_s3_ctx(store, profile_id)?;
    let ct = content_type.unwrap_or_else(|| "application/octet-stream".into());
    if let Some(lp) = local_path.filter(|s| !s.trim().is_empty()) {
        let lp_trimmed = lp.trim();
        let meta = tokio::fs::metadata(lp_trimmed)
            .await
            .map_err(|e| format!("Failed to stat local file for S3 upload: {e}"))?;
        if meta.len() > S3_MULTIPART_THRESHOLD_BYTES {
            return put_object_multipart_streaming(
                store,
                term_mgr,
                k8s,
                &profile,
                &ctx,
                bucket.trim(),
                key,
                lp_trimmed,
                meta.len(),
                &ct,
            )
            .await;
        }
        let body = tokio::fs::read(lp_trimmed)
            .await
            .map_err(|e| format!("Failed to read local file for S3 upload: {e}"))?;
        let len = body.len() as u64;
        let _ = execute_s3_signed(
            store, term_mgr, k8s, &profile, &ctx, "PUT", Some(bucket.trim()), Some(key),
            Vec::new(), &[("Content-Type", ct.as_str())], body,
        ).await?;
        return Ok(len);
    }
    let body = inline_text.unwrap_or_default().into_bytes();
    let len = body.len() as u64;
    let _ = execute_s3_signed(
        store, term_mgr, k8s, &profile, &ctx, "PUT", Some(bucket.trim()), Some(key),
        Vec::new(), &[("Content-Type", ct.as_str())], body,
    ).await?;
    Ok(len)
}

pub async fn download_object(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile_id: &str,
    bucket: &str,
    key: &str,
    local_path: &str,
) -> Result<(), String> {
    let (profile, ctx) = resolve_s3_ctx(store, profile_id)?;
    let mut resp = execute_s3_signed(store, term_mgr, k8s, &profile, &ctx, "GET", Some(bucket.trim()), Some(key), Vec::new(), &[], Vec::new()).await?;
    if let Some(parent) = Path::new(local_path).parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let mut file = fs::File::create(local_path).map_err(|e| e.to_string())?;
    use std::io::Write as _;
    while let Some(chunk) = resp.chunk().await.map_err(|e| e.to_string())? {
        file.write_all(&chunk).map_err(|e| e.to_string())?;
    }
    file.flush().map_err(|e| e.to_string())
}

pub async fn delete_objects(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    profile_id: &str,
    bucket: &str,
    keys: Vec<String>,
) -> Result<usize, String> {
    let (profile, ctx) = resolve_s3_ctx(store, profile_id)?;
    let mut deleted = 0usize;
    for k in keys {
        if !k.is_empty() {
            execute_s3_signed(store, term_mgr, k8s, &profile, &ctx, "DELETE", Some(bucket.trim()), Some(&k), Vec::new(), &[], Vec::new()).await?;
            deleted += 1;
        }
    }
    Ok(deleted)
}

pub fn presign_url(
    store: &WorkbenchStore,
    profile_id: &str,
    bucket: &str,
    key: &str,
    method: Option<String>,
    expires_seconds: Option<u64>,
) -> Result<String, String> {
    let (_, ctx) = resolve_s3_ctx(store, profile_id)?;
    let m = method.unwrap_or_else(|| "GET".into()).trim().to_ascii_uppercase();
    let exp = expires_seconds.unwrap_or(3600).clamp(1, 604_800).to_string();
    let (_, authority) = format_s3_host_authority(&ctx, Some(bucket.trim()));
    let canonical_uri = build_s3_canonical_uri(&ctx, Some(bucket.trim()), Some(key));

    let now_secs = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let (amz_date, date_stamp) = format_utc_amz_timestamps(now_secs);
    let scope = format!("{date_stamp}/{}/s3/aws4_request", ctx.region);
    let mut qp = vec![
        ("X-Amz-Algorithm".to_string(), "AWS4-HMAC-SHA256".to_string()),
        ("X-Amz-Credential".to_string(), format!("{}/{scope}", ctx.access_key)),
        ("X-Amz-Date".to_string(), amz_date.clone()),
        ("X-Amz-Expires".to_string(), exp),
        ("X-Amz-SignedHeaders".to_string(), "host".to_string()),
    ];
    if !ctx.session_token.is_empty() {
        qp.push(("X-Amz-Security-Token".into(), ctx.session_token.clone()));
    }
    qp.sort_by(|a, b| a.0.cmp(&b.0));
    let canonical_query = qp.iter().map(|(k, v)| format!("{}={}", s3_uri_encode_segment(k), s3_uri_encode_segment(v))).collect::<Vec<_>>().join("&");
    let canonical_req = format!("{m}\n{canonical_uri}\n{canonical_query}\nhost:{authority}\n\nhost\nUNSIGNED-PAYLOAD");
    let string_to_sign = format!("AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}", hex::encode(Sha256::digest(canonical_req.as_bytes())));
    let sig_key = derive_sigv4_signing_key(&ctx.secret_key, &date_stamp, &ctx.region);
    let sig = hex::encode(hmac_sha256(&sig_key, string_to_sign.as_bytes()));
    Ok(format!("{}://{authority}{canonical_uri}?{canonical_query}&X-Amz-Signature={sig}", ctx.scheme))
}

#[allow(clippy::too_many_arguments)]
pub async fn transfer_from_sftp(
    store: &WorkbenchStore,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    ssh_session_id: u64,
    remote_path: &str,
    s3_profile_id: &str,
    bucket: &str,
    key: &str,
) -> Result<u64, String> {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let tmp = std::env::temp_dir().join(format!("fastshell-sftp-s3-{nanos:x}.tmp"));
    let tmp_str = tmp.to_string_lossy().into_owned();
    term_mgr.sftp_download(ssh_session_id, remote_path.trim().to_string(), tmp_str.clone()).await?;
    let res = put_object(store, term_mgr, k8s, s3_profile_id, bucket, key, Some(tmp_str), None, None).await;
    let _ = fs::remove_file(&tmp);
    res
}
