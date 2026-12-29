//! Zero-Trust Security & Prod Read-Only Policy Guard (`PolicyGuard`).
//!
//! Enforces strict capability domain checks and protocol-specific read-only invariants:
//! - **SQL**: Single read-only query enforcement; strips comments, string literals, and quoted identifiers,
//!   then intercepts any mutating/DDL/DCL/transaction keywords anywhere in the token stream — including
//!   writable CTEs (`WITH d AS (DELETE FROM users RETURNING *) SELECT * FROM d`), `EXPLAIN ANALYZE DELETE`,
//!   `SELECT ... INTO OUTFILE`, and multi-statement chains (`SELECT 1; DROP TABLE x`).
//! - **Redis**: Non-blocking read-only command whitelist (`GET`, `SCAN`, `HGETALL`, `TTL`, `TYPE`, `INFO`, etc.);
//!   blocks all writes (`SET`, `DEL`, `FLUSHALL`, `EVAL`, etc.) and blocking/streaming commands (`BLPOP`, `SUBSCRIBE`, `MONITOR`).
//! - **SSH**: Non-shell `argv` validation with strict read-only diagnostic command whitelist and dangerous flag blocks
//!   (`rm`, `kill`, `systemctl stop`, `ip link set ... down`, `find -exec/-delete`, `sed -i`, shell interpreters).
//! - **PROD Read-Only Lock**: Blocks any non-read-only action (including non-GET/HEAD/OPTIONS HTTP API calls) against `PROD` targets.

use crate::config::McpGatewayConfig;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PolicyVerdict {
    Allowed,
    Blocked(String),
}

impl PolicyVerdict {
    pub fn into_result(self) -> Result<(), String> {
        match self {
            Self::Allowed => Ok(()),
            Self::Blocked(reason) => Err(reason),
        }
    }
}

pub struct PolicyGuard;

impl PolicyGuard {
    pub fn check_domain(config: &McpGatewayConfig, tool_name: &str) -> PolicyVerdict {
        if config.allowed_domains.is_tool_allowed(tool_name) {
            PolicyVerdict::Allowed
        } else {
            PolicyVerdict::Blocked(format!(
                "Policy denied: capability domain for tool '{tool_name}' is disabled in FastShell MCP Gateway settings"
            ))
        }
    }

    pub fn check_prod_api_method(
        config: &McpGatewayConfig,
        env_tier: &str,
        http_method: &str,
    ) -> PolicyVerdict {
        if config.prod_read_only_lock && is_prod_tier(env_tier) {
            let m = http_method.trim().to_ascii_uppercase();
            if !matches!(m.as_str(), "GET" | "HEAD" | "OPTIONS") {
                return PolicyVerdict::Blocked(format!(
                    "PROD Read-Only Lock: HTTP method '{m}' is blocked on PROD API targets (only GET/HEAD/OPTIONS allowed)"
                ));
            }
        }
        PolicyVerdict::Allowed
    }

    /// Validates that `sql` consists of exactly ONE strictly read-only SQL query.
    /// Intercepts writable CTEs (`WITH d AS (DELETE/UPDATE/INSERT/MERGE ...)`), multi-statement chains,
    /// `SELECT ... INTO OUTFILE/DUMPFILE`, mutating `PRAGMA key = val`, and DDL/DML/DCL commands.
    pub fn validate_readonly_sql(sql: &str) -> PolicyVerdict {
        let trimmed = sql.trim();
        if trimmed.is_empty() {
            return PolicyVerdict::Blocked("SQL query cannot be empty".into());
        }
        if trimmed.len() > 256 * 1024 {
            return PolicyVerdict::Blocked("SQL query exceeds 256 KiB safety limit".into());
        }

        let lexed = match lex_sql_keywords(trimmed) {
            Ok(v) => v,
            Err(reason) => return PolicyVerdict::Blocked(reason),
        };

        if lexed.statements.is_empty() {
            return PolicyVerdict::Blocked("SQL query contains no executable statement".into());
        }
        if lexed.statements.len() > 1 {
            return PolicyVerdict::Blocked(
                "Policy denied: multi-statement SQL chains are prohibited; submit a single read-only query".into(),
            );
        }

        let tokens = &lexed.statements[0];
        let first = tokens[0].as_str();

        if first == "PRAGMA" {
            if lexed.has_equals_operator {
                return PolicyVerdict::Blocked(
                    "Policy denied: mutating PRAGMA assignment ('=') is prohibited in read-only mode".into(),
                );
            }
            if let Some(pragma_name) = tokens.get(1).map(|s| s.as_str()) {
                if matches!(
                    pragma_name,
                    "WAL_CHECKPOINT"
                        | "SHRINK_MEMORY"
                        | "OPTIMIZE"
                        | "WRITABLE_SCHEMA"
                        | "SECURE_DELETE"
                        | "JOURNAL_MODE"
                        | "SYNCHRONOUS"
                        | "FOREIGN_KEYS"
                        | "AUTO_VACUUM"
                        | "INCREMENTAL_VACUUM"
                ) {
                    return PolicyVerdict::Blocked(format!(
                        "Policy denied: mutating PRAGMA '{pragma_name}' is prohibited in read-only mode"
                    ));
                }
            }
            return PolicyVerdict::Allowed;
        }

        const ALLOWED_LEADING: &[&str] = &[
            "SELECT", "WITH", "SHOW", "EXPLAIN", "DESCRIBE", "DESC", "VALUES",
        ];
        if !ALLOWED_LEADING.contains(&first) {
            return PolicyVerdict::Blocked(format!(
                "Policy denied: statement starting with '{first}' is prohibited; only read-only queries (SELECT/WITH/SHOW/EXPLAIN/DESCRIBE) are permitted"
            ));
        }

        const FORBIDDEN_KEYWORDS: &[&str] = &[
            "INSERT",
            "UPDATE",
            "DELETE",
            "MERGE",
            "UPSERT",
            "REPLACE",
            "CREATE",
            "ALTER",
            "DROP",
            "TRUNCATE",
            "RENAME",
            "COMMENT",
            "GRANT",
            "REVOKE",
            "CALL",
            "EXEC",
            "EXECUTE",
            "COPY",
            "LOAD",
            "IMPORT",
            "EXPORT",
            "INSTALL",
            "APC",
            "VACUUM",
            "REINDEX",
            "OPTIMIZE",
            "ANALYZE",
            "ATTACH",
            "DETACH",
            "BEGIN",
            "START",
            "COMMIT",
            "ROLLBACK",
            "SAVEPOINT",
            "RELEASE",
            "SET",
            "RESET",
            "USE",
            "LOCK",
            "UNLOCK",
            "KILL",
            "SHUTDOWN",
            "PREPARE",
            "DEALLOCATE",
            "LISTEN",
            "NOTIFY",
            "DO",
        ];

        for tok in tokens {
            if FORBIDDEN_KEYWORDS.contains(&tok.as_str()) {
                return PolicyVerdict::Blocked(format!(
                    "Policy denied: mutating or unsafe SQL keyword '{tok}' detected (writable CTEs and side-effecting subqueries are strictly blocked)"
                ));
            }
        }

        // Block `SELECT ... INTO OUTFILE` / `INTO DUMPFILE` / PostgreSQL `SELECT ... INTO <table> FROM`
        for (idx, tok) in tokens.iter().enumerate() {
            if tok == "INTO" {
                let next = tokens.get(idx + 1).map(|s| s.as_str()).unwrap_or("");
                if matches!(next, "OUTFILE" | "DUMPFILE" | "TEMP" | "TEMPORARY" | "TABLE") {
                    return PolicyVerdict::Blocked(format!(
                        "Policy denied: 'SELECT ... INTO {next}' is prohibited in read-only mode"
                    ));
                }
                // Also block `SELECT ... INTO new_table FROM ...`
                return PolicyVerdict::Blocked(
                    "Policy denied: 'SELECT ... INTO' clause is prohibited in read-only mode".into(),
                );
            }
            // Block dangerous file/command functions in Postgres/MySQL/DuckDB
            if matches!(
                tok.as_str(),
                "PG_READ_FILE"
                    | "PG_READ_BINARY_FILE"
                    | "PG_LS_DIR"
                    | "PG_TERMINATE_BACKEND"
                    | "PG_CANCEL_BACKEND"
                    | "PG_RELOAD_CONF"
                    | "PG_ROTATE_LOGFILE"
                    | "LO_IMPORT"
                    | "LO_EXPORT"
                    | "LOAD_FILE"
                    | "XP_CMDSHELL"
            ) {
                return PolicyVerdict::Blocked(format!(
                    "Policy denied: administrative SQL function '{tok}' is prohibited"
                ));
            }
        }

        PolicyVerdict::Allowed
    }

    /// Validates a Redis command vector against the strict read-only, non-blocking whitelist.
    pub fn validate_readonly_redis_command(args: &[String]) -> PolicyVerdict {
        if args.is_empty() {
            return PolicyVerdict::Blocked("Redis command cannot be empty".into());
        }
        let cmd = args[0].trim().to_ascii_uppercase();
        let sub = args
            .get(1)
            .map(|s| s.trim().to_ascii_uppercase())
            .unwrap_or_default();

        const READONLY_SINGLE: &[&str] = &[
            "PING",
            "ECHO",
            "INFO",
            "DBSIZE",
            "TIME",
            "LASTSAVE",
            "ROLE",
            "SCAN",
            "TYPE",
            "TTL",
            "PTTL",
            "EXPIRETIME",
            "PEXPIRETIME",
            "EXISTS",
            "STRLEN",
            "GET",
            "MGET",
            "GETRANGE",
            "SUBSTR",
            "GETBIT",
            "BITCOUNT",
            "BITPOS",
            "HGET",
            "HMGET",
            "HGETALL",
            "HKEYS",
            "HVALS",
            "HLEN",
            "HEXISTS",
            "HSTRLEN",
            "HSCAN",
            "HRANDFIELD",
            "LLEN",
            "LRANGE",
            "LINDEX",
            "LPOS",
            "SCARD",
            "SMEMBERS",
            "SISMEMBER",
            "SMISMEMBER",
            "SRANDMEMBER",
            "SSCAN",
            "SINTER",
            "SUNION",
            "SDIFF",
            "SINTERCARD",
            "ZCARD",
            "ZCOUNT",
            "ZLEXCOUNT",
            "ZRANGE",
            "ZRANGEBYSCORE",
            "ZRANGEBYLEX",
            "ZREVRANGE",
            "ZREVRANGEBYSCORE",
            "ZREVRANGEBYLEX",
            "ZRANK",
            "ZREVRANK",
            "ZSCORE",
            "ZMSCORE",
            "ZSCAN",
            "ZRANDMEMBER",
            "XLEN",
            "XRANGE",
            "XREVRANGE",
            "XPENDING",
            "PFCOUNT",
            "GEOPOS",
            "GEODIST",
            "GEOHASH",
            "GEOSEARCH",
        ];

        if READONLY_SINGLE.contains(&cmd.as_str()) {
            return PolicyVerdict::Allowed;
        }

        match cmd.as_str() {
            "MEMORY" if matches!(sub.as_str(), "USAGE" | "STATS" | "DOCTOR" | "MALLOC-STATS") => {
                PolicyVerdict::Allowed
            }
            "OBJECT" if matches!(sub.as_str(), "ENCODING" | "FREQ" | "IDLETIME" | "REFCOUNT") => {
                PolicyVerdict::Allowed
            }
            "XINFO" if matches!(sub.as_str(), "STREAM" | "GROUPS" | "CONSUMERS") => {
                PolicyVerdict::Allowed
            }
            "SLOWLOG" if matches!(sub.as_str(), "GET" | "LEN") => PolicyVerdict::Allowed,
            "CLIENT" if matches!(sub.as_str(), "LIST" | "INFO" | "ID" | "GETNAME") => {
                PolicyVerdict::Allowed
            }
            "CLUSTER"
                if matches!(
                    sub.as_str(),
                    "INFO" | "NODES" | "SLOTS" | "SHARDS" | "KEYSLOT" | "MYID"
                ) =>
            {
                PolicyVerdict::Allowed
            }
            "COMMAND" if matches!(sub.as_str(), "COUNT" | "INFO" | "DOCS" | "LIST") => {
                PolicyVerdict::Allowed
            }
            "XREAD" => {
                if args
                    .iter()
                    .any(|a| a.trim().eq_ignore_ascii_case("BLOCK"))
                {
                    PolicyVerdict::Blocked(
                        "Policy denied: blocking 'XREAD BLOCK' is prohibited over MCP/CLI".into(),
                    )
                } else {
                    PolicyVerdict::Allowed
                }
            }
            _ => PolicyVerdict::Blocked(format!(
                "Policy denied: Redis command '{cmd}{}' is not in the read-only non-blocking whitelist",
                if sub.is_empty() {
                    String::new()
                } else {
                    format!(" {sub}")
                }
            )),
        }
    }

    /// Validates an SSH `argv` command array for zero shell injection and read-only operational safety.
    pub fn validate_readonly_ssh_argv(argv: &[String]) -> PolicyVerdict {
        if argv.is_empty() {
            return PolicyVerdict::Blocked("SSH command argv cannot be empty".into());
        }
        if argv.len() > 32 {
            return PolicyVerdict::Blocked("SSH command argv exceeds 32 arguments limit".into());
        }

        for (idx, arg) in argv.iter().enumerate() {
            if arg.len() > 1024 {
                return PolicyVerdict::Blocked(format!(
                    "SSH argument #{idx} exceeds 1024-byte safety limit"
                ));
            }
            if arg.chars().any(|c| c.is_control()) {
                return PolicyVerdict::Blocked(format!(
                    "Policy denied: control characters or newlines in SSH argument #{idx}"
                ));
            }
            // Reject shell chaining / redirection / command substitution operators in arguments
            if arg.contains("$(")
                || arg.contains('`')
                || arg == "|"
                || arg == "||"
                || arg == "&&"
                || arg == ";"
                || arg == "&"
                || arg.starts_with('>')
                || arg.starts_with('<')
                || (idx == 0 && arg.contains([';', '|', '&', '>', '<', ' ', '\t']))
            {
                return PolicyVerdict::Blocked(format!(
                    "Policy denied: shell metacharacters or unsplit shell pipeline in argument '{arg}'"
                ));
            }
        }

        let prog_raw = argv[0].trim();
        if prog_raw.is_empty() {
            return PolicyVerdict::Blocked("SSH executable name cannot be empty".into());
        }
        let base_prog = prog_raw
            .rsplit('/')
            .next()
            .unwrap_or(prog_raw)
            .to_ascii_lowercase();

        const ALLOWED_SSH_PROGS: &[&str] = &[
            "uname",
            "uptime",
            "hostname",
            "whoami",
            "id",
            "date",
            "timedatectl",
            "df",
            "du",
            "free",
            "vm_stat",
            "vmstat",
            "iostat",
            "mpstat",
            "lscpu",
            "lsblk",
            "ps",
            "ls",
            "stat",
            "file",
            "cat",
            "head",
            "tail",
            "wc",
            "grep",
            "egrep",
            "fgrep",
            "rg",
            "find",
            "which",
            "whereis",
            "ss",
            "netstat",
            "lsof",
            "ip",
            "ifconfig",
            "ping",
            "dig",
            "nslookup",
            "host",
            "traceroute",
            "tracepath",
            "mtr",
            "systemctl",
            "journalctl",
            "docker",
            "kubectl",
            "top",
        ];

        if !ALLOWED_SSH_PROGS.contains(&base_prog.as_str()) {
            return PolicyVerdict::Blocked(format!(
                "Policy denied: SSH command '{base_prog}' is not permitted by the read-only diagnostic whitelist"
            ));
        }

        let rest: Vec<String> = argv[1..].iter().map(|s| s.trim().to_string()).collect();
        let rest_lower: Vec<String> = rest.iter().map(|s| s.to_ascii_lowercase()).collect();

        // Guard sensitive credential paths from direct file reading
        for arg in &rest_lower {
            if arg.contains("/etc/shadow")
                || arg.contains("/etc/gshadow")
                || arg.contains(".ssh/id_")
                || arg.ends_with(".pem")
                || arg.ends_with(".key")
                || arg.ends_with("/.env")
                || arg == ".env"
                || arg.contains("aws/credentials")
                || arg.contains("/proc/kcore")
            {
                return PolicyVerdict::Blocked(format!(
                    "Policy denied: direct access to sensitive credential path '{arg}' is prohibited"
                ));
            }
        }

        match base_prog.as_str() {
            "timedatectl" => {
                if !rest_lower.is_empty() && !matches!(rest_lower[0].as_str(), "status" | "show") {
                    return PolicyVerdict::Blocked(
                        "Policy denied: timedatectl only permits 'status' or 'show'".into(),
                    );
                }
            }
            "tail" | "journalctl" => {
                if rest_lower
                    .iter()
                    .any(|a| a == "-f" || a == "-F" || a.starts_with("--follow") || a.starts_with("--vacuum"))
                {
                    return PolicyVerdict::Blocked(format!(
                        "Policy denied: interactive follow or mutating flags are prohibited for '{base_prog}'"
                    ));
                }
            }
            "top" => {
                let bounded = (rest_lower.contains(&"-b".to_string()) && rest_lower.contains(&"-n".to_string()))
                    || rest_lower.contains(&"-l".to_string());
                if !bounded {
                    return PolicyVerdict::Blocked(
                        "Policy denied: 'top' requires non-interactive batch mode ('top -b -n 1' on Linux or 'top -l 1' on macOS)".into(),
                    );
                }
            }
            "find" => {
                for flag in &rest_lower {
                    if matches!(
                        flag.as_str(),
                        "-exec" | "-execdir" | "-ok" | "-okdir" | "-delete" | "-fprint" | "-fprint0" | "-fprintf" | "-fls"
                    ) {
                        return PolicyVerdict::Blocked(format!(
                            "Policy denied: mutating or exec flag '{flag}' is prohibited in 'find'"
                        ));
                    }
                }
            }
            "ip" => {
                if rest_lower
                    .iter()
                    .any(|a| matches!(a.as_str(), "set" | "add" | "del" | "delete" | "replace" | "change" | "flush" | " monitor"))
                {
                    return PolicyVerdict::Blocked(
                        "Policy denied: 'ip' only allows read-only show/list inspection (e.g. 'ip addr', 'ip route', 'ip link show')".into(),
                    );
                }
            }
            "ifconfig" => {
                if rest_lower
                    .iter()
                    .any(|a| matches!(a.as_str(), "up" | "down" | "add" | "del" | "alias" | "-alias" | "mtu" | "promisc"))
                {
                    return PolicyVerdict::Blocked(
                        "Policy denied: mutating 'ifconfig' interface state change is prohibited".into(),
                    );
                }
            }
            "ping" => {
                if !rest_lower.iter().any(|a| a == "-c" || a.starts_with("-c")) {
                    return PolicyVerdict::Blocked(
                        "Policy denied: 'ping' requires a bounded packet count ('-c <count>')".into(),
                    );
                }
            }
            "systemctl" => {
                let sub = rest_lower
                    .iter()
                    .find(|a| !a.starts_with('-'))
                    .map(|s| s.as_str())
                    .unwrap_or("");
                if !matches!(
                    sub,
                    "status"
                        | "list-units"
                        | "list-unit-files"
                        | "list-timers"
                        | "list-sockets"
                        | "is-active"
                        | "is-enabled"
                        | "is-failed"
                        | "show"
                ) {
                    return PolicyVerdict::Blocked(format!(
                        "Policy denied: 'systemctl {sub}' is prohibited; only read-only status/list/show subcommands are permitted"
                    ));
                }
            }
            "docker" => {
                let sub = rest_lower
                    .iter()
                    .find(|a| !a.starts_with('-'))
                    .map(|s| s.as_str())
                    .unwrap_or("");
                if !matches!(
                    sub,
                    "ps" | "inspect" | "logs" | "stats" | "info" | "version" | "images" | "top" | "port"
                ) {
                    return PolicyVerdict::Blocked(format!(
                        "Policy denied: 'docker {sub}' is prohibited; only read-only inspection subcommands are permitted"
                    ));
                }
                if sub == "logs" && rest_lower.iter().any(|a| a == "-f" || a == "--follow") {
                    return PolicyVerdict::Blocked(
                        "Policy denied: 'docker logs -f' unbounded follow is prohibited".into(),
                    );
                }
                if sub == "stats" && !rest_lower.iter().any(|a| a == "--no-stream") {
                    return PolicyVerdict::Blocked(
                        "Policy denied: 'docker stats' requires '--no-stream'".into(),
                    );
                }
            }
            "kubectl" => {
                let sub = rest_lower
                    .iter()
                    .find(|a| !a.starts_with('-'))
                    .map(|s| s.as_str())
                    .unwrap_or("");
                if !matches!(
                    sub,
                    "get" | "describe" | "logs" | "top" | "version" | "api-resources" | "cluster-info" | "events"
                ) {
                    return PolicyVerdict::Blocked(format!(
                        "Policy denied: 'kubectl {sub}' is prohibited; only read-only inspection subcommands are permitted"
                    ));
                }
                if rest_lower.iter().any(|a| a == "-f" || a == "--follow" || a == "-w" || a == "--watch") {
                    return PolicyVerdict::Blocked(
                        "Policy denied: unbounded '--follow' or '--watch' is prohibited for kubectl".into(),
                    );
                }
            }
            _ => {}
        }

        PolicyVerdict::Allowed
    }
}

pub fn is_prod_tier(env_tier: &str) -> bool {
    let u = env_tier.trim().to_ascii_uppercase();
    u == "PROD" || u == "PRODUCTION"
}

struct LexedSql {
    /// Uppercase unquoted SQL keyword/identifier tokens per semicolon-separated statement.
    statements: Vec<Vec<String>>,
    has_equals_operator: bool,
}

fn lex_sql_keywords(sql: &str) -> Result<LexedSql, String> {
    let bytes = sql.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let mut statements: Vec<Vec<String>> = Vec::new();
    let mut current: Vec<String> = Vec::new();
    let mut has_equals = false;

    while i < len {
        let b = bytes[i];
        // Line comment `--`
        if b == b'-' && bytes.get(i + 1) == Some(&b'-') {
            i += 2;
            while i < len && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        // MySQL `#` line comment
        if b == b'#' {
            i += 1;
            while i < len && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        // Block comment `/* ... */` (note: MySQL conditional `/*!50000 DROP ... */` MUST NOT hide keywords!)
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            if bytes.get(i + 2) == Some(&b'!') {
                return Err(
                    "Policy denied: MySQL executable conditional comments ('/*! ... */') are prohibited in read-only mode"
                        .into(),
                );
            }
            i += 2;
            let mut closed = false;
            while i + 1 < len {
                if bytes[i] == b'*' && bytes[i + 1] == b'/' {
                    i += 2;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if !closed {
                return Err("Malformed SQL: unclosed block comment '/*'".into());
            }
            continue;
        }
        // Single-quoted string literal `'...'`
        if b == b'\'' {
            i += 1;
            let mut closed = false;
            while i < len {
                if bytes[i] == b'\\' {
                    i += 2;
                    continue;
                }
                if bytes[i] == b'\'' {
                    if bytes.get(i + 1) == Some(&b'\'') {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if !closed {
                return Err("Malformed SQL: unclosed string literal".into());
            }
            continue;
        }
        // Quoted identifiers `"..."`, `` `...` ``, `[...]`
        if b == b'"' || b == b'`' || b == b'[' {
            let close_ch = if b == b'[' { b']' } else { b };
            i += 1;
            let mut closed = false;
            while i < len {
                if bytes[i] == close_ch {
                    if close_ch != b']' && bytes.get(i + 1) == Some(&close_ch) {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if !closed {
                return Err("Malformed SQL: unclosed quoted identifier".into());
            }
            current.push("__QUOTED_IDENT__".to_string());
            continue;
        }
        // PostgreSQL dollar-quoted string `$tag$...$tag$`
        if b == b'$' {
            let mut tag_end = i + 1;
            while tag_end < len && (bytes[tag_end].is_ascii_alphanumeric() || bytes[tag_end] == b'_') {
                tag_end += 1;
            }
            if tag_end < len && bytes[tag_end] == b'$' && (tag_end == i + 1 || !bytes[i + 1].is_ascii_digit()) {
                let tag = &sql[i..=tag_end];
                let body_start = tag_end + 1;
                if let Some(rel_close) = sql[body_start..].find(tag) {
                    i = body_start + rel_close + tag.len();
                    continue;
                } else {
                    return Err("Malformed SQL: unclosed dollar-quoted string".into());
                }
            }
        }
        // Statement separator `;`
        if b == b';' {
            if !current.is_empty() {
                statements.push(std::mem::take(&mut current));
            }
            i += 1;
            continue;
        }
        if b == b'=' {
            has_equals = true;
            i += 1;
            continue;
        }
        // Unquoted word token (keyword or identifier)
        if b.is_ascii_alphabetic() || b == b'_' {
            let start = i;
            i += 1;
            while i < len && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' || bytes[i] == b'$') {
                i += 1;
            }
            current.push(sql[start..i].to_ascii_uppercase());
            continue;
        }
        if let Some(ch) = sql[i..].chars().next() {
            i += ch.len_utf8();
        } else {
            break;
        }
    }

    if !current.is_empty() {
        statements.push(current);
    }

    Ok(LexedSql {
        statements,
        has_equals_operator: has_equals,
    })
}
