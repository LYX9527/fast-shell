//! API Workbench HTTP/REST Runner, Multipart Binary Upload, Cookie Jars, Binary Ring Cache & SSE Streamer.

use super::models::{
    truncate_str, ApiExecutionRequest, ApiExecutionResponse, ApiMultipartFilePart,
    ApiStreamEventPayload, ApiTimingBreakdown,
};
use crate::db_host::parse_all_reqwest_certs;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use base64::Engine as _;
use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter};

// ============================================================================
// 2. API WORKBENCH (HTTP / REST + Multipart Binary + Binary Ring Cache + SSE)
// ============================================================================

const API_BINARY_RING_CAP: usize = 6;
static API_INFLIGHT: OnceLock<Mutex<HashMap<String, tokio::task::AbortHandle>>> = OnceLock::new();
static SSE_STREAMS: OnceLock<Mutex<HashMap<String, tokio::task::AbortHandle>>> = OnceLock::new();
static API_BINARY_CACHE: OnceLock<Mutex<VecDeque<(String, Vec<u8>)>>> = OnceLock::new();
static API_COOKIE_JARS: OnceLock<Mutex<HashMap<String, Arc<reqwest::cookie::Jar>>>> = OnceLock::new();
static NEXT_API_BIN_ID: AtomicU64 = AtomicU64::new(1);

fn api_cookie_jars() -> &'static Mutex<HashMap<String, Arc<reqwest::cookie::Jar>>> {
    API_COOKIE_JARS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn get_or_create_api_cookie_jar(session_id: &str) -> Arc<reqwest::cookie::Jar> {
    let mut map = api_cookie_jars().lock().unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        map.entry(session_id.to_string())
            .or_insert_with(|| Arc::new(reqwest::cookie::Jar::default())),
    )
}

pub fn clear_api_cookie_jar(cookie_session_id: &str) -> Result<(), String> {
    let trimmed = cookie_session_id.trim();
    let mut map = api_cookie_jars().lock().unwrap_or_else(|e| e.into_inner());
    if trimmed.is_empty() || trimmed == "*" {
        map.clear();
    } else {
        map.remove(trimmed);
    }
    Ok(())
}

fn api_inflight_map() -> &'static Mutex<HashMap<String, tokio::task::AbortHandle>> {
    API_INFLIGHT.get_or_init(|| Mutex::new(HashMap::new()))
}

fn sse_streams_map() -> &'static Mutex<HashMap<String, tokio::task::AbortHandle>> {
    SSE_STREAMS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn api_binary_cache() -> &'static Mutex<VecDeque<(String, Vec<u8>)>> {
    API_BINARY_CACHE.get_or_init(|| Mutex::new(VecDeque::with_capacity(API_BINARY_RING_CAP)))
}

fn store_cached_api_binary(bytes: Vec<u8>) -> String {
    let seq = NEXT_API_BIN_ID.fetch_add(1, Ordering::Relaxed);
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let id = format!("apibin-{ts}-{seq}");
    let mut ring = api_binary_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    while ring.len() >= API_BINARY_RING_CAP {
        ring.pop_front();
    }
    ring.push_back((id.clone(), bytes));
    id
}

pub fn save_cached_api_binary(cached_id: &str, dest_path: &str) -> Result<(), String> {
    let trimmed_dest = dest_path.trim();
    if trimmed_dest.is_empty() {
        return Err("Destination file path is required".into());
    }
    let bytes = {
        let ring = api_binary_cache()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        ring.iter()
            .find(|(id, _)| id == cached_id)
            .map(|(_, data)| data.clone())
            .ok_or_else(|| {
                "Cached binary response has expired from memory; please re-send the request".to_string()
            })?
    };
    if let Some(parent) = Path::new(trimmed_dest).parent() {
        if !parent.as_os_str().is_empty() {
            let _ = std::fs::create_dir_all(parent);
        }
    }
    std::fs::write(trimmed_dest, &bytes)
        .map_err(|e| format!("Failed to save binary response to '{trimmed_dest}': {e}"))
}


pub fn cancel_api_request(request_id: &str) -> bool {
    if let Some(handle) = api_inflight_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(request_id)
    {
        handle.abort();
        true
    } else {
        false
    }
}

pub async fn execute_api_request_with_k8s(
    req: ApiExecutionRequest,
    term_mgr: Option<Arc<TerminalManager>>,
    k8s: Option<Arc<crate::k8s_host::K8sHost>>,
    store: Option<Arc<crate::vault::WorkbenchStore>>,
) -> Result<ApiExecutionResponse, String> {
    let req_id = req.request_id.clone().unwrap_or_default();
    let task = tokio::spawn(async move { execute_api_request_inner(req, term_mgr, k8s, store).await });
    if !req_id.is_empty() {
        api_inflight_map()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(req_id.clone(), task.abort_handle());
    }
    let joined = task.await;
    if !req_id.is_empty() {
        api_inflight_map()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&req_id);
    }
    match joined {
        Ok(res) => res,
        Err(e) if e.is_cancelled() => Err("Request cancelled".into()),
        Err(e) => Err(format!("Request execution error: {e}")),
    }
}

fn guess_mime_from_filename(name: &str) -> &'static str {
    let ext = Path::new(name)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    match ext.as_str() {
        "json" => "application/json",
        "txt" | "log" | "md" => "text/plain",
        "html" | "htm" => "text/html",
        "csv" => "text/csv",
        "xml" => "application/xml",
        "pdf" => "application/pdf",
        "zip" => "application/zip",
        "gz" | "tgz" => "application/gzip",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "mp4" => "video/mp4",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        _ => "application/octet-stream",
    }
}

fn escape_multipart_param(raw: &str) -> String {
    raw.replace('\\', "\\\\")
        .replace('"', "%22")
        .replace(['\r', '\n'], " ")
}

fn build_multipart_body(
    fields: &[(String, String)],
    files: &[ApiMultipartFilePart],
) -> Result<(String, Vec<u8>), String> {
    const MAX_SINGLE_FILE: u64 = 16 * 1024 * 1024;
    const MAX_TOTAL_BODY: usize = 32 * 1024 * 1024;

    let seq = NEXT_API_BIN_ID.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let boundary = format!("----FastShellBoundary{nanos:x}{seq:x}");
    let mut body: Vec<u8> = Vec::with_capacity(4096);

    for (k, v) in fields {
        if k.trim().is_empty() {
            continue;
        }
        let header = format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"{}\"\r\n\r\n",
            escape_multipart_param(k.trim())
        );
        if body.len() + header.len() + v.len() + 2 > MAX_TOTAL_BODY {
            return Err("Multipart request body exceeds 32 MiB limit".into());
        }
        body.extend_from_slice(header.as_bytes());
        body.extend_from_slice(v.as_bytes());
        body.extend_from_slice(b"\r\n");
    }

    for part in files {
        let field_name = if part.name.trim().is_empty() {
            "file"
        } else {
            part.name.trim()
        };
        let fp = part.file_path.trim();
        if fp.is_empty() {
            return Err(format!("Multipart file field '{field_name}' has an empty file path"));
        }
        let meta = std::fs::metadata(fp)
            .map_err(|e| format!("Cannot read upload file '{fp}': {e}"))?;
        if !meta.is_file() {
            return Err(format!("Upload path '{fp}' is not a regular file"));
        }
        if meta.len() > MAX_SINGLE_FILE {
            return Err(format!(
                "Upload file '{fp}' ({:.1} MiB) exceeds 16 MiB single-file limit",
                meta.len() as f64 / (1024.0 * 1024.0)
            ));
        }
        let raw_bytes =
            std::fs::read(fp).map_err(|e| format!("Cannot read upload file '{fp}': {e}"))?;
        if raw_bytes.len() as u64 > MAX_SINGLE_FILE {
            return Err(format!("Upload file '{fp}' exceeds 16 MiB single-file limit"));
        }

        let file_name = part
            .file_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| {
                Path::new(fp)
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
            })
            .unwrap_or_else(|| "upload.bin".to_string());
        let mime = part
            .content_type
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.chars().any(|c| matches!(c, '\r' | '\n')))
            .unwrap_or_else(|| guess_mime_from_filename(&file_name));

        let header = format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"{}\"; filename=\"{}\"\r\nContent-Type: {mime}\r\n\r\n",
            escape_multipart_param(field_name),
            escape_multipart_param(&file_name),
        );
        if body.len() + header.len() + raw_bytes.len() + 64 > MAX_TOTAL_BODY {
            return Err("Multipart total request body exceeds 32 MiB limit".into());
        }
        body.extend_from_slice(header.as_bytes());
        body.extend_from_slice(&raw_bytes);
        body.extend_from_slice(b"\r\n");
    }

    let closing = format!("--{boundary}--\r\n");
    if body.len() + closing.len() > MAX_TOTAL_BODY {
        return Err("Multipart total request body exceeds 32 MiB limit".into());
    }
    body.extend_from_slice(closing.as_bytes());

    let content_type = format!("multipart/form-data; boundary={boundary}");
    Ok((content_type, body))
}

async fn execute_api_request_inner(
    req: ApiExecutionRequest,
    term_mgr: Option<Arc<TerminalManager>>,
    k8s: Option<Arc<crate::k8s_host::K8sHost>>,
    store: Option<Arc<crate::vault::WorkbenchStore>>,
) -> Result<ApiExecutionResponse, String> {
    let timeout_ms = req.timeout_ms.unwrap_or(30_000).clamp(500, 120_000);
    let mut builder = reqwest::Client::builder().timeout(Duration::from_millis(timeout_ms));
    if let Some(csid) = req
        .cookie_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        builder = builder.cookie_provider(get_or_create_api_cookie_jar(csid));
    }
    if req.follows_redirects != Some(true) {
        builder = builder.redirect(reqwest::redirect::Policy::none());
    }
    if req.insecure_skip_verify {
        builder = builder.danger_accept_invalid_certs(true);
    }
    if !req.ca_pem.trim().is_empty() {
        for cert in parse_all_reqwest_certs(&req.ca_pem)? {
            builder = builder.add_root_certificate(cert);
        }
    }

    let mut target_url = req.url.trim().to_string();
    let mut explicit_host_hdr: Option<String> = None;
    let mut _tunnel: Option<EphemeralTunnel> = None;
    let mut is_tunneled = false;

    let k8s_spec_raw = req
        .k8s_tunnel_spec
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            req.k8s_tunnel_profile_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .and_then(|kpid| {
                    let parsed = url::Url::parse(&target_url).ok()?;
                    let h = parsed.host_str()?;
                    let p = parsed.port_or_known_default().unwrap_or(80);
                    Some(format!("k8s://{kpid}/default/service/{h}:{p}"))
                })
        });

    if let (Some(spec_s), Some(kh), Some(st), Some(tm)) =
        (k8s_spec_raw, k8s.as_ref(), store.as_ref(), term_mgr.as_ref())
    {
        let mut parsed = url::Url::parse(&target_url)
            .map_err(|e| format!("Invalid request URL '{target_url}': {e}"))?;
        let orig_host = parsed.host_str().unwrap_or("localhost").to_string();
        let orig_port = parsed.port_or_known_default().unwrap_or(80);
        let spec = crate::k8s_ws::parse_k8s_tunnel_spec_str(&spec_s, orig_port)?;
        let (_, lp) = kh.resolve_k8s_tunnel_spec(st, tm, &spec).await?;
        is_tunneled = true;
        if orig_host.parse::<IpAddr>().is_err() {
            builder = builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
            let _ = parsed.set_port(Some(lp));
            target_url = parsed.to_string();
            explicit_host_hdr = Some(format!("{orig_host}:{orig_port}"));
        } else {
            let _ = parsed.set_host(Some("127.0.0.1"));
            let _ = parsed.set_port(Some(lp));
            target_url = parsed.to_string();
            explicit_host_hdr = Some(format!("{orig_host}:{orig_port}"));
        }
    } else if let Some(tid) = req
        .ssh_tunnel_profile_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let tm = term_mgr
            .as_ref()
            .ok_or_else(|| "SSH tunnel manager unavailable".to_string())?;
        let mut parsed = url::Url::parse(&target_url)
            .map_err(|e| format!("Invalid request URL '{target_url}': {e}"))?;
        let orig_host = parsed
            .host_str()
            .ok_or_else(|| "URL is missing hostname".to_string())?
            .to_string();
        let orig_port = parsed
            .port_or_known_default()
            .ok_or_else(|| "Cannot determine target port from URL".to_string())?;
        let t = tm
            .open_ephemeral_tunnel(tid, &orig_host, orig_port)
            .await?;
        let lp = t.local_port;
        _tunnel = Some(t);
        is_tunneled = true;
        if orig_host.parse::<IpAddr>().is_err() {
            builder = builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
            let _ = parsed.set_port(Some(lp));
            target_url = parsed.to_string();
            if parsed.port().is_some() {
                explicit_host_hdr = Some(if matches!((parsed.scheme(), orig_port), ("http", 80) | ("https", 443)) {
                    orig_host
                } else {
                    format!("{orig_host}:{orig_port}")
                });
            }
        } else {
            let _ = parsed.set_host(Some("127.0.0.1"));
            let _ = parsed.set_port(Some(lp));
            target_url = parsed.to_string();
            explicit_host_hdr = Some(format!("{orig_host}:{orig_port}"));
        }
    }

    let client = builder.build().map_err(|e| e.to_string())?;
    let method = reqwest::Method::from_bytes(req.method.trim().to_ascii_uppercase().as_bytes())
        .map_err(|_| format!("Invalid HTTP method: {}", req.method))?;
    let is_head = method == reqwest::Method::HEAD;

    let is_multipart = !is_head && (!req.multipart_files.is_empty() || !req.multipart_fields.is_empty());
    let multipart_payload = if is_multipart {
        Some(build_multipart_body(&req.multipart_fields, &req.multipart_files)?)
    } else {
        None
    };

    let mut http_req = client.request(method, &target_url);
    let mut has_user_host = false;
    for (k, v) in &req.headers {
        let kt = k.trim();
        if kt.is_empty() {
            continue;
        }
        if kt.eq_ignore_ascii_case("host") {
            has_user_host = true;
        }
        // When Rust builds the binary multipart payload, always use our exact generated boundary header
        if is_multipart && kt.eq_ignore_ascii_case("content-type") {
            continue;
        }
        if is_head && kt.eq_ignore_ascii_case("content-type") && req.body.is_empty() {
            continue;
        }
        http_req = http_req.header(kt, v);
    }
    if !has_user_host {
        if let Some(h) = explicit_host_hdr {
            http_req = http_req.header("Host", h);
        }
    }

    if !is_head {
        if let Some((ct, bin_body)) = multipart_payload {
            http_req = http_req.header("Content-Type", ct).body(bin_body);
        } else if !req.body.is_empty() {
            http_req = http_req.body(req.body.clone());
        }
    }

    // Skip raw local OS-DNS TcpStream pre-probe whenever SSH or K8s tunnel is active (0ms ghost stall!)
    let probe_connect_ms = if is_tunneled {
        None
    } else if let Ok(parsed_u) = url::Url::parse(&target_url) {
        if let (Some(h), Some(p)) = (parsed_u.host_str(), parsed_u.port_or_known_default()) {
            let t0 = Instant::now();
            if tokio::time::timeout(
                Duration::from_millis(2500),
                tokio::net::TcpStream::connect((h, p)),
            )
            .await
            .is_ok_and(|r| r.is_ok())
            {
                Some(t0.elapsed().as_millis() as u64)
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };

    let send_started = Instant::now();
    let resp = http_req
        .send()
        .await
        .map_err(|e| format!("HTTP request failed: {e}"))?;
    let headers_elapsed_ms = send_started.elapsed().as_millis() as u64;
    let status = resp.status();
    let status_code = status.as_u16();
    let status_text = status.canonical_reason().unwrap_or("").to_string();
    let mut resp_headers = Vec::new();
    for (name, val) in resp.headers() {
        resp_headers.push((
            name.as_str().to_string(),
            val.to_str().unwrap_or("<binary>").to_string(),
        ));
    }

    const MAX_DOWNLOAD: usize = 256 * 1024 * 1024;
    const MAX_BINARY_RING_ITEM: usize = 64 * 1024 * 1024;
    let dl_started = Instant::now();
    let mut buf = Vec::new();
    let mut reached_limit = false;
    let mut resp = resp;
    while let Some(chunk) = resp.chunk().await.map_err(|e| e.to_string())? {
        if buf.len() + chunk.len() > MAX_DOWNLOAD {
            let take = MAX_DOWNLOAD.saturating_sub(buf.len());
            buf.extend_from_slice(&chunk[..take]);
            reached_limit = true;
            break;
        }
        buf.extend_from_slice(&chunk);
    }
    let download_ms = dl_started.elapsed().as_millis() as u64;
    let elapsed_ms = send_started.elapsed().as_millis() as u64;
    let connect_ms = probe_connect_ms
        .unwrap_or(headers_elapsed_ms / 3)
        .min(headers_elapsed_ms);
    let ttfb_ms = headers_elapsed_ms.saturating_sub(connect_ms);
    let total_ms = elapsed_ms.max(connect_ms + ttfb_ms + download_ms);
    let size_bytes = buf.len();
    let nul_sample_len = buf.len().min(64 * 1024);
    let has_nul = buf[..nul_sample_len].contains(&0);
    let valid_utf8_len = if has_nul {
        None
    } else {
        match std::str::from_utf8(&buf) {
            Ok(_) => Some(buf.len()),
            Err(e) if reached_limit && e.error_len().is_none() => Some(e.valid_up_to()),
            Err(_) => None,
        }
    };
    let is_binary = valid_utf8_len.is_none();
    let raw_base64 = if is_binary && !reached_limit && buf.len() <= 4 * 1024 * 1024 {
        Some(base64::engine::general_purpose::STANDARD.encode(&buf))
    } else {
        None
    };
    let cached_binary_id = if !reached_limit && !buf.is_empty() && buf.len() <= MAX_BINARY_RING_ITEM {
        Some(store_cached_api_binary(buf.clone()))
    } else {
        None
    };
    // Preserve exact untouched full wire UTF-8 body with zero preview truncation!
    let raw_body = match valid_utf8_len {
        Some(n) if n == buf.len() => String::from_utf8(buf).unwrap_or_default(),
        Some(n) => {
            buf.truncate(n);
            String::from_utf8(buf).unwrap_or_default()
        }
        None => String::new(),
    };

    let mut assertions = Vec::new();
    if let Some(exp) = req.expected_status {
        assertions.push((format!("HTTP Status == {exp}"), status_code == exp));
    }
    if !req.expected_contains.trim().is_empty() {
        assertions.push((
            format!("Body contains '{}'", req.expected_contains.trim()),
            raw_body.contains(req.expected_contains.trim()),
        ));
    }

    Ok(ApiExecutionResponse {
        status: status_code,
        status_text,
        elapsed_ms,
        size_bytes,
        headers: resp_headers,
        body: raw_body,
        is_binary,
        truncated_preview: reached_limit,
        reached_download_limit: reached_limit,
        raw_base64,
        cached_binary_id,
        assertions,
        timing: Some(ApiTimingBreakdown {
            connect_ms,
            ttfb_ms,
            download_ms,
            total_ms,
        }),
    })
}

#[allow(clippy::too_many_arguments)]
pub fn start_api_sse_stream(
    app: AppHandle,
    stream_id: String,
    url: String,
    headers: Vec<(String, String)>,
    method: Option<String>,
    body: Option<String>,
    insecure_skip_verify: bool,
    ca_pem: Option<String>,
    ssh_tunnel_profile_id: Option<String>,
    k8s_tunnel_profile_id: Option<String>,
    k8s_tunnel_spec: Option<String>,
    term_mgr: Option<Arc<TerminalManager>>,
    k8s: Option<Arc<crate::k8s_host::K8sHost>>,
    store: Option<Arc<crate::vault::WorkbenchStore>>,
) -> Result<(), String> {
    stop_api_sse_stream(&stream_id);
    let sid = stream_id.clone();
    let task = tokio::spawn(async move {
        const SSE_MAX_EVENT_CHARS: usize = 2 * 1024 * 1024;
        let now_ms = || {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0)
        };
        let emit_err = |msg: String| {
            let _ = app.emit(
                "api_stream://event",
                ApiStreamEventPayload {
                    stream_id: sid.clone(),
                    kind: "error".into(),
                    event_name: None,
                    event_id: None,
                    data: msg,
                    timestamp_ms: now_ms(),
                },
            );
        };

        let mut builder = reqwest::Client::builder();
        if insecure_skip_verify {
            builder = builder.danger_accept_invalid_certs(true);
        }
        if let Some(ref pem) = ca_pem.as_ref().filter(|s| !s.trim().is_empty()) {
            match parse_all_reqwest_certs(pem) {
                Ok(certs) => {
                    for c in certs {
                        builder = builder.add_root_certificate(c);
                    }
                }
                Err(e) => {
                    emit_err(e);
                    return;
                }
            }
        }

        let mut target_url = url.trim().to_string();
        let mut _tunnel: Option<EphemeralTunnel> = None;
        let mut explicit_host: Option<String> = None;

        let eff_k8s_raw = k8s_tunnel_spec
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .or_else(|| {
                k8s_tunnel_profile_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
            });

        if let (Some(kraw), Some(kh), Some(st), Some(tm)) = (
            eff_k8s_raw.as_deref(),
            k8s.as_ref(),
            store.as_ref(),
            term_mgr.as_ref(),
        ) {
            let Ok(mut parsed) = url::Url::parse(&target_url) else {
                emit_err(format!("Invalid SSE URL: {target_url}"));
                return;
            };
            let orig_host = parsed.host_str().unwrap_or("localhost").to_string();
            let orig_port = parsed.port_or_known_default().unwrap_or(80);
            let spec_str = if kraw.starts_with("k8s://") || kraw.starts_with('{') {
                kraw.to_string()
            } else {
                format!("k8s://{kraw}/default/service/{orig_host}:{orig_port}")
            };
            match crate::k8s_ws::parse_k8s_tunnel_spec_str(&spec_str, orig_port) {
                Ok(spec) => match kh.resolve_k8s_tunnel_spec(st, tm, &spec).await {
                    Ok((_, lp)) => {
                        if orig_host.parse::<IpAddr>().is_err() {
                            builder = builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
                            let _ = parsed.set_port(Some(lp));
                        } else {
                            let _ = parsed.set_host(Some("127.0.0.1"));
                            let _ = parsed.set_port(Some(lp));
                        }
                        target_url = parsed.to_string();
                        explicit_host = Some(format!("{orig_host}:{orig_port}"));
                    }
                    Err(e) => {
                        emit_err(e);
                        return;
                    }
                },
                Err(e) => {
                    emit_err(e);
                    return;
                }
            }
        } else if let (Some(tid), Some(tm)) = (
            ssh_tunnel_profile_id.as_deref().map(str::trim).filter(|s| !s.is_empty()),
            term_mgr.as_ref(),
        ) {
            let Ok(mut parsed) = url::Url::parse(&target_url) else {
                emit_err(format!("Invalid SSE URL: {target_url}"));
                return;
            };
            let orig_host = parsed.host_str().unwrap_or("localhost").to_string();
            let orig_port = parsed.port_or_known_default().unwrap_or(80);
            match tm.open_ephemeral_tunnel(tid, &orig_host, orig_port).await {
                Ok(t) => {
                    let lp = t.local_port;
                    _tunnel = Some(t);
                    if orig_host.parse::<IpAddr>().is_err() {
                        builder = builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
                        let _ = parsed.set_port(Some(lp));
                    } else {
                        let _ = parsed.set_host(Some("127.0.0.1"));
                        let _ = parsed.set_port(Some(lp));
                    }
                    target_url = parsed.to_string();
                    explicit_host = Some(format!("{orig_host}:{orig_port}"));
                }
                Err(e) => {
                    emit_err(e);
                    return;
                }
            }
        }

        let client = match builder.build() {
            Ok(c) => c,
            Err(e) => {
                emit_err(e.to_string());
                return;
            }
        };

        let method_upper = method
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("GET")
            .to_ascii_uppercase();
        let http_method = match reqwest::Method::from_bytes(method_upper.as_bytes()) {
            Ok(m) => m,
            Err(_) => {
                emit_err(format!("Invalid HTTP method for SSE: {method_upper}"));
                return;
            }
        };

        let has_accept = headers
            .iter()
            .any(|(k, _)| k.trim().eq_ignore_ascii_case("accept"));
        let has_cache_ctl = headers
            .iter()
            .any(|(k, _)| k.trim().eq_ignore_ascii_case("cache-control"));

        let mut req = client.request(http_method.clone(), &target_url);
        if !has_accept {
            req = req.header("Accept", "text/event-stream");
        }
        if !has_cache_ctl {
            req = req.header("Cache-Control", "no-cache");
        }

        let mut has_host = false;
        let mut has_content_type = false;
        for (k, v) in headers {
            let kt = k.trim();
            if !kt.is_empty() {
                if kt.eq_ignore_ascii_case("host") {
                    has_host = true;
                }
                if kt.eq_ignore_ascii_case("content-type") {
                    has_content_type = true;
                }
                req = req.header(kt, v);
            }
        }
        if !has_host {
            if let Some(h) = explicit_host {
                req = req.header("Host", h);
            }
        }
        if let Some(body_payload) = body.filter(|s| !s.trim().is_empty()) {
            if http_method != reqwest::Method::HEAD {
                if !has_content_type {
                    req = req.header("Content-Type", "application/json");
                }
                req = req.body(body_payload);
            }
        }

        let resp = match req.send().await {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                let st = r.status();
                let err_detail = r
                    .text()
                    .await
                    .ok()
                    .map(|s| truncate_str(s.trim(), 2048))
                    .filter(|s| !s.is_empty());
                let msg = match err_detail {
                    Some(detail) => format!("HTTP {st}: {detail}"),
                    None => format!("HTTP {st}"),
                };
                let _ = app.emit(
                    "api_stream://event",
                    ApiStreamEventPayload {
                        stream_id: sid,
                        kind: "error".into(),
                        event_name: None,
                        event_id: None,
                        data: msg,
                        timestamp_ms: now_ms(),
                    },
                );
                return;
            }
            Err(e) => {
                let _ = app.emit(
                    "api_stream://event",
                    ApiStreamEventPayload {
                        stream_id: sid,
                        kind: "error".into(),
                        event_name: None,
                        event_id: None,
                        data: e.to_string(),
                        timestamp_ms: now_ms(),
                    },
                );
                return;
            }
        };
        let _ = app.emit(
            "api_stream://event",
            ApiStreamEventPayload {
                stream_id: sid.clone(),
                kind: "connected".into(),
                event_name: None,
                event_id: None,
                data: String::new(),
                timestamp_ms: now_ms(),
            },
        );

        let mut resp = resp;
        let mut pending = String::new();
        let mut cur_event: Option<String> = None;
        let mut cur_id: Option<String> = None;
        let mut cur_data: Vec<String> = Vec::new();

        let process_line = |line: &str,
                            cur_event: &mut Option<String>,
                            cur_id: &mut Option<String>,
                            cur_data: &mut Vec<String>| {
            if line.is_empty() {
                if !cur_data.is_empty() {
                    let joined = truncate_str(&cur_data.join("\n"), SSE_MAX_EVENT_CHARS);
                    let _ = app.emit(
                        "api_stream://event",
                        ApiStreamEventPayload {
                            stream_id: sid.clone(),
                            kind: "event".into(),
                            event_name: cur_event.take(),
                            event_id: cur_id.clone(),
                            data: joined,
                            timestamp_ms: now_ms(),
                        },
                    );
                    cur_data.clear();
                }
            } else if let Some(rest) = line.strip_prefix("event:") {
                *cur_event = Some(rest.trim().to_string());
            } else if let Some(rest) = line.strip_prefix("id:") {
                *cur_id = Some(rest.trim().to_string());
            } else if let Some(rest) = line.strip_prefix("data:") {
                cur_data.push(rest.strip_prefix(' ').unwrap_or(rest).to_string());
            } else if cur_data.is_empty()
                && line.trim_start().starts_with('{')
                && line.trim_end().ends_with('}')
            {
                // Support NDJSON streaming endpoints (e.g. Ollama `/api/chat` & `/api/generate`) seamlessly
                let _ = app.emit(
                    "api_stream://event",
                    ApiStreamEventPayload {
                        stream_id: sid.clone(),
                        kind: "event".into(),
                        event_name: Some("ndjson".into()),
                        event_id: None,
                        data: truncate_str(line.trim(), SSE_MAX_EVENT_CHARS),
                        timestamp_ms: now_ms(),
                    },
                );
            }
        };

        while let Ok(Some(chunk)) = resp.chunk().await {
            pending.push_str(&String::from_utf8_lossy(&chunk));
            while let Some(nl) = pending.find('\n') {
                let line = pending[..nl].trim_end_matches('\r').to_string();
                pending.drain(..=nl);
                process_line(&line, &mut cur_event, &mut cur_id, &mut cur_data);
            }
        }
        let trailing = pending.trim_end_matches(['\r', '\n']).to_string();
        if !trailing.is_empty() {
            process_line(&trailing, &mut cur_event, &mut cur_id, &mut cur_data);
        }
        if !cur_data.is_empty() {
            process_line("", &mut cur_event, &mut cur_id, &mut cur_data);
        }
        let _ = app.emit(
            "api_stream://event",
            ApiStreamEventPayload {
                stream_id: sid,
                kind: "closed".into(),
                event_name: None,
                event_id: None,
                data: String::new(),
                timestamp_ms: now_ms(),
            },
        );
    });
    sse_streams_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(stream_id, task.abort_handle());
    Ok(())
}

pub fn stop_api_sse_stream(stream_id: &str) {
    if let Some(h) = sse_streams_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(stream_id)
    {
        h.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn test_get_with_json_body_and_over_2mb_untruncated_response() {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind loopback");
        let addr = listener.local_addr().expect("local_addr");

        let server_task = tokio::spawn(async move {
            let (mut sock, mut raw, header_end) = loop {
                let (mut candidate, _) = listener.accept().await.expect("accept");
                let mut buf = Vec::new();
                let mut tmp = [0u8; 4096];
                let mut found_end = None;
                loop {
                    let n = candidate.read(&mut tmp).await.expect("read req");
                    if n == 0 {
                        break;
                    }
                    buf.extend_from_slice(&tmp[..n]);
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        found_end = Some(pos + 4);
                        break;
                    }
                }
                if let Some(end) = found_end {
                    break (candidate, buf, end);
                }
                // Ignore empty TCP latency pre-probe connection from `execute_api_request_inner`
            };
            let mut tmp = [0u8; 4096];
            let head_str = String::from_utf8_lossy(&raw[..header_end]).to_string();
            let first_line = head_str.lines().next().unwrap_or("");
            assert_eq!(
                first_line,
                "GET /water?start=2026-07-01&sids=30038013 HTTP/1.1"
            );
            let mut content_len = 0usize;
            let mut saw_json_ct = false;
            for line in head_str.lines().skip(1) {
                if let Some((k, v)) = line.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("content-length") {
                        content_len = v.trim().parse().unwrap_or(0);
                    }
                    if k.trim().eq_ignore_ascii_case("content-type")
                        && v.to_ascii_lowercase().contains("application/json")
                    {
                        saw_json_ct = true;
                    }
                }
            }
            assert!(saw_json_ct, "expected Content-Type: application/json on GET");
            while raw.len() < header_end + content_len {
                let n = sock.read(&mut tmp).await.expect("read body");
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(&tmp[..n]);
            }
            let body_str =
                String::from_utf8_lossy(&raw[header_end..header_end + content_len]).to_string();
            assert_eq!(body_str, r#"{"filter":"FiveMinutes"}"#);

            let mut resp_json = String::with_capacity(2_700_000);
            resp_json.push_str(r#"{"ok":true,"filter":"FiveMinutes","records":["#);
            for i in 0..30_000 {
                if i > 0 {
                    resp_json.push(',');
                }
                resp_json.push_str(&format!(
                    r#"{{"idx":{i},"sid":"30038013","waterLevel":12.345,"remark":"padding-0123456789abcdef"}}"#
                ));
            }
            resp_json.push_str("]}");
            assert!(resp_json.len() > 2 * 1024 * 1024);

            let resp_head = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp_json.len()
            );
            sock.write_all(resp_head.as_bytes()).await.expect("write head");
            sock.write_all(resp_json.as_bytes()).await.expect("write body");
            let _ = sock.shutdown().await;
            resp_json.len()
        });

        let req = ApiExecutionRequest {
            request_id: Some("test-get-json-2mb".into()),
            method: "GET".into(),
            url: format!("http://{addr}/water?start=2026-07-01&sids=30038013"),
            headers: vec![("Content-Type".into(), "application/json".into())],
            body: r#"{"filter":"FiveMinutes"}"#.into(),
            multipart_fields: vec![],
            multipart_files: vec![],
            cookie_session_id: None,
            ca_pem: String::new(),
            insecure_skip_verify: false,
            ssh_tunnel_profile_id: None,
            k8s_tunnel_profile_id: None,
            k8s_tunnel_spec: None,
            timeout_ms: Some(15_000),
            expected_status: Some(200),
            expected_contains: r#""idx":29999"#.into(),
            follows_redirects: Some(false),
        };

        let res = execute_api_request_with_k8s(req, None, None, None)
            .await
            .expect("execute GET with JSON body");
        let expected_len = server_task.await.expect("server join");

        assert_eq!(res.status, 200);
        assert!(!res.is_binary);
        assert!(!res.truncated_preview);
        assert!(!res.reached_download_limit);
        assert_eq!(res.size_bytes, expected_len);
        assert_eq!(res.body.len(), expected_len);
        assert!(res.body.ends_with(r#""remark":"padding-0123456789abcdef"}]}"#));
        assert!(res.assertions.iter().all(|(_, passed)| *passed));
    }
}

