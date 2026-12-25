//! Database CRUD, User & Privilege Management, and Visual Table Designer.

use super::{
    qualify_table, quote_ident, quote_sql_literal, AdminUserFlags, CreateTableDraft, DatabaseHost,
    DbUserAccount,
};
use crate::sql_wire::DbCell;
use std::collections::HashMap;

impl DatabaseHost {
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

    #[allow(clippy::too_many_arguments)]
    pub async fn admin_database_ddl(
        &self,
        session_id: u64,
        action: &str,
        db_name: &str,
        charset: &str,
        collation: &str,
        owner: Option<&str>,
        new_name: Option<&str>,
        apply: bool,
    ) -> Result<String, String> {
        let engine = self.session_engine(session_id).await?;
        let trimmed_db = db_name.trim();
        if trimmed_db.is_empty() {
            return Err("Database / schema name is required".into());
        }
        let qname = quote_ident(&engine, trimmed_db);
        let owner_clean = owner.map(str::trim).filter(|s| !s.is_empty());
        let new_name_clean = new_name
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != trimmed_db);

        let stmts: Vec<String> = match (engine.as_str(), action) {
            ("mysql" | "mariadb", "create") => {
                let mut s = format!("CREATE DATABASE {qname}");
                if !charset.trim().is_empty() {
                    s.push_str(&format!(" CHARACTER SET {}", sanitize_token(charset)));
                }
                if !collation.trim().is_empty() {
                    s.push_str(&format!(" COLLATE {}", sanitize_token(collation)));
                }
                vec![s]
            }
            ("mysql" | "mariadb", "alter") => {
                let mut s = format!("ALTER DATABASE {qname}");
                if !charset.trim().is_empty() {
                    s.push_str(&format!(" CHARACTER SET {}", sanitize_token(charset)));
                }
                if !collation.trim().is_empty() {
                    s.push_str(&format!(" COLLATE {}", sanitize_token(collation)));
                }
                vec![s]
            }
            ("postgres" | "kingbase", "create") => {
                let mut s = format!("CREATE DATABASE {qname}");
                if let Some(ow) = owner_clean {
                    s.push_str(&format!(" OWNER {}", quote_ident(&engine, ow)));
                }
                if !charset.trim().is_empty() {
                    s.push_str(&format!(" ENCODING {}", quote_sql_literal(charset.trim())));
                }
                if !collation.trim().is_empty() {
                    s.push_str(&format!(
                        " LC_COLLATE {}",
                        quote_sql_literal(collation.trim())
                    ));
                }
                vec![s]
            }
            ("postgres" | "kingbase", "alter") => {
                let mut list = Vec::new();
                let mut current_ident = qname.clone();
                if let Some(nn) = new_name_clean {
                    let qnew = quote_ident(&engine, nn);
                    list.push(format!("ALTER DATABASE {current_ident} RENAME TO {qnew}"));
                    current_ident = qnew;
                }
                if let Some(ow) = owner_clean {
                    list.push(format!(
                        "ALTER DATABASE {current_ident} OWNER TO {}",
                        quote_ident(&engine, ow)
                    ));
                }
                if list.is_empty() {
                    return Err("Please specify a new database name or owner to alter".into());
                }
                list
            }
            ("sqlserver", "create") | ("clickhouse", "create") => {
                vec![format!("CREATE DATABASE {qname}")]
            }
            ("sqlserver", "alter") => {
                let nn = new_name_clean
                    .ok_or_else(|| "New database name is required for SQL Server rename".to_string())?;
                vec![format!(
                    "ALTER DATABASE {qname} MODIFY NAME = {}",
                    quote_ident(&engine, nn)
                )]
            }
            ("clickhouse", "alter") => {
                let nn = new_name_clean
                    .ok_or_else(|| "New database name is required for ClickHouse rename".to_string())?;
                vec![format!(
                    "RENAME DATABASE {qname} TO {}",
                    quote_ident(&engine, nn)
                )]
            }
            ("dm" | "oracle", "create") => {
                let mut s = format!("CREATE SCHEMA {qname}");
                if engine == "dm" {
                    if let Some(ow) = owner_clean {
                        s.push_str(&format!(" AUTHORIZATION {}", quote_ident(&engine, ow)));
                    }
                }
                vec![s]
            }
            ("dm", "drop") => vec![format!("DROP SCHEMA {qname} CASCADE")],
            ("oracle", "drop") => vec![format!("DROP USER {qname} CASCADE")],
            (_, "drop") => vec![format!("DROP DATABASE {qname}")],
            _ => return Err(format!("Operation '{action}' is not supported for engine {engine}")),
        };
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

    pub async fn list_users(&self, session_id: u64) -> Result<Vec<DbUserAccount>, String> {
        let engine = self.session_engine(session_id).await?;
        match engine.as_str() {
            "mysql" | "mariadb" => {
                let admin_query =
                    "SELECT User, Host, Super_priv, account_locked FROM mysql.user ORDER BY User, Host";
                match self.execute_sql(session_id, admin_query.to_string()).await {
                    Ok(res) => {
                        let mut users = Vec::with_capacity(res.rows.len());
                        for (idx, r) in res.rows.into_iter().enumerate() {
                            if r.len() >= 4 {
                                let uname = r[0].value.clone();
                                let uhost = r[1].value.clone();
                                let superuser = r[2].value.eq_ignore_ascii_case("Y");
                                let can_login = !r[3].value.eq_ignore_ascii_case("Y");
                                let mut grants_summary = String::new();
                                if idx < 64 && !uname.is_empty() {
                                    let show_sql = format!(
                                        "SHOW GRANTS FOR {}@{}",
                                        quote_sql_literal(&uname),
                                        quote_sql_literal(if uhost.is_empty() { "%" } else { &uhost })
                                    );
                                    if let Ok(gres) = self.execute_sql(session_id, show_sql).await {
                                        grants_summary = summarize_mysql_grants(&gres.rows);
                                    }
                                }
                                users.push(DbUserAccount {
                                    username: uname,
                                    host: uhost,
                                    superuser,
                                    can_login,
                                    roles_or_grants: grants_summary,
                                });
                            }
                        }
                        Ok(users)
                    }
                    Err(_) => {
                        // Graceful fallback for non-privileged accounts without SELECT on mysql.user
                        let cur_res = self
                            .execute_sql(session_id, "SELECT CURRENT_USER()".to_string())
                            .await?;
                        let cur = cur_res
                            .rows
                            .first()
                            .and_then(|r| r.first())
                            .map(|c| c.value.clone())
                            .unwrap_or_default();
                        let (uname, uhost) = cur
                            .rsplit_once('@')
                            .map(|(u, h)| (u.to_string(), h.to_string()))
                            .unwrap_or((cur, "%".to_string()));
                        let grants_res = self
                            .execute_sql(session_id, "SHOW GRANTS".to_string())
                            .await
                            .ok();
                        let grants_summary = grants_res
                            .as_ref()
                            .map(|g| summarize_mysql_grants(&g.rows))
                            .unwrap_or_default();
                        let is_super = grants_summary.to_ascii_uppercase().contains("ALL PRIVILEGES ON *.*");
                        Ok(vec![DbUserAccount {
                            username: uname,
                            host: uhost,
                            superuser: is_super,
                            can_login: true,
                            roles_or_grants: grants_summary,
                        }])
                    }
                }
            }
            "postgres" | "kingbase" => {
                let query = "SELECT
                    r.rolname,
                    CASE WHEN r.rolsuper THEN 'Y' ELSE 'N' END,
                    CASE WHEN r.rolcanlogin THEN 'Y' ELSE 'N' END,
                    CONCAT_WS(' · ',
                        NULLIF(CONCAT_WS(', ',
                            CASE WHEN r.rolsuper THEN 'SUPERUSER' END,
                            CASE WHEN r.rolcreatedb THEN 'CREATEDB' END,
                            CASE WHEN r.rolcreaterole THEN 'CREATEROLE' END,
                            CASE WHEN r.rolreplication THEN 'REPLICATION' END
                        ), ''),
                        (SELECT 'Roles: ' || string_agg(m_role.rolname, ', ' ORDER BY m_role.rolname)
                         FROM pg_catalog.pg_auth_members am
                         JOIN pg_catalog.pg_roles m_role ON m_role.oid = am.roleid
                         WHERE am.member = r.oid),
                        (SELECT 'Table Grants: ' || COUNT(DISTINCT table_schema || '.' || table_name)::text || ' (' || string_agg(DISTINCT privilege_type, ', ') || ')'
                         FROM information_schema.role_table_grants rtg
                         WHERE rtg.grantee = r.rolname
                           AND rtg.table_schema NOT IN ('pg_catalog', 'information_schema'))
                    ) AS details
                FROM pg_catalog.pg_roles r
                WHERE r.rolname NOT LIKE 'pg_%'
                ORDER BY r.rolname";
                match self.execute_sql(session_id, query.to_string()).await {
                    Ok(res) => {
                        let mut users = Vec::with_capacity(res.rows.len());
                        for r in res.rows {
                            if r.len() >= 4 {
                                users.push(DbUserAccount {
                                    username: r[0].value.clone(),
                                    host: String::new(),
                                    superuser: r[1].value.eq_ignore_ascii_case("Y"),
                                    can_login: r[2].value.eq_ignore_ascii_case("Y"),
                                    roles_or_grants: r[3].value.clone(),
                                });
                            }
                        }
                        Ok(users)
                    }
                    Err(_) => {
                        let fallback = "SELECT rolname, CASE WHEN rolsuper THEN 'Y' ELSE 'N' END, CASE WHEN rolcanlogin THEN 'Y' ELSE 'N' END, CASE WHEN rolcreatedb THEN 'CREATEDB' ELSE '' END FROM pg_catalog.pg_roles WHERE rolname NOT LIKE 'pg_%' ORDER BY rolname";
                        let res = self.execute_sql(session_id, fallback.to_string()).await?;
                        Ok(res
                            .rows
                            .into_iter()
                            .filter(|r| r.len() >= 4)
                            .map(|r| DbUserAccount {
                                username: r[0].value.clone(),
                                host: String::new(),
                                superuser: r[1].value.eq_ignore_ascii_case("Y"),
                                can_login: r[2].value.eq_ignore_ascii_case("Y"),
                                roles_or_grants: r[3].value.clone(),
                            })
                            .collect())
                    }
                }
            }
            "sqlserver" => {
                let query = "SELECT
                    p.name,
                    p.type_desc,
                    CASE WHEN ISNULL((SELECT TOP 1 1 FROM sys.server_role_members rm JOIN sys.server_principals rp ON rp.principal_id = rm.role_principal_id WHERE rm.member_principal_id = p.principal_id AND rp.name = 'sysadmin'), 0) = 1 THEN 'Y' ELSE 'N' END,
                    CASE WHEN p.is_disabled = 0 THEN 'Y' ELSE 'N' END,
                    ISNULL((SELECT STRING_AGG(rp.name, ', ') FROM sys.server_role_members rm JOIN sys.server_principals rp ON rp.principal_id = rm.role_principal_id WHERE rm.member_principal_id = p.principal_id), p.type_desc)
                FROM sys.server_principals p
                WHERE p.type IN ('S', 'U')
                ORDER BY p.name";
                match self.execute_sql(session_id, query.to_string()).await {
                    Ok(res) => Ok(res
                        .rows
                        .into_iter()
                        .filter(|r| r.len() >= 5)
                        .map(|r| DbUserAccount {
                            username: r[0].value.clone(),
                            host: r[1].value.clone(),
                            superuser: r[2].value.eq_ignore_ascii_case("Y"),
                            can_login: r[3].value.eq_ignore_ascii_case("Y"),
                            roles_or_grants: r[4].value.clone(),
                        })
                        .collect()),
                    Err(_) => {
                        let basic = "SELECT name, type_desc, 'N', CASE WHEN is_disabled = 0 THEN 'Y' ELSE 'N' END FROM sys.server_principals WHERE type IN ('S', 'U') ORDER BY name";
                        let res = self.execute_sql(session_id, basic.to_string()).await?;
                        Ok(res
                            .rows
                            .into_iter()
                            .filter(|r| r.len() >= 4)
                            .map(|r| DbUserAccount {
                                username: r[0].value.clone(),
                                host: r[1].value.clone(),
                                superuser: false,
                                can_login: r[3].value.eq_ignore_ascii_case("Y"),
                                roles_or_grants: r[1].value.clone(),
                            })
                            .collect())
                    }
                }
            }
            "oracle" | "dm" => {
                let dba_sql = "SELECT u.USERNAME, u.ACCOUNT_STATUS FROM DBA_USERS u ORDER BY u.USERNAME";
                if let Ok(res) = self.execute_sql(session_id, dba_sql.to_string()).await {
                    let mut role_map: HashMap<String, Vec<String>> = HashMap::new();
                    if let Ok(rres) = self
                        .execute_sql(
                            session_id,
                            "SELECT GRANTEE, GRANTED_ROLE FROM DBA_ROLE_PRIVS ORDER BY GRANTEE, GRANTED_ROLE"
                                .to_string(),
                        )
                        .await
                    {
                        for row in rres.rows {
                            if row.len() >= 2 {
                                role_map
                                    .entry(row[0].value.clone())
                                    .or_default()
                                    .push(row[1].value.clone());
                            }
                        }
                    }
                    let mut users = Vec::with_capacity(res.rows.len());
                    for r in res.rows {
                        if r.len() >= 2 {
                            let uname = r[0].value.clone();
                            let status = r[1].value.clone();
                            let roles = role_map.remove(&uname).unwrap_or_default();
                            let is_dba = roles.iter().any(|rl| rl.eq_ignore_ascii_case("DBA"));
                            let detail = if roles.is_empty() {
                                status.clone()
                            } else {
                                format!("{status} · {}", roles.join(", "))
                            };
                            users.push(DbUserAccount {
                                username: uname,
                                host: String::new(),
                                superuser: is_dba,
                                can_login: !status.to_ascii_uppercase().contains("LOCK"),
                                roles_or_grants: detail,
                            });
                        }
                    }
                    return Ok(users);
                }

                // Fallback when current session lacks DBA_USERS privileges
                let mut self_status_map: HashMap<String, String> = HashMap::new();
                if let Ok(sres) = self
                    .execute_sql(
                        session_id,
                        "SELECT USERNAME, ACCOUNT_STATUS FROM USER_USERS".to_string(),
                    )
                    .await
                {
                    for row in sres.rows {
                        if row.len() >= 2 {
                            self_status_map.insert(row[0].value.clone(), row[1].value.clone());
                        }
                    }
                }
                let mut self_roles = Vec::new();
                if let Ok(rres) = self
                    .execute_sql(
                        session_id,
                        "SELECT GRANTED_ROLE FROM USER_ROLE_PRIVS ORDER BY GRANTED_ROLE".to_string(),
                    )
                    .await
                {
                    for row in rres.rows {
                        if let Some(c) = row.first() {
                            self_roles.push(c.value.clone());
                        }
                    }
                }
                let all_res = self
                    .execute_sql(
                        session_id,
                        "SELECT USERNAME FROM ALL_USERS ORDER BY USERNAME".to_string(),
                    )
                    .await?;
                Ok(all_res
                    .rows
                    .into_iter()
                    .filter_map(|r| r.first().map(|c| c.value.clone()))
                    .map(|uname| {
                        let st = self_status_map.get(&uname).cloned().unwrap_or_default();
                        let is_self = self_status_map.contains_key(&uname);
                        let can_login = !st.to_ascii_uppercase().contains("LOCK");
                        let roles_or_grants = if is_self && !self_roles.is_empty() {
                            format!("{st} · {}", self_roles.join(", "))
                        } else {
                            st
                        };
                        DbUserAccount {
                            username: uname,
                            host: String::new(),
                            superuser: is_self
                                && self_roles.iter().any(|rl| rl.eq_ignore_ascii_case("DBA")),
                            can_login,
                            roles_or_grants,
                        }
                    })
                    .collect())
            }
            "clickhouse" => {
                let query = "SELECT name, auth_type FROM system.users ORDER BY name";
                match self.execute_sql(session_id, query.to_string()).await {
                    Ok(res) => Ok(res
                        .rows
                        .into_iter()
                        .filter(|r| !r.is_empty())
                        .map(|r| DbUserAccount {
                            username: r[0].value.clone(),
                            host: String::new(),
                            superuser: r[0].value == "default",
                            can_login: true,
                            roles_or_grants: r.get(1).map(|c| c.value.clone()).unwrap_or_default(),
                        })
                        .collect()),
                    Err(_) => {
                        let res = self
                            .execute_sql(
                                session_id,
                                "SELECT name FROM system.users ORDER BY name".to_string(),
                            )
                            .await?;
                        Ok(res
                            .rows
                            .into_iter()
                            .filter_map(|r| r.first().map(|c| c.value.clone()))
                            .map(|name| DbUserAccount {
                                superuser: name == "default",
                                username: name,
                                host: String::new(),
                                can_login: true,
                                roles_or_grants: String::new(),
                            })
                            .collect())
                    }
                }
            }
            _ => Ok(Vec::new()),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn admin_user_ddl(
        &self,
        session_id: u64,
        action: &str,
        username: &str,
        host: &str,
        password: &str,
        privilege: &str,
        target_db: &str,
        flags: AdminUserFlags,
        apply: bool,
    ) -> Result<String, String> {
        let engine = self.session_engine(session_id).await?;
        let host_val = if host.trim().is_empty() { "%" } else { host.trim() };
        let grant_opt_suffix = if flags.with_grant_option {
            " WITH GRANT OPTION"
        } else {
            ""
        };
        let mut stmts: Vec<String> = match (engine.as_str(), action) {
            ("mysql" | "mariadb", "create") => {
                let mut list = vec![format!(
                    "CREATE USER {}@{} IDENTIFIED BY {}",
                    quote_sql_literal(username.trim()),
                    quote_sql_literal(host_val),
                    quote_sql_literal(password)
                )];
                if flags.superuser {
                    list.push(format!(
                        "GRANT ALL PRIVILEGES ON *.* TO {}@{}{grant_opt_suffix}",
                        quote_sql_literal(username.trim()),
                        quote_sql_literal(host_val)
                    ));
                }
                list
            }
            ("mysql" | "mariadb", "password") => vec![format!(
                "ALTER USER {}@{} IDENTIFIED BY {}",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val),
                quote_sql_literal(password)
            )],
            ("mysql" | "mariadb", "lock") => vec![format!(
                "ALTER USER {}@{} ACCOUNT LOCK",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val)
            )],
            ("mysql" | "mariadb", "unlock") => vec![format!(
                "ALTER USER {}@{} ACCOUNT UNLOCK",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val)
            )],
            ("mysql" | "mariadb", "grant") => {
                let db_scope = if target_db.trim().is_empty() || target_db.trim() == "*" {
                    "*.*".to_string()
                } else {
                    format!("{}.*", quote_ident(&engine, target_db.trim()))
                };
                vec![format!(
                    "GRANT {} ON {} TO {}@{}{grant_opt_suffix}",
                    sanitize_privilege(privilege),
                    db_scope,
                    quote_sql_literal(username.trim()),
                    quote_sql_literal(host_val)
                )]
            }
            ("mysql" | "mariadb", "revoke") => {
                let db_scope = if target_db.trim().is_empty() || target_db.trim() == "*" {
                    "*.*".to_string()
                } else {
                    format!("{}.*", quote_ident(&engine, target_db.trim()))
                };
                vec![format!(
                    "REVOKE {} ON {} FROM {}@{}",
                    sanitize_privilege(privilege),
                    db_scope,
                    quote_sql_literal(username.trim()),
                    quote_sql_literal(host_val)
                )]
            }
            ("mysql" | "mariadb", "drop") => vec![format!(
                "DROP USER {}@{}",
                quote_sql_literal(username.trim()),
                quote_sql_literal(host_val)
            )],
            ("postgres" | "kingbase", "create") => {
                let mut role_opts = vec!["LOGIN"];
                if flags.superuser {
                    role_opts.push("SUPERUSER");
                }
                if flags.createdb {
                    role_opts.push("CREATEDB");
                }
                if flags.createrole {
                    role_opts.push("CREATEROLE");
                }
                let pw_part = if password.is_empty() {
                    String::new()
                } else {
                    format!(" PASSWORD {}", quote_sql_literal(password))
                };
                vec![format!(
                    "CREATE ROLE {} WITH {}{}",
                    quote_ident(&engine, username.trim()),
                    role_opts.join(" "),
                    pw_part
                )]
            }
            ("postgres" | "kingbase", "password") => vec![format!(
                "ALTER ROLE {} WITH PASSWORD {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            )],
            ("postgres" | "kingbase", "lock") => vec![format!(
                "ALTER ROLE {} WITH NOLOGIN",
                quote_ident(&engine, username.trim())
            )],
            ("postgres" | "kingbase", "unlock") => vec![format!(
                "ALTER ROLE {} WITH LOGIN",
                quote_ident(&engine, username.trim())
            )],
            ("postgres" | "kingbase", "grant") => {
                let tdb = if target_db.trim().is_empty() || target_db.trim() == "*" {
                    self.get_session(session_id)
                        .await
                        .ok()
                        .map(|s| s.summary.lock().unwrap_or_else(|e| e.into_inner()).database.clone())
                        .filter(|d| !d.is_empty())
                        .unwrap_or_else(|| "postgres".into())
                } else {
                    target_db.trim().to_string()
                };
                let raw_priv = sanitize_privilege(privilege);
                let pg_db_priv = match raw_priv.as_str() {
                    "SELECT" | "SELECT, INSERT, UPDATE, DELETE" => "CONNECT",
                    "ALL PRIVILEGES" | "ALL" => "ALL PRIVILEGES",
                    other => other,
                };
                vec![format!(
                    "GRANT {} ON DATABASE {} TO {}{grant_opt_suffix}",
                    pg_db_priv,
                    quote_ident(&engine, &tdb),
                    quote_ident(&engine, username.trim())
                )]
            }
            ("postgres" | "kingbase", "revoke") => vec![format!(
                "REVOKE {} ON DATABASE {} FROM {}",
                sanitize_privilege(privilege),
                quote_ident(&engine, target_db.trim()),
                quote_ident(&engine, username.trim())
            )],
            ("postgres" | "kingbase", "drop") => {
                vec![format!("DROP ROLE {}", quote_ident(&engine, username.trim()))]
            }
            ("sqlserver", "create") => {
                let mut list = vec![format!(
                    "CREATE LOGIN {} WITH PASSWORD = {}",
                    quote_ident(&engine, username.trim()),
                    quote_sql_literal(password)
                )];
                if flags.superuser {
                    list.push(format!(
                        "ALTER SERVER ROLE [sysadmin] ADD MEMBER {}",
                        quote_ident(&engine, username.trim())
                    ));
                }
                list
            }
            ("sqlserver", "password") => vec![format!(
                "ALTER LOGIN {} WITH PASSWORD = {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            )],
            ("sqlserver", "lock") => vec![format!(
                "ALTER LOGIN {} DISABLE",
                quote_ident(&engine, username.trim())
            )],
            ("sqlserver", "unlock") => vec![format!(
                "ALTER LOGIN {} ENABLE",
                quote_ident(&engine, username.trim())
            )],
            ("sqlserver", "drop") => {
                vec![format!("DROP LOGIN {}", quote_ident(&engine, username.trim()))]
            }
            ("oracle" | "dm", "create") => {
                let mut list = vec![format!(
                    "CREATE USER {} IDENTIFIED BY {}",
                    quote_ident(&engine, username.trim()),
                    quote_ident(&engine, password)
                )];
                if flags.superuser {
                    list.push(format!(
                        "GRANT DBA TO {}{}",
                        quote_ident(&engine, username.trim()),
                        if flags.with_grant_option {
                            " WITH ADMIN OPTION"
                        } else {
                            ""
                        }
                    ));
                }
                list
            }
            ("oracle" | "dm", "password") => vec![format!(
                "ALTER USER {} IDENTIFIED BY {}",
                quote_ident(&engine, username.trim()),
                quote_ident(&engine, password)
            )],
            ("oracle" | "dm", "lock") => vec![format!(
                "ALTER USER {} ACCOUNT LOCK",
                quote_ident(&engine, username.trim())
            )],
            ("oracle" | "dm", "unlock") => vec![format!(
                "ALTER USER {} ACCOUNT UNLOCK",
                quote_ident(&engine, username.trim())
            )],
            ("oracle" | "dm", "grant") => vec![format!(
                "GRANT {} TO {}{}",
                sanitize_privilege(privilege),
                quote_ident(&engine, username.trim()),
                if flags.with_grant_option {
                    " WITH ADMIN OPTION"
                } else {
                    ""
                }
            )],
            ("oracle" | "dm", "revoke") => vec![format!(
                "REVOKE {} FROM {}",
                sanitize_privilege(privilege),
                quote_ident(&engine, username.trim())
            )],
            ("oracle" | "dm", "drop") => {
                vec![format!("DROP USER {} CASCADE", quote_ident(&engine, username.trim()))]
            }
            ("clickhouse", "create") => vec![format!(
                "CREATE USER {} IDENTIFIED BY {}",
                quote_ident(&engine, username.trim()),
                quote_sql_literal(password)
            )],
            ("clickhouse", "drop") => {
                vec![format!("DROP USER {}", quote_ident(&engine, username.trim()))]
            }
            _ => return Err(format!("User management action '{action}' is not supported for {engine}")),
        };

        if apply {
            for st in &stmts {
                self.execute_sql(session_id, st.clone()).await?;
            }
        }
        Ok(stmts
            .drain(..)
            .map(|s| format!("{s};"))
            .collect::<Vec<_>>()
            .join("\n"))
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

fn summarize_mysql_grants(rows: &[Vec<DbCell>]) -> String {
    let mut parts = Vec::new();
    for row in rows {
        if let Some(cell) = row.first() {
            let line = cell.value.trim();
            if line.is_empty() {
                continue;
            }
            // Strip trailing IDENTIFIED BY PASSWORD '...' if present on legacy MySQL 5.7
            let clean = line
                .split(" IDENTIFIED BY ")
                .next()
                .unwrap_or(line)
                .trim();
            let concise = clean
                .strip_prefix("GRANT ")
                .and_then(|rest| rest.split(" TO ").next())
                .unwrap_or(clean);
            if concise != "USAGE ON *.*" || rows.len() == 1 {
                parts.push(concise.to_string());
            }
        }
    }
    parts.join("; ")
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
