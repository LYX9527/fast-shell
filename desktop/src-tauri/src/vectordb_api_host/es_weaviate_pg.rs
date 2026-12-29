//! PGVector Engine Implementation (`SqlPluginBrokerPool` + `postgres` lane).

use super::models::{
    parse_bracketed_f32_vector, resolve_vdb_secret, truncate_str, VectorCollectionSummary,
    VectorPointItem,
};
use crate::db_host::{quote_ident, quote_sql_literal};
use crate::sql_wire::{
    parse_first_pem_cert_der, SqlConnectParams, SqlEngineProcess, SqlPluginBrokerPool,
    TLS_AUTOMATIC, TLS_LOOPBACK_PLAIN, TLS_MYSQL_ENCRYPT_ONLY, TLS_VERIFY,
};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::ConnectionProfile;
use std::sync::Arc;

// ----------------------------------------------------------------------------
// PGVector Engine Implementation (via `SqlPluginBrokerPool` + `postgres` lane)
// ----------------------------------------------------------------------------

pub(super) async fn pgvector_with_lane<T, F, Fut>(
    profile: &ConnectionProfile,
    password_override: Option<&str>,
    broker_pool: &Arc<SqlPluginBrokerPool>,
    term_mgr: &Arc<TerminalManager>,
    op: F,
) -> Result<T, String>
where
    F: FnOnce(Arc<SqlEngineProcess>, u32) -> Fut,
    Fut: std::future::Future<Output = Result<T, String>>,
{
    let password = resolve_vdb_secret(profile, password_override);
    let remote_host = if profile.host.trim().is_empty() {
        "127.0.0.1".to_string()
    } else {
        profile.host.trim().to_string()
    };
    let remote_port = if profile.port == 0 { 5432 } else { profile.port };
    let mut _tunnel: Option<EphemeralTunnel> = None;
    let (dial_host, dial_port, sni_override) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
        let t = term_mgr
            .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &remote_host, remote_port)
            .await?;
        let lp = t.local_port;
        _tunnel = Some(t);
        ("127.0.0.1".to_string(), lp, remote_host)
    } else {
        (remote_host, remote_port, String::new())
    };

    let tls_mode = resolve_pgvector_tls_mode(profile);
    let custom_ca_der = parse_first_pem_cert_der(&profile.ca_pem)?;
    let effective_tls = if custom_ca_der.is_some() {
        TLS_VERIFY
    } else {
        tls_mode
    };
    let database = if profile.database.trim().is_empty() {
        "postgres".to_string()
    } else {
        profile.database.trim().to_string()
    };
    let user = if profile.user.trim().is_empty() {
        "postgres".to_string()
    } else {
        profile.user.trim().to_string()
    };

    let params = SqlConnectParams {
        host: dial_host,
        port: dial_port,
        database,
        user,
        password,
        tls_mode: effective_tls,
        custom_ca_der,
        tls_server_name: if effective_tls == TLS_VERIFY {
            sni_override
        } else {
            String::new()
        },
        socks5_proxy: String::new(),
    };

    let proc = broker_pool.get_or_spawn("postgres").await?;
    let lane = proc.allocate_lane();
    proc.connect_lane(lane, &params).await?;
    let res = op(Arc::clone(&proc), lane).await;
    proc.send_close_lane(lane).await;
    res
}

fn resolve_pgvector_tls_mode(profile: &ConnectionProfile) -> u8 {
    if let Some(vdb_scheme) = profile.options.get("vdbScheme").map(|s| s.trim()) {
        match vdb_scheme {
            "https" => {
                return if profile.tls_mode == "encryptOnly" {
                    TLS_MYSQL_ENCRYPT_ONLY
                } else {
                    TLS_VERIFY
                };
            }
            "httpsInsecure" => return TLS_MYSQL_ENCRYPT_ONLY,
            "http" => {
                return match profile.tls_mode.as_str() {
                    "verify" => TLS_VERIFY,
                    "encryptOnly" => TLS_MYSQL_ENCRYPT_ONLY,
                    _ => TLS_LOOPBACK_PLAIN,
                };
            }
            _ => {}
        }
    }
    match profile.tls_mode.as_str() {
        "verify" => TLS_VERIFY,
        "plain" => TLS_LOOPBACK_PLAIN,
        "encryptOnly" => TLS_MYSQL_ENCRYPT_ONLY,
        _ => TLS_AUTOMATIC,
    }
}

pub(super) fn parse_pg_qualified_table(name: &str) -> (String, String) {
    let trimmed = name.trim();
    if let Some((sch, tbl)) = trimmed.split_once('.') {
        let s = sch.trim().trim_matches('"');
        let t = tbl.trim().trim_matches('"');
        (
            if s.is_empty() { "public".into() } else { s.into() },
            t.into(),
        )
    } else {
        ("public".into(), trimmed.trim_matches('"').into())
    }
}

fn parse_pgvector_dim(format_type: &str) -> Option<u32> {
    let start = format_type.find('(')?;
    let end = format_type[start + 1..].find(')')?;
    format_type[start + 1..start + 1 + end].trim().parse::<u32>().ok()
}

pub(super) async fn pgvector_list_collections_on_lane(
    proc: &SqlEngineProcess,
    lane: u32,
) -> Result<Vec<VectorCollectionSummary>, String> {
    let sql = "SELECT
        n.nspname,
        c.relname,
        pg_catalog.format_type(a.atttypid, a.atttypmod) AS vec_type,
        GREATEST(c.reltuples::bigint, 0)::text AS est_rows,
        COALESCE((
            SELECT pg_get_indexdef(i.indexrelid)
            FROM pg_index i
            WHERE i.indrelid = c.oid AND a.attnum = ANY(i.indkey)
            LIMIT 1
        ), '') AS idx_def
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
    JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
    WHERE c.relkind IN ('r', 'p')
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND t.typname IN ('vector', 'halfvec', 'sparsevec')
    ORDER BY n.nspname, c.relname, a.attnum";
    let res = proc.execute_sql(lane, sql).await?;
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for r in res.rows {
        if r.len() < 5 {
            continue;
        }
        let schema = &r[0].value;
        let table = &r[1].value;
        let display_name = if schema == "public" {
            table.clone()
        } else {
            format!("{schema}.{table}")
        };
        if !seen.insert(display_name.clone()) {
            continue;
        }
        let dim = parse_pgvector_dim(&r[2].value);
        let count = r[3].value.parse::<u64>().ok();
        let idx_lower = r[4].value.to_ascii_lowercase();
        let distance = if idx_lower.contains("_l2_ops") {
            "L2".into()
        } else if idx_lower.contains("_ip_ops") {
            "IP".into()
        } else {
            "Cosine".into()
        };
        let status = if idx_lower.contains("hnsw") {
            "hnsw".into()
        } else if idx_lower.contains("ivfflat") {
            "ivfflat".into()
        } else {
            "ready".into()
        };
        out.push(VectorCollectionSummary {
            name: display_name,
            dimension: dim,
            distance,
            count,
            status,
        });
    }
    Ok(out)
}

#[derive(Debug, Clone)]
struct PgVectorTableMeta {
    schema: String,
    table: String,
    pk_col: Option<(String, String)>,
    vec_col: Option<(String, String, Option<u32>)>,
    all_cols: Vec<(String, String, String)>, // (name, typname, format_type)
    index_defs: Vec<String>,
}

async fn pgvector_inspect_table(
    proc: &SqlEngineProcess,
    lane: u32,
    collection: &str,
) -> Result<PgVectorTableMeta, String> {
    let (schema, table) = parse_pg_qualified_table(collection);
    let col_sql = format!(
        "SELECT
            a.attname,
            t.typname,
            pg_catalog.format_type(a.atttypid, a.atttypmod),
            CASE WHEN EXISTS (
                SELECT 1 FROM pg_index i
                WHERE i.indrelid = c.oid AND i.indisprimary AND a.attnum = ANY(i.indkey)
            ) THEN 'Y' ELSE 'N' END AS is_pk
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
        JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
        WHERE n.nspname = {} AND c.relname = {}
        ORDER BY a.attnum",
        quote_sql_literal(&schema),
        quote_sql_literal(&table)
    );
    let res = proc.execute_sql(lane, &col_sql).await?;
    if res.rows.is_empty() {
        return Err(format!("pgvector table '{collection}' does not exist"));
    }
    let mut pk_col = None;
    let mut vec_col = None;
    let mut all_cols = Vec::with_capacity(res.rows.len());
    for r in res.rows {
        if r.len() >= 4 {
            let cname = r[0].value.clone();
            let typname = r[1].value.clone();
            let fmt_type = r[2].value.clone();
            let is_pk = r[3].value == "Y";
            if is_pk && pk_col.is_none() {
                pk_col = Some((cname.clone(), typname.clone()));
            }
            if vec_col.is_none() && matches!(typname.as_str(), "vector" | "halfvec" | "sparsevec") {
                vec_col = Some((cname.clone(), typname.clone(), parse_pgvector_dim(&fmt_type)));
            }
            all_cols.push((cname, typname, fmt_type));
        }
    }
    if pk_col.is_none() {
        if let Some(first) = all_cols
            .iter()
            .find(|(n, _, _)| n.eq_ignore_ascii_case("id"))
            .or_else(|| all_cols.first())
        {
            pk_col = Some((first.0.clone(), first.1.clone()));
        }
    }

    let idx_sql = format!(
        "SELECT indexdef FROM pg_indexes WHERE schemaname = {} AND tablename = {}",
        quote_sql_literal(&schema),
        quote_sql_literal(&table)
    );
    let idx_defs = proc
        .execute_sql(lane, &idx_sql)
        .await
        .ok()
        .map(|ir| {
            ir.rows
                .into_iter()
                .filter_map(|r| r.first().map(|c| c.value.clone()))
                .collect()
        })
        .unwrap_or_default();

    Ok(PgVectorTableMeta {
        schema,
        table,
        pk_col,
        vec_col,
        all_cols,
        index_defs: idx_defs,
    })
}

pub(super) async fn pgvector_describe_collection_on_lane(
    proc: &SqlEngineProcess,
    lane: u32,
    collection: &str,
) -> Result<serde_json::Value, String> {
    let meta = pgvector_inspect_table(proc, lane, collection).await?;
    let qualified = format!(
        "{}.{}",
        quote_ident("postgres", &meta.schema),
        quote_ident("postgres", &meta.table)
    );
    let cnt_res = proc
        .execute_sql(lane, &format!("SELECT COUNT(*)::text FROM {qualified}"))
        .await
        .ok();
    let exact_count = cnt_res
        .and_then(|r| r.rows.first().and_then(|row| row.first()).map(|c| c.value.clone()))
        .and_then(|s| s.parse::<u64>().ok());

    let fields: Vec<serde_json::Value> = meta
        .all_cols
        .iter()
        .map(|(name, typname, fmt_type)| {
            serde_json::json!({
                "name": name,
                "type": fmt_type,
                "udt": typname,
                "primaryKey": meta.pk_col.as_ref().is_some_and(|(pk, _)| pk == name),
            })
        })
        .collect();
    Ok(serde_json::json!({
        "engine": "pgvector",
        "schema": meta.schema,
        "table": meta.table,
        "rowCount": exact_count,
        "vectorField": meta.vec_col.as_ref().map(|(n, _, _)| n),
        "dimension": meta.vec_col.as_ref().and_then(|(_, _, d)| *d),
        "fields": fields,
        "indexes": meta.index_defs,
    }))
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn pgvector_create_collection_on_lane(
    proc: &SqlEngineProcess,
    lane: u32,
    name: &str,
    dimension: u32,
    distance: &str,
    primary_field: &str,
    id_type: &str,
    vector_field: &str,
    auto_id: bool,
) -> Result<(), String> {
    proc.execute_sql(lane, "CREATE EXTENSION IF NOT EXISTS vector")
        .await?;
    let (schema, table) = parse_pg_qualified_table(name);
    if schema != "public" {
        proc.execute_sql(
            lane,
            &format!("CREATE SCHEMA IF NOT EXISTS {}", quote_ident("postgres", &schema)),
        )
        .await?;
    }
    let qualified = format!(
        "{}.{}",
        quote_ident("postgres", &schema),
        quote_ident("postgres", &table)
    );
    let q_pk = quote_ident("postgres", primary_field);
    let q_vec = quote_ident("postgres", vector_field);
    let is_varchar = id_type.to_ascii_lowercase().contains("char")
        || id_type.to_ascii_lowercase().contains("text")
        || id_type.to_ascii_lowercase().contains("string");
    let pk_type_sql = match (is_varchar, auto_id) {
        (false, true) => "BIGSERIAL",
        (false, false) => "BIGINT",
        (true, true) => "TEXT DEFAULT md5(random()::text || clock_timestamp()::text)",
        (true, false) => "TEXT",
    };

    let vec_sql_type = if dimension > 2000 {
        format!("halfvec({dimension})")
    } else {
        format!("vector({dimension})")
    };
    let mut cols_sql = vec![
        format!("{q_pk} {pk_type_sql} PRIMARY KEY"),
        format!("{q_vec} {vec_sql_type}"),
    ];
    if !primary_field.eq_ignore_ascii_case("metadata")
        && !vector_field.eq_ignore_ascii_case("metadata")
    {
        cols_sql.push("\"metadata\" JSONB NOT NULL DEFAULT '{}'::jsonb".to_string());
    }

    let create_sql = format!("CREATE TABLE {qualified} ({})", cols_sql.join(", "));
    proc.execute_sql(lane, &create_sql).await?;

    let prefix = if dimension > 2000 { "halfvec" } else { "vector" };
    let ops = match distance.trim().to_ascii_uppercase().as_str() {
        "L2" | "EUCLID" | "EUCLIDEAN" => format!("{prefix}_l2_ops"),
        "IP" | "DOT" | "INNER_PRODUCT" => format!("{prefix}_ip_ops"),
        _ => format!("{prefix}_cosine_ops"),
    };
    let idx_ident = quote_ident("postgres", &format!("idx_{table}_{vector_field}_hnsw"));
    let idx_sql = format!("CREATE INDEX IF NOT EXISTS {idx_ident} ON {qualified} USING hnsw ({q_vec} {ops})");
    // If HNSW index fails (e.g. dimension > 4000 or older pgvector < 0.5), table remains usable
    let _ = proc.execute_sql(lane, &idx_sql).await;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn pgvector_query_points_on_lane(
    proc: &SqlEngineProcess,
    lane: u32,
    collection: &str,
    vector: &[f32],
    filter_json: &str,
    limit: u32,
    want_vectors: bool,
    vector_name: Option<&str>,
) -> Result<Vec<VectorPointItem>, String> {
    proc.execute_sql(lane, "BEGIN READ ONLY").await?;
    let run_res = async {
        let meta = pgvector_inspect_table(proc, lane, collection).await?;
        let chosen_vec = vector_name
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(|vn| {
                meta.all_cols
                    .iter()
                    .find(|(cname, typname, _)| {
                        cname == vn && matches!(typname.as_str(), "vector" | "halfvec" | "sparsevec")
                    })
                    .map(|(cname, typname, fmt_type)| {
                        (cname.clone(), typname.clone(), parse_pgvector_dim(fmt_type))
                    })
            })
            .or_else(|| meta.vec_col.clone());
        let (vec_name, vec_typname, _) = chosen_vec
            .ok_or_else(|| format!("Table '{collection}' has no vector/halfvec column"))?;
        let (pk_name, _) = meta
            .pk_col
            .clone()
            .unwrap_or_else(|| (meta.all_cols[0].0.clone(), meta.all_cols[0].1.clone()));

        let qualified = format!(
            "{}.{}",
            quote_ident("postgres", &meta.schema),
            quote_ident("postgres", &meta.table)
        );
        let q_pk = quote_ident("postgres", &pk_name);
        let q_vec = quote_ident("postgres", &vec_name);

        let payload_cols: Vec<String> = meta
            .all_cols
            .iter()
            .filter(|(_, typname, _)| !matches!(typname.as_str(), "vector" | "halfvec" | "sparsevec"))
            .map(|(cname, _, _)| format!("t.{}", quote_ident("postgres", cname)))
            .collect();
        let payload_expr = if payload_cols.is_empty() {
            "'{}'::text".to_string()
        } else {
            format!(
                "row_to_json((SELECT r FROM (SELECT {}) r))::text",
                payload_cols.join(", ")
            )
        };

        let has_metadata_jsonb = meta
            .all_cols
            .iter()
            .any(|(cname, typname, _)| cname == "metadata" && typname == "jsonb");
        let where_clause = build_pgvector_where(filter_json, &meta.all_cols, has_metadata_jsonb)?;

        let idx_joined = meta.index_defs.join(" ").to_ascii_lowercase();
        let dist_op = if idx_joined.contains("_l2_ops") {
            "<->"
        } else if idx_joined.contains("_ip_ops") {
            "<#>"
        } else {
            "<=>"
        };

        let sql = if vector.is_empty() {
            format!(
                "SELECT t.{q_pk}::text, ''::text, t.{q_vec}::text, {payload_expr} FROM {qualified} t{where_clause} LIMIT {limit}"
            )
        } else {
            for v in vector {
                if !v.is_finite() {
                    return Err("Query vector contains non-finite float values".into());
                }
            }
            let vec_str = format!(
                "[{}]",
                vector
                    .iter()
                    .map(|v| v.to_string())
                    .collect::<Vec<_>>()
                    .join(",")
            );
            let vec_lit = format!("{}::{vec_typname}", quote_sql_literal(&vec_str));
            format!(
                "SELECT t.{q_pk}::text, (t.{q_vec} {dist_op} {vec_lit})::float8::text, t.{q_vec}::text, {payload_expr} FROM {qualified} t{where_clause} ORDER BY t.{q_vec} {dist_op} {vec_lit} ASC LIMIT {limit}"
            )
        };

        let res = proc.execute_sql(lane, &sql).await?;
        let mut out = Vec::with_capacity(res.rows.len());
        for (i, r) in res.rows.into_iter().enumerate() {
            if r.len() < 4 {
                continue;
            }
            let id = if r[0].kind == 2 || r[0].value.is_empty() {
                i.to_string()
            } else {
                r[0].value.clone()
            };
            let score = if r[1].kind == 2 || r[1].value.is_empty() {
                None
            } else {
                r[1].value.parse::<f64>().ok()
            };
            let full_vec = if want_vectors && r[2].kind != 2 {
                parse_bracketed_f32_vector(&r[2].value)
            } else {
                None
            };
            let vec_preview = if r[2].kind == 2 {
                String::new()
            } else {
                truncate_str(&r[2].value, 96)
            };
            let pretty_payload = serde_json::from_str::<serde_json::Value>(&r[3].value)
                .ok()
                .and_then(|v| serde_json::to_string_pretty(&v).ok())
                .unwrap_or_else(|| r[3].value.clone());
            out.push(VectorPointItem {
                id,
                score,
                payload_json: pretty_payload,
                vector_preview: vec_preview,
                vector: full_vec,
            });
        }
        Ok(out)
    }
    .await;
    let _ = proc.execute_sql(lane, "ROLLBACK").await;
    run_res
}

fn validate_pgvector_raw_where_expr(expr: &str) -> Result<(), String> {
    let bytes = expr.as_bytes();
    let n = bytes.len();
    let mut i = 0;
    let mut paren_depth: i32 = 0;
    while i < n {
        let b = bytes[i];
        let next = if i + 1 < n { bytes[i + 1] } else { 0 };
        if b == b'\'' {
            i += 1;
            let mut closed = false;
            while i < n {
                if bytes[i] == b'\'' {
                    if i + 1 < n && bytes[i + 1] == b'\'' {
                        i += 2;
                    } else {
                        i += 1;
                        closed = true;
                        break;
                    }
                } else {
                    i += 1;
                }
            }
            if !closed {
                return Err("Invalid pgvector filter: unclosed single-quoted literal".into());
            }
            continue;
        }
        if b == b'"' {
            i += 1;
            let mut closed = false;
            while i < n {
                if bytes[i] == b'"' {
                    if i + 1 < n && bytes[i + 1] == b'"' {
                        i += 2;
                    } else {
                        i += 1;
                        closed = true;
                        break;
                    }
                } else {
                    i += 1;
                }
            }
            if !closed {
                return Err("Invalid pgvector filter: unclosed quoted identifier".into());
            }
            continue;
        }
        if b == b';' {
            return Err("Invalid pgvector filter: multi-statement semicolons are not permitted".into());
        }
        if (b == b'-' && next == b'-') || (b == b'/' && next == b'*') {
            return Err("Invalid pgvector filter: SQL comments are not permitted in filter expression".into());
        }
        if b == b'$' && (next == b'$' || next.is_ascii_alphabetic() || next == b'_') {
            return Err("Invalid pgvector filter: dollar-quoted literals are not permitted".into());
        }
        if b == b'(' {
            paren_depth += 1;
        } else if b == b')' {
            paren_depth -= 1;
            if paren_depth < 0 {
                return Err("Invalid pgvector filter: unbalanced parentheses".into());
            }
        }
        i += 1;
    }
    if paren_depth != 0 {
        return Err("Invalid pgvector filter: unbalanced parentheses".into());
    }
    Ok(())
}

fn build_pgvector_where(
    filter_json: &str,
    all_cols: &[(String, String, String)],
    has_metadata_jsonb: bool,
) -> Result<String, String> {
    let trimmed = filter_json.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if trimmed.starts_with('{') {
        let val: serde_json::Value =
            serde_json::from_str(trimmed).map_err(|e| format!("Invalid filter JSON: {e}"))?;
        let Some(map) = val.as_object() else {
            return Ok(String::new());
        };
        if map.is_empty() {
            return Ok(String::new());
        }
        if let Some(raw_sql) = map
            .get("where")
            .or_else(|| map.get("filter"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            validate_pgvector_raw_where_expr(raw_sql.trim())?;
            return Ok(format!(" WHERE ({})", raw_sql.trim()));
        }
        let mut conds = Vec::new();
        let mut jsonb_sub = serde_json::Map::new();
        for (k, v) in map {
            if let Some((cname, _, _)) = all_cols.iter().find(|(n, _, _)| n == k) {
                let qcol = format!("t.{}", quote_ident("postgres", cname));
                match v {
                    serde_json::Value::Null => conds.push(format!("{qcol} IS NULL")),
                    serde_json::Value::Bool(b) => conds.push(format!("{qcol} = {b}")),
                    serde_json::Value::Number(n) => conds.push(format!("{qcol} = {n}")),
                    serde_json::Value::String(s) => {
                        conds.push(format!("{qcol}::text = {}", quote_sql_literal(s)))
                    }
                    other => conds.push(format!(
                        "{qcol}::jsonb @> {}::jsonb",
                        quote_sql_literal(&other.to_string())
                    )),
                }
            } else if has_metadata_jsonb {
                jsonb_sub.insert(k.clone(), v.clone());
            } else {
                return Err(format!("Filter column '{k}' does not exist on table"));
            }
        }
        if !jsonb_sub.is_empty() {
            let sub_str = serde_json::Value::Object(jsonb_sub).to_string();
            conds.push(format!(
                "t.\"metadata\" @> {}::jsonb",
                quote_sql_literal(&sub_str)
            ));
        }
        if conds.is_empty() {
            Ok(String::new())
        } else {
            Ok(format!(" WHERE ({})", conds.join(" AND ")))
        }
    } else {
        validate_pgvector_raw_where_expr(trimmed)?;
        Ok(format!(" WHERE ({trimmed})"))
    }
}

pub(super) async fn pgvector_insert_entities_on_lane(
    proc: &SqlEngineProcess,
    lane: u32,
    collection: &str,
    parsed: &serde_json::Value,
) -> Result<u32, String> {
    let meta = pgvector_inspect_table(proc, lane, collection).await?;
    let (vec_name, vec_typname, _) = meta
        .vec_col
        .clone()
        .ok_or_else(|| format!("Table '{collection}' has no vector/halfvec column"))?;
    let pk_name = meta.pk_col.as_ref().map(|(n, _)| n.clone());
    let has_metadata_jsonb = meta
        .all_cols
        .iter()
        .any(|(cname, typname, _)| cname == "metadata" && typname == "jsonb");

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

    let qualified = format!(
        "{}.{}",
        quote_ident("postgres", &meta.schema),
        quote_ident("postgres", &meta.table)
    );

    let mut inserted = 0u32;
    for item in &items {
        let Some(obj) = item.as_object() else {
            return Err("Each pgvector entity must be a JSON object".into());
        };
        let mut col_idents = Vec::new();
        let mut val_exprs = Vec::new();
        let mut extra_meta = serde_json::Map::new();

        // 1. Vector column
        if let Some(v_val) = obj
            .get(&vec_name)
            .or_else(|| obj.get("vector"))
            .or_else(|| obj.get("embedding"))
        {
            let vec_str = if let Some(arr) = v_val.as_array() {
                let nums: Result<Vec<String>, String> = arr
                    .iter()
                    .map(|x| {
                        x.as_f64()
                            .filter(|f| f.is_finite())
                            .map(|f| f.to_string())
                            .ok_or_else(|| "Vector array must contain finite numbers".to_string())
                    })
                    .collect();
                format!("[{}]", nums?.join(","))
            } else if let Some(s) = v_val.as_str() {
                s.to_string()
            } else {
                return Err("Invalid vector value".into());
            };
            col_idents.push(quote_ident("postgres", &vec_name));
            val_exprs.push(format!("{}::{vec_typname}", quote_sql_literal(&vec_str)));
        }

        // 2. Primary key (if explicitly supplied)
        if let Some(ref pk) = pk_name {
            if let Some(id_val) = obj.get(pk).or_else(|| obj.get("id")) {
                if !id_val.is_null() {
                    col_idents.push(quote_ident("postgres", pk));
                    match id_val {
                        serde_json::Value::Number(n) => val_exprs.push(n.to_string()),
                        serde_json::Value::String(s) => val_exprs.push(quote_sql_literal(s)),
                        other => val_exprs.push(quote_sql_literal(&other.to_string())),
                    }
                }
            }
        }

        // 3. Other matching table columns & metadata JSONB
        if let Some( nested_payload ) = obj.get("payload").or_else(|| obj.get("metadata")).and_then(|v| v.as_object()) {
            for (k, v) in nested_payload {
                extra_meta.insert(k.clone(), v.clone());
            }
        }
        for (k, v) in obj {
            if k == &vec_name
                || k == "vector"
                || k == "embedding"
                || k == "payload"
                || k == "metadata"
                || pk_name.as_deref() == Some(k.as_str())
                || (k == "id" && pk_name.is_some())
            {
                continue;
            }
            if let Some((cname, typname, _)) = meta.all_cols.iter().find(|(n, _, _)| n == k) {
                col_idents.push(quote_ident("postgres", cname));
                match v {
                    serde_json::Value::Null => val_exprs.push("NULL".into()),
                    serde_json::Value::Bool(b) => val_exprs.push(b.to_string()),
                    serde_json::Value::Number(n) => val_exprs.push(n.to_string()),
                    serde_json::Value::String(s) => val_exprs.push(quote_sql_literal(s)),
                    other if typname == "jsonb" || typname == "json" => {
                        val_exprs.push(format!("{}::{typname}", quote_sql_literal(&other.to_string())))
                    }
                    other => val_exprs.push(quote_sql_literal(&other.to_string())),
                }
            } else {
                extra_meta.insert(k.clone(), v.clone());
            }
        }

        if has_metadata_jsonb && !extra_meta.is_empty() {
            col_idents.push("\"metadata\"".into());
            val_exprs.push(format!(
                "{}::jsonb",
                quote_sql_literal(&serde_json::Value::Object(extra_meta).to_string())
            ));
        }

        let sql = if col_idents.is_empty() {
            format!("INSERT INTO {qualified} DEFAULT VALUES")
        } else {
            format!(
                "INSERT INTO {qualified} ({}) VALUES ({})",
                col_idents.join(", "),
                val_exprs.join(", ")
            )
        };
        proc.execute_sql(lane, &sql).await?;
        inserted += 1;
    }
    Ok(inserted)
}

pub(super) async fn pgvector_delete_entities_on_lane(
    proc: &SqlEngineProcess,
    lane: u32,
    collection: &str,
    ids: &[String],
) -> Result<u32, String> {
    let meta = pgvector_inspect_table(proc, lane, collection).await?;
    let (pk_name, pk_typname) = meta
        .pk_col
        .ok_or_else(|| format!("Table '{collection}' has no primary key column"))?;
    let qualified = format!(
        "{}.{}",
        quote_ident("postgres", &meta.schema),
        quote_ident("postgres", &meta.table)
    );
    let q_pk = quote_ident("postgres", &pk_name);
    let is_int_pk = matches!(pk_typname.as_str(), "int2" | "int4" | "int8" | "oid")
        && ids.iter().all(|s| s.parse::<i64>().is_ok());

    let sql = if is_int_pk {
        let nums: Vec<String> = ids
            .iter()
            .filter_map(|s| s.parse::<i64>().ok().map(|n| n.to_string()))
            .collect();
        format!("DELETE FROM {qualified} WHERE {q_pk} IN ({})", nums.join(", "))
    } else {
        let lits: Vec<String> = ids.iter().map(|s| quote_sql_literal(s)).collect();
        format!(
            "DELETE FROM {qualified} WHERE {q_pk}::text IN ({})",
            lits.join(", ")
        )
    };
    let res = proc.execute_sql(lane, &sql).await?;
    let deleted = if res.updates >= 0 {
        res.updates as u32
    } else {
        ids.len() as u32
    };
    Ok(deleted)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_pgvector_where_blocks_semicolon_and_comment_injection() {
        let cols = vec![
            ("id".to_string(), "int8".to_string(), "bigint".to_string()),
            ("category".to_string(), "text".to_string(), "text".to_string()),
            ("metadata".to_string(), "jsonb".to_string(), "jsonb".to_string()),
        ];

        // Multi-statement semicolon injection blocked in raw expression
        assert!(build_pgvector_where("1=1); DELETE FROM docs; --", &cols, true).is_err());
        assert!(build_pgvector_where("id = 1; DROP TABLE docs", &cols, true).is_err());
        // Multi-statement semicolon blocked inside JSON {"where": "..."}
        assert!(build_pgvector_where(r#"{"where":"id = 1; UPDATE docs SET id = 2"}"#, &cols, true).is_err());
        // Unbalanced closing paren breakout blocked
        assert!(build_pgvector_where("1=1) UNION SELECT 1,2,3,4", &cols, true).is_err());

        // Safe semicolon inside single-quoted string literal is allowed
        let ok_raw = build_pgvector_where("category = 'a;b' AND (id > 0)", &cols, true).unwrap();
        assert_eq!(ok_raw, " WHERE (category = 'a;b' AND (id > 0))");

        // Safe structured JSON key-value filter escapes literals properly
        let ok_json = build_pgvector_where(r#"{"category":"news;tech","tag":"rag"}"#, &cols, true).unwrap();
        assert!(ok_json.contains("t.\"category\"::text = 'news;tech'"));
        assert!(ok_json.contains("t.\"metadata\" @>"));
    }

    #[test]
    fn test_resolve_pgvector_tls_mode_respects_vdb_scheme() {
        let mut prof: ConnectionProfile = serde_json::from_value(serde_json::json!({
            "id": "p1",
            "name": "pgv",
            "kind": "vectordb",
            "engine": "pgvector"
        }))
        .unwrap();

        prof.options.insert("vdbScheme".into(), "https".into());
        assert_eq!(resolve_pgvector_tls_mode(&prof), TLS_VERIFY);

        prof.options.insert("vdbScheme".into(), "httpsInsecure".into());
        assert_eq!(resolve_pgvector_tls_mode(&prof), TLS_MYSQL_ENCRYPT_ONLY);

        prof.options.insert("vdbScheme".into(), "http".into());
        assert_eq!(resolve_pgvector_tls_mode(&prof), TLS_LOOPBACK_PLAIN);
    }
}
