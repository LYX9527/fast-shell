//! VectorDB Chroma & Pinecone Drivers, Text-to-Vector AI Embeddings (`ai_embed_text`),
//! Native Rust RFC 6455 WebSocket Workbench Client (`ws://` / `wss://` with custom Headers,
//! custom CA, `insecure_skip_verify`, and `ssh_tunnel_profile_id`), and Cross-Protocol E2E Assertions.


mod vdb_cloud_ai;
mod ws_stream;

pub use vdb_cloud_ai::ai_embed_text_complete;
pub(crate) use vdb_cloud_ai::{
    pinecone_create_collection, pinecone_delete_collection, pinecone_delete_entities,
    pinecone_describe_collection, pinecone_insert_entities, pinecone_list_collections,
    pinecone_query_points,
};
pub use ws_stream::{
    run_e2e_assert_sql, send_api_ws_message, start_api_ws_stream, stop_api_ws_stream,
};

use crate::vault::ConnectionProfile;
use crate::vectordb_api_host::{
    apply_vectordb_auth, extract_f32_vector, truncate_str, VdbHttpContext, VectorCollectionSummary,
    VectorPointItem,
};

// ============================================================================
// 1. CHROMA VECTORDB (HTTP v2 + Automatic HTTP v1 Fallback)
// ============================================================================

fn chroma_tenant_and_db(profile: &ConnectionProfile) -> (String, String) {
    let tenant = profile
        .options
        .get("chromaTenant")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or("default_tenant")
        .to_string();
    let db = if !profile.database.trim().is_empty() {
        profile.database.trim().to_string()
    } else {
        profile
            .options
            .get("chromaDatabase")
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or("default_database")
            .to_string()
    };
    (tenant, db)
}

struct ChromaApiSurface {
    prefix: String,
    is_v2: bool,
    tenant: String,
    database: String,
}

async fn detect_chroma_api_surface(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
) -> Result<(ChromaApiSurface, Vec<serde_json::Value>), String> {
    let (tenant, database) = chroma_tenant_and_db(profile);
    let v2_prefix = format!(
        "{}/api/v2/tenants/{tenant}/databases/{database}/collections",
        ctx.base
    );
    let v2_resp = apply_vectordb_auth(ctx.client.get(&v2_prefix), profile, secret)
        .send()
        .await
        .map_err(|e| format!("Chroma connection failed: {e}"))?;

    if v2_resp.status().is_success() {
        let arr: Vec<serde_json::Value> = v2_resp.json().await.unwrap_or_default();
        return Ok((
            ChromaApiSurface {
                prefix: v2_prefix,
                is_v2: true,
                tenant,
                database,
            },
            arr,
        ));
    }

    if !matches!(v2_resp.status().as_u16(), 400 | 404 | 405 | 410 | 422) {
        let code = v2_resp.status();
        let txt = v2_resp.text().await.unwrap_or_default();
        return Err(format!("Chroma HTTP {code}: {}", truncate_str(&txt, 220)));
    }

    // Fallback to Chroma HTTP v1 API
    let v1_prefix = format!("{}/api/v1/collections", ctx.base);
    let v1_url = format!("{v1_prefix}?tenant={tenant}&database={database}");
    let v1_resp = apply_vectordb_auth(ctx.client.get(&v1_url), profile, secret)
        .send()
        .await
        .map_err(|e| format!("Chroma v1 connection failed: {e}"))?;
    if !v1_resp.status().is_success() {
        let code = v1_resp.status();
        let txt = v1_resp.text().await.unwrap_or_default();
        return Err(format!("Chroma HTTP {code}: {}", truncate_str(&txt, 220)));
    }
    let arr: Vec<serde_json::Value> = v1_resp.json().await.unwrap_or_default();
    Ok((
        ChromaApiSurface {
            prefix: v1_prefix,
            is_v2: false,
            tenant,
            database,
        },
        arr,
    ))
}

async fn resolve_chroma_collection_id(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    name_or_id: &str,
) -> Result<(ChromaApiSurface, String, serde_json::Value), String> {
    let (surface, list) = detect_chroma_api_surface(ctx, profile, secret).await?;
    for item in list {
        let cname = item.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let cid = item.get("id").and_then(|v| v.as_str()).unwrap_or("");
        if cname == name_or_id || cid == name_or_id {
            let resolved_id = if cid.is_empty() {
                cname.to_string()
            } else {
                cid.to_string()
            };
            return Ok((surface, resolved_id, item));
        }
    }
    Err(format!("Chroma collection '{name_or_id}' not found"))
}

pub(crate) async fn chroma_list_collections(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
) -> Result<Vec<VectorCollectionSummary>, String> {
    let (surface, list) = detect_chroma_api_surface(ctx, profile, secret).await?;
    let fetch_counts = list.len() <= 32;
    let mut out = Vec::with_capacity(list.len());
    for item in list {
        let name = item
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if name.is_empty() {
            continue;
        }
        let cid = item.get("id").and_then(|v| v.as_str()).unwrap_or(&name);
        let dim = item
            .get("dimension")
            .and_then(|v| v.as_u64())
            .map(|d| d as u32);
        let dist = item
            .get("metadata")
            .and_then(|m| m.get("hnsw:space"))
            .or_else(|| {
                item.get("configuration_json")
                    .and_then(|c| c.get("hnsw"))
                    .and_then(|h| h.get("space"))
            })
            .and_then(|v| v.as_str())
            .unwrap_or("l2")
            .to_string();
        let mut count = None;
        if fetch_counts {
            let cnt_url = format!("{}/{cid}/count", surface.prefix);
            if let Ok(r) = apply_vectordb_auth(ctx.client.get(&cnt_url), profile, secret)
                .send()
                .await
            {
                if r.status().is_success() {
                    if let Ok(txt) = r.text().await {
                        count = txt.trim().parse::<u64>().ok();
                    }
                }
            }
        }
        out.push(VectorCollectionSummary {
            name,
            dimension: dim,
            distance: dist,
            count,
            status: "ready".into(),
        });
    }
    Ok(out)
}

pub(crate) async fn chroma_create_collection(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    name: &str,
    distance: &str,
) -> Result<(), String> {
    let (surface, _) = detect_chroma_api_surface(ctx, profile, secret).await?;
    let space = match distance.trim().to_ascii_lowercase().as_str() {
        "cosine" => "cosine",
        "ip" | "dot" | "inner_product" => "ip",
        _ => "l2",
    };
    let url = if surface.is_v2 {
        surface.prefix.clone()
    } else {
        format!(
            "{}?tenant={}&database={}",
            surface.prefix, surface.tenant, surface.database
        )
    };
    let body = serde_json::json!({
        "name": name,
        "metadata": { "hnsw:space": space },
        "get_or_create": false,
    });
    let resp = apply_vectordb_auth(ctx.client.post(&url).json(&body), profile, secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Chroma create collection failed: {txt}"));
    }
    Ok(())
}

pub(crate) async fn chroma_delete_collection(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    name: &str,
) -> Result<(), String> {
    let (surface, _) = detect_chroma_api_surface(ctx, profile, secret).await?;
    let url = if surface.is_v2 {
        format!("{}/{name}", surface.prefix)
    } else {
        format!(
            "{}/{name}?tenant={}&database={}",
            surface.prefix, surface.tenant, surface.database
        )
    };
    let resp = apply_vectordb_auth(ctx.client.delete(&url), profile, secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Chroma delete collection failed: {txt}"));
    }
    Ok(())
}

pub(crate) async fn chroma_describe_collection(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
) -> Result<serde_json::Value, String> {
    let (surface, cid, mut meta) =
        resolve_chroma_collection_id(ctx, profile, secret, collection).await?;
    let cnt_url = format!("{}/{cid}/count", surface.prefix);
    if let Ok(r) = apply_vectordb_auth(ctx.client.get(&cnt_url), profile, secret)
        .send()
        .await
    {
        if let Ok(txt) = r.text().await {
            if let Ok(n) = txt.trim().parse::<u64>() {
                if let Some(obj) = meta.as_object_mut() {
                    obj.insert("count".into(), serde_json::Value::from(n));
                }
            }
        }
    }
    Ok(meta)
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn chroma_query_points(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    vector: &[f32],
    filter_json: &str,
    limit: u32,
    want_vectors: bool,
) -> Result<Vec<VectorPointItem>, String> {
    let (surface, cid, _) = resolve_chroma_collection_id(ctx, profile, secret, collection).await?;
    let filter_val: Option<serde_json::Value> = if filter_json.trim().is_empty() {
        None
    } else {
        Some(
            serde_json::from_str(filter_json)
                .map_err(|e| format!("Invalid Chroma where filter JSON: {e}"))?,
        )
    };

    if vector.is_empty() {
        let mut body = serde_json::json!({
            "limit": limit,
            "include": ["embeddings", "documents", "metadatas"],
        });
        if let Some(f) = filter_val {
            body["where"] = f.get("where").cloned().unwrap_or(f);
        }
        let resp = apply_vectordb_auth(
            ctx.client
                .post(format!("{}/{cid}/get", surface.prefix))
                .json(&body),
            profile,
            secret,
        )
        .send()
        .await
        .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            let txt = resp.text().await.unwrap_or_default();
            return Err(format!("Chroma get failed: {txt}"));
        }
        let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        let ids = val.get("ids").and_then(|v| v.as_array()).cloned().unwrap_or_default();
        let docs = val.get("documents").and_then(|v| v.as_array());
        let metas = val.get("metadatas").and_then(|v| v.as_array());
        let embs = val.get("embeddings").and_then(|v| v.as_array());

        let mut out = Vec::with_capacity(ids.len());
        for (idx, id_val) in ids.into_iter().enumerate() {
            let mut payload = serde_json::Map::new();
            if let Some(m) = metas.and_then(|a| a.get(idx)).filter(|v| !v.is_null()) {
                payload.insert("metadata".into(), m.clone());
            }
            if let Some(d) = docs.and_then(|a| a.get(idx)).filter(|v| !v.is_null()) {
                payload.insert("document".into(), d.clone());
            }
            let raw_emb = embs.and_then(|a| a.get(idx)).filter(|v| !v.is_null());
            let parsed_vec = if want_vectors {
                raw_emb.and_then(|v| extract_f32_vector(v, None))
            } else {
                None
            };
            let vec_prev = raw_emb
                .map(|v| truncate_str(&v.to_string(), 96))
                .unwrap_or_default();
            out.push(VectorPointItem {
                id: id_val.as_str().unwrap_or("").to_string(),
                score: None,
                payload_json: serde_json::to_string_pretty(&serde_json::Value::Object(payload))
                    .unwrap_or_default(),
                vector_preview: vec_prev,
                vector: parsed_vec,
            });
        }
        return Ok(out);
    }

    let mut body = serde_json::json!({
        "query_embeddings": [vector],
        "n_results": limit,
        "include": ["embeddings", "documents", "metadatas", "distances"],
    });
    if let Some(f) = filter_val {
        body["where"] = f.get("where").cloned().unwrap_or(f);
    }
    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/{cid}/query", surface.prefix))
            .json(&body),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Chroma query failed: {txt}"));
    }
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    let ids = val
        .get("ids")
        .and_then(|v| v.get(0))
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let dists = val.get("distances").and_then(|v| v.get(0)).and_then(|v| v.as_array());
    let docs = val.get("documents").and_then(|v| v.get(0)).and_then(|v| v.as_array());
    let metas = val.get("metadatas").and_then(|v| v.get(0)).and_then(|v| v.as_array());
    let embs = val.get("embeddings").and_then(|v| v.get(0)).and_then(|v| v.as_array());

    let mut out = Vec::with_capacity(ids.len());
    for (idx, id_val) in ids.into_iter().enumerate() {
        let mut payload = serde_json::Map::new();
        if let Some(m) = metas.and_then(|a| a.get(idx)).filter(|v| !v.is_null()) {
            payload.insert("metadata".into(), m.clone());
        }
        if let Some(d) = docs.and_then(|a| a.get(idx)).filter(|v| !v.is_null()) {
            payload.insert("document".into(), d.clone());
        }
        let raw_emb = embs.and_then(|a| a.get(idx)).filter(|v| !v.is_null());
        let parsed_vec = if want_vectors {
            raw_emb.and_then(|v| extract_f32_vector(v, None))
        } else {
            None
        };
        let vec_prev = raw_emb
            .map(|v| truncate_str(&v.to_string(), 96))
            .unwrap_or_default();
        let score = dists.and_then(|a| a.get(idx)).and_then(|v| v.as_f64());
        out.push(VectorPointItem {
            id: id_val.as_str().unwrap_or("").to_string(),
            score,
            payload_json: serde_json::to_string_pretty(&serde_json::Value::Object(payload))
                .unwrap_or_default(),
            vector_preview: vec_prev,
            vector: parsed_vec,
        });
    }
    Ok(out)
}

pub(crate) async fn chroma_insert_entities(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    parsed: &serde_json::Value,
) -> Result<u32, String> {
    let (surface, cid, _) = resolve_chroma_collection_id(ctx, profile, secret, collection).await?;
    let (upsert_body, count) = if let Some(ids_arr) = parsed.get("ids").and_then(|v| v.as_array()) {
        (parsed.clone(), ids_arr.len() as u32)
    } else {
        let items: Vec<serde_json::Value> = if let Some(arr) = parsed
            .get("points")
            .or_else(|| parsed.get("data"))
            .and_then(|v| v.as_array())
        {
            arr.clone()
        } else if let Some(arr) = parsed.as_array() {
            arr.clone()
        } else {
            vec![parsed.clone()]
        };

        let mut ids = Vec::with_capacity(items.len());
        let mut embeddings = Vec::with_capacity(items.len());
        let mut metadatas = Vec::with_capacity(items.len());
        let mut documents = Vec::with_capacity(items.len());
        let mut has_docs = false;
        let mut has_metas = false;

        for (i, item) in items.iter().enumerate() {
            let obj = item
                .as_object()
                .ok_or_else(|| "Chroma upsert entity must be a JSON object".to_string())?;
            let id = obj
                .get("id")
                .map(|v| v.to_string().trim_matches('"').to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| format!("doc-{i}"));
            let vec_val = obj
                .get("embedding")
                .or_else(|| obj.get("vector"))
                .or_else(|| obj.get("values"))
                .cloned()
                .ok_or_else(|| "Chroma upsert requires 'embedding' or 'vector' array".to_string())?;
            ids.push(id);
            embeddings.push(vec_val);

            if let Some(doc) = obj
                .get("document")
                .or_else(|| obj.get("text"))
                .and_then(|v| v.as_str())
            {
                has_docs = true;
                documents.push(serde_json::Value::String(doc.to_string()));
            } else {
                documents.push(serde_json::Value::Null);
            }

            if let Some(meta) = obj.get("metadata").or_else(|| obj.get("payload")) {
                if meta.is_object() {
                    has_metas = true;
                    metadatas.push(meta.clone());
                } else {
                    metadatas.push(serde_json::Value::Null);
                }
            } else {
                metadatas.push(serde_json::Value::Null);
            }
        }

        let cnt = ids.len() as u32;
        let mut body = serde_json::json!({
            "ids": ids,
            "embeddings": embeddings,
        });
        if has_metas {
            body["metadatas"] = serde_json::Value::Array(metadatas);
        }
        if has_docs {
            body["documents"] = serde_json::Value::Array(documents);
        }
        (body, cnt)
    };

    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/{cid}/upsert", surface.prefix))
            .json(&upsert_body),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Chroma upsert failed: {txt}"));
    }
    Ok(count)
}

pub(crate) async fn chroma_delete_entities(
    ctx: &VdbHttpContext,
    profile: &ConnectionProfile,
    secret: &str,
    collection: &str,
    ids: &[String],
) -> Result<u32, String> {
    let (surface, cid, _) = resolve_chroma_collection_id(ctx, profile, secret, collection).await?;
    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/{cid}/delete", surface.prefix))
            .json(&serde_json::json!({ "ids": ids })),
        profile,
        secret,
    )
    .send()
    .await
    .map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        let txt = resp.text().await.unwrap_or_default();
        return Err(format!("Chroma delete points failed: {txt}"));
    }
    Ok(ids.len() as u32)
}
