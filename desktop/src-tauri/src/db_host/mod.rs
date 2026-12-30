//! Unified Database Session Host supporting all 9 SQL engines:
//! - Built-in zero-plugin SQLite (`rusqlite` bundled, read-only protection + live unlock, full snapshot & batch mutations)
//! - Built-in zero-plugin ClickHouse (`reqwest` HTTP/HTTPS + custom CA)
//! - 7 relational engines via `fastshell-plugin-sql` (`DataPluginWire` v4):
//!   PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, DM8 (达梦), KingbaseES (人大金仓)
//! Plus Database CRUD, User & Privilege Management, and Visual Create Table / Column CRUD.

mod admin_ddl;
mod models;
mod native_engines;
mod plugin_host;

#[allow(unused_imports)]
pub use models::{
    AdminUserFlags, CreateTableColumnDraft, CreateTableDraft, CreateTableIndexDraft,
    DbSessionSummary, DbUserAccount,
};
pub(crate) use models::{
    ClickHouseBackend, DbSessionEntry, PluginSqlBackend, SessionBackend, SqliteBackend,
    SqliteSnapshot,
};
pub use native_engines::{parse_all_reqwest_certs, quote_ident, quote_sql_literal};
pub(crate) use native_engines::{
    open_sqlite_conn, qualify_table, read_sqlite_columns, sqlite_param_from_input,
    sqlite_value_to_cell,
};

use crate::sql_wire::{
    parse_first_pem_cert_der, SqlConnectParams, SqlPluginBrokerPool, DB_DISCONNECTED_PREFIX,
    TLS_AUTOMATIC, TLS_LOOPBACK_PLAIN, TLS_MYSQL_ENCRYPT_ONLY, TLS_VERIFY,
};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use tokio::sync::Mutex;

pub struct DatabaseHost {
    broker_pool: Arc<SqlPluginBrokerPool>,
    sessions: Mutex<HashMap<u64, Arc<DbSessionEntry>>>,
    next_session_id: AtomicU64,
    next_sqlite_snap: AtomicU32,
}

impl DatabaseHost {
    pub fn new() -> Self {
        Self {
            broker_pool: Arc::new(SqlPluginBrokerPool::new()),
            sessions: Mutex::new(HashMap::new()),
            next_session_id: AtomicU64::new(1),
            next_sqlite_snap: AtomicU32::new(1),
        }
    }

    pub fn broker_pool(&self) -> &Arc<SqlPluginBrokerPool> {
        &self.broker_pool
    }

    pub async fn shutdown_idle_sql_plugins(&self) {
        let active_ptrs: Vec<usize> = {
            let guard = self.sessions.lock().await;
            guard
                .values()
                .filter_map(|entry| match &entry.backend {
                    SessionBackend::Plugin(p) => Some(Arc::as_ptr(&p.process) as usize),
                    _ => None,
                })
                .collect()
        };
        self.broker_pool.shutdown_idle(&active_ptrs).await;
    }

    pub(crate) async fn get_session(&self, session_id: u64) -> Result<Arc<DbSessionEntry>, String> {
        self.sessions
            .lock()
            .await
            .get(&session_id)
            .cloned()
            .ok_or_else(|| format!("{DB_DISCONNECTED_PREFIX}Database session is not connected"))
    }

    pub async fn find_session_by_profile(&self, profile_id: &str) -> Option<u64> {
        let guard = self.sessions.lock().await;
        for (&sid, entry) in guard.iter() {
            let pid = entry
                .summary
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .profile_id
                .clone();
            if pid == profile_id {
                return Some(sid);
            }
        }
        None
    }

    pub async fn has_active_transaction(
        &self,
        session_id: Option<u64>,
        profile_id: Option<&str>,
    ) -> bool {
        let guard = self.sessions.lock().await;
        let check_entry = |entry: &DbSessionEntry| -> bool {
            match &entry.backend {
                SessionBackend::Sqlite(sq) => sq
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .tx_conn
                    .as_ref()
                    .is_some_and(|c| !c.is_autocommit()),
                SessionBackend::ClickHouse(_) => false,
                SessionBackend::Plugin(p) => p.in_manual_tx.load(Ordering::SeqCst),
            }
        };
        if let Some(sid) = session_id {
            if let Some(entry) = guard.get(&sid) {
                return check_entry(entry);
            }
        }
        if let Some(pid) = profile_id.map(str::trim).filter(|s| !s.is_empty()) {
            for entry in guard.values() {
                let matches = entry
                    .summary
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .profile_id
                    == pid;
                if matches && check_entry(entry) {
                    return true;
                }
            }
        }
        false
    }

    pub(crate) async fn inspect_session_result<T>(&self, session_id: u64, res: Result<T, String>) -> Result<T, String> {
        if let Err(ref msg) = res {
            if msg.starts_with(DB_DISCONNECTED_PREFIX) {
                let _ = self.disconnect(session_id).await;
            }
        }
        res
    }

    pub async fn connect(
        &self,
        profile: &ConnectionProfile,
        password_override: Option<String>,
        term_mgr: &Arc<TerminalManager>,
    ) -> Result<DbSessionSummary, String> {
        self.connect_with_k8s(profile, password_override, term_mgr, None, None)
            .await
    }

    pub async fn connect_with_k8s(
        &self,
        profile: &ConnectionProfile,
        password_override: Option<String>,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<crate::k8s_host::K8sHost>>,
        store: Option<&crate::vault::WorkbenchStore>,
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
                    tx_conn: None,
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
        let mut is_k8s_tunneled = false;
        let (dial_host, dial_port, sni_override) = if let (Some(kh), Some(st)) = (k8s, store) {
            if let Some((kh_host, kh_port)) = kh
                .resolve_k8s_tunnel_for_profile(st, term_mgr, profile, remote_port)
                .await?
            {
                is_k8s_tunneled = true;
                (kh_host, kh_port, remote_host.clone())
            } else if !profile.ssh_tunnel_profile_id.trim().is_empty() {
                let t = term_mgr
                    .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &remote_host, remote_port)
                    .await?;
                let lp = t.local_port;
                tunnel = Some(t);
                ("127.0.0.1".to_string(), lp, remote_host.clone())
            } else {
                (remote_host.clone(), remote_port, String::new())
            }
        } else if !profile.ssh_tunnel_profile_id.trim().is_empty() {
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
            let mut builder = reqwest::Client::builder().timeout(std::time::Duration::from_secs(45));
            if profile.tls_mode == "encryptOnly" {
                builder = builder.danger_accept_invalid_certs(true);
            }
            if !profile.ca_pem.trim().is_empty() {
                for cert in parse_all_reqwest_certs(&profile.ca_pem)? {
                    builder = builder.add_root_certificate(cert);
                }
            }
            let base_url = if use_https
                && tunnel.is_some()
                && remote_host.parse::<std::net::IpAddr>().is_err()
            {
                builder = builder.resolve(
                    &remote_host,
                    std::net::SocketAddr::from(([127, 0, 0, 1], dial_port)),
                );
                format!("{scheme}://{remote_host}:{dial_port}")
            } else {
                format!("{scheme}://{dial_host}:{dial_port}")
            };
            let client = builder.build().map_err(|e| e.to_string())?;
            let db_name = if profile.database.trim().is_empty() {
                "default".to_string()
            } else {
                profile.database.trim().to_string()
            };
            let ch = ClickHouseBackend {
                base_url,
                database: StdMutex::new(db_name.clone()),
                user: if profile.user.trim().is_empty() {
                    "default".to_string()
                } else {
                    profile.user.trim().to_string()
                },
                password,
                client,
                objects: StdMutex::new(Vec::new()),
                active_abort: StdMutex::new(None),
            };
            // Ping ClickHouse
            ch.raw_query("SELECT 1 FORMAT TabSeparated").await?;
            let summary = DbSessionSummary {
                session_id,
                profile_id: profile.id.clone(),
                engine: "clickhouse".into(),
                database: db_name,
                read_only: false,
                tunneled: tunnel.is_some() || is_k8s_tunneled,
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
            socks5_proxy: String::new(),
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
            tunneled: tunnel.is_some() || is_k8s_tunneled,
            address_display: format!("{remote_host}:{remote_port}"),
        };
        let entry = Arc::new(DbSessionEntry {
            summary: StdMutex::new(summary.clone()),
            backend: SessionBackend::Plugin(PluginSqlBackend {
                process: proc,
                browse_lane: Mutex::new(browse_lane),
                query_lane: Mutex::new(query_lane),
                query_lane_id: AtomicU32::new(query_lane),
                active_query_req_id: Arc::new(AtomicU32::new(0)),
                in_manual_tx: std::sync::atomic::AtomicBool::new(false),
                connect_params: Mutex::new(params),
            }),
            _tunnel: tunnel,
        });
        self.sessions.lock().await.insert(session_id, entry);
        Ok(summary)
    }

    pub async fn disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(entry) = self.sessions.lock().await.remove(&session_id) {
            match &entry.backend {
                SessionBackend::Plugin(p) => {
                    let cur_q_lane = p.query_lane_id.load(Ordering::SeqCst);
                    let active_req = p.active_query_req_id.load(Ordering::SeqCst);
                    if cur_q_lane != 0 && active_req != 0 {
                        let _ = p.process.cancel_request(cur_q_lane, active_req).await;
                    }
                    let b_lane = *p.browse_lane.lock().await;
                    let q_lane = *p.query_lane.lock().await;
                    p.process.send_close_lane(b_lane).await;
                    p.process.send_close_lane(q_lane).await;
                }
                SessionBackend::ClickHouse(ch) => {
                    if let Some(h) = ch
                        .active_abort
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .take()
                    {
                        h.abort();
                    }
                }
                SessionBackend::Sqlite(_) => {}
            }
        }
        Ok(())
    }

    pub async fn cancel_query(&self, session_id: u64) -> Result<(), String> {
        let entry = self.get_session(session_id).await?;
        match &entry.backend {
            SessionBackend::Plugin(p) => {
                let lane_id = p.query_lane_id.load(Ordering::SeqCst);
                let req_id = p.active_query_req_id.load(Ordering::SeqCst);
                if lane_id != 0 && req_id != 0 {
                    p.process.cancel_request(lane_id, req_id).await?;
                }
                Ok(())
            }
            SessionBackend::ClickHouse(ch) => {
                if let Some(h) = ch
                    .active_abort
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .take()
                {
                    h.abort();
                }
                Ok(())
            }
            SessionBackend::Sqlite(_) => Ok(()),
        }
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
            guard.tx_conn = None;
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
                *ch.database.lock().unwrap_or_else(|e| e.into_inner()) = database.clone();
                let mut sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
                sum.database = database;
                Ok(sum.clone())
            }
            SessionBackend::Plugin(p) => {
                let mut browse_guard = p.browse_lane.lock().await;
                let mut query_guard = p.query_lane.lock().await;
                let mut params_guard = p.connect_params.lock().await;
                let mut new_params = params_guard.clone();
                new_params.database = database.clone();

                let new_browse = p.process.allocate_lane();
                let new_query = p.process.allocate_lane();
                p.process.connect_lane(new_browse, &new_params).await?;
                if let Err(e) = p.process.connect_lane(new_query, &new_params).await {
                    p.process.send_close_lane(new_browse).await;
                    return Err(e);
                }
                let old_browse = *browse_guard;
                let old_query = *query_guard;
                *browse_guard = new_browse;
                *query_guard = new_query;
                p.query_lane_id.store(new_query, Ordering::SeqCst);
                p.in_manual_tx.store(false, Ordering::SeqCst);
                *params_guard = new_params;
                p.process.send_close_lane(old_browse).await;
                p.process.send_close_lane(old_query).await;

                let mut sum = entry.summary.lock().unwrap_or_else(|e| e.into_inner());
                sum.database = database;
                Ok(sum.clone())
            }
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
