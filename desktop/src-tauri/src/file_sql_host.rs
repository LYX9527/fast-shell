//! DuckDB Federated SQL Host (`file_sql_host.rs`):
//! - Powered by the on-demand `duckdb.fsplugin` daemon (`fastshell-plugin-duckdb --daemon`) through the
//!   zero-C++ `fastshell-filesql-client` (`DuckdbPluginClient`); DuckDB is never linked into `fastshell-desktop`.
//! - Supports full Parquet (ZSTD, LZ4_RAW, SNAPPY, GZIP, DataPageV2, DELTA_BINARY_PACKED, Struct/List, Decimal/Timestamp),
//!   Excel (`.xlsx`/`.xls`), CSV/TSV, JSON/NDJSON, S3/OSS objects, API JSON responses, and Database/Mongo results
//! - Zero load-time silent truncation; triple aliases (`<semantic>`, `file_N`, `tN`).
//! - Missing plugin -> `Err("DUCKDB_PLUGIN_NOT_INSTALLED: ...")` (UI shows the plugin-center install guide).

use crate::k8s_host::K8sHost;
use crate::s3_oss_host;
use crate::terminal_ssh::TerminalManager;
use crate::vault::WorkbenchStore;
pub use fastshell_filesql_client::{DuckdbPluginClient, DEFAULT_PREVIEW_MAX_ROWS};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value as JsonValue};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

fn sync_resolved_duckdb_binary() {
    static EXTERNAL_PIN: OnceLock<bool> = OnceLock::new();
    static SYNCED_BIN: OnceLock<Mutex<Option<PathBuf>>> = OnceLock::new();
    let pinned = *EXTERNAL_PIN.get_or_init(|| {
        std::env::var(fastshell_filesql_client::DUCKDB_PLUGIN_BIN_ENV)
            .map(|v| !v.trim().is_empty())
            .unwrap_or(false)
    });
    if pinned {
        return;
    }
    let lock = SYNCED_BIN.get_or_init(|| Mutex::new(None));
    let Ok(mut guard) = lock.lock() else {
        return;
    };
    match crate::plugin_manager::resolve_plugin_binary("duckdb") {
        Ok((_, bin_path, _)) => {
            if guard.as_ref() != Some(&bin_path) {
                DuckdbPluginClient::global().shutdown_all();
                std::env::set_var(fastshell_filesql_client::DUCKDB_PLUGIN_BIN_ENV, &bin_path);
                *guard = Some(bin_path);
            }
        }
        Err(_) => {
            if guard.take().is_some() {
                DuckdbPluginClient::global().shutdown_all();
                std::env::remove_var(fastshell_filesql_client::DUCKDB_PLUGIN_BIN_ENV);
            }
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbColumnInput {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_type: Option<String>,
}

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

/// Runs one session RPC against the plugin daemon hosting logical session `session_key`.
pub fn session_rpc(session_key: &str, request: JsonValue) -> Result<JsonValue, String> {
    sync_resolved_duckdb_binary();
    DuckdbPluginClient::global().session_call_value(session_key, &request)
}

/// Legacy-compatible entry point backed by the persistent plugin session `federated-main`
/// (zero 250k silent truncation, O(1) cache hits on repeated queries, and preserves mounted S3/API/DB tables).
pub fn execute_filesql_query(
    file_paths: Vec<String>,
    sql: String,
    limit: Option<usize>,
) -> Result<JsonValue, String> {
    session_rpc(
        DEFAULT_FEDERATED_SESSION_KEY,
        json!({
            "op": "query",
            "sql": sql,
            "maxRows": limit.unwrap_or(DEFAULT_PREVIEW_MAX_ROWS),
            "syncFiles": file_paths,
        }),
    )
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
                let res = session_rpc(
                    &skey,
                    json!({
                        "op": "mountFile",
                        "path": staged_str,
                        "preferredAlias": alias_hint,
                        "sourceKind": "s3",
                        "displaySource": display,
                        "ownedTempFile": true,
                    }),
                );
                if res.is_err() {
                    let _ = fs::remove_file(&staged_str);
                }
                res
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
        } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({
                "op": "mountFile",
                "path": path,
                "preferredAlias": preferred_alias,
                "sourceKind": source_kind,
                "displaySource": display_source,
                "sheetName": sheet_name,
                "ownedTempFile": owned_temp_file,
            }),
        ),
        DesktopFederatedOp::MountApiJson {
            session_id,
            name,
            json_body,
            display_source,
        } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({
                "op": "mountApiJson",
                "name": name,
                "jsonBody": json_body,
                "displaySource": display_source,
            }),
        ),
        DesktopFederatedOp::MountDbResult {
            session_id,
            name,
            columns,
            rows,
            display_source,
        } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({
                "op": "mountDbResult",
                "name": name,
                "columns": columns,
                "rows": rows,
                "displaySource": display_source,
            }),
        ),
        DesktopFederatedOp::Unmount { session_id, alias } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({ "op": "unmount", "alias": alias }),
        ),
        DesktopFederatedOp::Clear { session_id } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({ "op": "clear" }),
        ),
        DesktopFederatedOp::CloseSession { session_id } => {
            let closed =
                DuckdbPluginClient::global().close_session(resolve_session_key(session_id.as_deref()));
            Ok(json!({ "closed": closed }))
        }
        DesktopFederatedOp::ListTables { session_id } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({ "op": "listTables" }),
        ),
        DesktopFederatedOp::ListExcelSheets { path } => session_rpc(
            DEFAULT_FEDERATED_SESSION_KEY,
            json!({ "op": "listExcelSheets", "path": path.trim() }),
        ),
        DesktopFederatedOp::Query {
            session_id,
            sql,
            max_rows,
            sync_files,
        } => session_rpc(
            resolve_session_key(session_id.as_deref()),
            json!({
                "op": "query",
                "sql": sql,
                "maxRows": max_rows,
                "syncFiles": sync_files,
            }),
        ),
        DesktopFederatedOp::MountS3Object { .. } => unreachable!(),
    }
}
