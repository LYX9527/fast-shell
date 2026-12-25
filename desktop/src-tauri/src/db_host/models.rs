//! Database Session Models, Draft Schemas, and Engine Backends.

use crate::sql_wire::{
    DbColumnInfo, DbObjectEntry, SqlConnectParams, SqlEngineProcess,
};
use crate::terminal_ssh::EphemeralTunnel;
use rusqlite::Connection as SqliteConn;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::AtomicU32;
use std::sync::{Arc, Mutex as StdMutex};
use tokio::sync::Mutex;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbSessionSummary {
    pub session_id: u64,
    pub profile_id: String,
    pub engine: String,
    pub database: String,
    pub read_only: bool,
    pub tunneled: bool,
    pub address_display: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateTableColumnDraft {
    pub name: String,
    pub data_type: String,
    pub nullable: bool,
    pub primary_key: bool,
    pub auto_increment: bool,
    #[serde(default)]
    pub default_expr: String,
    #[serde(default)]
    pub comment: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateTableIndexDraft {
    pub name: String,
    pub columns: Vec<String>,
    pub unique: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateTableDraft {
    #[serde(default)]
    pub schema: String,
    pub table_name: String,
    #[serde(default)]
    pub comment: String,
    pub columns: Vec<CreateTableColumnDraft>,
    #[serde(default)]
    pub indexes: Vec<CreateTableIndexDraft>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbUserAccount {
    pub username: String,
    pub host: String,
    pub superuser: bool,
    pub can_login: bool,
    pub roles_or_grants: String,
}

pub(crate) struct SqliteSnapshot {
    pub(crate) table_name: String,
    pub(crate) columns: Vec<DbColumnInfo>,
    pub(crate) rowids: Vec<Option<i64>>,
}

pub(crate) struct SqliteBackend {
    pub(crate) file_path: String,
    pub(crate) read_only: bool,
    pub(crate) objects: Vec<DbObjectEntry>,
    pub(crate) snapshots: HashMap<u32, SqliteSnapshot>,
    pub(crate) tx_conn: Option<SqliteConn>,
}

pub(crate) struct ClickHouseBackend {
    pub(crate) base_url: String,
    pub(crate) database: StdMutex<String>,
    pub(crate) user: String,
    pub(crate) password: String,
    pub(crate) client: reqwest::Client,
    pub(crate) objects: StdMutex<Vec<DbObjectEntry>>,
    pub(crate) active_abort: StdMutex<Option<tokio::task::AbortHandle>>,
}

pub(crate) struct PluginSqlBackend {
    pub(crate) process: Arc<SqlEngineProcess>,
    pub(crate) browse_lane: Mutex<u32>,
    pub(crate) query_lane: Mutex<u32>,
    pub(crate) query_lane_id: AtomicU32,
    pub(crate) active_query_req_id: Arc<AtomicU32>,
    pub(crate) in_manual_tx: std::sync::atomic::AtomicBool,
    pub(crate) connect_params: Mutex<SqlConnectParams>,
}

pub(crate) enum SessionBackend {
    Sqlite(StdMutex<SqliteBackend>),
    ClickHouse(ClickHouseBackend),
    Plugin(PluginSqlBackend),
}

pub(crate) struct DbSessionEntry {
    pub(crate) summary: StdMutex<DbSessionSummary>,
    pub(crate) backend: SessionBackend,
    pub(crate) _tunnel: Option<EphemeralTunnel>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct AdminUserFlags {
    pub superuser: bool,
    pub createdb: bool,
    pub createrole: bool,
    pub with_grant_option: bool,
}
