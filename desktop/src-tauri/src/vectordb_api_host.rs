//! VectorDB Workbench (Qdrant, Elasticsearch, Weaviate, Milvus REST v2, PGVector),
//! API Workbench (HTTP/REST runner with timing, assertions & cURL import/export),
//! and AI SQL / Command Assistant.

use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter};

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
}

fn build_http_client(ca_pem: &str, timeout_secs: u64) -> Result<reqwest::Client, String> {
    let mut builder = reqwest::Client::builder().timeout(Duration::from_secs(timeout_secs));
    if !ca_pem.trim().is_empty() {
        let cert = reqwest::Certificate::from_pem(ca_pem.as_bytes())
            .map_err(|e| format!("Invalid custom CA PEM: {e}"))?;
        builder = builder.add_root_certificate(cert);
    }
    builder.build().map_err(|e| e.to_string())
}

fn vectordb_base_url(profile: &ConnectionProfile) -> String {
    let host = if profile.host.trim().is_empty() {
        "127.0.0.1"
    } else {
        profile.host.trim()
    };
    if host.starts_with("http://") || host.starts_with("https://") {
        return host.trim_end_matches('/').to_string();
    }
    let default_port = match profile.engine.as_str() {
        "qdrant" => 6333,
        "elasticsearch" => 9200,
        "weaviate" => 8080,
        "milvus" => 19530,
        _ => 6333,
    };
    let port = if profile.port == 0 { default_port } else { profile.port };
    let scheme = if matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly") || port == 443 {
        "https"
    } else {
        "http"
    };
    format!("{scheme}://{host}:{port}")
}

fn apply_vectordb_auth(
    req: reqwest::RequestBuilder,
    profile: &ConnectionProfile,
    secret: &str,
) -> reqwest::RequestBuilder {
    if secret.is_empty() {
        return req;
    }
    match profile.engine.as_str() {
        "qdrant" => req.header("api-key", secret),
        "elasticsearch" => {
            if !profile.user.trim().is_empty() {
                req.basic_auth(profile.user.trim(), Some(secret))
            } else {
                req.header("Authorization", format!("ApiKey {secret}"))
            }
        }
        _ => req.bearer_auth(secret),
    }
}

pub async fn vectordb_list_collections(
    profile: &ConnectionProfile,
) -> Result<Vec<VectorCollectionSummary>, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 20)?;
    let base = vectordb_base_url(profile);

    match engine.as_str() {
        "qdrant" => {
            let resp = apply_vectordb_auth(client.get(format!("{base}/collections")), profile, &secret)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let mut out = Vec::new();
            if let Some(arr) = val
                .get("result")
                .and_then(|r| r.get("collections"))
                .and_then(|c| c.as_array())
            {
                for item in arr {
                    if let Some(name) = item.get("name").and_then(|n| n.as_str()) {
                        let detail: Option<serde_json::Value> = apply_vectordb_auth(
                            client.get(format!("{base}/collections/{name}")),
                            profile,
                            &secret,
                        )
                        .send()
                        .await
                        .ok()
                        .and_then(|r| futures_or_none(r));
                        let _ = detail;
                        out.push(VectorCollectionSummary {
                            name: name.to_string(),
                            dimension: None,
                            distance: "Cosine".into(),
                            count: None,
                            status: "green".into(),
                        });
                    }
                }
            }
            Ok(out)
        }
        "elasticsearch" => {
            let resp = apply_vectordb_auth(
                client.get(format!("{base}/_cat/indices?format=json")),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            let arr: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let mut out = Vec::new();
            if let Some(list) = arr.as_array() {
                for item in list {
                    let Some(name) = item.get("index").and_then(|n| n.as_str()) else {
                        continue;
                    };
                    if name.starts_with('.') {
                        continue;
                    }
                    let count = item
                        .get("docs.count")
                        .and_then(|c| c.as_str())
                        .and_then(|s| s.parse::<u64>().ok());
                    let status = item
                        .get("health")
                        .and_then(|h| h.as_str())
                        .unwrap_or("green")
                        .to_string();
                    out.push(VectorCollectionSummary {
                        name: name.to_string(),
                        dimension: None,
                        distance: "BM25 / DenseVector".into(),
                        count,
                        status,
                    });
                }
            }
            Ok(out)
        }
        "weaviate" => {
            let resp = apply_vectordb_auth(client.get(format!("{base}/v1/schema")), profile, &secret)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let mut out = Vec::new();
            if let Some(classes) = val.get("classes").and_then(|c| c.as_array()) {
                for cls in classes {
                    if let Some(name) = cls.get("class").and_then(|n| n.as_str()) {
                        out.push(VectorCollectionSummary {
                            name: name.to_string(),
                            dimension: None,
                            distance: cls
                                .get("vectorIndexConfig")
                                .and_then(|v| v.get("distance"))
                                .and_then(|d| d.as_str())
                                .unwrap_or("cosine")
                                .to_string(),
                            count: None,
                            status: "ready".into(),
                        });
                    }
                }
            }
            Ok(out)
        }
        "milvus" => {
            let resp = apply_vectordb_auth(
                client
                    .post(format!("{base}/v2/vectordb/collections/list"))
                    .json(&serde_json::json!({})),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let mut out = Vec::new();
            if let Some(arr) = val.get("data").and_then(|d| d.as_array()) {
                for item in arr {
                    if let Some(name) = item.as_str() {
                        out.push(VectorCollectionSummary {
                            name: name.to_string(),
                            dimension: None,
                            distance: "COSINE".into(),
                            count: None,
                            status: "loaded".into(),
                        });
                    }
                }
            }
            Ok(out)
        }
        _ => Err(format!("Unsupported VectorDB engine: {engine}")),
    }
}

fn futures_or_none(_r: reqwest::Response) -> Option<serde_json::Value> {
    None
}

pub async fn vectordb_create_collection(
    profile: &ConnectionProfile,
    name: String,
    dimension: u32,
    distance: String,
) -> Result<(), String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 20)?;
    let base = vectordb_base_url(profile);

    let req = match engine.as_str() {
        "qdrant" => client
            .put(format!("{base}/collections/{name}"))
            .json(&serde_json::json!({
                "vectors": {
                    "size": dimension,
                    "distance": if distance.is_empty() { "Cosine" } else { &distance }
                }
            })),
        "elasticsearch" => client.put(format!("{base}/{name}")).json(&serde_json::json!({
            "mappings": {
                "properties": {
                    "embedding": {
                        "type": "dense_vector",
                        "dims": dimension,
                        "index": true,
                        "similarity": "cosine"
                    }
                }
            }
        })),
        "weaviate" => client.post(format!("{base}/v1/schema")).json(&serde_json::json!({
            "class": name,
            "vectorizer": "none"
        })),
        "milvus" => client
            .post(format!("{base}/v2/vectordb/collections/create"))
            .json(&serde_json::json!({
                "collectionName": name,
                "dimension": dimension,
                "metricType": if distance.is_empty() { "COSINE" } else { &distance }
            })),
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    };

    let resp = apply_vectordb_auth(req, profile, &secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(format!("Create collection failed: {body}"));
    }
    Ok(())
}

pub async fn vectordb_delete_collection(
    profile: &ConnectionProfile,
    name: String,
) -> Result<(), String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 20)?;
    let base = vectordb_base_url(profile);

    let req = match engine.as_str() {
        "qdrant" => client.delete(format!("{base}/collections/{name}")),
        "elasticsearch" => client.delete(format!("{base}/{name}")),
        "weaviate" => client.delete(format!("{base}/v1/schema/{name}")),
        "milvus" => client
            .post(format!("{base}/v2/vectordb/collections/drop"))
            .json(&serde_json::json!({ "collectionName": name })),
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    };

    let resp = apply_vectordb_auth(req, profile, &secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(format!("Delete collection failed: {body}"));
    }
    Ok(())
}

pub async fn vectordb_query_points(
    profile: &ConnectionProfile,
    collection: String,
    vector: Vec<f32>,
    filter_json: String,
    top_k: u32,
) -> Result<Vec<VectorPointItem>, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 25)?;
    let base = vectordb_base_url(profile);
    let limit = top_k.clamp(1, 200);
    let filter_val: Option<serde_json::Value> = if filter_json.trim().is_empty() {
        None
    } else {
        Some(serde_json::from_str(&filter_json).map_err(|e| format!("Invalid filter JSON: {e}"))?)
    };

    match engine.as_str() {
        "qdrant" => {
            let req = if vector.is_empty() {
                let mut body = serde_json::json!({
                    "limit": limit,
                    "with_payload": true,
                    "with_vector": true
                });
                if let Some(f) = filter_val {
                    body["filter"] = f;
                }
                client
                    .post(format!("{base}/collections/{collection}/points/scroll"))
                    .json(&body)
            } else {
                let mut body = serde_json::json!({
                    "vector": vector,
                    "limit": limit,
                    "with_payload": true,
                    "with_vector": false
                });
                if let Some(f) = filter_val {
                    body["filter"] = f;
                }
                client
                    .post(format!("{base}/collections/{collection}/points/search"))
                    .json(&body)
            };
            let resp = apply_vectordb_auth(req, profile, &secret)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let points_arr = val
                .get("result")
                .and_then(|r| r.get("points").or(Some(r)))
                .and_then(|p| p.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(points_arr
                .into_iter()
                .map(|pt| VectorPointItem {
                    id: pt
                        .get("id")
                        .map(|v| v.to_string().trim_matches('"').to_string())
                        .unwrap_or_default(),
                    score: pt.get("score").and_then(|s| s.as_f64()),
                    payload_json: serde_json::to_string_pretty(
                        pt.get("payload").unwrap_or(&serde_json::Value::Null),
                    )
                    .unwrap_or_default(),
                    vector_preview: pt
                        .get("vector")
                        .map(|v| truncate_str(&v.to_string(), 96))
                        .unwrap_or_default(),
                })
                .collect())
        }
        "elasticsearch" => {
            let body = if !vector.is_empty() {
                let mut knn = serde_json::json!({
                    "field": "embedding",
                    "query_vector": vector,
                    "k": limit,
                    "num_candidates": (limit * 4).max(50)
                });
                if let Some(f) = filter_val {
                    knn["filter"] = f;
                }
                serde_json::json!({ "size": limit, "knn": knn })
            } else if let Some(f) = filter_val {
                serde_json::json!({ "size": limit, "query": f })
            } else {
                serde_json::json!({ "size": limit, "query": { "match_all": {} } })
            };
            let resp = apply_vectordb_auth(
                client.post(format!("{base}/{collection}/_search")).json(&body),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let hits = val
                .get("hits")
                .and_then(|h| h.get("hits"))
                .and_then(|a| a.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(hits
                .into_iter()
                .map(|h| VectorPointItem {
                    id: h
                        .get("_id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    score: h.get("_score").and_then(|s| s.as_f64()),
                    payload_json: serde_json::to_string_pretty(
                        h.get("_source").unwrap_or(&serde_json::Value::Null),
                    )
                    .unwrap_or_default(),
                    vector_preview: String::new(),
                })
                .collect())
        }
        "weaviate" => {
            if !vector.is_empty() {
                let vec_json = serde_json::to_string(&vector).unwrap_or_else(|_| "[]".into());
                let gql = format!(
                    "{{ Get {{ {collection}(nearVector: {{ vector: {vec_json} }}, limit: {limit}) {{ _additional {{ id distance certainty }} }} }} }}"
                );
                let resp = apply_vectordb_auth(
                    client
                        .post(format!("{base}/v1/graphql"))
                        .json(&serde_json::json!({ "query": gql })),
                    profile,
                    &secret,
                )
                .send()
                .await
                .map_err(|e| e.to_string())?;
                let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
                let rows = val
                    .get("data")
                    .and_then(|d| d.get("Get"))
                    .and_then(|g| g.get(&collection))
                    .and_then(|a| a.as_array())
                    .cloned()
                    .unwrap_or_default();
                return Ok(rows
                    .into_iter()
                    .map(|row| {
                        let add = row.get("_additional");
                        VectorPointItem {
                            id: add
                                .and_then(|x| x.get("id"))
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            score: add
                                .and_then(|x| x.get("certainty").or_else(|| x.get("distance")))
                                .and_then(|v| v.as_f64()),
                            payload_json: serde_json::to_string_pretty(&row).unwrap_or_default(),
                            vector_preview: String::new(),
                        }
                    })
                    .collect());
            }
            let resp = apply_vectordb_auth(
                client.get(format!("{base}/v1/objects?class={collection}&limit={limit}")),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let objs = val
                .get("objects")
                .and_then(|o| o.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(objs
                .into_iter()
                .map(|o| VectorPointItem {
                    id: o
                        .get("id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string(),
                    score: None,
                    payload_json: serde_json::to_string_pretty(
                        o.get("properties").unwrap_or(&serde_json::Value::Null),
                    )
                    .unwrap_or_default(),
                    vector_preview: String::new(),
                })
                .collect())
        }
        "milvus" => {
            let filter_expr = filter_json.trim();
            let req = if vector.is_empty() {
                let mut body = serde_json::json!({
                    "collectionName": collection,
                    "limit": limit,
                    "outputFields": ["*"]
                });
                if !filter_expr.is_empty() && !filter_expr.starts_with('{') {
                    body["filter"] = serde_json::Value::String(filter_expr.to_string());
                }
                client
                    .post(format!("{base}/v2/vectordb/entities/query"))
                    .json(&body)
            } else {
                let mut body = serde_json::json!({
                    "collectionName": collection,
                    "data": [vector],
                    "limit": limit,
                    "outputFields": ["*"]
                });
                if !filter_expr.is_empty() && !filter_expr.starts_with('{') {
                    body["filter"] = serde_json::Value::String(filter_expr.to_string());
                }
                client
                    .post(format!("{base}/v2/vectordb/entities/search"))
                    .json(&body)
            };
            let resp = apply_vectordb_auth(req, profile, &secret)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let arr = val
                .get("data")
                .and_then(|d| d.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(arr
                .into_iter()
                .enumerate()
                .map(|(i, item)| VectorPointItem {
                    id: item
                        .get("id")
                        .map(|v| v.to_string().trim_matches('"').to_string())
                        .unwrap_or_else(|| i.to_string()),
                    score: item.get("distance").and_then(|d| d.as_f64()),
                    payload_json: serde_json::to_string_pretty(&item).unwrap_or_default(),
                    vector_preview: String::new(),
                })
                .collect())
        }
        _ => Err(format!("Unsupported VectorDB engine: {engine}")),
    }
}

fn truncate_str(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut t: String = s.chars().take(max_chars).collect();
        t.push('…');
        t
    }
}

pub async fn vectordb_describe_collection(
    profile: &ConnectionProfile,
    collection: String,
) -> Result<serde_json::Value, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 20)?;
    let base = vectordb_base_url(profile);

    let req = match engine.as_str() {
        "qdrant" => client.get(format!("{base}/collections/{collection}")),
        "elasticsearch" => client.get(format!("{base}/{collection}")),
        "weaviate" => client.get(format!("{base}/v1/schema/{collection}")),
        "milvus" => client
            .post(format!("{base}/v2/vectordb/collections/describe"))
            .json(&serde_json::json!({ "collectionName": collection })),
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    };
    let resp = apply_vectordb_auth(req, profile, &secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    resp.json().await.map_err(|e| e.to_string())
}

pub async fn vectordb_insert_entities(
    profile: &ConnectionProfile,
    collection: String,
    payload_json: String,
) -> Result<u32, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 25)?;
    let base = vectordb_base_url(profile);
    let parsed: serde_json::Value =
        serde_json::from_str(&payload_json).map_err(|e| format!("Invalid insert JSON: {e}"))?;

    let (req, count) = match engine.as_str() {
        "qdrant" => {
            let pts = if let Some(arr) = parsed.get("points").and_then(|p| p.as_array()) {
                (parsed.clone(), arr.len() as u32)
            } else if let Some(arr) = parsed.as_array() {
                (serde_json::json!({ "points": arr }), arr.len() as u32)
            } else {
                (serde_json::json!({ "points": [parsed] }), 1)
            };
            (
                client
                    .put(format!("{base}/collections/{collection}/points?wait=true"))
                    .json(&pts.0),
                pts.1,
            )
        }
        "elasticsearch" => {
            let items = parsed
                .as_array()
                .cloned()
                .unwrap_or_else(|| vec![parsed.clone()]);
            let mut ndjson = String::new();
            for item in &items {
                ndjson.push_str(&format!("{{\"index\":{{\"_index\":\"{collection}\"}}}}\n"));
                ndjson.push_str(&serde_json::to_string(item).unwrap_or_else(|_| "{}".into()));
                ndjson.push('\n');
            }
            (
                client
                    .post(format!("{base}/_bulk?refresh=true"))
                    .header("Content-Type", "application/x-ndjson")
                    .body(ndjson),
                items.len() as u32,
            )
        }
        "weaviate" => {
            let mut obj = parsed;
            if obj.get("class").is_none() {
                obj["class"] = serde_json::Value::String(collection);
            }
            (client.post(format!("{base}/v1/objects")).json(&obj), 1)
        }
        "milvus" => {
            let data = if parsed.get("data").is_some() {
                parsed["data"].clone()
            } else if parsed.is_array() {
                parsed
            } else {
                serde_json::json!([parsed])
            };
            let cnt = data.as_array().map(|a| a.len() as u32).unwrap_or(1);
            (
                client
                    .post(format!("{base}/v2/vectordb/entities/insert"))
                    .json(&serde_json::json!({
                        "collectionName": collection,
                        "data": data
                    })),
                cnt,
            )
        }
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    };

    let resp = apply_vectordb_auth(req, profile, &secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(format!("Insert entities failed: {body}"));
    }
    Ok(count)
}

pub async fn vectordb_delete_entities(
    profile: &ConnectionProfile,
    collection: String,
    ids: Vec<String>,
) -> Result<u32, String> {
    if ids.is_empty() {
        return Ok(0);
    }
    let engine = profile.engine.trim().to_ascii_lowercase();
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 20)?;
    let base = vectordb_base_url(profile);

    match engine.as_str() {
        "qdrant" => {
            let pts: Vec<serde_json::Value> = ids
                .iter()
                .map(|s| {
                    s.parse::<u64>()
                        .map(serde_json::Value::from)
                        .unwrap_or_else(|_| serde_json::Value::String(s.clone()))
                })
                .collect();
            let resp = apply_vectordb_auth(
                client
                    .post(format!(
                        "{base}/collections/{collection}/points/delete?wait=true"
                    ))
                    .json(&serde_json::json!({ "points": pts })),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("Delete points failed: HTTP {}", resp.status()));
            }
        }
        "elasticsearch" => {
            for id in &ids {
                let _ = apply_vectordb_auth(
                    client.delete(format!("{base}/{collection}/_doc/{id}?refresh=true")),
                    profile,
                    &secret,
                )
                .send()
                .await;
            }
        }
        "weaviate" => {
            for id in &ids {
                let _ = apply_vectordb_auth(
                    client.delete(format!("{base}/v1/objects/{collection}/{id}")),
                    profile,
                    &secret,
                )
                .send()
                .await;
            }
        }
        "milvus" => {
            let quoted = ids
                .iter()
                .map(|s| {
                    if s.chars().all(|c| c.is_ascii_digit()) {
                        s.clone()
                    } else {
                        format!("\"{}\"", s.replace('"', "\\\""))
                    }
                })
                .collect::<Vec<_>>()
                .join(", ");
            let resp = apply_vectordb_auth(
                client
                    .post(format!("{base}/v2/vectordb/entities/delete"))
                    .json(&serde_json::json!({
                        "collectionName": collection,
                        "filter": format!("id in [{quoted}]")
                    })),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("Milvus delete failed: HTTP {}", resp.status()));
            }
        }
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    }
    Ok(ids.len() as u32)
}

pub async fn vectordb_collection_memory(
    profile: &ConnectionProfile,
    collection: String,
    action: String,
) -> Result<(), String> {
    if !profile.engine.eq_ignore_ascii_case("milvus") {
        return Ok(());
    }
    let secret = SecretVault::get(&format!("profile:{}:password", profile.id))
        .ok()
        .flatten()
        .unwrap_or_default();
    let client = build_http_client(&profile.ca_pem, 25)?;
    let base = vectordb_base_url(profile);
    let ep = if action == "release" {
        "release"
    } else {
        "load"
    };
    let resp = apply_vectordb_auth(
        client
            .post(format!("{base}/v2/vectordb/collections/{ep}"))
            .json(&serde_json::json!({ "collectionName": collection })),
        profile,
        &secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Milvus {ep} failed: {txt}"));
    }
    Ok(())
}

// ============================================================================
// 2. API WORKBENCH (HTTP / REST Runner + Streaming SSE + Cancel + Assertions)
// ============================================================================

static API_INFLIGHT: OnceLock<Mutex<HashMap<String, tokio::task::AbortHandle>>> = OnceLock::new();
static SSE_STREAMS: OnceLock<Mutex<HashMap<String, tokio::task::AbortHandle>>> = OnceLock::new();

fn api_inflight_map() -> &'static Mutex<HashMap<String, tokio::task::AbortHandle>> {
    API_INFLIGHT.get_or_init(|| Mutex::new(HashMap::new()))
}

fn sse_streams_map() -> &'static Mutex<HashMap<String, tokio::task::AbortHandle>> {
    SSE_STREAMS.get_or_init(|| Mutex::new(HashMap::new()))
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
    pub assertions: Vec<(String, bool)>,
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

pub async fn execute_api_request(req: ApiExecutionRequest) -> Result<ApiExecutionResponse, String> {
    let req_id = req.request_id.clone().unwrap_or_default();
    let task = tokio::spawn(async move { execute_api_request_inner(req).await });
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

async fn execute_api_request_inner(req: ApiExecutionRequest) -> Result<ApiExecutionResponse, String> {
    let timeout_ms = req.timeout_ms.unwrap_or(30_000).clamp(500, 120_000);
    let mut builder = reqwest::Client::builder().timeout(Duration::from_millis(timeout_ms));
    if req.follows_redirects != Some(true) {
        builder = builder.redirect(reqwest::redirect::Policy::none());
    }
    if !req.ca_pem.trim().is_empty() {
        let cert = reqwest::Certificate::from_pem(req.ca_pem.as_bytes())
            .map_err(|e| format!("Invalid custom CA certificate: {e}"))?;
        builder = builder.add_root_certificate(cert);
    }
    let client = builder.build().map_err(|e| e.to_string())?;
    let method = reqwest::Method::from_bytes(req.method.trim().to_ascii_uppercase().as_bytes())
        .map_err(|_| format!("Invalid HTTP method: {}", req.method))?;

    let mut http_req = client.request(method, req.url.trim());
    for (k, v) in &req.headers {
        if !k.trim().is_empty() {
            http_req = http_req.header(k.trim(), v);
        }
    }
    if !req.body.is_empty() {
        http_req = http_req.body(req.body.clone());
    }

    let started = Instant::now();
    let resp = http_req
        .send()
        .await
        .map_err(|e| format!("HTTP request failed: {e}"))?;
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

    const MAX_DOWNLOAD: usize = 16 * 1024 * 1024;
    const PREVIEW_CAP: usize = 256 * 1024;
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
    let elapsed_ms = started.elapsed().as_millis() as u64;
    let size_bytes = buf.len();
    let preview_slice = &buf[..buf.len().min(PREVIEW_CAP)];
    let is_binary = std::str::from_utf8(preview_slice).is_err() || preview_slice.contains(&0);
    // Preserve exact untouched raw wire UTF-8 body so Raw vs Pretty vs Tree views are 100% accurate!
    let raw_body = if is_binary {
        String::new()
    } else {
        String::from_utf8_lossy(preview_slice).into_owned()
    };
    let raw_base64 = if !reached_limit && buf.len() <= 4 * 1024 * 1024 {
        Some(base64::engine::general_purpose::STANDARD.encode(&buf))
    } else {
        None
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
        truncated_preview: size_bytes > PREVIEW_CAP,
        reached_download_limit: reached_limit,
        raw_base64,
        assertions,
    })
}

pub fn start_api_sse_stream(
    app: AppHandle,
    stream_id: String,
    url: String,
    headers: Vec<(String, String)>,
) -> Result<(), String> {
    stop_api_sse_stream(&stream_id);
    let sid = stream_id.clone();
    let task = tokio::spawn(async move {
        let now_ms = || {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as u64)
                .unwrap_or(0)
        };
        let client = match reqwest::Client::builder().build() {
            Ok(c) => c,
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
        let mut req = client
            .get(url.trim())
            .header("Accept", "text/event-stream")
            .header("Cache-Control", "no-cache");
        for (k, v) in headers {
            if !k.trim().is_empty() {
                req = req.header(k.trim(), v);
            }
        }
        let resp = match req.send().await {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                let _ = app.emit(
                    "api_stream://event",
                    ApiStreamEventPayload {
                        stream_id: sid,
                        kind: "error".into(),
                        event_name: None,
                        event_id: None,
                        data: format!("HTTP {}", r.status()),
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

        while let Ok(Some(chunk)) = resp.chunk().await {
            pending.push_str(&String::from_utf8_lossy(&chunk));
            while let Some(nl) = pending.find('\n') {
                let line = pending[..nl].trim_end_matches('\r').to_string();
                pending.drain(..=nl);
                if line.is_empty() {
                    if !cur_data.is_empty() {
                        let joined = truncate_str(&cur_data.join("\n"), 4096);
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
                    cur_event = Some(rest.trim().to_string());
                } else if let Some(rest) = line.strip_prefix("id:") {
                    cur_id = Some(rest.trim().to_string());
                } else if let Some(rest) = line.strip_prefix("data:") {
                    cur_data.push(rest.strip_prefix(' ').unwrap_or(rest).to_string());
                }
            }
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

pub async fn ai_fetch_models_list(
    provider: &str,
    endpoint: &str,
    api_key: &str,
) -> Result<Vec<String>, String> {
    if api_key.trim().is_empty() {
        return Err("API Key is required".into());
    }
    let base = endpoint.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err("Endpoint URL is required".into());
    }
    let client = build_http_client("", 15)?;
    let url = format!("{base}/models");
    let mut req = client.get(&url);
    if provider.eq_ignore_ascii_case("anthropic") {
        req = req
            .header("x-api-key", api_key.trim())
            .header("anthropic-version", "2023-06-01");
    } else if provider.eq_ignore_ascii_case("gemini") {
        req = req.header("x-goog-api-key", api_key.trim());
    } else {
        req = req.bearer_auth(api_key.trim());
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
    let client = build_http_client("", 15)?;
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
    if api_key.trim().is_empty() {
        return Err("Please configure your AI API Key in Preferences first".into());
    }
    let base = if endpoint.trim().is_empty() {
        "https://api.openai.com/v1"
    } else {
        endpoint.trim().trim_end_matches('/')
    };
    let client = build_http_client("", 50)?;
    if provider.eq_ignore_ascii_case("anthropic") {
        let url = if base.ends_with("/messages") {
            base.to_string()
        } else {
            format!("{base}/messages")
        };
        let resp = client
            .post(&url)
            .header("x-api-key", api_key.trim())
            .header("anthropic-version", "2023-06-01")
            .json(&serde_json::json!({
                "model": model.trim(),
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
        base.to_string()
    } else {
        format!("{base}/chat/completions")
    };
    let resp = client
        .post(&url)
        .bearer_auth(api_key.trim())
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

// ============================================================================
// 3. AI SQL & SHELL ASSISTANT
// ============================================================================

pub async fn ai_draft_assistant(
    endpoint: &str,
    model: &str,
    api_key: &str,
    engine: &str,
    schema_context: &str,
    user_prompt: &str,
) -> Result<String, String> {
    if api_key.trim().is_empty() {
        return Err("Please configure your AI API Key in Preferences first".into());
    }
    let base = if endpoint.trim().is_empty() {
        "https://api.openai.com/v1"
    } else {
        endpoint.trim().trim_end_matches('/')
    };
    let url = if base.ends_with("/chat/completions") {
        base.to_string()
    } else {
        format!("{base}/chat/completions")
    };
    let system_msg = if engine == "shell" {
        "You are FastShell's command assistant. Output ONLY the exact shell command requested without markdown code fences or prose.".to_string()
    } else {
        format!(
            "You are FastShell's SQL assistant for {engine}. Given the database schema below, output ONLY valid {engine} SQL without markdown fences.\nSchema:\n{schema_context}"
        )
    };

    let client = build_http_client("", 40)?;
    let resp = client
        .post(&url)
        .bearer_auth(api_key.trim())
        .json(&serde_json::json!({
            "model": if model.trim().is_empty() { "gpt-4o-mini" } else { model.trim() },
            "temperature": 0.1,
            "messages": [
                { "role": "system", "content": system_msg },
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
    let content = val
        .get("choices")
        .and_then(|c| c.get(0))
        .and_then(|c| c.get("message"))
        .and_then(|m| m.get("content"))
        .and_then(|t| t.as_str())
        .unwrap_or("")
        .trim();

    // Strip accidental ```sql fences if model emitted them
    let cleaned = content
        .strip_prefix("```sql")
        .or_else(|| content.strip_prefix("```sh"))
        .or_else(|| content.strip_prefix("```"))
        .unwrap_or(content)
        .trim()
        .strip_suffix("```")
        .unwrap_or(content)
        .trim();
    Ok(cleaned.to_string())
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

    let mut i = 0;
    while i < tokens.len() {
        let t = tokens[i].as_str();
        match t {
            "curl" => {}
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
        follows_redirects: Some(false),
    })
}
