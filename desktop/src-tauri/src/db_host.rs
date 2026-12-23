//! Unified Database Session Host supporting all 9 SQL engines:
//! - Built-in zero-plugin SQLite (`rusqlite` bundled, read-only protection + live unlock, full snapshot & batch mutations)
//! - Built-in zero-plugin ClickHouse (`reqwest` HTTP/HTTPS + custom CA)
//! - 7 relational engines via `fastshell-plugin-sql` (`DataPluginWire` v4):
//!   PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, DM8 (达梦), KingbaseES (人大金仓)
//! Plus Database CRUD, User & Privilege Management, and Visual Create Table / Column CRUD.

use crate::sql_wire::{
    parse_first_pem_cert_der, BatchCellEditItem, DbCell, DbColumnInfo, DbDdlInfo, DbFilterRule,
    DbObjectEntry, DbQueryResult, DbSortRule, DbTablePage, InsertColumnAssignment,
    SqlConnectParams, SqlEngineProcess, SqlPluginBrokerPool, TLS_AUTOMATIC, TLS_LOOPBACK_PLAIN,
    TLS_MYSQL_ENCRYPT_ONLY, TLS_VERIFY,
};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use rusqlite::{types::ValueRef, Connection as SqliteConn, OpenFlags};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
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

struct SqliteSnapshot {
    table_name: String,
    columns: Vec<DbColumnInfo>,
    rowids: Vec<Option<i64>>,
}

struct SqliteBackend {
    file_path: String,
    read_only: bool,
    objects: Vec<DbObjectEntry>,
    snapshots: HashMap<u32, SqliteSnapshot>,
}

struct ClickHouseBackend {
    base_url: String,
    database: String,
    user: String,
    password: String,
    client: reqwest::Client,
    objects: StdMutex<Vec<DbObjectEntry>>,
}

struct PluginSqlBackend {
    process: Arc<SqlEngineProcess>,
    browse_lane: u32,
    query_lane: u32,
    connect_params: SqlConnectParams,
}

enum SessionBackend {
    Sqlite(StdMutex<SqliteBackend>),
    ClickHouse(ClickHouseBackend),
    Plugin(Mutex<PluginSqlBackend>),
}

struct DbSessionEntry {
    summary: StdMutex<DbSessionSummary>,
    backend: SessionBackend,
    _tunnel: Option<EphemeralTunnel>,
}

pub struct DatabaseHost {
    broker_pool: SqlPluginBrokerPool,
    sessions: Mutex<HashMap<u64, Arc<DbSessionEntry>>>,
    next_session_id: AtomicU64,
    next_sqlite_snap: AtomicU32,
}

impl DatabaseHost {
    pub fn new() -> Self {
        Self {
            broker_pool: SqlPluginBrokerPool::new(),
            sessions: Mutex::new(HashMap::new()),
            next_session_id: AtomicU64::new(1),
            next_sqlite_snap: AtomicU32::new(1),
        }
    }

    async fn get_session(&self, session_id: u64) -> Result<Arc<DbSessionEntry>, String> {
        self.sessions
            .lock()
            .await
            .get(&session_id)
            .cloned()
            .ok_or_else(|| "Database session is not connected".to_string())
    }

    pub async fn connect(
        &self,
        profile: &ConnectionProfile,
        password_override: Option<String>,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<DbSessionSummary, String> {
        let engine = profile.engine.trim().to_ascii_lowercase();
        let password = match password_override.filter(|s| !s.is_empty()) {
            Some(pw) => pw,
            None => SecretVault::get(&format!("profile:{}:password", profile.id))
                .ok()
                .flatten()
                .unwrap_or_default(),
        };

        let session_id = self.next_session_id.fetch_add(1, Ordering::Relaxed);

        if engine == "sqlite" {
            let path = if !profile.file_path.trim().is_empty() {
                profile.file_path.trim().to_string()
            } else {
                profile.database.trim().to_string()
            };
            if path.is_empty() {
                return Err("SQLite file path is required".to_string());
            }
            let rw_opt = profile
                .options
                .get("readWrite")
                .is_some_and(|v| v == "true" || v == "1");
            let read_only = !rw_opt;
            // Verify SQLite opens cleanly
            let _conn = open_sqlite_conn(&path, read_only)?;
            let summary = DbSessionSummary {
                session_id,
                profile_id: profile.id.clone(),
                engine: "sqlite".into(),
                database: std::path::Path::new(&path)
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| path.clone()),
                read_only,
                tunneled: false,
                address_display: path.clone(),
            };
            let entry = Arc::new(DbSessionEntry {
                summary: StdMutex::new(summary.clone()),
                backend: SessionBackend::Sqlite(StdMutex::new(SqliteBackend {
                    file_path: path,
                    read_only,
                    objects: Vec::new(),
                    snapshots: HashMap::new(),
                })),
                _tunnel: None,
            });
            self.sessions.lock().await.insert(session_id, entry);
            return Ok(summary);
        }

        let default_port = default_port_for_engine(&engine);
        let remote_host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let remote_port = if profile.port == 0 {
            default_port
        } else {
            profile.port
        };

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port, sni_override) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &remote_host, remote_port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp, remote_host.clone())
        } else {
            (remote_host.clone(), remote_port, String::new())
        };

        if engine == "clickhouse" {
            let use_https = matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly")
                || remote_port == 8443
                || remote_port == 9440;
            let scheme = if use_https { "https" } else { "http" };
            let base_url = format!("{scheme}://{dial_host}:{dial_port}");
            let mut builder = reqwest::Client::builder().timeout(std::time::Duration::from_secs(45));
            if !profile.ca_pem.trim().is_empty() {
                let cert = reqwest::Certificate::from_pem(profile.ca_pem.as_bytes())
                    .map_err(|e| format!("Invalid ClickHouse custom CA PEM: {e}"))?;
                builder = builder.add_root_certificate(cert);
            }
            let client = builder.build().map_err(|e| e.to_string())?;
            let db_name = if profile.database.trim().is_empty() {
                "default".to_string()
            } else {
                profile.database.trim().to_string()
            };
            let ch = ClickHouseBackend {
                base_url,
                database: db_name.clone(),
                user: if profile.user.trim().is_empty() {
                    "default".to_string()
                } else {
                    profile.user.trim().to_string()
                },
                password,
                client,
                objects: StdMutex::new(Vec::new()),
            };
            // Ping ClickHouse
            ch.raw_query("SELECT 1 FORMAT TabSeparated").await?;
            let summary = DbSessionSummary {
                session_id,
                profile_id: profile.id.clone(),
                engine: "clickhouse".into(),
                database: db_name,
                read_only: false,
                tunneled: tunnel.is_some(),
                address_display: format!("{remote_host}:{remote_port}"),
            };
            let entry = Arc::new(DbSessionEntry {
                summary: StdMutex::new(summary.clone()),
                backend: SessionBackend::ClickHouse(ch),
                _tunnel: tunnel,
            });
            self.sessions.lock().await.insert(session_id, entry);
            return Ok(summary);
        }

        // Relational plugin engines: postgres, mysql, mariadb, sqlserver, oracle, dm, kingbase
        if !matches!(
            engine.as_str(),
            "postgres" | "mysql" | "mariadb" | "sqlserver" | "oracle" | "dm" | "kingbase"
        ) {
            return Err(format!("Unsupported database engine: {engine}"));
        }

        let tls_mode = match profile.tls_mode.as_str() {
            "verify" => TLS_VERIFY,
            "plain" => TLS_LOOPBACK_PLAIN,
            "encryptOnly" => TLS_MYSQL_ENCRYPT_ONLY,
            _ => TLS_AUTOMATIC,
        };
        let custom_ca_der = parse_first_pem_cert_der(&profile.ca_pem)?;
        let effective_tls = if custom_ca_der.is_some() {
            TLS_VERIFY
        } else {
            tls_mode
        };

        let params = SqlConnectParams {
            host: dial_host,
            port: dial_port,
            database: profile.database.trim().to_string(),
            user: profile.user.trim().to_string(),
            password,
            tls_mode: effective_tls,
            custom_ca_der,
            tls_server_name: if effective_tls == TLS_VERIFY {
                sni_override
            } else {
                String::new()
            },
        };

        let proc = self.broker_pool.get_or_spawn(&engine).await?;
        let browse_lane = proc.allocate_lane();
        let query_lane = proc.allocate_lane();

        proc.connect_lane(browse_lane, &params).await?;
        if let Err(e) = proc.connect_lane(query_lane, &params).await {
            proc.send_close_lane(browse_lane).await;
            return Err(e);
        }

        let summary = DbSessionSummary {
            session_id,
            profile_id: profile.id.clone(),
            engine: engine.clone(),
            database: params.database.clone(),
            read_only: false,
            tunneled: tunnel.is_some(),
            address_display: format!("{remote_host}:{remote_port}"),
        };
        let entry = Arc::new(DbSessionEntry {
            summary: StdMutex::new(summary.clone()),
            backend: SessionBackend::Plugin(Mutex::new(PluginSqlBackend {
                process: proc,
                browse_lane,
                query_lane,
                connect_params: params,
            })),
            _tunnel: tunnel,
        });
        self.sessions.lock().await.insert(session_id, entry);
        Ok(summary)
    }

    pub async fn disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(entry) = self.sessions.lock().await.remove(&session_id) {
            if let SessionBackend::Plugin(ref p) = entry.backend {
                let guard = p.lock().await;
                guard.process.send_close_lane(guard.browse_lane).await;
                guard.process.send_close_lane(guard.query_lane).await;
            }
        }
        Ok(())
    }

    pub async fn toggle_sqlite_writable(&self, session_id: u64, writable: bool) -> Result<DbSessionSummary, String> {
        let entry = self.get_session(session_id).await?;
        let SessionBackend::Sqlite(ref sq) = entry.backend else {
            return Err("Read-only lock toggle applies only to SQLite files".into());
        };
        {
            let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
            let _ = open_sqlite_conn(&guard.file_path, !writable)?;
            guard.read_only = !writable;
            guard.snapshots.clear();
        }
        let mut sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
        sum.read_only = !writable;
        Ok(sum.clone())
    }

    pub async fn switch_database(&self, session_id: u64, database: String) -> Result<DbSessionSummary, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) => Err("SQLite uses a single database file per connection".into()),
            SessionBackend::ClickHouse(ch) => {
                // Verify target database exists
                let check_sql = format!(
                    "SELECT name FROM system.databases WHERE name = {} FORMAT TabSeparated",
                    quote_sql_literal(&database)
                );
                let out = ch.raw_query(&check_sql).await?;
                if out.trim().is_empty() {
                    return Err(format!("Database '{database}' does not exist"));
                }
                let mut sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
                sum.database = database;
                Ok(sum.clone())
            }
            SessionBackend::Plugin(p) => {
                let mut guard = p.lock().await;
                let mut new_params = guard.connect_params.clone();
                new_params.database = database.clone();

                let new_browse = guard.process.allocate_lane();
                let new_query = guard.process.allocate_lane();
                guard.process.connect_lane(new_browse, &new_params).await?;
                if let Err(e) = guard.process.connect_lane(new_query, &new_params).await {
                    guard.process.send_close_lane(new_browse).await;
                    return Err(e);
                }
                let old_browse = guard.browse_lane;
                let old_query = guard.query_lane;
                guard.browse_lane = new_browse;
                guard.query_lane = new_query;
                guard.connect_params = new_params;
                guard.process.send_close_lane(old_browse).await;
                guard.process.send_close_lane(old_query).await;

                let mut sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
                sum.database = database;
                Ok(sum.clone())
            }
        }
    }

    pub async fn list_databases(&self, session_id: u64) -> Result<Vec<String>, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) => {
                let sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
                Ok(vec![sum.database.clone()])
            }
            SessionBackend::ClickHouse(ch) => {
                let out = ch.raw_query("SHOW DATABASES FORMAT TabSeparated").await?;
                Ok(out
                    .lines()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect())
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard.process.list_databases(guard.browse_lane).await
            }
        }
    }

    pub async fn list_objects(&self, session_id: u64) -> Result<Vec<DbObjectEntry>, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let mut stmt = conn
                    .prepare(
                        "SELECT name, UPPER(type) FROM sqlite_master
                         WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
                         ORDER BY CASE WHEN type = 'table' THEN 0 ELSE 1 END, name",
                    )
                    .map_err(|e| e.to_string())?;
                let rows = stmt
                    .query_map([], |row| {
                        Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                    })
                    .map_err(|e| e.to_string())?;
                let mut objs = Vec::new();
                for (idx, item) in rows.enumerate() {
                    let (name, kind) = item.map_err(|e| e.to_string())?;
                    objs.push(DbObjectEntry {
                        handle: idx as i32,
                        catalog: "main".into(),
                        schema: String::new(),
                        name,
                        object_type: kind,
                        comment: String::new(),
                    });
                }
                guard.objects = objs.clone();
                Ok(objs)
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let sql = format!(
                    "SELECT name, engine, comment FROM system.tables WHERE database = {} ORDER BY name FORMAT JSONCompact",
                    quote_sql_literal(&active_db)
                );
                let res = ch.query_json_compact(&sql, &active_db).await?;
                let mut objs = Vec::with_capacity(res.rows.len());
                for (idx, r) in res.rows.iter().enumerate() {
                    if r.len() >= 3 {
                        let eng = r[1].value.to_ascii_uppercase();
                        let otype = if eng.contains("VIEW") { "VIEW" } else { "TABLE" };
                        objs.push(DbObjectEntry {
                            handle: idx as i32,
                            catalog: active_db.clone(),
                            schema: active_db.clone(),
                            name: r[0].value.clone(),
                            object_type: otype.into(),
                            comment: r[2].value.clone(),
                        });
                    }
                }
                *ch.objects.lock().unwrap_or_else(|e| e.into_inner()) = objs.clone();
                Ok(objs)
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard.process.list_objects(guard.browse_lane).await
            }
        }
    }

    pub async fn get_columns(&self, session_id: u64, handle: i32) -> Result<Vec<DbColumnInfo>, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let obj = guard
                    .objects
                    .get(handle as usize)
                    .ok_or_else(|| "SQLite object handle out of date; refresh object tree".to_string())?;
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                read_sqlite_columns(&conn, &obj.name)
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let sql = format!(
                    "SELECT name, type, position, comment FROM system.columns WHERE database = {} AND table = {} ORDER BY position FORMAT JSONCompact",
                    quote_sql_literal(&obj.schema),
                    quote_sql_literal(&obj.name)
                );
                let res = ch.query_json_compact(&sql, &obj.schema).await?;
                let mut cols = Vec::with_capacity(res.rows.len());
                for r in res.rows {
                    if r.len() >= 4 {
                        let dt = r[1].value.clone();
                        cols.push(DbColumnInfo {
                            name: r[0].value.clone(),
                            nullable: dt.starts_with("Nullable("),
                            data_type: dt,
                            position: r[2].value.parse::<i32>().unwrap_or(0),
                            comment: r[3].value.clone(),
                        });
                    }
                }
                Ok(cols)
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard.process.get_columns(guard.browse_lane, handle).await
            }
        }
    }

    pub async fn get_ddl(&self, session_id: u64, handle: i32) -> Result<DbDdlInfo, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let obj = guard
                    .objects
                    .get(handle as usize)
                    .ok_or_else(|| "SQLite object handle out of date".to_string())?;
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let ddl: String = conn
                    .query_row(
                        "SELECT COALESCE(sql, '') FROM sqlite_master WHERE name = ?1",
                        [&obj.name],
                        |r| r.get(0),
                    )
                    .map_err(|e| e.to_string())?;
                Ok(DbDdlInfo {
                    ddl: if ddl.ends_with(';') { ddl } else { format!("{ddl};") },
                    approximate: false,
                    truncated: false,
                })
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let sql = format!(
                    "SHOW CREATE TABLE {}.{} FORMAT TabSeparatedRaw",
                    quote_ident("clickhouse", &obj.schema),
                    quote_ident("clickhouse", &obj.name)
                );
                let ddl = ch.raw_query(&sql).await?;
                Ok(DbDdlInfo {
                    ddl: ddl.trim().to_string(),
                    approximate: false,
                    truncated: false,
                })
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard.process.get_ddl(guard.browse_lane, handle).await
            }
        }
    }

    pub async fn fetch_table_data(
        &self,
        session_id: u64,
        handle: i32,
        offset: i32,
        limit: i32,
        match_any: bool,
        filters: Vec<DbFilterRule>,
        sorts: Vec<DbSortRule>,
    ) -> Result<DbTablePage, String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                let obj = guard
                    .objects
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "SQLite object handle out of date".to_string())?;
                let is_table = obj.object_type == "TABLE";
                let writable = is_table && !guard.read_only;
                let conn = open_sqlite_conn(&guard.file_path, true)?;
                let cols = read_sqlite_columns(&conn, &obj.name)?;
                if cols.is_empty() {
                    return Err("Table has no columns".into());
                }

                // Check if rowid is available on this SQLite table
                let has_rowid = is_table
                    && conn
                        .prepare(&format!(
                            "SELECT rowid FROM {} LIMIT 0",
                            quote_ident("sqlite", &obj.name)
                        ))
                        .is_ok();

                let col_idents: Vec<String> = cols
                    .iter()
                    .map(|c| quote_ident("sqlite", &c.name))
                    .collect();
                let where_sql = build_adhoc_where("sqlite", &cols, &filters, match_any)?;
                let order_sql = build_adhoc_order("sqlite", &cols, &sorts)?;
                let page_limit = limit.clamp(1, 200);
                let page_offset = offset.clamp(0, 1_000_000);

                let display_sql = format!(
                    "SELECT {} FROM {}{}{} LIMIT {} OFFSET {}",
                    col_idents.join(", "),
                    quote_ident("sqlite", &obj.name),
                    where_sql,
                    order_sql,
                    page_limit + 1,
                    page_offset
                );
                let exec_sql = if has_rowid {
                    format!(
                        "SELECT rowid, {} FROM {}{}{} LIMIT {} OFFSET {}",
                        col_idents.join(", "),
                        quote_ident("sqlite", &obj.name),
                        where_sql,
                        order_sql,
                        page_limit + 1,
                        page_offset
                    )
                } else {
                    display_sql.clone()
                };

                let mut stmt = conn.prepare(&exec_sql).map_err(|e| e.to_string())?;
                let mut rows_iter = stmt.query([]).map_err(|e| e.to_string())?;
                let mut out_rows = Vec::new();
                let mut rowids = Vec::new();
                let mut more = false;

                while let Some(r) = rows_iter.next().map_err(|e| e.to_string())? {
                    if out_rows.len() == page_limit as usize {
                        more = true;
                        break;
                    }
                    let start_col = if has_rowid {
                        let rid = match r.get_ref(0).map_err(|e| e.to_string())? {
                            ValueRef::Integer(v) => Some(v),
                            _ => None,
                        };
                        rowids.push(rid);
                        1
                    } else {
                        rowids.push(None);
                        0
                    };
                    let mut cells = Vec::with_capacity(cols.len());
                    for idx in 0..cols.len() {
                        cells.push(sqlite_value_to_cell(
                            r.get_ref(start_col + idx).map_err(|e| e.to_string())?,
                        ));
                    }
                    out_rows.push(cells);
                }

                let snap_id = if writable && has_rowid {
                    let id = self.next_sqlite_snap.fetch_add(1, Ordering::Relaxed);
                    guard.snapshots.insert(
                        id,
                        SqliteSnapshot {
                            table_name: obj.name.clone(),
                            columns: cols.clone(),
                            rowids: rowids.clone(),
                        },
                    );
                    if guard.snapshots.len() > 16 {
                        if let Some(&first_k) = guard.snapshots.keys().next() {
                            guard.snapshots.remove(&first_k);
                        }
                    }
                    id
                } else {
                    0
                };

                let can_edit = snap_id != 0;
                let editable_columns = vec![can_edit; cols.len()];
                let editable_cells = vec![vec![can_edit; cols.len()]; out_rows.len()];
                let insert_flags: Vec<u8> = if writable {
                    cols.iter()
                        .map(|c| {
                            let mut f = 1u8;
                            if c.nullable {
                                f |= 2 | 4;
                            } else {
                                f |= 4; // SQLite allows INTEGER PRIMARY KEY / DEFAULT omission
                            }
                            f
                        })
                        .collect()
                } else {
                    Vec::new()
                };
                let deletable_rows = if can_edit {
                    rowids.iter().map(|r| r.is_some()).collect()
                } else {
                    Vec::new()
                };

                Ok(DbTablePage {
                    snapshot_id: snap_id,
                    editable_columns,
                    editable_cells,
                    can_insert: writable,
                    insert_column_flags: insert_flags,
                    deletable_rows,
                    executed_sql: display_sql,
                    columns: cols.into_iter().map(|c| c.name).collect(),
                    rows: out_rows,
                    more,
                })
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let cols = self.get_columns(session_id, handle).await?;
                let col_idents: Vec<String> = cols
                    .iter()
                    .map(|c| quote_ident("clickhouse", &c.name))
                    .collect();
                let where_sql = build_adhoc_where("clickhouse", &cols, &filters, match_any)?;
                let order_sql = build_adhoc_order("clickhouse", &cols, &sorts)?;
                let page_limit = limit.clamp(1, 200);
                let page_offset = offset.clamp(0, 1_000_000);
                let display_sql = format!(
                    "SELECT {} FROM {}.{}{}{} LIMIT {} OFFSET {}",
                    col_idents.join(", "),
                    quote_ident("clickhouse", &obj.schema),
                    quote_ident("clickhouse", &obj.name),
                    where_sql,
                    order_sql,
                    page_limit + 1,
                    page_offset
                );
                let res = ch
                    .query_json_compact(&format!("{display_sql} FORMAT JSONCompact"), &obj.schema)
                    .await?;
                let mut rows = res.rows;
                let more = rows.len() > page_limit as usize;
                if more {
                    rows.truncate(page_limit as usize);
                }
                let is_table = obj.object_type == "TABLE";
                let ins_flags = if is_table {
                    vec![1 | 2 | 4; cols.len()]
                } else {
                    Vec::new()
                };
                Ok(DbTablePage {
                    snapshot_id: 0,
                    editable_columns: vec![false; cols.len()],
                    editable_cells: Vec::new(),
                    can_insert: is_table,
                    insert_column_flags: ins_flags,
                    deletable_rows: Vec::new(),
                    executed_sql: display_sql,
                    columns: res.columns,
                    rows,
                    more,
                })
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard
                    .process
                    .fetch_table_data(
                        guard.browse_lane,
                        handle,
                        offset,
                        limit,
                        match_any,
                        &filters,
                        &sorts,
                    )
                    .await
            }
        }
    }

    pub async fn execute_sql(&self, session_id: u64, sql: String) -> Result<DbQueryResult, String> {
        let trimmed = sql.trim();
        if trimmed.is_empty() {
            return Err("SQL statement cannot be empty".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let (path, read_only) = {
                    let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    (guard.file_path.clone(), guard.read_only)
                };
                let conn = open_sqlite_conn(&path, read_only)?;
                let mut stmt = conn.prepare(trimmed).map_err(|e| e.to_string())?;
                let col_count = stmt.column_count();
                if col_count > 0 {
                    let columns: Vec<String> = stmt
                        .column_names()
                        .into_iter()
                        .map(str::to_owned)
                        .collect();
                    let mut rows_iter = stmt.query([]).map_err(|e| e.to_string())?;
                    let mut out_rows = Vec::new();
                    let mut more = false;
                    while let Some(r) = rows_iter.next().map_err(|e| e.to_string())? {
                        if out_rows.len() == 500 {
                            more = true;
                            break;
                        }
                        let mut row = Vec::with_capacity(col_count);
                        for idx in 0..col_count {
                            row.push(sqlite_value_to_cell(
                                r.get_ref(idx).map_err(|e| e.to_string())?,
                            ));
                        }
                        out_rows.push(row);
                    }
                    Ok(DbQueryResult {
                        columns,
                        rows: out_rows,
                        more,
                        updates: -1,
                        executed_sql: trimmed.to_string(),
                    })
                } else {
                    drop(stmt);
                    let affected = conn.execute(trimmed, []).map_err(|e| e.to_string())?;
                    Ok(DbQueryResult {
                        columns: Vec::new(),
                        rows: Vec::new(),
                        more: false,
                        updates: affected as i64,
                        executed_sql: trimmed.to_string(),
                    })
                }
            }
            SessionBackend::ClickHouse(ch) => {
                let active_db = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .database
                    .clone();
                let upper = trimmed.trim_end_matches(';').trim().to_ascii_uppercase();
                let returns_rows = ["SELECT", "SHOW", "DESCRIBE", "DESC", "EXPLAIN", "WITH"]
                    .iter()
                    .any(|kw| upper.starts_with(kw));
                if returns_rows {
                    let clean = trimmed.trim_end_matches(';').trim();
                    let q = if upper.contains(" FORMAT ") {
                        clean.to_string()
                    } else {
                        format!("{clean} FORMAT JSONCompact")
                    };
                    let mut res = ch.query_json_compact(&q, &active_db).await?;
                    res.executed_sql = trimmed.to_string();
                    Ok(res)
                } else {
                    ch.raw_exec(trimmed.trim_end_matches(';'), &active_db).await?;
                    Ok(DbQueryResult {
                        columns: Vec::new(),
                        rows: Vec::new(),
                        more: false,
                        updates: 0,
                        executed_sql: trimmed.to_string(),
                    })
                }
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard.process.execute_sql(guard.query_lane, trimmed).await
            }
        }
    }

    pub async fn mutate_cell(
        &self,
        session_id: u64,
        snapshot_id: u32,
        row_index: i32,
        col_index: i32,
        is_null: bool,
        value: String,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) => {
                self.mutate_batch_edit(
                    session_id,
                    snapshot_id,
                    vec![BatchCellEditItem {
                        row_index,
                        col_index,
                        is_null,
                        value,
                    }],
                    apply,
                )
                .await
            }
            SessionBackend::ClickHouse(_) => {
                Err("ClickHouse uses columnar MergeTree mutations; use SQL Editor for ALTER TABLE ... UPDATE".into())
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard
                    .process
                    .mutate_cell(
                        guard.browse_lane,
                        snapshot_id,
                        row_index,
                        col_index,
                        is_null,
                        &value,
                        apply,
                    )
                    .await
            }
        }
    }

    pub async fn mutate_batch_edit(
        &self,
        session_id: u64,
        snapshot_id: u32,
        edits: Vec<BatchCellEditItem>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        if edits.is_empty() {
            return Err("No cell edits provided".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                if guard.read_only {
                    return Err("SQLite connection is locked in read-only mode".into());
                }
                let snap = guard
                    .snapshots
                    .get(&snapshot_id)
                    .ok_or_else(|| "Table snapshot expired; please refresh".to_string())?;

                let mut by_row: HashMap<usize, Vec<&BatchCellEditItem>> = HashMap::new();
                for e in &edits {
                    if e.row_index < 0 || e.col_index < 0 {
                        return Err("Invalid cell coordinate".into());
                    }
                    by_row.entry(e.row_index as usize).or_default().push(e);
                }

                let mut preview_lines = Vec::new();
                let mut row_indices: Vec<usize> = by_row.keys().copied().collect();
                row_indices.sort_unstable();

                for &r_idx in &row_indices {
                    let rowid = snap
                        .rowids
                        .get(r_idx)
                        .and_then(|x| *x)
                        .ok_or_else(|| "Row lacks SQLite rowid locator".to_string())?;
                    let items = &by_row[&r_idx];
                    let set_parts: Vec<String> = items
                        .iter()
                        .map(|it| {
                            let cname = snap
                                .columns
                                .get(it.col_index as usize)
                                .map(|c| quote_ident("sqlite", &c.name))
                                .unwrap_or_else(|| "?".into());
                            let val_disp = if it.is_null {
                                "NULL".into()
                            } else {
                                quote_sql_literal(&it.value)
                            };
                            format!("{cname} = {val_disp}")
                        })
                        .collect();
                    preview_lines.push(format!(
                        "UPDATE {} SET {} WHERE rowid = {};",
                        quote_ident("sqlite", &snap.table_name),
                        set_parts.join(", "),
                        rowid
                    ));
                }
                let preview_sql = preview_lines.join("\n");
                if !apply {
                    return Ok((preview_sql, 0));
                }

                let mut conn = open_sqlite_conn(&guard.file_path, false)?;
                let tx = conn.transaction().map_err(|e| e.to_string())?;
                for &r_idx in &row_indices {
                    let rowid = snap.rowids[r_idx].unwrap();
                    let items = &by_row[&r_idx];
                    let mut set_clauses = Vec::with_capacity(items.len());
                    let mut params: Vec<rusqlite::types::Value> = Vec::with_capacity(items.len() + 1);
                    for it in items {
                        let col = snap
                            .columns
                            .get(it.col_index as usize)
                            .ok_or("Column index out of range")?;
                        set_clauses.push(format!("{} = ?", quote_ident("sqlite", &col.name)));
                        if it.is_null {
                            params.push(rusqlite::types::Value::Null);
                        } else {
                            params.push(rusqlite::types::Value::Text(it.value.clone()));
                        }
                    }
                    params.push(rusqlite::types::Value::Integer(rowid));
                    let sql = format!(
                        "UPDATE {} SET {} WHERE rowid = ?",
                        quote_ident("sqlite", &snap.table_name),
                        set_clauses.join(", ")
                    );
                    let changed = tx
                        .execute(&sql, rusqlite::params_from_iter(params))
                        .map_err(|e| e.to_string())?;
                    if changed != 1 {
                        return Err("Edit conflict: row no longer exists".into());
                    }
                }
                tx.commit().map_err(|e| e.to_string())?;
                guard.snapshots.clear();
                Ok((preview_sql, edits.len() as i64))
            }
            SessionBackend::ClickHouse(_) => {
                Err("Direct cell batch editing is not supported on ClickHouse MergeTree tables".into())
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard
                    .process
                    .mutate_batch_edit(guard.browse_lane, snapshot_id, &edits, apply)
                    .await
            }
        }
    }

    pub async fn mutate_insert(
        &self,
        session_id: u64,
        handle: i32,
        cols: Vec<InsertColumnAssignment>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(_) | SessionBackend::ClickHouse(_) => {
                self.mutate_batch_insert(session_id, handle, vec![cols], apply)
                    .await
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard
                    .process
                    .mutate_insert(guard.browse_lane, handle, &cols, apply)
                    .await
            }
        }
    }

    pub async fn mutate_batch_insert(
        &self,
        session_id: u64,
        handle: i32,
        rows: Vec<Vec<InsertColumnAssignment>>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        if rows.is_empty() {
            return Err("No rows to insert".into());
        }
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let (file_path, read_only, obj_name) = {
                    let guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.read_only && apply {
                        return Err("SQLite connection is locked in read-only mode".into());
                    }
                    let obj = guard
                        .objects
                        .get(handle as usize)
                        .ok_or_else(|| "SQLite object handle out of date".to_string())?;
                    (guard.file_path.clone(), guard.read_only, obj.name.clone())
                };
                if read_only {
                    return Err("SQLite connection is locked in read-only mode".into());
                }
                let ro_conn = open_sqlite_conn(&file_path, true)?;
                let schema_cols = read_sqlite_columns(&ro_conn, &obj_name)?;
                drop(ro_conn);

                let mut preview = Vec::with_capacity(rows.len());
                for r in &rows {
                    if r.is_empty() {
                        preview.push(format!(
                            "INSERT INTO {} DEFAULT VALUES;",
                            quote_ident("sqlite", &obj_name)
                        ));
                    } else {
                        let cnames: Vec<String> = r
                            .iter()
                            .filter_map(|a| schema_cols.get(a.col_index as usize))
                            .map(|c| quote_ident("sqlite", &c.name))
                            .collect();
                        let vals: Vec<String> = r
                            .iter()
                            .map(|a| {
                                if a.is_null {
                                    "NULL".into()
                                } else {
                                    quote_sql_literal(&a.value)
                                }
                            })
                            .collect();
                        preview.push(format!(
                            "INSERT INTO {} ({}) VALUES ({});",
                            quote_ident("sqlite", &obj_name),
                            cnames.join(", "),
                            vals.join(", ")
                        ));
                    }
                }
                let preview_sql = preview.join("\n");
                if !apply {
                    return Ok((preview_sql, 0));
                }

                let mut conn = open_sqlite_conn(&file_path, false)?;
                let tx = conn.transaction().map_err(|e| e.to_string())?;
                for r in &rows {
                    if r.is_empty() {
                        let sql = format!(
                            "INSERT INTO {} DEFAULT VALUES",
                            quote_ident("sqlite", &obj_name)
                        );
                        tx.execute(&sql, []).map_err(|e| e.to_string())?;
                    } else {
                        let mut cnames = Vec::with_capacity(r.len());
                        let mut placeholders = Vec::with_capacity(r.len());
                        let mut params = Vec::with_capacity(r.len());
                        for a in r {
                            let col = schema_cols
                                .get(a.col_index as usize)
                                .ok_or("Column index out of range")?;
                            cnames.push(quote_ident("sqlite", &col.name));
                            placeholders.push("?");
                            if a.is_null {
                                params.push(rusqlite::types::Value::Null);
                            } else {
                                params.push(rusqlite::types::Value::Text(a.value.clone()));
                            }
                        }
                        let sql = format!(
                            "INSERT INTO {} ({}) VALUES ({})",
                            quote_ident("sqlite", &obj_name),
                            cnames.join(", "),
                            placeholders.join(", ")
                        );
                        tx.execute(&sql, rusqlite::params_from_iter(params))
                            .map_err(|e| e.to_string())?;
                    }
                }
                tx.commit().map_err(|e| e.to_string())?;
                Ok((preview_sql, rows.len() as i64))
            }
            SessionBackend::ClickHouse(ch) => {
                let obj = ch
                    .objects
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(handle as usize)
                    .cloned()
                    .ok_or_else(|| "ClickHouse object handle out of date".to_string())?;
                let schema_cols = self.get_columns(session_id, handle).await?;
                let mut stmts = Vec::with_capacity(rows.len());
                for r in &rows {
                    let cnames: Vec<String> = r
                        .iter()
                        .filter_map(|a| schema_cols.get(a.col_index as usize))
                        .map(|c| quote_ident("clickhouse", &c.name))
                        .collect();
                    let vals: Vec<String> = r
                        .iter()
                        .map(|a| {
                            if a.is_null {
                                "NULL".into()
                            } else {
                                quote_sql_literal(&a.value)
                            }
                        })
                        .collect();
                    stmts.push(format!(
                        "INSERT INTO {}.{} ({}) VALUES ({})",
                        quote_ident("clickhouse", &obj.schema),
                        quote_ident("clickhouse", &obj.name),
                        cnames.join(", "),
                        vals.join(", ")
                    ));
                }
                let preview = stmts.join(";\n");
                if !apply {
                    return Ok((preview, 0));
                }
                for st in &stmts {
                    ch.raw_exec(st, &obj.schema).await?;
                }
                Ok((preview, rows.len() as i64))
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard
                    .process
                    .mutate_batch_insert(guard.browse_lane, handle, &rows, apply)
                    .await
            }
        }
    }

    pub async fn mutate_delete(
        &self,
        session_id: u64,
        snapshot_id: u32,
        row_indices: Vec<i32>,
        apply: bool,
    ) -> Result<(String, i64), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Sqlite(sq) => {
                let mut guard = sq.lock().unwrap_or_else(|e| e.into_inner());
                if guard.read_only {
                    return Err("SQLite connection is locked in read-only mode".into());
                }
                let snap = guard
                    .snapshots
                    .get(&snapshot_id)
                    .ok_or_else(|| "Table snapshot expired; please refresh".to_string())?;
                let mut rids = Vec::with_capacity(row_indices.len());
                for &idx in &row_indices {
                    let rid = snap
                        .rowids
                        .get(idx as usize)
                        .and_then(|x| *x)
                        .ok_or("Row cannot be deleted without rowid")?;
                    rids.push(rid);
                }
                let id_list: Vec<String> = rids.iter().map(|id| id.to_string()).collect();
                let sql = format!(
                    "DELETE FROM {} WHERE rowid IN ({})",
                    quote_ident("sqlite", &snap.table_name),
                    id_list.join(", ")
                );
                if !apply {
                    return Ok((format!("{sql};"), 0));
                }
                let mut conn = open_sqlite_conn(&guard.file_path, false)?;
                let tx = conn.transaction().map_err(|e| e.to_string())?;
                let affected = tx.execute(&sql, []).map_err(|e| e.to_string())?;
                tx.commit().map_err(|e| e.to_string())?;
                guard.snapshots.clear();
                Ok((sql, affected as i64))
            }
            SessionBackend::ClickHouse(_) => {
                Err("Use ALTER TABLE ... DELETE WHERE ... in SQL Editor for ClickHouse".into())
            }
            SessionBackend::Plugin(p) => {
                let guard = p.lock().await;
                guard
                    .process
                    .mutate_delete(guard.browse_lane, snapshot_id, &row_indices, apply)
                    .await
            }
        }
    }

    // -------------------------------------------------------------------------
    // Database CRUD, User & Privilege Management, and Visual Table Designer
    // -------------------------------------------------------------------------

    pub async fn session_engine(&self, session_id: u64) -> Result<String, String> {
        let entry = self.get_session(session_id).await?;
        let engine = entry
            .summary
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .engine
            .clone();
        Ok(engine)
    }

    pub async fn admin_database_ddl(
        &self,
        session_id: u64,
        action: &str,
        db_name: &str,
        charset: &str,
        collation: &str,
        apply: bool,
    ) -> Result<String, String> {
        let engine = self.session_engine(session_id).await?;
        let qname = quote_ident(&engine, db_name.trim());
        let sql = match (engine.as_str(), action) {
            ("mysql" | "mariadb", "create") => {
                let mut s = format!("CREATE DATABASE {qname}");
                if !charset.trim().is_empty() {
                    s.push_str(&format!(" CHARACTER SET {}", sanitize_token(charset)));
                }
                if !collation.trim().is_empty() {
                    s.push_str(&format!(" COLLATE {}", sanitize_token(collation)));
                }
                s
            }
            ("mysql" | "mariadb", "alter") => {
                let mut s = format!("ALTER DATABASE {qname}");
                if !charset.trim().is_empty() {
                    s.push_str(&format!(" CHARACTER SET {}", sanitize_token(charset)));
                }
                if !collation.trim().is_empty() {
                    s.push_str(&format!(" COLLATE {}", sanitize_token(collation)));
                }
                s
            }
            ("postgres" | "kingbase", "create") => {
                let mut s = format!("CREATE DATABASE {qname}");
                if !charset.trim().is_empty() {
                    s.push_str(&format!(" ENCODING {}", quote_sql_literal(charset.trim())));
                }
                s
            }
            ("sqlserver" | "clickhouse", "create") => format!("CREATE DATABASE {qname}"),
            ("dm" | "oracle", "create") => format!("CREATE SCHEMA {qname}"),
            (_, "drop") => format!("DROP DATABASE {qname}"),
            _ => return Err(format!("Operation '{action}' is not supported for engine {engine}")),
        };
        if apply {
            self.execute_sql(session_id, sql.clone()).await?;
        }
        Ok(format!("{sql};"))
    }

    pub async fn list_users(&self, session_id: u64) -> Result<Vec<DbUserAccount>, String> {
        let engine = self.session_engine(session_id).await?;
        let query = match engine.as_str() {
            "mysql" | "mariadb" => {
                "SELECT User, Host, Super_priv, account_locked FROM mysql.user ORDER BY User, Host"
            }
            "postgres" | "kingbase" => {
                "SELECT rolname, '', CASE WHEN rolsuper THEN 'Y' ELSE 'N' END, CASE WHEN rolcanlogin THEN 'Y' ELSE 'N' END FROM pg_catalog.pg_roles WHERE rolname NOT LIKE 'pg_%' ORDER BY rolname"
            }
            "sqlserver" => {
                "SELECT name, type_desc, 'N', CASE WHEN is_disabled = 0 THEN 'Y' ELSE 'N' END FROM sys.server_principals WHERE type IN ('S', 'U') ORDER BY name"
            }
            "oracle" | "dm" => {
                "SELECT USERNAME, '', 'N', 'Y' FROM ALL_USERS ORDER BY USERNAME"
            }
            "clickhouse" => {
                "SELECT name, '', 'N', 'Y' FROM system.users ORDER BY name"
            }
            _ => return Ok(Vec::new()),
        };

        let res = self.execute_sql(session_id, query.to_string()).await?;
        let mut users = Vec::with_capacity(res.rows.len());
        for r in res.rows {
            if r.len() >= 4 {
                let is_mysql = matches!(engine.as_str(), "mysql" | "mariadb");
                let can_login = if is_mysql {
                    !r[3].value.eq_ignore_ascii_case("Y")
                } else {
                    r[3].value.eq_ignore_ascii_case("Y")
                };
                users.push(DbUserAccount {
                    username: r[0].value.clone(),
                    host: r[1].value.clone(),
                    superuser: r[2].value.eq_ignore_ascii_case("Y"),
                    can_login,
                    roles_or_grants: String::new(),
                });
            }
        }
        Ok(users)
    }

    pub async fn admin_user_ddl(
        &self,
        session_id: u64,
        action: &str,
        username: &str,
        host: &str,
        password: &str,
        privilege: &str,
        target_db: &str,
        apply: bool,
    ) -> Result<String, String> {
        let engine = self.session_engine(session_id).await?;
        let host_val = if host.trim().is_empty() { "%" } else { host.trim() };
        let sql = match (engine.as_str(), action) {
            ("mysql" | "mariadb", "create") => format!(
                "CREATE USER {}@{} IDENTIFIED BY {}",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val),
                quote_sql_literal(password)
            ),
            ("mysql" | "mariadb", "password") => format!(
                "ALTER USER {}@{} IDENTIFIED BY {}",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val),
                quote_sql_literal(password)
            ),
            ("mysql" | "mariadb", "grant") => {
                let db_scope = if target_db.trim().is_empty() || target_db.trim() == "*" {
                    "*.*".to_string()
                } else {
                    format!("{}.*", quote_ident(&engine, target_db.trim()))
                };
                format!(
                    "GRANT {} ON {} TO {}@{}",
                    sanitize_privilege(privilege),
                    db_scope,
                    quote_sql_literal(username.trim()),
                    quote_sql_literal(host_val)
                )
            }
            ("mysql" | "mariadb", "revoke") => {
                let db_scope = if target_db.trim().is_empty() || target_db.trim() == "*" {
                    "*.*".to_string()
                } else {
                    format!("{}.*", quote_ident(&engine, target_db.trim()))
                };
                format!(
                    "REVOKE {} ON {} FROM {}@{}",
                    sanitize_privilege(privilege),
                    db_scope,
                    quote_sql_literal(username.trim()),
                    quote_sql_literal(host_val)
                )
            }
            ("mysql" | "mariadb", "drop") => format!(
                "DROP USER {}@{}",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val)
            ),
            ("postgres" | "kingbase", "create") => format!(
                "CREATE ROLE {} WITH LOGIN PASSWORD {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            ),
            ("postgres" | "kingbase", "password") => format!(
                "ALTER ROLE {} WITH PASSWORD {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            ),
            ("postgres" | "kingbase", "grant") => format!(
                "GRANT {} ON DATABASE {} TO {}",
                sanitize_privilege(privilege),
                quote_ident(&engine, target_db.trim()),
                quote_ident(&engine, username.trim())
            ),
            ("postgres" | "kingbase", "revoke") => format!(
                "REVOKE {} ON DATABASE {} FROM {}",
                sanitize_privilege(privilege),
                quote_ident(&engine, target_db.trim()),
                quote_ident(&engine, username.trim())
            ),
            ("postgres" | "kingbase", "drop") => {
                format!("DROP ROLE {}", quote_ident(&engine, username.trim()))
            }
            ("sqlserver", "create") => format!(
                "CREATE LOGIN {} WITH PASSWORD = {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            ),
            ("sqlserver", "password") => format!(
                "ALTER LOGIN {} WITH PASSWORD = {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            ),
            ("sqlserver", "drop") => {
                format!("DROP LOGIN {}", quote_ident(&engine, username.trim()))
            }
            ("oracle" | "dm", "create") => format!(
                "CREATE USER {} IDENTIFIED BY {}",
                quote_ident(&engine, username.trim()),
                quote_ident(&engine, password)
            ),
            ("oracle" | "dm", "password") => format!(
                "ALTER USER {} IDENTIFIED BY {}",
                quote_ident(&engine, username.trim()),
                quote_ident(&engine, password)
            ),
            ("oracle" | "dm", "grant") => format!(
                "GRANT {} TO {}",
                sanitize_privilege(privilege),
                quote_ident(&engine, username.trim())
            ),
            ("oracle" | "dm", "revoke") => format!(
                "REVOKE {} FROM {}",
                sanitize_privilege(privilege),
                quote_ident(&engine, username.trim())
            ),
            ("oracle" | "dm", "drop") => {
                format!("DROP USER {}", quote_ident(&engine, username.trim()))
            }
            ("clickhouse", "create") => format!(
                "CREATE USER {} IDENTIFIED BY {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            ),
            ("clickhouse", "drop") => {
                format!("DROP USER {}", quote_ident(&engine, username.trim()))
            }
            _ => return Err(format!("User management action '{action}' is not supported for {engine}")),
        };

        if apply {
            self.execute_sql(session_id, sql.clone()).await?;
        }
        Ok(format!("{sql};"))
    }

    pub async fn create_table_ddl(
        &self,
        session_id: u64,
        draft: CreateTableDraft,
        apply: bool,
    ) -> Result<String, String> {
        let engine = self.session_engine(session_id).await?;
        let stmts = build_create_table_statements(&engine, &draft)?;
        if apply {
            for st in &stmts {
                self.execute_sql(session_id, st.clone()).await?;
            }
        }
        Ok(stmts
            .into_iter()
            .map(|s| format!("{s};"))
            .collect::<Vec<_>>()
            .join("\n"))
    }

    pub async fn admin_table_ddl(
        &self,
        session_id: u64,
        action: &str,
        schema: &str,
        table_name: &str,
        extra: &str,
        col_type: &str,
        nullable: bool,
        apply: bool,
    ) -> Result<String, String> {
        let engine = self.session_engine(session_id).await?;
        let qualified = qualify_table(&engine, schema, table_name);
        let sql = match action {
            "dropTable" => format!("DROP TABLE {qualified}"),
            "truncateTable" => {
                if engine == "sqlite" {
                    format!("DELETE FROM {qualified}")
                } else {
                    format!("TRUNCATE TABLE {qualified}")
                }
            }
            "renameTable" => match engine.as_str() {
                "mysql" | "mariadb" | "clickhouse" => {
                    format!("RENAME TABLE {qualified} TO {}", qualify_table(&engine, schema, extra))
                }
                "sqlserver" => format!(
                    "EXEC sp_rename {}, {}",
                    quote_sql_literal(&qualified),
                    quote_sql_literal(extra.trim())
                ),
                _ => format!("ALTER TABLE {qualified} RENAME TO {}", quote_ident(&engine, extra.trim())),
            },
            "addColumn" => {
                let null_sql = if nullable { "NULL" } else { "NOT NULL" };
                let kw = if matches!(engine.as_str(), "oracle" | "sqlserver") {
                    "ADD"
                } else {
                    "ADD COLUMN"
                };
                format!(
                    "ALTER TABLE {qualified} {kw} {} {} {null_sql}",
                    quote_ident(&engine, extra.trim()),
                    col_type.trim()
                )
            }
            "dropColumn" => format!(
                "ALTER TABLE {qualified} DROP COLUMN {}",
                quote_ident(&engine, extra.trim())
            ),
            _ => return Err(format!("Unsupported table DDL action: {action}")),
        };
        if apply {
            self.execute_sql(session_id, sql.clone()).await?;
        }
        Ok(format!("{sql};"))
    }
}

impl ClickHouseBackend {
    async fn raw_query(&self, sql: &str) -> Result<String, String> {
        self.raw_exec_with_output(sql, &self.database).await
    }

    async fn raw_exec(&self, sql: &str, db: &str) -> Result<(), String> {
        self.raw_exec_with_output(sql, db).await.map(|_| ())
    }

    async fn raw_exec_with_output(&self, sql: &str, db: &str) -> Result<String, String> {
        let resp = self
            .client
            .post(&self.base_url)
            .query(&[("database", db)])
            .header("X-ClickHouse-User", &self.user)
            .header("X-ClickHouse-Key", &self.password)
            .body(sql.to_string())
            .send()
            .await
            .map_err(|e| format!("ClickHouse connection failed: {e}"))?;
        let status = resp.status();
        let text = resp.text().await.map_err(|e| e.to_string())?;
        if !status.is_success() {
            return Err(format!("ClickHouse error ({status}): {}", text.trim()));
        }
        Ok(text)
    }

    async fn query_json_compact(&self, sql: &str, db: &str) -> Result<DbQueryResult, String> {
        let raw = self.raw_exec_with_output(sql, db).await?;
        let parsed: serde_json::Value =
            serde_json::from_str(&raw).map_err(|e| format!("Invalid ClickHouse JSONCompact payload: {e}"))?;
        let columns: Vec<String> = parsed
            .get("meta")
            .and_then(|m| m.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|item| {
                        item.get("name")
                            .and_then(|n| n.as_str())
                            .unwrap_or("")
                            .to_string()
                    })
                    .collect()
            })
            .unwrap_or_default();
        let mut rows = Vec::new();
        if let Some(data) = parsed.get("data").and_then(|d| d.as_array()) {
            for r in data.iter().take(501) {
                if let Some(cells_arr) = r.as_array() {
                    let mut row = Vec::with_capacity(cells_arr.len());
                    for val in cells_arr {
                        row.push(match val {
                            serde_json::Value::Null => DbCell {
                                kind: 2,
                                value: String::new(),
                            },
                            serde_json::Value::Number(n) => DbCell {
                                kind: 1,
                                value: n.to_string(),
                            },
                            serde_json::Value::Bool(b) => DbCell {
                                kind: 1,
                                value: b.to_string(),
                            },
                            serde_json::Value::String(s) => DbCell {
                                kind: 0,
                                value: s.clone(),
                            },
                            other => DbCell {
                                kind: 0,
                                value: other.to_string(),
                            },
                        });
                    }
                    rows.push(row);
                }
            }
        }
        let more = rows.len() > 500;
        if more {
            rows.truncate(500);
        }
        Ok(DbQueryResult {
            columns,
            rows,
            more,
            updates: -1,
            executed_sql: sql.to_string(),
        })
    }
}

fn open_sqlite_conn(path: &str, read_only: bool) -> Result<SqliteConn, String> {
    let flags = if read_only {
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX
    } else {
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NO_MUTEX
    };
    SqliteConn::open_with_flags(path, flags).map_err(|e| format!("SQLite error: {e}"))
}

fn read_sqlite_columns(conn: &SqliteConn, table_name: &str) -> Result<Vec<DbColumnInfo>, String> {
    let sql = format!("PRAGMA table_info({})", quote_ident("sqlite", table_name));
    let mut stmt = conn.prepare(&sql).map_err(|e| e.to_string())?;
    let iter = stmt
        .query_map([], |r| {
            let cid: i32 = r.get(0)?;
            let name: String = r.get(1)?;
            let dtype: String = r.get(2)?;
            let notnull: i32 = r.get(3)?;
            let pk: i32 = r.get(5)?;
            Ok(DbColumnInfo {
                name,
                data_type: if dtype.is_empty() { "ANY".into() } else { dtype },
                nullable: notnull == 0 && pk == 0,
                position: cid + 1,
                comment: if pk > 0 { "PRIMARY KEY".into() } else { String::new() },
            })
        })
        .map_err(|e| e.to_string())?;
    let mut cols = Vec::new();
    for item in iter {
        cols.push(item.map_err(|e| e.to_string())?);
    }
    Ok(cols)
}

fn sqlite_value_to_cell(v: ValueRef<'_>) -> DbCell {
    match v {
        ValueRef::Null => DbCell {
            kind: 2,
            value: String::new(),
        },
        ValueRef::Integer(i) => DbCell {
            kind: 1,
            value: i.to_string(),
        },
        ValueRef::Real(f) => DbCell {
            kind: 1,
            value: f.to_string(),
        },
        ValueRef::Text(bytes) => DbCell {
            kind: 0,
            value: String::from_utf8_lossy(bytes).into_owned(),
        },
        ValueRef::Blob(bytes) => {
            let mut hex = String::from("0x");
            for b in bytes.iter().take(256) {
                hex.push_str(&format!("{b:02x}"));
            }
            if bytes.len() > 256 {
                hex.push('…');
            }
            DbCell { kind: 3, value: hex }
        }
    }
}

fn default_port_for_engine(engine: &str) -> u16 {
    match engine {
        "postgres" => 5432,
        "mysql" | "mariadb" => 3306,
        "sqlserver" => 1433,
        "oracle" => 1521,
        "clickhouse" => 8123,
        "dm" => 5236,
        "kingbase" => 54321,
        _ => 5432,
    }
}

pub fn quote_ident(engine: &str, name: &str) -> String {
    match engine {
        "mysql" | "mariadb" | "clickhouse" => format!("`{}`", name.replace('`', "``")),
        "sqlserver" => format!("[{}]", name.replace(']', "]]")),
        _ => format!("\"{}\"", name.replace('"', "\"\"")),
    }
}

pub fn quote_sql_literal(val: &str) -> String {
    format!("'{}'", val.replace('\'', "''"))
}

fn qualify_table(engine: &str, schema: &str, table: &str) -> String {
    if schema.trim().is_empty() || engine == "sqlite" {
        quote_ident(engine, table.trim())
    } else {
        format!(
            "{}.{}",
            quote_ident(engine, schema.trim()),
            quote_ident(engine, table.trim())
        )
    }
}

fn sanitize_token(raw: &str) -> String {
    raw.chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
        .collect()
}

fn sanitize_privilege(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(*c, ' ' | ',' | '_'))
        .collect();
    if cleaned.trim().is_empty() {
        "SELECT".into()
    } else {
        cleaned.trim().to_ascii_uppercase()
    }
}

fn build_adhoc_where(
    engine: &str,
    cols: &[DbColumnInfo],
    filters: &[DbFilterRule],
    match_any: bool,
) -> Result<String, String> {
    if filters.is_empty() {
        return Ok(String::new());
    }
    let mut parts = Vec::with_capacity(filters.len());
    for f in filters {
        let col = cols
            .get(f.column as usize)
            .ok_or("Filter column index out of range")?;
        let ident = quote_ident(engine, &col.name);
        let cond = match f.op {
            0 => format!("{ident} = {}", quote_sql_literal(&f.first)),
            1 => format!("{ident} <> {}", quote_sql_literal(&f.first)),
            2 => format!("{ident} < {}", quote_sql_literal(&f.first)),
            3 => format!("{ident} <= {}", quote_sql_literal(&f.first)),
            4 => format!("{ident} > {}", quote_sql_literal(&f.first)),
            5 => format!("{ident} >= {}", quote_sql_literal(&f.first)),
            6 => format!("{ident} LIKE {}", quote_sql_literal(&format!("%{}%", f.first))),
            7 => format!("{ident} LIKE {}", quote_sql_literal(&format!("{}%", f.first))),
            8 => format!("{ident} LIKE {}", quote_sql_literal(&format!("%{}", f.first))),
            9 => format!("{ident} IS NULL"),
            10 => format!("{ident} IS NOT NULL"),
            11 => format!(
                "{ident} BETWEEN {} AND {}",
                quote_sql_literal(&f.first),
                quote_sql_literal(&f.second)
            ),
            12 => format!("{ident} NOT LIKE {}", quote_sql_literal(&format!("%{}%", f.first))),
            _ => return Err("Invalid filter operator".into()),
        };
        parts.push(cond);
    }
    let joiner = if match_any { " OR " } else { " AND " };
    Ok(format!(" WHERE ({})", parts.join(joiner)))
}

fn build_adhoc_order(
    engine: &str,
    cols: &[DbColumnInfo],
    sorts: &[DbSortRule],
) -> Result<String, String> {
    if sorts.is_empty() {
        return Ok(String::new());
    }
    let mut parts = Vec::with_capacity(sorts.len());
    for s in sorts {
        let col = cols
            .get(s.column as usize)
            .ok_or("Sort column index out of range")?;
        let dir = if s.ascending { "ASC" } else { "DESC" };
        parts.push(format!("{} {dir}", quote_ident(engine, &col.name)));
    }
    Ok(format!(" ORDER BY {}", parts.join(", ")))
}

fn build_create_table_statements(engine: &str, draft: &CreateTableDraft) -> Result<Vec<String>, String> {
    let tname = draft.table_name.trim();
    if tname.is_empty() {
        return Err("Table name is required".into());
    }
    if draft.columns.is_empty() {
        return Err("At least one column is required".into());
    }

    let qualified = qualify_table(engine, &draft.schema, tname);
    let mut col_defs = Vec::with_capacity(draft.columns.len() + 1);
    let mut pks = Vec::new();
    let mut post_stmts = Vec::new();

    for col in &draft.columns {
        let cname = col.name.trim();
        if cname.is_empty() {
            return Err("Column name cannot be empty".into());
        }
        let qcol = quote_ident(engine, cname);
        let mut dtype = col.data_type.trim().to_string();
        if dtype.is_empty() {
            dtype = "VARCHAR(255)".into();
        }

        if col.primary_key {
            pks.push(qcol.clone());
        }

        let mut def = if col.auto_increment && matches!(engine, "postgres" | "kingbase") {
            let serial = if dtype.to_ascii_uppercase().contains("BIG") {
                "BIGSERIAL"
            } else {
                "SERIAL"
            };
            format!("{qcol} {serial}")
        } else if col.auto_increment && engine == "sqlite" && col.primary_key {
            format!("{qcol} INTEGER PRIMARY KEY AUTOINCREMENT")
        } else {
            format!("{qcol} {dtype}")
        };

        if !(col.auto_increment && engine == "sqlite" && col.primary_key) {
            if col.auto_increment {
                match engine {
                    "mysql" | "mariadb" => def.push_str(" AUTO_INCREMENT"),
                    "sqlserver" | "dm" => def.push_str(" IDENTITY(1,1)"),
                    "oracle" => def.push_str(" GENERATED BY DEFAULT AS IDENTITY"),
                    _ => {}
                }
            }
            if !col.nullable || col.primary_key {
                def.push_str(" NOT NULL");
            }
            if !col.default_expr.trim().is_empty() && !col.auto_increment {
                def.push_str(&format!(" DEFAULT {}", col.default_expr.trim()));
            }
            if !col.comment.trim().is_empty() {
                if matches!(engine, "mysql" | "mariadb" | "clickhouse") {
                    def.push_str(&format!(" COMMENT {}", quote_sql_literal(col.comment.trim())));
                } else if matches!(engine, "postgres" | "kingbase" | "oracle" | "dm") {
                    post_stmts.push(format!(
                        "COMMENT ON COLUMN {qualified}.{qcol} IS {}",
                        quote_sql_literal(col.comment.trim())
                    ));
                }
            }
        }
        col_defs.push(def);
    }

    let sqlite_inline_pk = engine == "sqlite"
        && pks.len() == 1
        && draft.columns.iter().any(|c| c.primary_key && c.auto_increment);
    if !pks.is_empty() && !sqlite_inline_pk && engine != "clickhouse" {
        col_defs.push(format!("PRIMARY KEY ({})", pks.join(", ")));
    }

    let mut create_sql = format!("CREATE TABLE {qualified} (\n  {}\n)", col_defs.join(",\n  "));
    if engine == "clickhouse" {
        let order_expr = if pks.is_empty() {
            "tuple()".to_string()
        } else {
            format!("({})", pks.join(", "))
        };
        create_sql.push_str(&format!(" ENGINE = MergeTree() ORDER BY {order_expr}"));
    }
    if !draft.comment.trim().is_empty() {
        if matches!(engine, "mysql" | "mariadb" | "clickhouse") {
            create_sql.push_str(&format!(" COMMENT = {}", quote_sql_literal(draft.comment.trim())));
        } else if matches!(engine, "postgres" | "kingbase" | "oracle" | "dm") {
            post_stmts.insert(
                0,
                format!(
                    "COMMENT ON TABLE {qualified} IS {}",
                    quote_sql_literal(draft.comment.trim())
                ),
            );
        }
    }

    let mut all = vec![create_sql];
    for idx in &draft.indexes {
        if idx.name.trim().is_empty() || idx.columns.is_empty() || engine == "clickhouse" {
            continue;
        }
        let uq = if idx.unique { "UNIQUE " } else { "" };
        let cols: Vec<String> = idx
            .columns
            .iter()
            .map(|c| quote_ident(engine, c.trim()))
            .collect();
        all.push(format!(
            "CREATE {uq}INDEX {} ON {qualified} ({})",
            quote_ident(engine, idx.name.trim()),
            cols.join(", ")
        ));
    }
    all.extend(post_stmts);
    Ok(all)
}
