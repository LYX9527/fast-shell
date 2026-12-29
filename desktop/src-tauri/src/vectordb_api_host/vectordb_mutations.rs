//! VectorDB Entity Insertion & Deletion across Qdrant, Elasticsearch, Weaviate, Milvus, PGVector, Chroma, and Pinecone.

use super::es_weaviate_pg::{
    pgvector_delete_entities_on_lane, pgvector_insert_entities_on_lane, pgvector_with_lane,
};
use super::models::{
    apply_vectordb_auth, build_vdb_http_context, check_milvus_business_code, milvus_attach_db_name,
    resolve_vdb_secret,
};
use super::qdrant_milvus::discover_milvus_pk_and_vec_fields;
use crate::sql_wire::SqlPluginBrokerPool;
use crate::terminal_ssh::TerminalManager;
use crate::vault::ConnectionProfile;
use std::sync::Arc;

pub async fn vectordb_insert_entities(
    profile: &ConnectionProfile,
    collection: String,
    payload_json: String,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<u32, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let parsed: serde_json::Value =
        serde_json::from_str(&payload_json).map_err(|e| format!("Invalid insert JSON: {e}"))?;

    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            None,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                pgvector_insert_entities_on_lane(&proc, lane, &collection, &parsed).await
            },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 25).await?;
    if engine == "chroma" {
        return crate::api_ws_vdb_ext::chroma_insert_entities(
            &ctx,
            profile,
            &secret,
            &collection,
            &parsed,
        )
        .await;
    }
    if engine == "pinecone" {
        return crate::api_ws_vdb_ext::pinecone_insert_entities(
            &ctx,
            profile,
            &secret,
            &collection,
            &parsed,
            Some(term_mgr),
        )
        .await;
    }
    let client = &ctx.client;
    let base = &ctx.base;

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
            if let Some(arr) = parsed.as_array() {
                let objs: Vec<serde_json::Value> = arr
                    .iter()
                    .cloned()
                    .map(|mut obj| {
                        if obj.get("class").is_none() {
                            obj["class"] = serde_json::Value::String(collection.clone());
                        }
                        obj
                    })
                    .collect();
                let cnt = objs.len() as u32;
                (
                    client
                        .post(format!("{base}/v1/batch/objects"))
                        .json(&serde_json::json!({ "objects": objs })),
                    cnt,
                )
            } else {
                let mut obj = parsed;
                if obj.get("class").is_none() {
                    obj["class"] = serde_json::Value::String(collection);
                }
                (client.post(format!("{base}/v1/objects")).json(&obj), 1)
            }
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
            let mut body = serde_json::json!({
                "collectionName": collection,
                "data": data
            });
            milvus_attach_db_name(&mut body, profile);
            (
                client
                    .post(format!("{base}/v2/vectordb/entities/insert"))
                    .json(&body),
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
    if engine == "milvus" {
        if let Ok(val) = resp.json::<serde_json::Value>().await {
            check_milvus_business_code(&val, "Insert entities failed")?;
        }
    }
    Ok(count)
}

pub async fn vectordb_delete_entities(
    profile: &ConnectionProfile,
    collection: String,
    ids: Vec<String>,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<u32, String> {
    if ids.is_empty() {
        return Ok(0);
    }
    let engine = profile.engine.trim().to_ascii_lowercase();
    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            None,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                pgvector_delete_entities_on_lane(&proc, lane, &collection, &ids).await
            },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 20).await?;
    let client = &ctx.client;
    let base = &ctx.base;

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
                let resp = apply_vectordb_auth(
                    client.delete(format!("{base}/{collection}/_doc/{id}?refresh=true")),
                    profile,
                    &secret,
                )
                .send()
                .await
                .map_err(|e| e.to_string())?;
                if !resp.status().is_success() && resp.status().as_u16() != 404 {
                    return Err(format!("Elasticsearch delete failed: HTTP {}", resp.status()));
                }
            }
        }
        "weaviate" => {
            for id in &ids {
                let resp = apply_vectordb_auth(
                    client.delete(format!("{base}/v1/objects/{collection}/{id}")),
                    profile,
                    &secret,
                )
                .send()
                .await
                .map_err(|e| e.to_string())?;
                if !resp.status().is_success() && resp.status().as_u16() != 404 {
                    return Err(format!("Weaviate delete failed: HTTP {}", resp.status()));
                }
            }
        }
        "milvus" => {
            let (pk_field, pk_is_str, _) =
                discover_milvus_pk_and_vec_fields(client, base, &collection, profile, &secret)
                    .await;
            let quoted = ids
                .iter()
                .map(|s| {
                    if !pk_is_str
                        && !s.is_empty()
                        && (s.chars().all(|c| c.is_ascii_digit())
                            || (s.starts_with('-')
                                && s.len() > 1
                                && s[1..].chars().all(|c| c.is_ascii_digit())))
                    {
                        s.clone()
                    } else {
                        format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
                    }
                })
                .collect::<Vec<_>>()
                .join(", ");
            let mut body = serde_json::json!({
                "collectionName": collection,
                "filter": format!("{pk_field} in [{quoted}]")
            });
            milvus_attach_db_name(&mut body, profile);
            let resp = apply_vectordb_auth(
                client
                    .post(format!("{base}/v2/vectordb/entities/delete"))
                    .json(&body),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("Milvus delete failed: HTTP {}", resp.status()));
            }
            if let Ok(val) = resp.json::<serde_json::Value>().await {
                check_milvus_business_code(&val, "Milvus delete failed")?;
            }
        }
        "chroma" => {
            return crate::api_ws_vdb_ext::chroma_delete_entities(
                &ctx,
                profile,
                &secret,
                &collection,
                &ids,
            )
            .await;
        }
        "pinecone" => {
            return crate::api_ws_vdb_ext::pinecone_delete_entities(
                &ctx,
                profile,
                &secret,
                &collection,
                &ids,
                Some(term_mgr),
            )
            .await;
        }
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    }
    Ok(ids.len() as u32)
}
