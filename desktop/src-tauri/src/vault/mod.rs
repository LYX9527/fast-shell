//! Workbench Vault Models, App Data Store Root, and Submodule Re-exports.

mod api_library;
mod config_importers;
mod os_keychain;
mod profiles;
mod secret_store;

pub use api_library::import_connections_archive;
#[allow(unused_imports)]
pub use api_library::ParsedConnectionsArchive;
pub use secret_store::{
    parse_navicat_ncx_entries_with_existing, parse_openssh_config, read_import_file_lossless,
    SecretVault,
};
#[allow(unused_imports)]
pub use secret_store::{parse_navicat_ncx, parse_navicat_ncx_entries};

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const APP_IDENTIFIER: &str = "com.fastshell.workbench";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshHopConfig {
    pub host: String,
    pub port: u16,
    pub user: String,
    /// "password" | "privateKey" | "agent" | "keyboardInteractive"
    pub auth_type: String,
    #[serde(default)]
    pub private_key_path: String,
    #[serde(default)]
    pub agent_path: String,
    #[serde(default)]
    pub secret_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConnectionProfile {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub group: String,
    #[serde(default)]
    pub group_id: Option<String>,
    #[serde(default)]
    pub icon: String,
    /// "ssh" | "localTerminal" | "database" | "redis" | "kafka" | "mqtt" | "vectordb" | "rdp" | "vnc" | "telnet" | "serial" | "mosh" | "api"
    pub kind: String,
    /// Sub-engine, e.g. "postgres" | "mysql" | "mariadb" | "sqlite" | "sqlserver" | "oracle" | "clickhouse" | "dm" | "kingbase"
    /// or for vectordb: "qdrant" | "elasticsearch" | "weaviate" | "milvus" | "pgvector"
    #[serde(default)]
    pub engine: String,
    #[serde(default)]
    pub host: String,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub user: String,
    #[serde(default)]
    pub database: String,
    /// File path for SQLite or PKCS#12 or SSH private key
    #[serde(default)]
    pub file_path: String,
    /// "automatic" | "verify" | "encryptOnly" | "plain"
    #[serde(default = "default_tls_mode")]
    pub tls_mode: String,
    #[serde(default)]
    pub ca_pem: String,
    /// Optional saved SSH profile ID for automatic 127.0.0.1:0 SSH tunnel bridging
    #[serde(default)]
    pub ssh_tunnel_profile_id: String,
    /// Multi-hop SSH jump hosts (up to 2 jump hosts + final target = 3 hops)
    #[serde(default)]
    pub ssh_hops: Vec<SshHopConfig>,
    /// Auth mode for primary SSH / Kafka / VectorDB / API
    #[serde(default)]
    pub auth_mode: String,
    /// Extra JSON options per service (Kafka SASL mechanism, Schema Registry, MQTT clientId/QoS, RDP domain/trustMode, SQLite readWrite)
    #[serde(default)]
    pub options: BTreeMap<String, String>,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub updated_at: u64,
}

fn default_tls_mode() -> String {
    "automatic".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConnectionGroup {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub parent_id: Option<String>,
    #[serde(default = "default_group_icon")]
    pub icon: String,
    #[serde(default)]
    pub env_tier: String,
    #[serde(default)]
    pub linked_api_env_id: Option<String>,
    #[serde(default)]
    pub is_project_group: bool,
    #[serde(default)]
    pub updated_at: u64,
}

fn default_group_icon() -> String {
    "folder".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedWorkspaceLayout {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub mode: String,
    #[serde(default)]
    pub col_split_ratio: Option<f64>,
    #[serde(default)]
    pub row_split_ratio: Option<f64>,
    #[serde(default)]
    pub active_pane: Option<String>,
    #[serde(default)]
    pub split_tree: Option<serde_json::Value>,
    #[serde(default)]
    pub entries: serde_json::Value,
    #[serde(default)]
    pub updated_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandSnippet {
    pub id: String,
    pub name: String,
    pub command: String,
    #[serde(default)]
    pub category: String,
    #[serde(default)]
    pub updated_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncTombstone {
    pub id: String,
    pub kind: String,
    pub deleted_at: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncStatusInfo {
    #[serde(default)]
    pub last_push_at: Option<u64>,
    #[serde(default)]
    pub last_pull_at: Option<u64>,
    #[serde(default)]
    pub last_etag: Option<String>,
    #[serde(default)]
    pub last_provider: Option<String>,
    #[serde(default)]
    pub last_error: Option<String>,
    #[serde(default)]
    pub tombstone_count: usize,
    #[serde(default)]
    pub profile_count: usize,
    #[serde(default)]
    pub group_count: usize,
    #[serde(default)]
    pub snippet_count: usize,
    #[serde(default)]
    pub workspace_count: usize,
    #[serde(default)]
    pub auto_pull_on_startup: bool,
    #[serde(default)]
    pub auto_push_on_change: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiSavedRequest {
    pub id: String,
    pub name: String,
    pub group: String,
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: Vec<(String, String)>,
    #[serde(default)]
    pub body: String,
    #[serde(default)]
    pub expected_status: Option<u16>,
    #[serde(default)]
    pub expected_contains: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkbenchSettings {
    /// "dark" | "light" | "system"
    #[serde(default = "default_theme")]
    pub theme: String,
    /// "zh-Hans" | "en"
    #[serde(default = "default_language")]
    pub language: String,
    #[serde(default = "default_terminal_font_size")]
    pub terminal_font_size: u16,
    #[serde(default)]
    pub terminal_font_family: String,
    #[serde(default = "default_terminal_scrollback")]
    pub terminal_scrollback: u32,
    #[serde(default)]
    pub default_shell: String,
    #[serde(default)]
    pub ai_enabled: bool,
    #[serde(default)]
    pub ai_provider: String,
    #[serde(default)]
    pub ai_endpoint: String,
    #[serde(default)]
    pub ai_model: String,
    #[serde(default = "default_embedding_provider")]
    pub embedding_provider: String,
    #[serde(default = "default_embedding_endpoint")]
    pub embedding_endpoint: String,
    #[serde(default = "default_embedding_model")]
    pub embedding_model: String,
    #[serde(default)]
    pub terminal_copy_on_select: bool,
    #[serde(default)]
    pub terminal_right_click_paste: bool,
    #[serde(default = "default_true")]
    pub terminal_osc52_clipboard: bool,
    #[serde(default = "default_terminal_cursor_style")]
    pub terminal_cursor_style: String,
    #[serde(default = "default_true")]
    pub terminal_cursor_blink: bool,
    #[serde(default = "default_true")]
    pub terminal_keyword_highlight: bool,
    #[serde(default = "default_true")]
    pub terminal_auto_reconnect: bool,
    #[serde(default = "default_true")]
    pub api_inject_terminal_bookmark: bool,
    #[serde(default)]
    pub sync_auto_pull_on_startup: bool,
    #[serde(default)]
    pub sync_auto_push_on_change: bool,
    #[serde(default)]
    pub diagnostics_enabled: bool,
    #[serde(default = "default_true")]
    pub auto_update_check: bool,
    #[serde(default = "default_true")]
    pub inspector_tools_enabled: bool,
    #[serde(default = "default_true")]
    pub inspector_sftp_enabled: bool,
    #[serde(default)]
    pub sftp_hide_hidden_files: bool,
    #[serde(default)]
    pub terminal_colors_json: String,
    #[serde(default)]
    pub shortcuts_json: String,
    #[serde(default)]
    pub ai_profiles_json: String,
    #[serde(default)]
    pub forward_templates_json: String,
}

fn default_theme() -> String {
    "dark".to_string()
}

fn default_language() -> String {
    "zh-Hans".to_string()
}

fn default_terminal_font_size() -> u16 {
    13
}

fn default_terminal_scrollback() -> u32 {
    10_000
}

fn default_true() -> bool {
    true
}

fn default_embedding_provider() -> String {
    "openai".to_string()
}

fn default_embedding_endpoint() -> String {
    "https://api.openai.com/v1".to_string()
}

fn default_embedding_model() -> String {
    "text-embedding-3-small".to_string()
}

fn default_terminal_cursor_style() -> String {
    "block".to_string()
}

impl Default for WorkbenchSettings {
    fn default() -> Self {
        Self {
            theme: default_theme(),
            language: default_language(),
            terminal_font_size: default_terminal_font_size(),
            terminal_font_family: String::new(),
            terminal_scrollback: default_terminal_scrollback(),
            default_shell: String::new(),
            ai_enabled: false,
            ai_provider: "openai".to_string(),
            ai_endpoint: "https://api.openai.com/v1".to_string(),
            ai_model: "gpt-4o-mini".to_string(),
            embedding_provider: default_embedding_provider(),
            embedding_endpoint: default_embedding_endpoint(),
            embedding_model: default_embedding_model(),
            terminal_copy_on_select: false,
            terminal_right_click_paste: false,
            terminal_osc52_clipboard: true,
            terminal_cursor_style: default_terminal_cursor_style(),
            terminal_cursor_blink: true,
            terminal_keyword_highlight: true,
            terminal_auto_reconnect: true,
            api_inject_terminal_bookmark: true,
            sync_auto_pull_on_startup: false,
            sync_auto_push_on_change: false,
            diagnostics_enabled: false,
            auto_update_check: true,
            inspector_tools_enabled: true,
            inspector_sftp_enabled: true,
            sftp_hide_hidden_files: false,
            terminal_colors_json: String::new(),
            shortcuts_json: String::new(),
            ai_profiles_json: String::new(),
            forward_templates_json: String::new(),
        }
    }
}

pub fn app_data_root() -> PathBuf {
    if let Ok(override_dir) = std::env::var("FASTSHELL_APP_DATA_DIR") {
        if !override_dir.trim().is_empty() {
            return PathBuf::from(override_dir);
        }
    }
    #[cfg(windows)]
    {
        if let Ok(appdata) = std::env::var("APPDATA") {
            return PathBuf::from(appdata).join(APP_IDENTIFIER);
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
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
            return PathBuf::from(xdg).join(APP_IDENTIFIER);
        }
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(".config").join(APP_IDENTIFIER);
        }
    }
    std::env::temp_dir().join(APP_IDENTIFIER)
}

pub struct WorkbenchStore {
    root: PathBuf,
    lock: Mutex<()>,
}

fn now_epoch_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn read_json_or_default<T: for<'de> Deserialize<'de> + Default>(path: &Path) -> T {
    fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn write_json_atomic<T: Serialize + ?Sized>(path: &Path, value: &T) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let payload = serde_json::to_vec_pretty(value).map_err(|e| e.to_string())?;
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, payload).map_err(|e| e.to_string())?;
    fs::rename(&tmp, path).map_err(|e| e.to_string())
}

#[cfg(test)]
pub(crate) static TEST_ENV_LOCK: Mutex<()> = Mutex::new(());
