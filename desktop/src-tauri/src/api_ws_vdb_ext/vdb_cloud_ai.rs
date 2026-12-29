//! Pinecone VectorDB (Control Plane & Data Plane) and Text-to-Vector AI Embeddings (`ai_embed_text`).

use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::ConnectionProfile;
use crate::vectordb_api_host::{
    apply_vectordb_auth, build_http_client, extract_f32_vector, is_local_or_private_ai_endpoint,
    normalize_ai_base_url, truncate_str, VdbHttpContext, VectorCollectionSummary, VectorPointItem,
};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

// ============================================================================
// 2. PINECONE VECTORDB (Control Plane `api.pinecone.io` & Data Plane Index Host)
// ============================================================================

fn is_pinecone_control_plane(ctx: &VdbHttpContext) -> bool {
    ctx.orig_host.eq_ignore_ascii_case("api.pinecone.io")
}

async fn resolve_pinecone_data_plane(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    term_mgr: Option<&Arc<TerminalManager>>,
) -> Result<(reqwest::Client, String, String, Option<EphemeralTunnel>), String> {
    // Support "indexName::namespace" or direct namespace when connected to an Index Host
    let default_ns = profile
        .options
        .get("pineconeNamespace")
        .or_else(|| profile.options.get("namespace"))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| profile.database.trim().to_string());

    if !is_pinecone_control_plane(ctx) {
        let ns = if collection.is_empty() || collection == "(default)" || collection == "default" {
            default_ns
        } else {
            collection.to_string()
        };
        return Ok((ctx.client.clone(), ctx.base.clone(), ns, None));
    }

    let (idx_name, ns) = match collection.split_once("::") {
        Some((i, n)) => (i.trim(), n.trim().to_string()),
        None => (collection.trim(), default_ns),
    };
    if idx_name.is_empty() {
        return Err("Pinecone index name is required".into());
    }

    let desc_resp = apply_vectordb_auth(
        ctx.client.get(format!("{}/indexes/{idx_name}", ctx.base)),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| format!("Failed to resolve Pinecone index '{idx_name}': {e}"))?;
    if !desc_resp.status().is_success() {
        let txt = desc_resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone describe index '{idx_name}' failed: {txt}"));
    }
    let idx_meta: serde_json::Value = desc_resp.json().await.map_err(|e| e.to_string())?;
    let index_host = idx_meta
        .get("host")
        .and_then(|h| h.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("Pinecone index '{idx_name}' did not return a data-plane host"))?
        .trim_start_matches("https://")
        .trim_end_matches('/')
        .to_string();

    if !profile.ssh_tunnel_profile_id.trim().is_empty() {
        let tm = term_mgr.ok_or("SSH tunnel manager unavailable")?;
        let t = tm
            .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &index_host, 443)
            .await?;
        let lp = t.local_port;
        let mut b = reqwest::Client::builder().timeout(Duration::from_secs(25));
        if profile.tls_mode == "encryptOnly" {
            b = b.danger_accept_invalid_certs(true);
        }
        b = b.resolve(&index_host, SocketAddr::from(([127, 0, 0, 1], lp)));
        let cl = b.build().map_err(|e| e.to_string())?;
        Ok((cl, format!("https://{index_host}:{lp}"), ns, Some(t)))
    } else {
        Ok((ctx.client.clone(), format!("https://{index_host}"), ns, None))
    }
}

pub(crate) async fn pinecone_list_collections(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    _term_mgr: Option<&Arc<TerminalManager>>,
) -> Result<Vec<VectorCollectionSummary>, String> {
    if is_pinecone_control_plane(ctx) {
        let resp = apply_vectordb_auth(ctx.client.get(format!("{}/indexes", ctx.base)), profile, secret)
            .send()
            .await
            .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            let code = resp.status();
            let txt = resp.text().await.unwrap_or_default();
            return Err(format!("Pinecone HTTP {code}: {}", truncate_str(&txt, 220)));
        }
        let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        let arr = val
            .get("indexes")
            .or(Some(&val))
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let mut out = Vec::with_capacity(arr.len());
        for idx in arr {
            let Some(name) = idx.get("name").and_then(|v| v.as_str()) else {
                continue;
            };
            let dim = idx
                .get("dimension")
                .and_then(|v| v.as_u64())
                .map(|n| n as u32);
            let metric = idx
                .get("metric")
                .and_then(|v| v.as_str())
                .unwrap_or("cosine")
                .to_string();
            let state = idx
                .get("status")
                .and_then(|s| s.get("state"))
                .and_then(|v| v.as_str())
                .unwrap_or("Ready")
                .to_string();
            out.push(VectorCollectionSummary {
                name: name.to_string(),
                dimension: dim,
                distance: metric,
                count: None,
                status: state,
            });
        }
        return Ok(out);
    }

    // Direct Pinecone Index Host: query /describe_index_stats and expose namespaces as collections!
    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/describe_index_stats", ctx.base))
            .json(&serde_json::json!({})),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let code = resp.status();
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone HTTP {code}: {}", truncate_str(&txt, 220)));
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    let dim = val
        .get("dimension")
        .and_then(|v| v.as_u64())
        .map(|d| d as u32);
    let total = val.get("totalVectorCount").and_then(|v| v.as_u64());
    let mut out = Vec::new();
    if let Some(ns_map) = val.get("namespaces").and_then(|v| v.as_object()) {
        for (ns_name, ns_info) in ns_map {
            let cnt = ns_info.get("vectorCount").and_then(|v| v.as_u64());
            out.push(VectorCollectionSummary {
                name: if ns_name.is_empty() {
                    "(default)".to_string()
                } else {
                    ns_name.clone()
                },
                dimension: dim,
                distance: "cosine".into(),
                count: cnt,
                status: "Ready".into(),
            });
        }
    }
    if out.is_empty() {
        out.push(VectorCollectionSummary {
            name: "(default)".to_string(),
            dimension: dim,
            distance: "cosine".into(),
            count: total,
            status: "Ready".into(),
        });
    }
    Ok(out)
}

pub(crate) async fn pinecone_create_collection(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    name: &str,
    dimension: u32,
    distance: &str,
) -> Result<(), String> {
    if !is_pinecone_control_plane(ctx) {
        return Err("Creating a new Pinecone index requires connecting to control plane host 'api.pinecone.io' (namespaces on an index host are created automatically on upsert)".into());
    }
    let metric = match distance.trim().to_ascii_lowercase().as_str() {
        "l2" | "euclidean" | "euclid" => "euclidean",
        "ip" | "dot" | "dotproduct" | "dot_product" => "dotproduct",
        _ => "cosine",
    };
    let cloud = profile
        .options
        .get("pineconeCloud")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("aws");
    let region = profile
        .options
        .get("pineconeRegion")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("us-east-1");
    let body = serde_json::json!({
        "name": name,
        "dimension": dimension.max(1),
        "metric": metric,
        "spec": {
            "serverless": {
                "cloud": cloud,
                "region": region,
            }
        }
    });
    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/indexes", ctx.base))
            .json(&body),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone create index failed: {txt}"));
    }
    Ok(())
}

pub(crate) async fn pinecone_delete_collection(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    name: &str,
) -> Result<(), String> {
    if is_pinecone_control_plane(ctx) {
        let resp = apply_vectordb_auth(
            ctx.client.delete(format!("{}/indexes/{name}", ctx.base)),
            profile,
            secret,
        )
        .send()
        .await
        .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            let txt = resp.text().await.unwrap_or_default();
            return Err(format!("Pinecone delete index failed: {txt}"));
        }
        return Ok(());
    }

    // On an Index Host, delete all vectors in the specified namespace
    let ns = if name == "(default)" { "" } else { name };
    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/vectors/delete", ctx.base))
            .json(&serde_json::json!({ "deleteAll": true, "namespace": ns })),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone clear namespace failed: {txt}"));
    }
    Ok(())
}

pub(crate) async fn pinecone_describe_collection(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    term_mgr: Option<&Arc<TerminalManager>>,
) -> Result<serde_json::Value, String> {
    let (cl, data_base, _ns, _tun) =
        resolve_pinecone_data_plane(ctx, profile, secret, collection, term_mgr).await?;
    let resp = apply_vectordb_auth(
        cl.post(format!("{data_base}/describe_index_stats"))
            .json(&serde_json::json!({})),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone describe_index_stats failed: {txt}"));
    }
    resp.json().await.map_err(|e| e.to_string())
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn pinecone_query_points(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    vector: &[f32],
    filter_json: &str,
    limit: u32,
    want_vectors: bool,
    term_mgr: Option<&Arc<TerminalManager>>,
) -> Result<Vec<VectorPointItem>, String> {
    let (cl, data_base, ns, _tun) =
        resolve_pinecone_data_plane(ctx, profile, secret, collection, term_mgr).await?;

    let mut effective_vec: Vec<f32> = vector.to_vec();
    if effective_vec.is_empty() {
        // Try serverless /vectors/list + /vectors/fetch first for zero-vector browse
        let list_req = apply_vectordb_auth(
            cl.get(format!("{data_base}/vectors/list"))
                .query(&[("limit", limit.to_string()), ("namespace", ns.clone())]),
            profile,
            secret,
        );
        if let Ok(lresp) = list_req.send().await {
            if lresp.status().is_success() {
                if let Ok(lval) = lresp.json::<serde_json::Value>().await {
                    let ids: Vec<String> = lval
                        .get("vectors")
                        .and_then(|v| v.as_array())
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|x| x.get("id").and_then(|i| i.as_str()))
                                .map(str::to_owned)
                                .collect()
                        })
                        .unwrap_or_default();
                    if ids.is_empty() {
                        return Ok(Vec::new());
                    }
                    let mut query_pairs: Vec<(&str, String)> =
                        ids.iter().map(|id| ("ids", id.clone())).collect();
                    if !ns.is_empty() {
                        query_pairs.push(("namespace", ns.clone()));
                    }
                    let fresp = apply_vectordb_auth(
                        cl.get(format!("{data_base}/vectors/fetch"))
                            .query(&query_pairs),
                        profile,
                        secret,
                    )
                    .send()
                    .await
                    .map_err(|e| e.to_string())?;
                    if fresp.status().is_success() {
                        let fval: serde_json::Value =
                            fresp.json().await.map_err(|e| e.to_string())?;
                        let mut out = Vec::new();
                        if let Some(vmap) = fval.get("vectors").and_then(|v| v.as_object()) {
                            for id in &ids {
                                if let Some(item) = vmap.get(id) {
                                    let raw_vals = item.get("values");
                                    let parsed_vec = if want_vectors {
                                        raw_vals.and_then(|v| extract_f32_vector(v, None))
                                    } else {
                                        None
                                    };
                                    out.push(VectorPointItem {
                                        id: id.clone(),
                                        score: None,
                                        payload_json: serde_json::to_string_pretty(
                                            item.get("metadata")
                                                .unwrap_or(&serde_json::Value::Null),
                                        )
                                        .unwrap_or_default(),
                                        vector_preview: raw_vals
                                            .map(|v| truncate_str(&v.to_string(), 96))
                                            .unwrap_or_default(),
                                        vector: parsed_vec,
                                    });
                                }
                            }
                        }
                        return Ok(out);
                    }
                }
            }
        }

        // Pod index fallback: probe index dimension and query with unit probe vector
        let stats_resp = apply_vectordb_auth(
            cl.post(format!("{data_base}/describe_index_stats"))
                .json(&serde_json::json!({})),
            profile,
            secret,
        )
        .send()
        .await
        .map_err(|e| e.to_string())?;
        let stats_val: serde_json::Value = stats_resp.json().await.unwrap_or_default();
        let dim = stats_val
            .get("dimension")
            .and_then(|v| v.as_u64())
            .unwrap_or(1536)
            .clamp(1, 20_000) as usize;
        effective_vec = vec![0.0; dim];
        effective_vec[0] = 1.0;
    }

    let mut body = serde_json::json!({
        "vector": effective_vec,
        "topK": limit,
        "includeValues": want_vectors,
        "includeMetadata": true,
        "namespace": ns,
    });
    if !filter_json.trim().is_empty() {
        let f: serde_json::Value = serde_json::from_str(filter_json)
            .map_err(|e| format!("Invalid Pinecone metadata filter JSON: {e}"))?;
        body["filter"] = f.get("filter").cloned().unwrap_or(f);
    }
    let resp = apply_vectordb_auth(
        cl.post(format!("{data_base}/query")).json(&body),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone query failed: {txt}"));
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    let matches = val
        .get("matches")
        .and_then(|m| m.as_array())
        .cloned()
        .unwrap_or_default();
    Ok(matches
        .into_iter()
        .map(|m| {
            let raw_vals = m.get("values");
            let parsed_vec = if want_vectors {
                raw_vals.and_then(|v| extract_f32_vector(v, None))
            } else {
                None
            };
            VectorPointItem {
                id: m
                    .get("id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                score: m.get("score").and_then(|s| s.as_f64()),
                payload_json: serde_json::to_string_pretty(
                    m.get("metadata").unwrap_or(&serde_json::Value::Null),
                )
                .unwrap_or_default(),
                vector_preview: raw_vals
                    .map(|v| truncate_str(&v.to_string(), 96))
                    .unwrap_or_default(),
                vector: parsed_vec,
            }
        })
        .collect())
}

pub(crate) async fn pinecone_insert_entities(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    parsed: &serde_json::Value,
    term_mgr: Option<&Arc<TerminalManager>>,
) -> Result<u32, String> {
    let (cl, data_base, ns, _tun) =
        resolve_pinecone_data_plane(ctx, profile, secret, collection, term_mgr).await?;

    let raw_items: Vec<serde_json::Value> = if let Some(arr) = parsed
        .get("vectors")
        .or_else(|| parsed.get("points"))
        .or_else(|| parsed.get("data"))
        .and_then(|v| v.as_array())
    {
        arr.clone()
    } else if let Some(arr) = parsed.as_array() {
        arr.clone()
    } else {
        vec![parsed.clone()]
    };

    let mut vectors = Vec::with_capacity(raw_items.len());
    for (i, item) in raw_items.iter().enumerate() {
        let obj = item
            .as_object()
            .ok_or_else(|| "Pinecone vector entity must be a JSON object".to_string())?;
        let id = obj
            .get("id")
            .map(|v| v.to_string().trim_matches('"').to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("vec-{i}"));
        let values = obj
            .get("values")
            .or_else(|| obj.get("vector"))
            .or_else(|| obj.get("embedding"))
            .cloned()
            .ok_or_else(|| "Pinecone upsert requires 'values' or 'vector' array".to_string())?;
        let mut entry = serde_json::json!({
            "id": id,
            "values": values,
        });
        if let Some(meta) = obj.get("metadata").or_else(|| obj.get("payload")) {
            if meta.is_object() {
                entry["metadata"] = meta.clone();
            }
        }
        vectors.push(entry);
    }

    let count = vectors.len() as u32;
    let body = serde_json::json!({
        "vectors": vectors,
        "namespace": ns,
    });
    let resp = apply_vectordb_auth(
        cl.post(format!("{data_base}/vectors/upsert")).json(&body),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone upsert failed: {txt}"));
    }
    Ok(count)
}

pub(crate) async fn pinecone_delete_entities(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    ids: &[String],
    term_mgr: Option<&Arc<TerminalManager>>,
) -> Result<u32, String> {
    let (cl, data_base, ns, _tun) =
        resolve_pinecone_data_plane(ctx, profile, secret, collection, term_mgr).await?;
    let resp = apply_vectordb_auth(
        cl.post(format!("{data_base}/vectors/delete"))
            .json(&serde_json::json!({
                "ids": ids,
                "namespace": ns,
            })),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Pinecone delete vectors failed: {txt}"));
    }
    Ok(ids.len() as u32)
}

// ============================================================================
// 3. TEXT-TO-VECTOR AI EMBEDDING (`ai_embed_text`)
// ============================================================================

fn extract_embedding_floats(val: &serde_json::Value) -> Option<Vec<f64>> {
    // OpenAI / compatible: { "data": [ { "embedding": [f64...] } ] }
    if let Some(arr) = val
        .get("data")
        .and_then(|d| d.get(0))
        .and_then(|item| item.get("embedding"))
        .and_then(|e| e.as_array())
    {
        let vec: Vec<f64> = arr.iter().filter_map(|x| x.as_f64()).collect();
        if !vec.is_empty() {
            return Some(vec);
        }
    }
    // Ollama /api/embed: { "embeddings": [ [f64...] ] }
    if let Some(arr) = val
        .get("embeddings")
        .and_then(|e| e.get(0))
        .and_then(|first| first.as_array())
    {
        let vec: Vec<f64> = arr.iter().filter_map(|x| x.as_f64()).collect();
        if !vec.is_empty() {
            return Some(vec);
        }
    }
    // Ollama legacy /api/embeddings: { "embedding": [f64...] }
    if let Some(arr) = val.get("embedding").and_then(|e| e.as_array()) {
        let vec: Vec<f64> = arr.iter().filter_map(|x| x.as_f64()).collect();
        if !vec.is_empty() {
            return Some(vec);
        }
    }
    None
}

pub async fn ai_embed_text_complete(
    provider: &str,
    endpoint: &str,
    api_key: &str,
    model: &str,
    input: &str,
    dimensions: Option<usize>,
) -> Result<Vec<f64>, String> {
    if input.trim().is_empty() {
        return Err("Embedding input text cannot be empty".into());
    }
    let prov_lower = provider.trim().to_ascii_lowercase();
    let key = api_key.trim();
    if prov_lower.contains("anthropic") || prov_lower.contains("claude") || key.starts_with("sk-ant-") {
        return Err(
            "Anthropic/Claude keys cannot be used for /embeddings; configure a dedicated Embedding provider & API key (OpenAI, Ollama, Jina, Voyage, or compatible)".into(),
        );
    }
    let base = normalize_ai_base_url(provider, endpoint);
    if key.is_empty() && !is_local_or_private_ai_endpoint(provider, &base) {
        return Err("Please configure your dedicated Embedding API Key first".into());
    }
    let mdl = if model.trim().is_empty() {
        "text-embedding-3-small"
    } else {
        model.trim()
    };
    let req_dim = dimensions.filter(|&d| d > 0);
    let validate_dim = |vec: Vec<f64>| -> Result<Vec<f64>, String> {
        if let Some(expected) = req_dim {
            if vec.len() != expected {
                return Err(format!(
                    "Embedding dimension mismatch: requested {expected}, model '{mdl}' returned {}",
                    vec.len()
                ));
            }
        }
        Ok(vec)
    };

    let client = build_http_client("", false, 45)?;
    let openai_url = if base.ends_with("/embeddings") {
        base.clone()
    } else {
        format!("{base}/embeddings")
    };

    let supports_dim_param = req_dim.is_some() && !mdl.eq_ignore_ascii_case("text-embedding-ada-002");
    let mut payload = serde_json::json!({
        "model": mdl,
        "input": input,
    });
    if supports_dim_param {
        if let Some(d) = req_dim {
            payload["dimensions"] = serde_json::Value::from(d);
        }
    }

    let mut req = client.post(&openai_url);
    if !key.is_empty() {
        req = req.bearer_auth(key);
    }
    let mut resp = req
        .json(&payload)
        .send()
        .await
        .map_err(|e| format!("Embedding request failed: {e}"))?;

    // If an OpenAI-compatible provider rejects `dimensions` with HTTP 400, retry once without `dimensions` and validate length
    if resp.status().as_u16() == 400 && supports_dim_param {
        let mut r_retry = client.post(&openai_url);
        if !key.is_empty() {
            r_retry = r_retry.bearer_auth(key);
        }
        if let Ok(r2) = r_retry
            .json(&serde_json::json!({ "model": mdl, "input": input }))
            .send()
            .await
        {
            resp = r2;
        }
    }

    if resp.status().is_success() {
        let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        if let Some(vec) = extract_embedding_floats(&val) {
            return validate_dim(vec);
        }
        return Err("Embedding response did not contain a float vector".into());
    }

    // Automatic Ollama fallback when /v1/embeddings returns 404
    if resp.status().as_u16() == 404 {
        let origin = base
            .trim_end_matches("/v1")
            .trim_end_matches("/embeddings")
            .trim_end_matches('/');
        for (fallback_url, body) in [
            (
                format!("{origin}/api/embed"),
                serde_json::json!({ "model": mdl, "input": input }),
            ),
            (
                format!("{origin}/api/embeddings"),
                serde_json::json!({ "model": mdl, "prompt": input }),
            ),
        ] {
            let mut r2 = client.post(&fallback_url);
            if !key.is_empty() {
                r2 = r2.bearer_auth(key);
            }
            if let Ok(fb_resp) = r2.json(&body).send().await {
                if fb_resp.status().is_success() {
                    if let Ok(val) = fb_resp.json::<serde_json::Value>().await {
                        if let Some(vec) = extract_embedding_floats(&val) {
                            return validate_dim(vec);
                        }
                    }
                }
            }
        }
    }

    let code = resp.status();
    let txt = resp.text().await.unwrap_or_default();
    Err(format!(
        "Embedding endpoint returned HTTP {code}: {}",
        truncate_str(&txt, 240)
    ))
}
