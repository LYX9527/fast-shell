//! Database Workbench Commands (All 9 SQL Engines, Transactions, Data Transfer, Structure, Process Monitor, AI Schema & Admin).

use crate::db_host::{
    AdminUserFlags, CreateTableDraft, DbSessionSummary, DbUserAccount,
};
use crate::sql_wire::{
    BatchCellEditItem, DbColumnInfo, DbDdlInfo, DbFilterRule, DbObjectEntry, DbQueryResult,
    DbSortRule, DbTablePage, InsertColumnAssignment,
};
use crate::vault::ConnectionProfile;
use crate::AppState;
use tauri::State;

// ============================================================================
// Database Workbench Commands (All 9 SQL Engines + Batch Mutations + Admin)
// ============================================================================

#[tauri::command]
pub(crate) async fn db_connect(
    state: State<'_, AppState>,
    profile_id: String,
    password_override: Option<String>,
) -> Result<DbSessionSummary, String> {
    let profiles = state.store.load_profiles();
    let profile = profiles
        .iter()
        .find(|p| p.id == profile_id)
        .ok_or_else(|| "Database connection profile not found".to_string())?;
    state
        .db
        .connect_with_k8s(
            profile,
            password_override,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
pub(crate) async fn db_test_connection(
    state: State<'_, AppState>,
    profile: ConnectionProfile,
    password_override: Option<String>,
) -> Result<String, String> {
    let summary = state
        .db
        .connect_with_k8s(
            &profile,
            password_override,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await?;
    let _ = state.db.disconnect(summary.session_id).await;
    Ok(summary.address_display)
}

#[tauri::command]
pub(crate) async fn db_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.db.disconnect(session_id).await
}

#[tauri::command]
pub(crate) async fn db_toggle_sqlite_writable(
    state: State<'_, AppState>,
    session_id: u64,
    writable: bool,
) -> Result<DbSessionSummary, String> {
    state.db.toggle_sqlite_writable(session_id, writable).await
}

#[tauri::command]
pub(crate) async fn db_switch_database(
    state: State<'_, AppState>,
    session_id: u64,
    database: String,
) -> Result<DbSessionSummary, String> {
    state.db.switch_database(session_id, database).await
}

#[tauri::command]
pub(crate) async fn db_list_databases(state: State<'_, AppState>, session_id: u64) -> Result<Vec<String>, String> {
    state.db.list_databases(session_id).await
}

#[tauri::command]
pub(crate) async fn db_list_objects(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Vec<DbObjectEntry>, String> {
    state.db.list_objects(session_id).await
}

#[tauri::command]
pub(crate) async fn db_get_columns(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
) -> Result<Vec<DbColumnInfo>, String> {
    state.db.get_columns(session_id, handle).await
}

#[tauri::command]
pub(crate) async fn db_get_ddl(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
) -> Result<DbDdlInfo, String> {
    state.db.get_ddl(session_id, handle).await
}

#[tauri::command]
pub(crate) async fn db_fetch_table_data(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
    offset: i32,
    limit: i32,
    match_any: bool,
    filters: Vec<DbFilterRule>,
    sorts: Vec<DbSortRule>,
) -> Result<DbTablePage, String> {
    state
        .db
        .fetch_table_data(session_id, handle, offset, limit, match_any, filters, sorts)
        .await
}

#[derive(Debug, serde::Deserialize)]
#[serde(untagged)]
pub(crate) enum FlexibleSessionId {
    Num(u64),
    Str(String),
}

impl FlexibleSessionId {
    pub(crate) fn into_u64(self) -> Result<u64, String> {
        match self {
            Self::Num(n) => Ok(n),
            Self::Str(s) => s
                .trim()
                .parse::<u64>()
                .map_err(|_| format!("Invalid sessionId '{s}'")),
        }
    }
}

#[tauri::command]
pub(crate) async fn db_execute_sql(
    state: State<'_, AppState>,
    session_id: u64,
    sql: String,
) -> Result<DbQueryResult, String> {
    state.db.execute_sql(session_id, sql).await
}

#[tauri::command]
pub(crate) async fn db_cancel_query(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
) -> Result<(), String> {
    state.db.cancel_query(session_id.into_u64()?).await
}

#[tauri::command]
pub(crate) async fn db_mutate_cell(
    state: State<'_, AppState>,
    session_id: u64,
    snapshot_id: u32,
    row_index: i32,
    col_index: i32,
    is_null: bool,
    value: String,
    apply: bool,
) -> Result<(String, i64), String> {
    state
        .db
        .mutate_cell(session_id, snapshot_id, row_index, col_index, is_null, value, apply)
        .await
}

#[tauri::command]
pub(crate) async fn db_mutate_batch_edit(
    state: State<'_, AppState>,
    session_id: u64,
    snapshot_id: u32,
    edits: Vec<BatchCellEditItem>,
    apply: bool,
) -> Result<(String, i64), String> {
    state
        .db
        .mutate_batch_edit(session_id, snapshot_id, edits, apply)
        .await
}

#[tauri::command]
pub(crate) async fn db_mutate_insert(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
    cols: Vec<InsertColumnAssignment>,
    apply: bool,
) -> Result<(String, i64), String> {
    state.db.mutate_insert(session_id, handle, cols, apply).await
}

#[tauri::command]
pub(crate) async fn db_mutate_batch_insert(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
    rows: Vec<Vec<InsertColumnAssignment>>,
    apply: bool,
) -> Result<(String, i64), String> {
    state
        .db
        .mutate_batch_insert(session_id, handle, rows, apply)
        .await
}

#[tauri::command]
pub(crate) async fn db_mutate_delete(
    state: State<'_, AppState>,
    session_id: u64,
    snapshot_id: u32,
    row_indices: Vec<i32>,
    apply: bool,
) -> Result<(String, i64), String> {
    state
        .db
        .mutate_delete(session_id, snapshot_id, row_indices, apply)
        .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_admin_database(
    state: State<'_, AppState>,
    session_id: u64,
    action: String,
    db_name: String,
    charset: Option<String>,
    collation: Option<String>,
    owner: Option<String>,
    new_name: Option<String>,
    apply: Option<bool>,
) -> Result<String, String> {
    state
        .db
        .admin_database_ddl(
            session_id,
            &action,
            &db_name,
            charset.as_deref().unwrap_or(""),
            collation.as_deref().unwrap_or(""),
            owner.as_deref(),
            new_name.as_deref(),
            apply.unwrap_or(true),
        )
        .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_catalog_admin(
    state: State<'_, AppState>,
    session_id: u64,
    action: String,
    db_name: String,
    charset: Option<String>,
    collation: Option<String>,
    owner: Option<String>,
    new_name: Option<String>,
    apply: Option<bool>,
) -> Result<String, String> {
    state
        .db
        .admin_database_ddl(
            session_id,
            &action,
            &db_name,
            charset.as_deref().unwrap_or(""),
            collation.as_deref().unwrap_or(""),
            owner.as_deref(),
            new_name.as_deref(),
            apply.unwrap_or(true),
        )
        .await
}

#[tauri::command]
pub(crate) async fn db_list_users(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Vec<DbUserAccount>, String> {
    state.db.list_users(session_id).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_admin_user(
    state: State<'_, AppState>,
    session_id: u64,
    action: String,
    username: String,
    host: Option<String>,
    password: Option<String>,
    privilege: Option<String>,
    target_db: Option<String>,
    superuser: Option<bool>,
    createdb: Option<bool>,
    createrole: Option<bool>,
    with_grant_option: Option<bool>,
    apply: Option<bool>,
) -> Result<String, String> {
    state
        .db
        .admin_user_ddl(
            session_id,
            &action,
            &username,
            host.as_deref().unwrap_or("%"),
            password.as_deref().unwrap_or(""),
            privilege.as_deref().unwrap_or(""),
            target_db.as_deref().unwrap_or("*"),
            AdminUserFlags {
                superuser: superuser.unwrap_or(false),
                createdb: createdb.unwrap_or(false),
                createrole: createrole.unwrap_or(false),
                with_grant_option: with_grant_option.unwrap_or(false),
            },
            apply.unwrap_or(true),
        )
        .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_create_user(
    state: State<'_, AppState>,
    session_id: u64,
    action: Option<String>,
    username: String,
    host: Option<String>,
    password: Option<String>,
    privilege: Option<String>,
    target_db: Option<String>,
    superuser: Option<bool>,
    createdb: Option<bool>,
    createrole: Option<bool>,
    with_grant_option: Option<bool>,
    apply: Option<bool>,
) -> Result<String, String> {
    state
        .db
        .admin_user_ddl(
            session_id,
            action.as_deref().unwrap_or("create"),
            &username,
            host.as_deref().unwrap_or("%"),
            password.as_deref().unwrap_or(""),
            privilege.as_deref().unwrap_or(""),
            target_db.as_deref().unwrap_or("*"),
            AdminUserFlags {
                superuser: superuser.unwrap_or(false),
                createdb: createdb.unwrap_or(false),
                createrole: createrole.unwrap_or(false),
                with_grant_option: with_grant_option.unwrap_or(false),
            },
            apply.unwrap_or(true),
        )
        .await
}

#[tauri::command]
pub(crate) async fn db_create_table(
    state: State<'_, AppState>,
    session_id: u64,
    draft: CreateTableDraft,
    apply: bool,
) -> Result<String, String> {
    state.db.create_table_ddl(session_id, draft, apply).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_admin_table(
    state: State<'_, AppState>,
    session_id: u64,
    action: String,
    schema: String,
    table_name: String,
    extra: String,
    col_type: String,
    nullable: bool,
    apply: bool,
) -> Result<String, String> {
    state
        .db
        .admin_table_ddl(
            session_id,
            &action,
            &schema,
            &table_name,
            &extra,
            &col_type,
            nullable,
            apply,
        )
        .await
}

#[tauri::command]
pub(crate) async fn db_execute_sql_ex(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    sql: String,
    max_rows: Option<u32>,
    offset: Option<u32>,
) -> Result<DbQueryResult, String> {
    state
        .db
        .execute_sql_ex(session_id.into_u64()?, sql, max_rows, offset)
        .await
}

#[tauri::command]
pub(crate) async fn db_tx_control(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    action: String,
) -> Result<serde_json::Value, String> {
    state.db.tx_control(session_id.into_u64()?, action).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_export_data(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    dest_path: String,
    format: String,
    table_schema: Option<String>,
    table_name: Option<String>,
    sql: Option<String>,
    max_rows: Option<u64>,
) -> Result<serde_json::Value, String> {
    state
        .db
        .export_data(
            session_id.into_u64()?,
            dest_path,
            format,
            table_schema,
            table_name,
            sql,
            max_rows,
        )
        .await
}

#[tauri::command]
pub(crate) async fn db_run_sql_file(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    file_path: String,
    continue_on_error: bool,
) -> Result<serde_json::Value, String> {
    state
        .db
        .run_sql_file(session_id.into_u64()?, file_path, continue_on_error)
        .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn db_import_data(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    file_path: String,
    format: String,
    schema: Option<String>,
    table: String,
    has_header: bool,
    null_tokens: Option<Vec<String>>,
) -> Result<serde_json::Value, String> {
    state
        .db
        .import_data(
            session_id.into_u64()?,
            file_path,
            format,
            schema,
            table,
            has_header,
            null_tokens,
        )
        .await
}

#[tauri::command]
pub(crate) async fn db_get_table_structure(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    handle: Option<u32>,
    schema: Option<String>,
    table: Option<String>,
) -> Result<serde_json::Value, String> {
    state
        .db
        .get_table_structure(session_id.into_u64()?, handle, schema, table)
        .await
}

#[tauri::command]
pub(crate) async fn db_manage_index_or_fk(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    req: serde_json::Value,
) -> Result<String, String> {
    state
        .db
        .manage_index_or_fk(session_id.into_u64()?, req)
        .await
}

#[tauri::command]
pub(crate) async fn db_list_processes(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
) -> Result<serde_json::Value, String> {
    state.db.list_processes(session_id.into_u64()?).await
}

#[tauri::command]
pub(crate) async fn db_kill_process(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    id: String,
    query_only: bool,
) -> Result<serde_json::Value, String> {
    state
        .db
        .kill_process(session_id.into_u64()?, id, query_only)
        .await
}

#[tauri::command]
pub(crate) async fn db_ai_schema_universal(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
) -> Result<serde_json::Value, String> {
    state.db.ai_schema_universal(session_id.into_u64()?).await
}

#[tauri::command]
pub(crate) async fn db_ai_sample_universal(
    state: State<'_, AppState>,
    session_id: FlexibleSessionId,
    schema: Option<String>,
    table: String,
    columns: Vec<String>,
    sample_limit: Option<u32>,
) -> Result<serde_json::Value, String> {
    state
        .db
        .ai_sample_universal(session_id.into_u64()?, schema, table, columns, sample_limit)
        .await
}
