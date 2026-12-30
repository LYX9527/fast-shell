//! Gateway Configuration, Capability Domain Toggles, Cross-Platform App Data Discovery,
//! `0600` Atomic File Persistence, and One-Click MCP Client JSON Snippet Generation.

use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

pub const APP_IDENTIFIER: &str = "com.fastshell.workbench";
pub const BRIDGE_STATE_FILENAME: &str = "mcp-bridge.json";
pub const GATEWAY_CONFIG_FILENAME: &str = "mcp-gateway-config.json";
pub const AUDIT_LEDGER_FILENAME: &str = "mcp-audit.jsonl";
pub const MCP_SERVER_VERSION: &str = "1.1.1";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct McpCapabilityDomains {
    #[serde(default = "default_true")]
    pub connections: bool,
    #[serde(default = "default_true")]
    pub sql: bool,
    #[serde(default = "default_true")]
    pub filesql: bool,
    #[serde(default = "default_true")]
    pub redis: bool,
    #[serde(default = "default_true")]
    pub k8s: bool,
    #[serde(default = "default_true")]
    pub s3: bool,
    #[serde(default = "default_true")]
    pub ssh: bool,
    #[serde(default = "default_true")]
    pub api: bool,
    #[serde(default = "default_true")]
    pub netdiag: bool,
}

impl Default for McpCapabilityDomains {
    fn default() -> Self {
        Self {
            connections: true,
            sql: true,
            filesql: true,
            redis: true,
            k8s: true,
            s3: true,
            ssh: true,
            api: true,
            netdiag: true,
        }
    }
}

impl McpCapabilityDomains {
    pub fn is_tool_allowed(&self, tool_name: &str) -> bool {
        match normalize_tool_domain(tool_name) {
            "status" | "redact" | "audit" => true,
            "connections" => self.connections,
            "sql" => self.sql,
            "filesql" => self.filesql,
            "redis" => self.redis,
            "k8s" => self.k8s,
            "s3" => self.s3,
            "ssh" => self.ssh,
            "api" => self.api,
            "netdiag" => self.netdiag,
            _ => false,
        }
    }
}

pub fn normalize_tool_domain(tool_name: &str) -> &'static str {
    let t = tool_name.trim();
    match t {
        "status" | "fastshell_status" => "status",
        "redact" | "fastshell_redact" => "redact",
        "audit" | "fastshell_audit" => "audit",
        "connections.list" | "fastshell_connections_list" => "connections",
        "sql.query" | "sql.schema" | "fastshell_sql_query" | "fastshell_sql_schema" => "sql",
        "filesql.query" | "fastshell_filesql_query" => "filesql",
        "redis.inspect" | "fastshell_redis_inspect" => "redis",
        "k8s.inspect" | "fastshell_k8s_inspect" => "k8s",
        "s3.ls" | "fastshell_s3_ls" => "s3",
        "ssh.exec" | "fastshell_ssh_exec" => "ssh",
        "api.run" | "fastshell_api_run" => "api",
        "netdiag" | "fastshell_netdiag" => "netdiag",
        _ => "unknown",
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct McpGatewayConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_true")]
    pub prod_read_only_lock: bool,
    #[serde(default = "default_true")]
    pub zero_trust_redaction: bool,
    #[serde(default)]
    pub allowed_domains: McpCapabilityDomains,
}

fn default_true() -> bool {
    true
}

impl Default for McpGatewayConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            prod_read_only_lock: true,
            zero_trust_redaction: true,
            allowed_domains: McpCapabilityDomains::default(),
        }
    }
}

impl McpGatewayConfig {
    pub fn load_from_dir(app_data_dir: &Path) -> Self {
        let path = app_data_dir.join(GATEWAY_CONFIG_FILENAME);
        fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Self>(&bytes).ok())
            .unwrap_or_default()
    }

    pub fn save_to_dir(&self, app_data_dir: &Path) -> Result<(), String> {
        let path = app_data_dir.join(GATEWAY_CONFIG_FILENAME);
        let bytes = serde_json::to_vec_pretty(self).map_err(|e| e.to_string())?;
        write_secure_file_0600(&path, &bytes)
    }
}

/// Atomically writes `bytes` to `path` with strict `0600` owner-only permissions on Unix.
pub fn write_secure_file_0600(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("Failed to create dir {}: {e}", parent.display()))?;
    }
    let pid = std::process::id();
    let nonce: u32 = rand::random();
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("mcp.tmp");
    let tmp_path = path.with_file_name(format!(".{file_name}.{pid}.{nonce:08x}.tmp"));

    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp_path)
            .map_err(|e| format!("Failed to open temp file {}: {e}", tmp_path.display()))?;
        f.write_all(bytes)
            .and_then(|_| f.sync_all())
            .map_err(|e| {
                let _ = fs::remove_file(&tmp_path);
                format!("Failed to write {}: {e}", tmp_path.display())
            })?;
        let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600));
    }

    #[cfg(not(unix))]
    {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)
            .map_err(|e| format!("Failed to open temp file {}: {e}", tmp_path.display()))?;
        f.write_all(bytes)
            .and_then(|_| f.sync_all())
            .map_err(|e| {
                let _ = fs::remove_file(&tmp_path);
                format!("Failed to write {}: {e}", tmp_path.display())
            })?;
    }

    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("Failed to publish {}: {e}", path.display())
    })
}

/// Discovers candidate FastShell application data directories across macOS, Windows, and Linux.
pub fn discover_app_data_dirs() -> Vec<PathBuf> {
    if let Ok(override_dir) = std::env::var("FASTSHELL_APP_DATA_DIR") {
        let trimmed = override_dir.trim();
        if !trimmed.is_empty() {
            return vec![PathBuf::from(trimmed)];
        }
    }

    let mut dirs = Vec::new();
    let mut push_unique = |p: PathBuf| {
        if !dirs.contains(&p) {
            dirs.push(p);
        }
    };

    if let Ok(home) = std::env::var("HOME") {
        let home_pb = PathBuf::from(&home);
        // macOS standard Application Support
        push_unique(
            home_pb
                .join("Library")
                .join("Application Support")
                .join(APP_IDENTIFIER),
        );
        push_unique(
            home_pb
                .join("Library")
                .join("Application Support")
                .join("FastShell"),
        );
        // Linux XDG
        if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
            if !xdg.trim().is_empty() {
                push_unique(PathBuf::from(xdg).join(APP_IDENTIFIER));
            }
        }
        push_unique(home_pb.join(".config").join(APP_IDENTIFIER));
        push_unique(home_pb.join(".local").join("share").join(APP_IDENTIFIER));
    }

    if let Ok(appdata) = std::env::var("APPDATA") {
        if !appdata.trim().is_empty() {
            push_unique(PathBuf::from(appdata).join(APP_IDENTIFIER));
        }
    }
    if let Ok(local_appdata) = std::env::var("LOCALAPPDATA") {
        if !local_appdata.trim().is_empty() {
            push_unique(PathBuf::from(local_appdata).join(APP_IDENTIFIER));
        }
    }

    if dirs.is_empty() {
        dirs.push(std::env::temp_dir().join(APP_IDENTIFIER));
    }
    dirs
}

pub fn primary_app_data_dir() -> PathBuf {
    if let Ok(override_dir) = std::env::var("FASTSHELL_APP_DATA_DIR") {
        let trimmed = override_dir.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join(APP_IDENTIFIER);
        }
    }
    #[cfg(windows)]
    {
        if let Ok(appdata) = std::env::var("APPDATA") {
            return PathBuf::from(appdata).join(APP_IDENTIFIER);
        }
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
            if !xdg.trim().is_empty() {
                return PathBuf::from(xdg).join(APP_IDENTIFIER);
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(".config").join(APP_IDENTIFIER);
        }
    }
    discover_app_data_dirs()
        .into_iter()
        .next()
        .unwrap_or_else(|| std::env::temp_dir().join(APP_IDENTIFIER))
}

/// Resolves the best path to the `fs` CLI executable for MCP client configuration snippets.
pub fn resolve_fs_binary_path(explicit_hint: Option<&str>) -> String {
    if let Some(hint) = explicit_hint {
        let t = hint.trim();
        if !t.is_empty() {
            return t.to_string();
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(name) = exe.file_name().and_then(|s| s.to_str()) {
            if name == "fs" || name == "fs.exe" {
                return exe.to_string_lossy().into_owned();
            }
        }
        // If called from inside FastShell.app/Contents/MacOS/FastShell or Windows install dir,
        // check sibling fs(.exe), Plugins/fs.exe, resources/Plugins/fs.exe, and Contents/Helpers/fs.
        let bin_name = if cfg!(windows) { "fs.exe" } else { "fs" };
        if let Some(exe_dir) = exe.parent() {
            let sibling_fs = exe_dir.join(bin_name);
            if sibling_fs.is_file() {
                return sibling_fs.to_string_lossy().into_owned();
            }
            let plugins_fs = exe_dir.join("Plugins").join(bin_name);
            if plugins_fs.is_file() {
                return plugins_fs.to_string_lossy().into_owned();
            }
            let res_plugins_fs = exe_dir.join("resources").join("Plugins").join(bin_name);
            if res_plugins_fs.is_file() {
                return res_plugins_fs.to_string_lossy().into_owned();
            }
            if let Some(contents_dir) = exe_dir.parent() {
                let helper_fs = contents_dir.join("Helpers").join("fs");
                if helper_fs.is_file() {
                    return helper_fs.to_string_lossy().into_owned();
                }
            }
        }
    }
    #[cfg(windows)]
    {
        if let Ok(local_appdata) = std::env::var("LOCALAPPDATA") {
            for sub in ["FastShell\\Plugins\\fs.exe", "Programs\\FastShell\\Plugins\\fs.exe"] {
                let candidate = Path::new(&local_appdata).join(sub);
                if candidate.is_file() {
                    return candidate.to_string_lossy().into_owned();
                }
            }
        }
        if let Ok(prog_files) = std::env::var("ProgramFiles") {
            let candidate = Path::new(&prog_files).join("FastShell\\Plugins\\fs.exe");
            if candidate.is_file() {
                return candidate.to_string_lossy().into_owned();
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        let app_helper = Path::new("/Applications/FastShell.app/Contents/Helpers/fs");
        if app_helper.is_file() {
            return app_helper.to_string_lossy().into_owned();
        }
        let app_macos = Path::new("/Applications/FastShell.app/Contents/MacOS/fs");
        if app_macos.is_file() {
            return app_macos.to_string_lossy().into_owned();
        }
    }
    "fs".to_string()
}

/// Generates ready-to-paste `mcpServers` JSON configuration for Claude Code, Cursor, or Antigravity.
pub fn generate_mcp_client_config(client: &str, fs_bin_override: Option<&str>) -> serde_json::Value {
    let command = resolve_fs_binary_path(fs_bin_override);
    let client_norm = client.trim().to_ascii_lowercase();
    match client_norm.as_str() {
        "claude" | "claude-code" | "claudecode" => serde_json::json!({
            "mcpServers": {
                "fastshell": {
                    "type": "stdio",
                    "command": command,
                    "args": ["mcp", "serve"]
                }
            }
        }),
        "cursor" => serde_json::json!({
            "mcpServers": {
                "fastshell": {
                    "command": command,
                    "args": ["mcp", "serve"]
                }
            }
        }),
        "antigravity" | "agy" => serde_json::json!({
            "mcpServers": {
                "fastshell": {
                    "command": command,
                    "args": ["mcp", "serve"],
                    "disabled": false
                }
            }
        }),
        _ => serde_json::json!({
            "mcpServers": {
                "fastshell": {
                    "command": command,
                    "args": ["mcp", "serve"]
                }
            }
        }),
    }
}
