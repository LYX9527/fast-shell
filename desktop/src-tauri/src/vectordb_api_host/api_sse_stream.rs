//! API Workbench Server-Sent Events (SSE) & NDJSON Streaming Runner (`start_api_sse_stream`).

use super::models::{truncate_str, ApiStreamEventPayload};
use crate::db_host::parse_all_reqwest_certs;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex, OnceLock};
use tauri::{AppHandle, Emitter};

static SSE_STREAMS: OnceLock<Mutex<HashMap<String, tokio::task::AbortHandle>>> = OnceLock::new();

fn sse_streams_map() -> &'static Mutex<HashMap<String, tokio::task::AbortHandle>> {
    SSE_STREAMS.get_or_init(|| Mutex::new(HashMap::new()))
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
                            builder =
                                builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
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
            ssh_tunnel_profile_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty()),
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
                        builder =
                            builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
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
