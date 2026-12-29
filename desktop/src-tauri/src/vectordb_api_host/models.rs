//! VectorDB & API Workbench Data Models, Auth Builders, AI Assistant & cURL Parser.

use crate::db_host::parse_all_reqwest_certs;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};

// ============================================================================
// 1. VECTORDB WORKBENCH
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VectorCollectionSummary {
    pub name: String,
    pub dimension: Option<u32>,
    pub distance: String,
    pub count: Option<u64>,
    pub status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VectorPointItem {
    pub id: String,
    pub score: Option<f64>,
    pub payload_json: String,
    pub vector_preview: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vector: Option<Vec<f32>>,
}

pub(crate) fn extract_f32_vector(
    val: &serde_json::Value,
    vector_name: Option<&str>,
) -> Option<Vec<f32>> {
    if let Some(arr) = val.as_array() {
        let mut out = Vec::with_capacity(arr.len());
        for x in arr {
            let n = x.as_f64()?;
            if !n.is_finite() {
                return None;
            }
            out.push(n as f32);
        }
        return (!out.is_empty()).then_some(out);
    }
    if let Some(obj) = val.as_object() {
        if let Some(vn) = vector_name.map(str::trim).filter(|s| !s.is_empty()) {
            if let Some(sub) = obj.get(vn) {
                if let Some(vec) = extract_f32_vector(sub, None) {
                    return Some(vec);
                }
            }
        }
        for sub in obj.values() {
            if let Some(vec) = extract_f32_vector(sub, None) {
                return Some(vec);
            }
        }
    }
    if let Some(s) = val.as_str() {
        return parse_bracketed_f32_vector(s);
    }
    None
}

pub(crate) fn parse_bracketed_f32_vector(raw: &str) -> Option<Vec<f32>> {
    let inner = raw.trim().strip_prefix('[')?.strip_suffix(']')?.trim();
    if inner.is_empty() {
        return None;
    }
    let mut out = Vec::new();
    for part in inner.split(',') {
        let v = part.trim().parse::<f32>().ok()?;
        if !v.is_finite() {
            return None;
        }
        out.push(v);
    }
    (!out.is_empty()).then_some(out)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VdbCreateExtraOptions {
    #[serde(default)]
    pub primary_field: Option<String>,
    #[serde(default)]
    pub id_type: Option<String>,
    #[serde(default)]
    pub vector_field: Option<String>,
    #[serde(default)]
    pub auto_id: Option<bool>,
    #[serde(default)]
    pub dynamic_field: Option<bool>,
}

pub(crate) struct VdbHttpContext {
    pub(crate) client: reqwest::Client,
    pub(crate) base: String,
    pub(crate) orig_host: String,
    pub(crate) _tunnel: Option<EphemeralTunnel>,
}

pub(crate) fn build_http_client(
    ca_pem: &str,
    insecure_skip_verify: bool,
    timeout_secs: u64,
) -> Result<reqwest::Client, String> {
    let mut builder = reqwest::Client::builder().timeout(Duration::from_secs(timeout_secs));
    if insecure_skip_verify {
        builder = builder.danger_accept_invalid_certs(true);
    }
    if !ca_pem.trim().is_empty() {
        for cert in parse_all_reqwest_certs(ca_pem)? {
            builder = builder.add_root_certificate(cert);
        }
    }
    builder.build().map_err(|e| e.to_string())
}

pub(super) fn resolve_vdb_scheme_and_verify(profile: &ConnectionProfile, port: u16) -> (&'static str, bool) {
    if let Some(raw_scheme) = profile.options.get("vdbScheme").map(|s| s.trim()) {
        match raw_scheme {
            "httpsInsecure" => return ("https", true),
            "https" => return ("https", profile.tls_mode == "encryptOnly"),
            "http" => return ("http", false),
            _ => {}
        }
    }
    if profile.tls_mode == "encryptOnly" {
        ("https", true)
    } else if profile.tls_mode == "verify"
        || port == 443
        || (profile.engine.eq_ignore_ascii_case("pinecone") && profile.tls_mode != "plain")
    {
        ("https", false)
    } else {
        ("http", false)
    }
}

pub(crate) fn default_vdb_port(engine: &str) -> u16 {
    match engine {
        "qdrant" => 6333,
        "elasticsearch" => 9200,
        "weaviate" => 8080,
        "milvus" => 19530,
        "pgvector" => 5432,
        "chroma" => 8000,
        "pinecone" => 443,
        _ => 6333,
    }
}

pub(super) async fn build_vdb_http_context(
    profile: &ConnectionProfile,
    term_mgr: Option<&Arc<TerminalManager>>,
    timeout_secs: u64,
) -> Result<VdbHttpContext, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let raw_host = if profile.host.trim().is_empty() {
        "127.0.0.1"
    } else {
        profile.host.trim()
    };

    let (scheme, insecure, orig_host, orig_port, base_path) =
        if raw_host.starts_with("http://") || raw_host.starts_with("https://") {
            let parsed = url::Url::parse(raw_host)
                .map_err(|e| format!("Invalid VectorDB endpoint URL '{raw_host}': {e}"))?;
            let url_is_https = parsed.scheme().eq_ignore_ascii_case("https");
            let vdb_opt = profile.options.get("vdbScheme").map(|s| s.trim());
            let skip = vdb_opt == Some("httpsInsecure") || profile.tls_mode == "encryptOnly";
            let sc = if url_is_https || matches!(vdb_opt, Some("https" | "httpsInsecure")) {
                "https"
            } else {
                "http"
            };
            let h = parsed.host_str().unwrap_or("127.0.0.1").to_string();
            let p = parsed.port_or_known_default().unwrap_or_else(|| default_vdb_port(&engine));
            let path = parsed.path().trim_end_matches('/').to_string();
            (sc, skip, h, p, path)
        } else {
            let def_port = default_vdb_port(&engine);
            let p = if profile.port == 0 { def_port } else { profile.port };
            let (sc, skip) = resolve_vdb_scheme_and_verify(profile, p);
            (sc, skip, raw_host.to_string(), p, String::new())
        };

    let mut builder = reqwest::Client::builder().timeout(Duration::from_secs(timeout_secs));
    if insecure {
        builder = builder.danger_accept_invalid_certs(true);
    }
    if !profile.ca_pem.trim().is_empty() {
        for cert in parse_all_reqwest_certs(&profile.ca_pem)? {
            builder = builder.add_root_certificate(cert);
        }
    }

    let mut tunnel: Option<EphemeralTunnel> = None;
    let host_for_ctx = orig_host.clone();
    let base = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
        let tm = term_mgr.ok_or_else(|| "Terminal manager unavailable for SSH tunnel".to_string())?;
        let t = tm
            .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &orig_host, orig_port)
            .await?;
        let lp = t.local_port;
        tunnel = Some(t);
        if orig_host.parse::<IpAddr>().is_err() {
            builder = builder.resolve(&orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
            format!("{scheme}://{orig_host}:{lp}{base_path}")
        } else {
            format!("{scheme}://127.0.0.1:{lp}{base_path}")
        }
    } else {
        let host_fmt = if orig_host.contains(':') && !orig_host.starts_with('[') {
            format!("[{orig_host}]")
        } else {
            orig_host
        };
        format!("{scheme}://{host_fmt}:{orig_port}{base_path}")
    };

    let client = builder.build().map_err(|e| e.to_string())?;
    Ok(VdbHttpContext {
        client,
        base,
        orig_host: host_for_ctx,
        _tunnel: tunnel,
    })
}

pub(super) fn resolve_vdb_secret(profile: &ConnectionProfile, password_override: Option<&str>) -> String {
    if let Some(pw) = password_override.filter(|s| !s.is_empty()) {
        return pw.to_string();
    }
    SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default()
}

pub(crate) fn apply_vectordb_auth(
    req: reqwest::RequestBuilder,
    profile: &ConnectionProfile,
    secret: &str,
) -> reqwest::RequestBuilder {
    let engine = profile.engine.trim().to_ascii_lowercase();
    match engine.as_str() {
        "qdrant" => {
            if secret.is_empty() {
                req
            } else {
                req.header("api-key", secret)
            }
        }
        "pinecone" => {
            let r = req.header("X-Pinecone-API-Version", "2024-07");
            if secret.is_empty() {
                r
            } else {
                r.header("Api-Key", secret)
            }
        }
        "chroma" => {
            if !profile.user.trim().is_empty() && profile.auth_mode.eq_ignore_ascii_case("basic") {
                req.basic_auth(profile.user.trim(), (!secret.is_empty()).then_some(secret))
            } else if secret.is_empty() {
                req
            } else if profile.auth_mode.eq_ignore_ascii_case("x-chroma-token")
                || profile
                    .options
                    .get("chromaHeader")
                    .is_some_and(|h| h.eq_ignore_ascii_case("x-chroma-token"))
            {
                req.header("X-Chroma-Token", secret)
            } else {
                req.bearer_auth(secret).header("X-Chroma-Token", secret)
            }
        }
        "elasticsearch" => {
            if !profile.user.trim().is_empty() {
                req.basic_auth(profile.user.trim(), (!secret.is_empty()).then_some(secret))
            } else if !secret.is_empty() {
                req.header("Authorization", format!("ApiKey {secret}"))
            } else {
                req
            }
        }
        "milvus" => {
            let user = profile.user.trim();
            if !user.is_empty() && !secret.is_empty() {
                let token = if secret.starts_with(&format!("{user}:")) {
                    secret.to_string()
                } else {
                    format!("{user}:{secret}")
                };
                req.bearer_auth(token)
            } else if !secret.is_empty() {
                req.bearer_auth(secret)
            } else if !user.is_empty() {
                req.bearer_auth(user)
            } else {
                req
            }
        }
        _ => {
            if secret.is_empty() {
                req
            } else {
                req.bearer_auth(secret)
            }
        }
    }
}

pub(super) fn milvus_attach_db_name(body: &mut serde_json::Value, profile: &ConnectionProfile) {
    let db = profile.database.trim();
    if !db.is_empty() {
        if let Some(obj) = body.as_object_mut() {
            obj.insert("dbName".into(), serde_json::Value::String(db.to_string()));
        }
    }
}

pub(super) fn check_milvus_business_code(val: &serde_json::Value, context: &str) -> Result<(), String> {
    if let Some(code) = val.get("code").and_then(|c| c.as_i64()) {
        if code != 0 && code != 200 {
            let msg = val
                .get("message")
                .or_else(|| val.get("msg"))
                .and_then(|m| m.as_str())
                .unwrap_or("Milvus error");
            return Err(format!("{context} (code {code}): {msg}"));
        }
    }
    Ok(())
}

pub(crate) fn truncate_str(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut t: String = s.chars().take(max_chars).collect();
        t.push('…');
        t
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiMultipartFilePart {
    pub name: String,
    pub file_path: String,
    #[serde(default)]
    pub file_name: Option<String>,
    #[serde(default)]
    pub content_type: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiExecutionRequest {
    #[serde(default)]
    pub request_id: Option<String>,
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: Vec<(String, String)>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub ca_pem: String,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
    #[serde(default)]
    pub expected_status: Option<u16>,
    #[serde(default)]
    pub expected_contains: String,
    #[serde(default)]
    pub follows_redirects: Option<bool>,
    #[serde(default)]
    pub multipart_fields: Vec<(String, String)>,
    #[serde(default)]
    pub multipart_files: Vec<ApiMultipartFilePart>,
    #[serde(default)]
    pub insecure_skip_verify: bool,
    #[serde(default)]
    pub ssh_tunnel_profile_id: Option<String>,
    #[serde(default)]
    pub k8s_tunnel_profile_id: Option<String>,
    #[serde(default)]
    pub k8s_tunnel_spec: Option<String>,
    #[serde(default)]
    pub cookie_session_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiTimingBreakdown {
    pub connect_ms: u64,
    pub ttfb_ms: u64,
    pub download_ms: u64,
    pub total_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiExecutionResponse {
    pub status: u16,
    pub status_text: String,
    pub elapsed_ms: u64,
    pub size_bytes: usize,
    pub headers: Vec<(String, String)>,
    pub body: String,
    #[serde(default)]
    pub is_binary: bool,
    #[serde(default)]
    pub truncated_preview: bool,
    #[serde(default)]
    pub reached_download_limit: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub raw_base64: Option<String>,
    pub cached_binary_id: Option<String>,
    pub assertions: Vec<(String, bool)>,
    #[serde(default)]
    pub timing: Option<ApiTimingBreakdown>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiStreamEventPayload {
    pub stream_id: String,
    /// "connected" | "event" | "closed" | "error"
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub event_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub event_id: Option<String>,
    pub data: String,
    pub timestamp_ms: u64,
}

// ============================================================================
// 3. AI ASSISTANT & LOCAL OLLAMA PASSWORDLESS ALLOWLIST
// ============================================================================

pub(crate) fn is_local_or_private_ai_endpoint(provider: &str, base_url: &str) -> bool {
    let prov = provider.trim().to_ascii_lowercase();
    if matches!(
        prov.as_str(),
        "ollama" | "local" | "lmstudio" | "vllm" | "llamacpp"
    ) {
        return true;
    }
    let Ok(parsed) = url::Url::parse(base_url.trim()) else {
        return false;
    };
    if parsed.port() == Some(11434) {
        return true;
    }
    let Some(host) = parsed.host_str() else {
        return false;
    };
    let h = host.trim_matches(['[', ']']).to_ascii_lowercase();
    if matches!(
        h.as_str(),
        "localhost" | "127.0.0.1" | "::1" | "0.0.0.0" | "host.docker.internal"
    ) || h.ends_with(".local")
        || h.ends_with(".lan")
        || h.ends_with(".internal")
        || h.ends_with(".home")
        || !h.contains('.')
    {
        return true;
    }
    if let Ok(ip) = h.parse::<IpAddr>() {
        return match ip {
            IpAddr::V4(v4) => {
                v4.is_loopback()
                    || v4.is_private()
                    || v4.is_link_local()
                    || (v4.octets()[0] == 100 && (64..=127).contains(&v4.octets()[1]))
            }
            IpAddr::V6(v6) => {
                v6.is_loopback()
                    || (v6.segments()[0] & 0xfe00) == 0xfc00
                    || (v6.segments()[0] & 0xffc0) == 0xfe80
            }
        };
    }
    false
}

pub(crate) fn normalize_ai_base_url(provider: &str, endpoint: &str) -> String {
    let raw = if endpoint.trim().is_empty() {
        "https://api.openai.com/v1"
    } else {
        endpoint.trim().trim_end_matches('/')
    };
    if let Ok(parsed) = url::Url::parse(raw) {
        let is_ollama = provider.eq_ignore_ascii_case("ollama") || parsed.port() == Some(11434);
        if is_ollama && (parsed.path().is_empty() || parsed.path() == "/") {
            return format!("{raw}/v1");
        }
    }
    raw.to_string()
}

pub async fn ai_fetch_models_list(
    provider: &str,
    endpoint: &str,
    api_key: &str,
) -> Result<Vec<String>, String> {
    if endpoint.trim().is_empty() {
        return Err("Endpoint URL is required".into());
    }
    let base = normalize_ai_base_url(provider, endpoint);
    let key = api_key.trim();
    if key.is_empty() && !is_local_or_private_ai_endpoint(provider, &base) {
        return Err("API Key is required".into());
    }
    let client = build_http_client("", false, 15)?;
    let url = format!("{base}/models");
    let mut req = client.get(&url);
    if !key.is_empty() {
        if provider.eq_ignore_ascii_case("anthropic") {
            req = req
                .header("x-api-key", key)
                .header("anthropic-version", "2023-06-01");
        } else if provider.eq_ignore_ascii_case("gemini") {
            req = req.header("x-goog-api-key", key);
        } else {
            req = req.bearer_auth(key);
        }
    }
    let resp = req
        .send()
        .await
        .map_err(|e| format!("Failed to fetch models: {e}"))?;
    if !resp.status().is_success() {
        let code = resp.status();
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("HTTP {code}: {}", truncate_str(&txt, 200)));
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    let mut models = Vec::new();
    if let Some(arr) = val
        .get("data")
        .or_else(|| val.get("models"))
        .and_then(|v| v.as_array())
    {
        for item in arr.iter().take(500) {
            if let Some(id) = item
                .get("id")
                .or_else(|| item.get("name"))
                .and_then(|v| v.as_str())
            {
                let clean = id.strip_prefix("models/").unwrap_or(id);
                models.push(clean.to_string());
            }
        }
    }
    models.sort();
    models.dedup();
    Ok(models)
}

pub async fn ai_probe_service_latency(
    provider: &str,
    endpoint: &str,
    api_key: &str,
) -> Result<u64, String> {
    let started = Instant::now();
    let _ = ai_fetch_models_list(provider, endpoint, api_key).await?;
    Ok(started.elapsed().as_millis() as u64)
}

pub async fn ai_query_account_balance(
    provider: &str,
    endpoint: &str,
    api_key: &str,
) -> Result<String, String> {
    if api_key.trim().is_empty() {
        return Err("API Key is required".into());
    }
    let client = build_http_client("", false, 15)?;
    let base = endpoint.trim().trim_end_matches('/');
    let url = if provider.eq_ignore_ascii_case("deepseek") || base.contains("deepseek.com") {
        "https://api.deepseek.com/user/balance".to_string()
    } else if provider.eq_ignore_ascii_case("kimi") || base.contains("moonshot.cn") {
        format!("{base}/users/me/balance")
    } else {
        return Err("Balance query is supported for DeepSeek and Kimi (Moonshot)".into());
    };
    let resp = client
        .get(&url)
        .bearer_auth(api_key.trim())
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("Balance API returned HTTP {}", resp.status()));
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    if let Some(infos) = val.get("balance_infos").and_then(|b| b.as_array()) {
        let parts: Vec<String> = infos
            .iter()
            .filter_map(|i| {
                let cur = i.get("currency")?.as_str()?;
                let bal = i.get("total_balance")?.as_str()?;
                Some(format!("{bal} {cur}"))
            })
            .collect();
        if !parts.is_empty() {
            return Ok(parts.join(" · "));
        }
    }
    if let Some(avail) = val
        .get("data")
        .and_then(|d| d.get("available_balance"))
        .and_then(|v| v.as_f64())
    {
        return Ok(format!("{avail:.2} CNY"));
    }
    Ok(val.to_string())
}

pub async fn ai_chat_complete(
    provider: &str,
    endpoint: &str,
    api_key: &str,
    model: &str,
    system_prompt: &str,
    user_prompt: &str,
) -> Result<String, String> {
    let base = normalize_ai_base_url(provider, endpoint);
    let key = api_key.trim();
    if key.is_empty() && !is_local_or_private_ai_endpoint(provider, &base) {
        return Err("Please configure your AI API Key in Preferences first".into());
    }
    let client = build_http_client("", false, 60)?;
    if provider.eq_ignore_ascii_case("anthropic") {
        let url = if base.ends_with("/messages") {
            base.clone()
        } else {
            format!("{base}/messages")
        };
        let mut req = client.post(&url).header("anthropic-version", "2023-06-01");
        if !key.is_empty() {
            req = req.header("x-api-key", key);
        }
        let resp = req
            .json(&serde_json::json!({
                "model": if model.trim().is_empty() { "claude-3-5-sonnet-latest" } else { model.trim() },
                "max_tokens": 2048,
                "system": system_prompt,
                "messages": [{ "role": "user", "content": user_prompt }]
            }))
            .send()
            .await
            .map_err(|e| format!("AI request failed: {e}"))?;
        if !resp.status().is_success() {
            let txt = resp.text().await.unwrap_or_default();
            return Err(format!("AI endpoint error: {txt}"));
        }
        let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        let text = val
            .get("content")
            .and_then(|c| c.get(0))
            .and_then(|c| c.get("text"))
            .and_then(|t| t.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        return Ok(text);
    }

    let url = if base.ends_with("/chat/completions") {
        base
    } else {
        format!("{base}/chat/completions")
    };
    let mut req = client.post(&url);
    if !key.is_empty() {
        req = req.bearer_auth(key);
    }
    let resp = req
        .json(&serde_json::json!({
            "model": if model.trim().is_empty() { "gpt-4o-mini" } else { model.trim() },
            "temperature": 0.15,
            "messages": [
                { "role": "system", "content": system_prompt },
                { "role": "user", "content": user_prompt }
            ]
        }))
        .send()
        .await
        .map_err(|e| format!("AI request failed: {e}"))?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("AI endpoint error: {txt}"));
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    Ok(val
        .get("choices")
        .and_then(|c| c.get(0))
        .and_then(|c| c.get("message"))
        .and_then(|m| m.get("content"))
        .and_then(|t| t.as_str())
        .unwrap_or("")
        .trim()
        .to_string())
}

pub(crate) fn strip_markdown_code_fences(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("```") {
        let after_lang = match rest.find('\n') {
            Some(nl) => &rest[nl + 1..],
            None => rest,
        };
        let body = match after_lang.rfind("```") {
            Some(end_idx) => &after_lang[..end_idx],
            None => after_lang,
        };
        return body.trim().to_string();
    }
    trimmed.to_string()
}

pub async fn ai_draft_assistant(
    provider: &str,
    endpoint: &str,
    model: &str,
    api_key: &str,
    engine: &str,
    schema_context: &str,
    user_prompt: &str,
) -> Result<String, String> {
    let prov = if provider.trim().is_empty() {
        "compatible"
    } else {
        provider.trim()
    };
    let system_msg = if engine == "shell" {
        "You are FastShell's command assistant. Output ONLY the exact shell command requested without markdown code fences or prose.".to_string()
    } else {
        format!(
            "You are FastShell's SQL assistant for {engine}. Given the database schema below, output ONLY valid {engine} SQL without markdown fences.\nSchema:\n{schema_context}"
        )
    };
    let content = ai_chat_complete(prov, endpoint, api_key, model, &system_msg, user_prompt).await?;
    Ok(strip_markdown_code_fences(&content))
}

pub fn parse_curl_command(curl: &str) -> Result<ApiExecutionRequest, String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let normalized = curl.replace("\\\n", " ").replace("\\\r\n", " ");
    let mut chars = normalized.chars().peekable();
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == '\\' && q == '"' {
                if let Some(n) = chars.next() {
                    cur.push(n);
                }
            } else if c == q {
                quote = None;
            } else {
                cur.push(c);
            }
        } else if c == '\'' || c == '"' {
            quote = Some(c);
        } else if c.is_whitespace() {
            if !cur.is_empty() {
                tokens.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(c);
        }
    }
    if !cur.is_empty() {
        tokens.push(cur);
    }

    let mut method = String::new();
    let mut url = String::new();
    let mut headers: Vec<(String, String)> = Vec::new();
    let mut body = String::new();
    let mut header_map = HashMap::new();
    let mut multipart_fields = Vec::new();
    let mut multipart_files = Vec::new();
    let mut insecure_skip_verify = false;
    let mut follows_redirects = false;

    let mut i = 0;
    while i < tokens.len() {
        let t = tokens[i].as_str();
        match t {
            "curl" => {}
            "-k" | "--insecure" => {
                insecure_skip_verify = true;
            }
            "-L" | "--location" => {
                follows_redirects = true;
            }
            "-X" | "--request" if i + 1 < tokens.len() => {
                i += 1;
                method = tokens[i].to_ascii_uppercase();
            }
            "-H" | "--header" if i + 1 < tokens.len() => {
                i += 1;
                if let Some((k, v)) = tokens[i].split_once(':') {
                    header_map.insert(k.trim().to_string(), v.trim().to_string());
                }
            }
            "-F" | "--form" if i + 1 < tokens.len() => {
                i += 1;
                if let Some((k, v)) = tokens[i].split_once('=') {
                    if let Some(fp) = v.strip_prefix('@') {
                        let (clean_fp, ct) = match fp.split_once(";type=") {
                            Some((p, t)) => (p.trim(), Some(t.trim().to_string())),
                            None => (fp.trim(), None),
                        };
                        multipart_files.push(ApiMultipartFilePart {
                            name: k.trim().to_string(),
                            file_path: clean_fp.to_string(),
                            file_name: None,
                            content_type: ct,
                        });
                    } else {
                        multipart_fields.push((k.trim().to_string(), v.to_string()));
                    }
                    if method.is_empty() {
                        method = "POST".into();
                    }
                }
            }
            "-d" | "--data" | "--data-raw" | "--data-binary" if i + 1 < tokens.len() => {
                i += 1;
                body = tokens[i].clone();
                if method.is_empty() {
                    method = "POST".into();
                }
            }
            s if s.starts_with("http://") || s.starts_with("https://") => {
                url = s.to_string();
            }
            _ => {}
        }
        i += 1;
    }
    for (k, v) in header_map {
        headers.push((k, v));
    }
    if url.is_empty() {
        return Err("No http(s):// URL found in cURL command".into());
    }
    if method.is_empty() {
        method = "GET".into();
    }
    Ok(ApiExecutionRequest {
        request_id: None,
        method,
        url,
        headers,
        body,
        ca_pem: String::new(),
        timeout_ms: Some(30_000),
        expected_status: None,
        expected_contains: String::new(),
        follows_redirects: Some(follows_redirects),
        multipart_fields,
        multipart_files,
        insecure_skip_verify,
        ssh_tunnel_profile_id: None,
        k8s_tunnel_profile_id: None,
        k8s_tunnel_spec: None,
        cookie_session_id: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_extract_f32_vector_unnamed_and_named() {
        let unnamed = serde_json::json!([0.25, -0.5, 0.75]);
        assert_eq!(
            extract_f32_vector(&unnamed, None),
            Some(vec![0.25_f32, -0.5, 0.75])
        );

        let named = serde_json::json!({
            "title_vec": [0.1, 0.2],
            "body_vec": [0.3, 0.4]
        });
        assert_eq!(
            extract_f32_vector(&named, Some("body_vec")),
            Some(vec![0.3_f32, 0.4])
        );

        assert_eq!(
            parse_bracketed_f32_vector("[0.5, -1.25, 2.0]"),
            Some(vec![0.5_f32, -1.25, 2.0])
        );
    }

    #[test]
    fn test_strip_markdown_code_fences() {
        let fenced = "```sql\nSELECT u.id FROM users u JOIN orders o ON o.user_id = u.id;\n```";
        assert_eq!(
            strip_markdown_code_fences(fenced),
            "SELECT u.id FROM users u JOIN orders o ON o.user_id = u.id;"
        );
        assert_eq!(strip_markdown_code_fences("ls -la"), "ls -la");
    }
}
