//! VectorDB Point Querying, Field Discovery, Entity Insertion & Deletion across Qdrant/ES/Weaviate/Milvus/PGVector/Chroma/Pinecone.

use super::es_weaviate_pg::{
    pgvector_delete_entities_on_lane, pgvector_insert_entities_on_lane,
    pgvector_query_points_on_lane, pgvector_with_lane,
};
use super::models::{
    apply_vectordb_auth, build_vdb_http_context, check_milvus_business_code, extract_f32_vector,
    milvus_attach_db_name, resolve_vdb_secret, truncate_str, VectorPointItem,
};
use crate::sql_wire::SqlPluginBrokerPool;
use crate::terminal_ssh::TerminalManager;
use crate::vault::ConnectionProfile;
use std::sync::Arc;

async fn discover_es_dense_vector_field(
    client: &reqwest::Client,
    base: &str,
    collection: &str,
    profile: &ConnectionProfile,
    secret: &str,
) -> String {
    fn walk_props(props: &serde_json::Value, prefix: &str) -> Option<String> {
        let map = props.as_object()?;
        for (k, v) in map {
            let path = if prefix.is_empty() {
                k.clone()
            } else {
                format!("{prefix}.{k}")
            };
            if v.get("type").and_then(|t| t.as_str()) == Some("dense_vector") {
                return Some(path);
            }
            if let Some(sub) = v.get("properties") {
                if let Some(found) = walk_props(sub, &path) {
                    return Some(found);
                }
            }
        }
        None
    }

    if let Ok(resp) = apply_vectordb_auth(
        client.get(format!("{base}/{collection}/_mapping")),
        profile,
        secret,
    )
    .send()
    .await
    {
        if let Ok(val) = resp.json::<serde_json::Value>().await {
            if let Some(top_map) = val.as_object() {
                for (_idx_name, idx_obj) in top_map {
                    if let Some(props) = idx_obj.get("mappings").and_then(|m| m.get("properties")) {
                        if let Some(found) = walk_props(props, "") {
                            return found;
                        }
                    }
                }
            }
        }
    }
    profile
        .options
        .get("vectorField")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "embedding".to_string())
}

async fn discover_weaviate_scalar_properties(
    client: &reqwest::Client,
    base: &str,
    collection: &str,
    profile: &ConnectionProfile,
    secret: &str,
) -> Vec<String> {
    let mut props = Vec::new();
    if let Ok(resp) = apply_vectordb_auth(
        client.get(format!("{base}/v1/schema/{collection}")),
        profile,
        secret,
    )
    .send()
    .await
    {
        if let Ok(val) = resp.json::<serde_json::Value>().await {
            if let Some(arr) = val.get("properties").and_then(|p| p.as_array()) {
                for p in arr {
                    let Some(name) = p.get("name").and_then(|n| n.as_str()) else {
                        continue;
                    };
                    // Weaviate primitive types start with lowercase (text, int, number, boolean, uuid, date, text[]);
                    // cross-references to another Class start with uppercase and require nested selections.
                    let is_scalar = p
                        .get("dataType")
                        .and_then(|dt| dt.as_array())
                        .and_then(|a| a.first())
                        .and_then(|s| s.as_str())
                        .map(|s| {
                            s.chars()
                                .next()
                                .is_some_and(|c| c.is_ascii_lowercase())
                        })
                        .unwrap_or(true);
                    if is_scalar
                        && !name.is_empty()
                        && name
                            .chars()
                            .all(|c| c.is_ascii_alphanumeric() || c == '_')
                    {
                        props.push(name.to_string());
                    }
                }
            }
        }
    }
    props
}

fn json_to_graphql_where_literal(val: &serde_json::Value, parent_key: Option<&str>) -> String {
    match val {
        serde_json::Value::Null => "null".into(),
        serde_json::Value::Bool(b) => b.to_string(),
        serde_json::Value::Number(n) => n.to_string(),
        serde_json::Value::String(s) => {
            // In Weaviate GraphQL `where`, `operator` is an unquoted GraphQL Enum (e.g. Equal, And, Or, Like, GreaterThan)
            if parent_key == Some("operator")
                && !s.is_empty()
                && s.chars().all(|c| c.is_ascii_alphabetic())
            {
                s.clone()
            } else {
                serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into())
            }
        }
        serde_json::Value::Array(arr) => {
            let items: Vec<String> = arr
                .iter()
                .map(|x| json_to_graphql_where_literal(x, parent_key))
                .collect();
            format!("[{}]", items.join(", "))
        }
        serde_json::Value::Object(map) => {
            let entries: Vec<String> = map
                .iter()
                .map(|(k, v)| format!("{k}: {}", json_to_graphql_where_literal(v, Some(k))))
                .collect();
            format!("{{ {} }}", entries.join(", "))
        }
    }
}

async fn discover_milvus_pk_and_vec_fields(
    client: &reqwest::Client,
    base: &str,
    collection: &str,
    profile: &ConnectionProfile,
    secret: &str,
) -> (String, bool, Option<String>) {
    let fallback_pk = profile
        .options
        .get("primaryField")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "id".to_string());
    let fallback_vec = profile
        .options
        .get("vectorField")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut body = serde_json::json!({ "collectionName": collection });
    milvus_attach_db_name(&mut body, profile);
    if let Ok(resp) = apply_vectordb_auth(
        client
            .post(format!("{base}/v2/vectordb/collections/describe"))
            .json(&body),
        profile,
        secret,
    )
    .send()
    .await
    {
        if let Ok(val) = resp.json::<serde_json::Value>().await {
            if let Some(fields) = val
                .get("data")
                .and_then(|d| d.get("fields"))
                .and_then(|f| f.as_array())
            {
                let mut pk_name = None;
                let mut pk_is_str = false;
                let mut vec_name = None;
                for f in fields {
                    let fname = f.get("name").and_then(|n| n.as_str()).unwrap_or("");
                    let ftype = f.get("type").and_then(|t| t.as_str()).unwrap_or("");
                    if f.get("primaryKey").and_then(|p| p.as_bool()) == Some(true)
                        && !fname.is_empty()
                    {
                        pk_name = Some(fname.to_string());
                        pk_is_str = ftype.to_ascii_lowercase().contains("char")
                            || ftype.to_ascii_lowercase().contains("string");
                    }
                    if vec_name.is_none()
                        && ftype.to_ascii_lowercase().contains("vector")
                        && !fname.is_empty()
                    {
                        vec_name = Some(fname.to_string());
                    }
                }
                if let Some(pk) = pk_name {
                    return (pk, pk_is_str, vec_name.or(fallback_vec));
                }
            }
        }
    }
    (fallback_pk, false, fallback_vec)
}

#[allow(clippy::too_many_arguments)]
pub async fn vectordb_query_points(
    profile: &ConnectionProfile,
    collection: String,
    vector: Vec<f32>,
    filter_json: String,
    top_k: u32,
    include_vectors: Option<bool>,
    vector_name: Option<String>,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
) -> Result<Vec<VectorPointItem>, String> {
    let engine = profile.engine.trim().to_ascii_lowercase();
    let limit = top_k.clamp(1, 200);
    let want_vectors = include_vectors.unwrap_or(true);
    let clean_vec_name = vector_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    if engine == "pgvector" {
        return pgvector_with_lane(
            profile,
            None,
            broker_pool,
            term_mgr,
            |proc, lane| async move {
                pgvector_query_points_on_lane(
                    &proc,
                    lane,
                    &collection,
                    &vector,
                    &filter_json,
                    limit,
                    want_vectors,
                    clean_vec_name.as_deref(),
                )
                .await
            },
        )
        .await;
    }

    let secret = resolve_vdb_secret(profile, None);
    let ctx = build_vdb_http_context(profile, Some(term_mgr), 25).await?;
    let client = &ctx.client;
    let base = &ctx.base;

    match engine.as_str() {
        "qdrant" => {
            let filter_val: Option<serde_json::Value> = if filter_json.trim().is_empty() {
                None
            } else {
                Some(
                    serde_json::from_str(&filter_json)
                        .map_err(|e| format!("Invalid Qdrant filter JSON: {e}"))?,
                )
            };
            let req = if vector.is_empty() {
                let mut body = serde_json::json!({
                    "limit": limit,
                    "with_payload": true,
                    "with_vector": want_vectors
                });
                if let Some(f) = filter_val {
                    body["filter"] = f;
                }
                client
                    .post(format!("{base}/collections/{collection}/points/scroll"))
                    .json(&body)
            } else {
                let vec_payload = if let Some(ref vn) = clean_vec_name {
                    serde_json::json!({
                        "name": vn,
                        "vector": vector,
                    })
                } else {
                    serde_json::json!(vector)
                };
                let mut body = serde_json::json!({
                    "vector": vec_payload,
                    "limit": limit,
                    "with_payload": true,
                    "with_vector": want_vectors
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
            if !resp.status().is_success() {
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Qdrant query failed: {txt}"));
            }
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let points_arr = val
                .get("result")
                .and_then(|r| r.get("points").or(Some(r)))
                .and_then(|p| p.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(points_arr
                .into_iter()
                .map(|pt| {
                    let raw_vec = pt.get("vector").filter(|v| !v.is_null());
                    let parsed_vec = if want_vectors {
                        raw_vec.and_then(|v| extract_f32_vector(v, clean_vec_name.as_deref()))
                    } else {
                        None
                    };
                    let vec_prev = if let Some(ref fv) = parsed_vec {
                        truncate_str(&serde_json::to_string(fv).unwrap_or_default(), 96)
                    } else {
                        raw_vec
                            .map(|v| truncate_str(&v.to_string(), 96))
                            .unwrap_or_default()
                    };
                    VectorPointItem {
                        id: pt
                            .get("id")
                            .map(|v| v.to_string().trim_matches('"').to_string())
                            .unwrap_or_default(),
                        score: pt.get("score").and_then(|s| s.as_f64()),
                        payload_json: serde_json::to_string_pretty(
                            pt.get("payload").unwrap_or(&serde_json::Value::Null),
                        )
                        .unwrap_or_default(),
                        vector_preview: vec_prev,
                        vector: parsed_vec,
                    }
                })
                .collect())
        }
        "elasticsearch" => {
            let filter_val: Option<serde_json::Value> = if filter_json.trim().is_empty() {
                None
            } else {
                Some(
                    serde_json::from_str(&filter_json)
                        .map_err(|e| format!("Invalid Elasticsearch query/filter JSON: {e}"))?,
                )
            };
            let vec_field = match clean_vec_name {
                Some(ref vn) => vn.clone(),
                None => {
                    discover_es_dense_vector_field(client, base, &collection, profile, &secret)
                        .await
                }
            };
            let body = if !vector.is_empty() {
                let mut knn = serde_json::json!({
                    "field": vec_field,
                    "query_vector": vector,
                    "k": limit,
                    "num_candidates": (limit * 4).max(50)
                });
                if let Some(f) = filter_val {
                    let unwrapped = f.get("query").cloned().unwrap_or(f);
                    knn["filter"] = unwrapped;
                }
                serde_json::json!({ "size": limit, "knn": knn })
            } else if let Some(f) = filter_val {
                if f.get("query").is_some() {
                    let mut b = f;
                    b["size"] = serde_json::Value::from(limit);
                    b
                } else {
                    serde_json::json!({ "size": limit, "query": f })
                }
            } else {
                serde_json::json!({ "size": limit, "query": { "match_all": {} } })
            };
            let resp = apply_vectordb_auth(
                client
                    .post(format!("{base}/{collection}/_search"))
                    .json(&body),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Elasticsearch query failed: {txt}"));
            }
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let hits = val
                .get("hits")
                .and_then(|h| h.get("hits"))
                .and_then(|a| a.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(hits
                .into_iter()
                .map(|h| {
                    let src = h.get("_source").unwrap_or(&serde_json::Value::Null);
                    let raw_vec = src.get(&vec_field);
                    let parsed_vec = if want_vectors {
                        raw_vec.and_then(|v| extract_f32_vector(v, None))
                    } else {
                        None
                    };
                    let vec_prev = raw_vec
                        .map(|v| truncate_str(&v.to_string(), 96))
                        .unwrap_or_default();
                    VectorPointItem {
                        id: h
                            .get("_id")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        score: h.get("_score").and_then(|s| s.as_f64()),
                        payload_json: serde_json::to_string_pretty(src).unwrap_or_default(),
                        vector_preview: vec_prev,
                        vector: parsed_vec,
                    }
                })
                .collect())
        }
        "weaviate" => {
            let trimmed_filter = filter_json.trim();
            if !vector.is_empty() || !trimmed_filter.is_empty() {
                let props = discover_weaviate_scalar_properties(
                    client,
                    base,
                    &collection,
                    profile,
                    &secret,
                )
                .await;
                let props_gql = if props.is_empty() {
                    String::new()
                } else {
                    format!("{} ", props.join(" "))
                };
                let mut args = vec![format!("limit: {limit}")];
                if !vector.is_empty() {
                    let vec_json = serde_json::to_string(&vector).unwrap_or_else(|_| "[]".into());
                    args.push(format!("nearVector: {{ vector: {vec_json} }}"));
                }
                if !trimmed_filter.is_empty() {
                    let where_gql = if let Ok(parsed_where) =
                        serde_json::from_str::<serde_json::Value>(trimmed_filter)
                    {
                        let inner = parsed_where.get("where").unwrap_or(&parsed_where);
                        json_to_graphql_where_literal(inner, None)
                    } else {
                        trimmed_filter.to_string()
                    };
                    args.push(format!("where: {where_gql}"));
                }
                let gql = format!(
                    "{{ Get {{ {collection}({}) {{ {props_gql}_additional {{ id distance certainty vector }} }} }} }}",
                    args.join(", ")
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
                if !resp.status().is_success() {
                    let txt = resp.text().await.unwrap_or_default();
                    return Err(format!("Weaviate GraphQL query failed: {txt}"));
                }
                let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
                if let Some(errs) = val.get("errors").and_then(|e| e.as_array()) {
                    if let Some(first_err) = errs.first() {
                        let msg = first_err
                            .get("message")
                            .and_then(|m| m.as_str())
                            .unwrap_or("Weaviate GraphQL error");
                        return Err(msg.to_string());
                    }
                }
                let rows = val
                    .get("data")
                    .and_then(|d| d.get("Get"))
                    .and_then(|g| g.get(&collection))
                    .and_then(|a| a.as_array())
                    .cloned()
                    .unwrap_or_default();
                return Ok(rows
                    .into_iter()
                    .map(|mut row| {
                        let add = row.get("_additional").cloned();
                        let raw_vec = add
                            .as_ref()
                            .and_then(|a| a.get("vector"))
                            .filter(|v| !v.is_null());
                        let parsed_vec = if want_vectors {
                            raw_vec.and_then(|v| extract_f32_vector(v, clean_vec_name.as_deref()))
                        } else {
                            None
                        };
                        let vec_prev = raw_vec
                            .map(|v| truncate_str(&v.to_string(), 96))
                            .unwrap_or_default();
                        if let Some(obj) = row.as_object_mut() {
                            obj.remove("_additional");
                        }
                        VectorPointItem {
                            id: add
                                .as_ref()
                                .and_then(|x| x.get("id"))
                                .and_then(|v| v.as_str())
                                .unwrap_or("")
                                .to_string(),
                            score: add
                                .as_ref()
                                .and_then(|x| x.get("certainty").or_else(|| x.get("distance")))
                                .and_then(|v| v.as_f64()),
                            payload_json: serde_json::to_string_pretty(&row).unwrap_or_default(),
                            vector_preview: vec_prev,
                            vector: parsed_vec,
                        }
                    })
                    .collect());
            }

            let resp = apply_vectordb_auth(
                client.get(format!(
                    "{base}/v1/objects?class={collection}&limit={limit}&include=vector"
                )),
                profile,
                &secret,
            )
            .send()
            .await
            .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Weaviate query failed: {txt}"));
            }
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let objs = val
                .get("objects")
                .and_then(|o| o.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(objs
                .into_iter()
                .map(|o| {
                    let raw_vec = o
                        .get("vector")
                        .or_else(|| o.get("vectors"))
                        .filter(|v| !v.is_null());
                    let parsed_vec = if want_vectors {
                        raw_vec.and_then(|v| extract_f32_vector(v, clean_vec_name.as_deref()))
                    } else {
                        None
                    };
                    VectorPointItem {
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
                        vector_preview: raw_vec
                            .map(|v| truncate_str(&v.to_string(), 96))
                            .unwrap_or_default(),
                        vector: parsed_vec,
                    }
                })
                .collect())
        }
        "milvus" => {
            let (pk_field, _pk_is_str, discovered_vec_opt) =
                discover_milvus_pk_and_vec_fields(client, base, &collection, profile, &secret)
                    .await;
            let vec_field_opt = clean_vec_name.clone().or(discovered_vec_opt);
            let raw_filter = filter_json.trim();
            let resolved_filter: Option<String> = if raw_filter.is_empty() {
                None
            } else if raw_filter.starts_with('{') {
                match serde_json::from_str::<serde_json::Value>(raw_filter) {
                    Ok(v) => v
                        .get("filter")
                        .or_else(|| v.get("expr"))
                        .and_then(|f| f.as_str())
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty()),
                    Err(_) => Some(raw_filter.to_string()),
                }
            } else {
                Some(raw_filter.to_string())
            };

            let req = if vector.is_empty() {
                let mut body = serde_json::json!({
                    "collectionName": collection,
                    "limit": limit,
                    "outputFields": ["*"]
                });
                if let Some(f) = resolved_filter {
                    body["filter"] = serde_json::Value::String(f);
                }
                milvus_attach_db_name(&mut body, profile);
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
                if let Some(ref vf) = vec_field_opt {
                    body["annsField"] = serde_json::Value::String(vf.clone());
                }
                if let Some(f) = resolved_filter {
                    body["filter"] = serde_json::Value::String(f);
                }
                milvus_attach_db_name(&mut body, profile);
                client
                    .post(format!("{base}/v2/vectordb/entities/search"))
                    .json(&body)
            };
            let resp = apply_vectordb_auth(req, profile, &secret)
                .send()
                .await
                .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                let txt = resp.text().await.unwrap_or_default();
                return Err(format!("Milvus query failed: {txt}"));
            }
            let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            check_milvus_business_code(&val, "Milvus query failed")?;
            let arr = val
                .get("data")
                .and_then(|d| d.as_array())
                .cloned()
                .unwrap_or_default();
            Ok(arr
                .into_iter()
                .enumerate()
                .map(|(i, item)| {
                    let id_str = item
                        .get(&pk_field)
                        .or_else(|| item.get("id"))
                        .map(|v| v.to_string().trim_matches('"').to_string())
                        .unwrap_or_else(|| i.to_string());
                    let raw_vec = vec_field_opt
                        .as_ref()
                        .and_then(|vf| item.get(vf))
                        .or_else(|| item.get("vector"))
                        .or_else(|| item.get("embedding"));
                    let parsed_vec = if want_vectors {
                        raw_vec.and_then(|v| extract_f32_vector(v, None))
                    } else {
                        None
                    };
                    let vec_prev = raw_vec
                        .map(|v| truncate_str(&v.to_string(), 96))
                        .unwrap_or_default();
                    VectorPointItem {
                        id: id_str,
                        score: item.get("distance").and_then(|d| d.as_f64()),
                        payload_json: serde_json::to_string_pretty(&item).unwrap_or_default(),
                        vector_preview: vec_prev,
                        vector: parsed_vec,
                    }
                })
                .collect())
        }
        "chroma" => {
            crate::api_ws_vdb_ext::chroma_query_points(
                &ctx,
                profile,
                &secret,
                &collection,
                &vector,
                &filter_json,
                limit,
                want_vectors,
            )
            .await
        }
        "pinecone" => {
            crate::api_ws_vdb_ext::pinecone_query_points(
                &ctx,
                profile,
                &secret,
                &collection,
                &vector,
                &filter_json,
                limit,
                want_vectors,
                Some(term_mgr),
            )
            .await
        }
        _ => Err(format!("Unsupported VectorDB engine: {engine}")),
    }
}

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

