//! Embedded DuckDB Federated SQL Host (`file_sql_host.rs`):
//! - Powered by `fastshell-filesql` (`core/crates/filesql`) persistent session-scoped DuckDB engine
//! - Supports full Parquet (ZSTD, LZ4_RAW, SNAPPY, GZIP, DataPageV2, DELTA_BINARY_PACKED, Struct/List, Decimal/Timestamp),
//!   Excel (`.xlsx`/`.xls`), CSV/TSV, JSON/NDJSON, S3/OSS objects, API JSON responses, and Database/Mongo results
//! - Zero load-time silent truncation; triple aliases (`<semantic>`, `file_N`, `tN`).

use crate::k8s_host::K8sHost;
use crate::s3_oss_host;
use crate::terminal_ssh::TerminalManager;
use crate::vault::WorkbenchStore;
pub use fastshell_filesql::{
    list_workbook_sheets, DbColumnInput, FederatedSessionRegistry, FileSqlQueryResult,
    MountFileOptions, DEFAULT_PREVIEW_MAX_ROWS,
};
use serde::Deserialize;
use serde_json::Value as JsonValue;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

pub const DEFAULT_FEDERATED_SESSION_KEY: &str = "federated-main";

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum DesktopFederatedOp {
    #[serde(rename_all = "camelCase")]
    MountFile {
        #[serde(default)]
        session_id: Option<String>,
        path: String,
        #[serde(default)]
        preferred_alias: Option<String>,
        #[serde(default)]
        source_kind: Option<String>,
        #[serde(default)]
        display_source: Option<String>,
        #[serde(default)]
        sheet_name: Option<String>,
        #[serde(default)]
        owned_temp_file: bool,
    },
    #[serde(rename_all = "camelCase")]
    MountS3Object {
        #[serde(default)]
        session_id: Option<String>,
        profile_id: String,
        bucket: String,
        key: String,
        #[serde(default)]
        preferred_alias: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    MountApiJson {
        #[serde(default)]
        session_id: Option<String>,
        name: String,
        json_body: String,
        #[serde(default)]
        display_source: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    MountDbResult {
        #[serde(default)]
        session_id: Option<String>,
        name: String,
        columns: Vec<DbColumnInput>,
        rows: Vec<Vec<JsonValue>>,
        #[serde(default)]
        display_source: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    Unmount {
        #[serde(default)]
        session_id: Option<String>,
        alias: String,
    },
    #[serde(rename_all = "camelCase")]
    Clear {
        #[serde(default)]
        session_id: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    CloseSession {
        #[serde(default)]
        session_id: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    ListTables {
        #[serde(default)]
        session_id: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    ListExcelSheets {
        path: String,
    },
    #[serde(rename_all = "camelCase")]
    Query {
        #[serde(default)]
        session_id: Option<String>,
        sql: String,
        #[serde(default)]
        max_rows: Option<usize>,
        #[serde(default)]
        sync_files: Option<Vec<String>>,
    },
}

fn resolve_session_key(session_id: Option<&str>) -> &str {
    session_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_FEDERATED_SESSION_KEY)
}

/// Legacy-compatible entry point backed by the persistent `FederatedSessionRegistry` DuckDB engine
/// (zero 250k silent truncation, O(1) cache hits on repeated queries, and preserves mounted S3/API/DB tables).
pub fn execute_filesql_query(
    file_paths: Vec<String>,
    sql: String,
    limit: Option<usize>,
) -> Result<FileSqlQueryResult, String> {
    let session_arc = FederatedSessionRegistry::global().get_or_create(DEFAULT_FEDERATED_SESSION_KEY)?;
    let mut sess = session_arc
        .lock()
        .map_err(|_| "DuckDB federated session lock poisoned".to_string())?;
    sess.sync_local_files(&file_paths)?;
    sess.query(&sql, Some(limit.unwrap_or(DEFAULT_PREVIEW_MAX_ROWS)))
}

pub async fn export_sftp_for_filesql(
    term_mgr: &Arc<TerminalManager>,
    ssh_session_id: u64,
    remote_path: String,
) -> Result<String, String> {
    let clean_remote = remote_path.trim();
    if clean_remote.is_empty() {
        return Err("Remote SFTP path is required".into());
    }
    let fname = Path::new(clean_remote)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("remote_dataset.csv");
    let safe_name: String = fname
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let stage_dir: PathBuf = std::env::temp_dir()
        .join("fastshell-filesql")
        .join(format!("s{ssh_session_id}"));
    fs::create_dir_all(&stage_dir)
        .map_err(|e| format!("Failed to create FileSQL staging folder: {e}"))?;
    let local_str = stage_dir.join(safe_name).to_string_lossy().into_owned();
    term_mgr
        .sftp_download(ssh_session_id, clean_remote.to_string(), local_str.clone())
        .await?;
    Ok(local_str)
}

pub async fn execute_federated_op(
    store: &Arc<WorkbenchStore>,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<K8sHost>,
    op: DesktopFederatedOp,
) -> Result<JsonValue, String> {
    match op {
        DesktopFederatedOp::MountS3Object {
            session_id,
            profile_id,
            bucket,
            key,
            preferred_alias,
        } => {
            let clean_bucket = bucket.trim().to_string();
            let clean_key = key.trim().to_string();
            if clean_bucket.is_empty() || clean_key.is_empty() {
                return Err("S3 bucket and object key are required".into());
            }
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let ext = Path::new(&clean_key)
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("dat");
            let stage_dir = std::env::temp_dir().join("fastshell-duckdb-s3");
            fs::create_dir_all(&stage_dir)
                .map_err(|e| format!("Failed to create S3 staging directory: {e}"))?;
            let staged_path = stage_dir.join(format!("s3_{nanos:x}.{ext}"));
            let staged_str = staged_path.to_string_lossy().into_owned();

            s3_oss_host::download_object(
                store,
                term_mgr,
                k8s,
                &profile_id,
                &clean_bucket,
                &clean_key,
                &staged_str,
            )
            .await?;

            let stem = Path::new(&clean_key)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("object")
                .to_string();
            let alias_hint = preferred_alias.unwrap_or_else(|| format!("s3_{stem}"));
            let display = format!("s3://{clean_bucket}/{clean_key}");
            let skey = resolve_session_key(session_id.as_deref()).to_string();

            tokio::task::spawn_blocking(move || {
                let sess_arc = FederatedSessionRegistry::global().get_or_create(&skey)?;
                let mut sess = sess_arc
                    .lock()
                    .map_err(|_| "DuckDB session lock poisoned".to_string())?;
                let meta = sess.mount_file(MountFileOptions {
                    path: staged_str,
                    preferred_alias: Some(alias_hint),
                    source_kind: Some("s3".into()),
                    display_source: Some(display),
                    sheet_name: None,
                    owned_temp_file: true,
                })?;
                serde_json::to_value(meta).map_err(|e| e.to_string())
            })
            .await
            .map_err(|e| format!("DuckDB worker join error: {e}"))?
        }
        sync_op => {
            tokio::task::spawn_blocking(move || execute_sync_federated_op(sync_op))
                .await
                .map_err(|e| format!("DuckDB worker join error: {e}"))?
        }
    }
}

fn execute_sync_federated_op(op: DesktopFederatedOp) -> Result<JsonValue, String> {
    match op {
        DesktopFederatedOp::MountFile {
            session_id,
            path,
            preferred_alias,
            source_kind,
            display_source,
            sheet_name,
            owned_temp_file,
        } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            let meta = sess.mount_file(MountFileOptions {
                path,
                preferred_alias,
                source_kind,
                display_source,
                sheet_name,
                owned_temp_file,
            })?;
            serde_json::to_value(meta).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::MountApiJson {
            session_id,
            name,
            json_body,
            display_source,
        } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            let meta = sess.mount_api_json(&name, &json_body, display_source)?;
            serde_json::to_value(meta).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::MountDbResult {
            session_id,
            name,
            columns,
            rows,
            display_source,
        } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            let meta = sess.mount_db_result(&name, &columns, &rows, display_source)?;
            serde_json::to_value(meta).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::Unmount { session_id, alias } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            let tables = sess.unmount(&alias)?;
            serde_json::to_value(tables).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::Clear { session_id } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            sess.clear();
            Ok(serde_json::json!([]))
        }
        DesktopFederatedOp::CloseSession { session_id } => {
            let skey = resolve_session_key(session_id.as_deref());
            let closed = FederatedSessionRegistry::global().close(skey);
            Ok(serde_json::json!({ "closed": closed }))
        }
        DesktopFederatedOp::ListTables { session_id } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            serde_json::to_value(sess.list_tables()).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::ListExcelSheets { path } => {
            let sheets = list_workbook_sheets(Path::new(path.trim()))?;
            serde_json::to_value(sheets).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::Query {
            session_id,
            sql,
            max_rows,
            sync_files,
        } => {
            let skey = resolve_session_key(session_id.as_deref());
            let sess_arc = FederatedSessionRegistry::global().get_or_create(skey)?;
            let mut sess = sess_arc
                .lock()
                .map_err(|_| "DuckDB session lock poisoned".to_string())?;
            if let Some(files) = sync_files {
                sess.sync_local_files(&files)?;
            }
            let res = sess.query(&sql, max_rows)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }
        DesktopFederatedOp::MountS3Object { .. } => unreachable!(),
    }
}
