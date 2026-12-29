//! VectorDB Workbench (Qdrant, Elasticsearch, Weaviate, Milvus REST v2, PGVector),
//! API Workbench (HTTP/REST runner with Multipart binary upload, SSH tunnel, binary cache,
//! timing, assertions & cURL import/export), and AI SQL / Command Assistant.


mod api_http_sse;
mod api_sse_stream;
mod es_weaviate_pg;
mod models;
mod qdrant_milvus;
mod vectordb_mutations;

pub use api_http_sse::{
    cancel_api_request, clear_api_cookie_jar, execute_api_request_with_k8s,
    save_cached_api_binary, start_api_sse_stream, stop_api_sse_stream,
};
#[allow(unused_imports)]
pub use api_http_sse::get_or_create_api_cookie_jar;
pub use models::{
    ai_chat_complete, ai_draft_assistant, ai_fetch_models_list, ai_probe_service_latency,
    ai_query_account_balance, parse_curl_command, ApiExecutionRequest, ApiExecutionResponse,
    ApiStreamEventPayload, VdbCreateExtraOptions, VectorCollectionSummary, VectorPointItem,
};
#[allow(unused_imports)]
pub use models::{ApiMultipartFilePart, ApiTimingBreakdown};
#[allow(unused_imports)]
pub(crate) use models::{
    apply_vectordb_auth, build_http_client, default_vdb_port, extract_f32_vector,
    is_local_or_private_ai_endpoint, normalize_ai_base_url, parse_bracketed_f32_vector,
    truncate_str, VdbHttpContext,
};
pub use qdrant_milvus::{
    vectordb_delete_entities, vectordb_insert_entities, vectordb_query_points,
};

use crate::db_host::quote_ident;
use crate::sql_wire::SqlPluginBrokerPool;
use crate::terminal_ssh::TerminalManager;
use crate::vault::ConnectionProfile;
use es_weaviate_pg::{
    parse_pg_qualified_table, pgvector_create_collection_on_lane,
    pgvector_describe_collection_on_lane, pgvector_list_collections_on_lane, pgvector_with_lane,
};
use models::{
     build_vdb_http_context, check_milvus_business_code, milvus_attach_db_name, resolve_vdb_secret,
};
use std::sync::Arc;

pub async fn vectordb_test_connection(
    profile: &ConnectionProfile,
    password_override: Option<&str>,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<String, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            password_override,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                let ext = proc
                    .execute_sql(
                        lane,
                        "SELECT extversion FROM pg_extension WHERE extname = 'vector'",
                    )
                    .await?;
                let cols = pgvector_list_collections_on_lane(&proc, lane).await?;
                let ver = ext
                    .rows
                    .first()
                    .and_then(|r| r.first())
                    .map(|c| c.value.clone());
                match ver {
                    Some(v) => Ok(format!("pgvector v{v} · {} Tables", cols.len())),
                    None => Ok(format!(
                        "PostgreSQL connected ({} vector tables; vector extension will be enabled on create)",
                        cols.len()
                    )),
                }
            },
        )
        .await;
    }
    let cols = vectordb_list_collections(profile, password_override, broker_pool, term_mgr).await?;
    Ok(format!("{} Collections", cols.len()))
}

pub async fn vectordb_list_collections(
    profile: &ConnectionProfile,
    password_override: Option<&str>,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<Vec<VectorCollectionSummary>, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            password_override,
            broker_pool,
            term_mgr,
            |proc, lane| async move { pgvector_list_collections_on_lane(&proc, lane).await },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, password_override);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 20).await?;
    let client = &ctx.client;
    let base = &ctx.base;

    match engine.as_str() {
        "qdrant" => {
            let resp = apply_vectordb_auth(client.get(format!("{base}/collections")), profile, &secret)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                let status = resp.status();
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Qdrant HTTP {status}: {}", truncate_str(&txt, 200)));
            }
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let mut out = Vec::new();
            if let Some(arr) = val
                .get("result")
                .and_then(|r| r.get("collections"))
                .and_then(|c| c.as_array())
            {
                for item in arr {
                    if let Some(name) = item.get("name").and_then(|n| n.as_str()) {
                        let mut dim = None;
                        let mut dist = "Cosine".to_string();
                        let mut cnt = None;
                        let mut st = "green".to_string();
                        if arr.len() <= 32 {
                            if let Ok(dresp) = apply_vectordb_auth(
                                client.get(format!("{base}/collections/{name}")),
                                profile,
                                &secret,
                            )
                            .send()
                            .await
                            {
                                if let Ok(dval) = dresp.json::<serde_json::Value>().await {
                                    if let Some(res) = dval.get("result") {
                                        cnt = res.get("points_count").and_then(|v| v.as_u64());
                                        if let Some(s) = res.get("status").and_then(|v| v.as_str()) {
                                            st = s.to_string();
                                        }
                                        if let Some(vecs) = res
                                            .get("config")
                                            .and_then(|c| c.get("params"))
                                            .and_then(|p| p.get("vectors"))
                                        {
                                            let target_v = if vecs.get("size").is_some() {
                                                Some(vecs)
                                            } else {
                                                vecs.as_object()
                                                    .and_then(|m| m.values().next())
                                            };
                                            if let Some(tv) = target_v {
                                                dim = tv
                                                    .get("size")
                                                    .and_then(|v| v.as_u64())
                                                    .map(|n| n as u32);
                                                if let Some(d) =
                                                    tv.get("distance").and_then(|v| v.as_str())
                                                {
                                                    dist = d.to_string();
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        out.push(VectorCollectionSummary {
                            name: name.to_string(),
                            dimension: dim,
                            distance: dist,
                            count: cnt,
                            status: st,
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
            if !resp.status().is_success() {
                let status = resp.status();
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Elasticsearch HTTP {status}: {}", truncate_str(&txt, 200)));
            }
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
            if !resp.status().is_success() {
                let status = resp.status();
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Weaviate HTTP {status}: {}", truncate_str(&txt, 200)));
            }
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
            let mut body = serde_json::json!({});
            milvus_attach_db_name(&mut body, profile);
            let resp = apply_vectordb_auth(
                client
                    .post(format!("{base}/v2/vectordb/collections/list"))
                    .json(&body),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                let status = resp.status();
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Milvus HTTP {status}: {}", truncate_str(&txt, 200)));
            }
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            check_milvus_business_code(&val, "Milvus list collections failed")?;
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
        "chroma" => crate::api_ws_vdb_ext::chroma_list_collections(&ctx, profile, &secret).await,
        "pinecone" => {
            crate::api_ws_vdb_ext::pinecone_list_collections(&ctx, profile, &secret, Some(term_mgr))
                .await
        }
        _ => Err(format!("Unsupported VectorDB engine: {engine}")),
    }
}

pub async fn vectordb_create_collection(
    profile: &ConnectionProfile,
    name: String,
    dimension: u32,
    distance: String,
    extra: Option<VdbCreateExtraOptions>,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<(), String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let ext = extra.unwrap_or_default();
    let primary_field = ext
        .primary_field
        .or_else(|| profile.options.get("primaryField").cloned())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "id".to_string());
    let id_type = ext
        .id_type
        .or_else(|| profile.options.get("idType").cloned())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Int64".to_string());
    let vector_field = ext
        .vector_field
        .or_else(|| profile.options.get("vectorField").cloned())
        .map(|s| s.trim().to_string());
    let auto_id = ext
        .auto_id
        .or_else(|| profile.options.get("autoId").map(|v| v == "true"))
        .unwrap_or(false);
    let dynamic_field = ext
        .dynamic_field
        .or_else(|| profile.options.get("dynamicField").map(|v| v != "false"))
        .unwrap_or(true);

    if engine == "pgvector" {
        let vf = vector_field
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "embedding".to_string());
        return pgvector_with_lane(
            profile,
            None,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                pgvector_create_collection_on_lane(
                    &proc,
                    lane,
                    &name,
                    dimension.max(1),
                    &distance,
                    &primary_field,
                    &id_type,
                    &vf,
                    auto_id,
                )
                .await
            },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 25).await?;
    if engine == "chroma" {
        return crate::api_ws_vdb_ext::chroma_create_collection(
            &ctx,
            profile,
            &secret,
            &name,
            &distance,
        )
        .await;
    }
    if engine == "pinecone" {
        return crate::api_ws_vdb_ext::pinecone_create_collection(
            &ctx,
            profile,
            &secret,
            &name,
            dimension,
            &distance,
        )
        .await;
    }
    let client = &ctx.client;
    let base = &ctx.base;

    let req = match engine.as_str() {
        "qdrant" => {
            let dist = if distance.trim().is_empty() {
                "Cosine"
            } else {
                distance.trim()
            };
            let vectors_cfg = if let Some(named) = vector_field.filter(|s| !s.is_empty()) {
                serde_json::json!({
                    named: {
                        "size": dimension,
                        "distance": dist
                    }
                })
            } else {
                serde_json::json!({
                    "size": dimension,
                    "distance": dist
                })
            };
            client
                .put(format!("{base}/collections/{name}"))
                .json(&serde_json::json!({ "vectors": vectors_cfg }))
        }
        "elasticsearch" => {
            let vf = vector_field
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "embedding".to_string());
            let sim = match distance.trim().to_ascii_lowercase().as_str() {
                "l2" | "l2_norm" | "euclid" => "l2_norm",
                "ip" | "dot" | "dot_product" => "dot_product",
                "max_inner_product" => "max_inner_product",
                _ => "cosine",
            };
            client.put(format!("{base}/{name}")).json(&serde_json::json!({
                "mappings": {
                    "properties": {
                        vf: {
                            "type": "dense_vector",
                            "dims": dimension,
                            "index": true,
                            "similarity": sim
                        }
                    }
                }
            }))
        }
        "weaviate" => {
            let dist = match distance.trim().to_ascii_lowercase().as_str() {
                "l2" | "l2-squared" | "euclid" => "l2-squared",
                "ip" | "dot" => "dot",
                "hamming" => "hamming",
                "manhattan" => "manhattan",
                _ => "cosine",
            };
            client.post(format!("{base}/v1/schema")).json(&serde_json::json!({
                "class": name,
                "vectorizer": "none",
                "vectorIndexConfig": {
                    "distance": dist
                }
            }))
        }
        "milvus" => {
            let vf = vector_field
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "vector".to_string());
            let metric = if distance.trim().is_empty() {
                "COSINE"
            } else {
                distance.trim()
            };
            let mut body = serde_json::json!({
                "collectionName": name,
                "dimension": dimension,
                "metricType": metric,
                "primaryFieldName": primary_field,
                "idType": id_type,
                "vectorFieldName": vf,
                "autoID": auto_id,
                "params": {
                    "enableDynamicField": dynamic_field
                }
            });
            milvus_attach_db_name(&mut body, profile);
            client
                .post(format!("{base}/v2/vectordb/collections/create"))
                .json(&body)
        }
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
    if engine == "milvus" {
        if let Ok(val) = resp.json::<serde_json::Value>().await {
            check_milvus_business_code(&val, "Create collection failed")?;
        }
    }
    Ok(())
}

pub async fn vectordb_delete_collection(
    profile: &ConnectionProfile,
    name: String,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<(), String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            None,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                let (schema, table) = parse_pg_qualified_table(&name);
                let sql = format!(
                    "DROP TABLE IF EXISTS {}.{} CASCADE",
                    quote_ident("postgres", &schema),
                    quote_ident("postgres", &table)
                );
                proc.execute_sql(lane, &sql).await?;
                Ok(())
            },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 20).await?;
    if engine == "chroma" {
        return crate::api_ws_vdb_ext::chroma_delete_collection(&ctx, profile, &secret, &name)
            .await;
    }
    if engine == "pinecone" {
        return crate::api_ws_vdb_ext::pinecone_delete_collection(&ctx, profile, &secret, &name)
            .await;
    }
    let client = &ctx.client;
    let base = &ctx.base;

    let req = match engine.as_str() {
        "qdrant" => client.delete(format!("{base}/collections/{name}")),
        "elasticsearch" => client.delete(format!("{base}/{name}")),
        "weaviate" => client.delete(format!("{base}/v1/schema/{name}")),
        "milvus" => {
            let mut body = serde_json::json!({ "collectionName": name });
            milvus_attach_db_name(&mut body, profile);
            client
                .post(format!("{base}/v2/vectordb/collections/drop"))
                .json(&body)
        }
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
    if engine == "milvus" {
        if let Ok(val) = resp.json::<serde_json::Value>().await {
            check_milvus_business_code(&val, "Drop collection failed")?;
        }
    }
    Ok(())
}

pub async fn vectordb_describe_collection(
    profile: &ConnectionProfile,
    collection: String,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<serde_json::Value, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            None,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                pgvector_describe_collection_on_lane(&proc, lane, &collection).await
            },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 20).await?;
    if engine == "chroma" {
        return crate::api_ws_vdb_ext::chroma_describe_collection(
            &ctx,
            profile,
            &secret,
            &collection,
        )
        .await;
    }
    if engine == "pinecone" {
        return crate::api_ws_vdb_ext::pinecone_describe_collection(
            &ctx,
            profile,
            &secret,
            &collection,
            Some(term_mgr),
        )
        .await;
    }
    let client = &ctx.client;
    let base = &ctx.base;

    let req = match engine.as_str() {
        "qdrant" => client.get(format!("{base}/collections/{collection}")),
        "elasticsearch" => client.get(format!("{base}/{collection}")),
        "weaviate" => client.get(format!("{base}/v1/schema/{collection}")),
        "milvus" => {
            let mut body = serde_json::json!({ "collectionName": collection });
            milvus_attach_db_name(&mut body, profile);
            client
                .post(format!("{base}/v2/vectordb/collections/describe"))
                .json(&body)
        }
        _ => return Err(format!("Unsupported VectorDB engine: {engine}")),
    };
    let resp = apply_vectordb_auth(req, profile, &secret)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
    if engine == "milvus" {
        check_milvus_business_code(&val, "Milvus describe collection failed")?;
    }
    Ok(val)
}

pub async fn vectordb_collection_memory(
    profile: &ConnectionProfile,
    collection: String,
    action: String,
    term_mgr: &Arc<TerminalManager>,
) -> Result<(), String> {
    if !profile.engine.eq_ignore_ascii_case("milvus") {
        return Ok(());
    }
    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 25).await?;
    let ep = if action == "release" {
        "release"
    } else {
        "load"
    };
    let mut body = serde_json::json!({ "collectionName": collection });
    milvus_attach_db_name(&mut body, profile);
    let resp = apply_vectordb_auth(
        ctx.client
            .post(format!("{}/v2/vectordb/collections/{ep}", ctx.base))
            .json(&body),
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
    if let Ok(val) = resp.json::<serde_json::Value>().await {
        check_milvus_business_code(&val, &format!("Milvus {ep} failed"))?;
    }
    Ok(())
}

