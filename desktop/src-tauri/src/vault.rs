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
    pub ai_endpoint: String,
    #[serde(default)]
    pub ai_model: String,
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
            ai_endpoint: "https://api.openai.com/v1".to_string(),
            ai_model: "gpt-4o-mini".to_string(),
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

impl WorkbenchStore {
    pub fn new() -> Self {
        let root = app_data_root();
        let _ = fs::create_dir_all(&root);
        Self {
            root,
            lock: Mutex::new(()),
        }
    }

    pub fn root_dir(&self) -> &Path {
        &self.root
    }

    fn profiles_path(&self) -> PathBuf {
        self.root.join("desktop_profiles.json")
    }

    fn settings_path(&self) -> PathBuf {
        self.root.join("desktop_settings.json")
    }

    fn snippets_path(&self) -> PathBuf {
        self.root.join("desktop_snippets.json")
    }

    fn api_requests_path(&self) -> PathBuf {
        self.root.join("desktop_api_requests.json")
    }

    fn groups_path(&self) -> PathBuf {
        self.root.join("desktop_groups.json")
    }

    fn workspaces_path(&self) -> PathBuf {
        self.root.join("desktop_workspaces.json")
    }

    fn api_library_path(&self) -> PathBuf {
        self.root.join("desktop_api_library.json")
    }

    fn known_hosts_path(&self) -> PathBuf {
        self.root.join("desktop_known_hosts.json")
    }

    pub fn load_profiles(&self) -> Vec<ConnectionProfile> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.profiles_path())
    }

    pub fn save_profile(&self, mut profile: ConnectionProfile) -> Result<Vec<ConnectionProfile>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<ConnectionProfile> = read_json_or_default(&self.profiles_path());
        profile.updated_at = now_epoch_secs();
        if let Some(existing) = list.iter_mut().find(|p| p.id == profile.id) {
            *existing = profile;
        } else {
            list.push(profile);
        }
        write_json_atomic(&self.profiles_path(), &list)?;
        Ok(list)
    }

    pub fn delete_profile(&self, id: &str) -> Result<Vec<ConnectionProfile>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<ConnectionProfile> = read_json_or_default(&self.profiles_path());
        list.retain(|p| p.id != id);
        write_json_atomic(&self.profiles_path(), &list)?;
        let _ = SecretVault::delete(&format!("profile:{id}:password"));
        let _ = SecretVault::delete(&format!("profile:{id}:passphrase"));
        Ok(list)
    }

    pub fn load_settings(&self) -> WorkbenchSettings {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.settings_path())
    }

    pub fn save_settings(&self, settings: &WorkbenchSettings) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.settings_path(), settings)
    }

    pub fn load_snippets(&self) -> Vec<CommandSnippet> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.snippets_path())
    }

    pub fn save_snippets(&self, snippets: &[CommandSnippet]) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.snippets_path(), &snippets)
    }

    pub fn load_api_requests(&self) -> Vec<ApiSavedRequest> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.api_requests_path())
    }

    pub fn save_api_requests(&self, reqs: &[ApiSavedRequest]) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.api_requests_path(), &reqs)
    }

    pub fn load_groups(&self) -> Vec<ConnectionGroup> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.groups_path())
    }

    pub fn save_groups(&self, groups: &[ConnectionGroup]) -> Result<Vec<ConnectionGroup>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.groups_path(), &groups)?;
        Ok(groups.to_vec())
    }

    pub fn load_workspaces(&self) -> Vec<SavedWorkspaceLayout> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.workspaces_path())
    }

    pub fn save_workspaces(
        &self,
        workspaces: &[SavedWorkspaceLayout],
    ) -> Result<Vec<SavedWorkspaceLayout>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.workspaces_path(), &workspaces)?;
        Ok(workspaces.to_vec())
    }

    pub fn load_api_library(&self) -> serde_json::Value {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        fs::read(self.api_library_path())
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_else(|| serde_json::Value::Null)
    }

    pub fn save_api_library(&self, value: &serde_json::Value) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.api_library_path(), value)
    }

    pub fn load_known_hosts(&self) -> BTreeMap<String, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.known_hosts_path())
    }

    pub fn record_known_host(&self, host_port: &str, fingerprint: &str) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut map: BTreeMap<String, String> = read_json_or_default(&self.known_hosts_path());
        map.insert(host_port.to_string(), fingerprint.to_string());
        write_json_atomic(&self.known_hosts_path(), &map)
    }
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

/// Cross-platform OS Credential Vault:
/// - Windows: Win32 Credential Manager (`CredWriteW` / `CredReadW` / `CredDeleteW`)
/// - macOS: macOS Keychain (`security` CLI)
/// - Test / Linux headless fallback: `FASTSHELL_TEST_VAULT_DIR` or restricted `0600` file
pub struct SecretVault;

impl SecretVault {
    pub fn set(account: &str, secret: &str) -> Result<(), String> {
        if secret.is_empty() {
            return Self::delete(account);
        }
        if let Some(dir) = test_vault_dir() {
            return write_file_vault(&dir, account, secret);
        }
        #[cfg(windows)]
        {
            return win32_cred::write(account, secret);
        }
        #[cfg(target_os = "macos")]
        {
            return macos_keychain::write(account, secret);
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let dir = app_data_root().join(".vault");
            write_file_vault(&dir, account, secret)
        }
    }

    pub fn get(account: &str) -> Result<Option<String>, String> {
        if let Some(dir) = test_vault_dir() {
            return Ok(read_file_vault(&dir, account));
        }
        #[cfg(windows)]
        {
            return win32_cred::read(account);
        }
        #[cfg(target_os = "macos")]
        {
            return macos_keychain::read(account);
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let dir = app_data_root().join(".vault");
            Ok(read_file_vault(&dir, account))
        }
    }

    pub fn delete(account: &str) -> Result<(), String> {
        if let Some(dir) = test_vault_dir() {
            delete_file_vault(&dir, account);
            return Ok(());
        }
        #[cfg(windows)]
        {
            return win32_cred::delete(account);
        }
        #[cfg(target_os = "macos")]
        {
            return macos_keychain::delete(account);
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let dir = app_data_root().join(".vault");
            delete_file_vault(&dir, account);
            Ok(())
        }
    }
}

fn test_vault_dir() -> Option<PathBuf> {
    std::env::var("FASTSHELL_TEST_VAULT_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
}

fn safe_vault_filename(account: &str) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(account.as_bytes());
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn write_file_vault(dir: &Path, account: &str, secret: &str) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let path = dir.join(safe_vault_filename(account));
    fs::write(&path, secret.as_bytes()).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

fn read_file_vault(dir: &Path, account: &str) -> Option<String> {
    let path = dir.join(safe_vault_filename(account));
    fs::read_to_string(path).ok()
}

fn delete_file_vault(dir: &Path, account: &str) {
    let path = dir.join(safe_vault_filename(account));
    let _ = fs::remove_file(path);
}

#[cfg(target_os = "macos")]
mod macos_keychain {
    use std::process::Command;

    const SERVICE: &str = "com.fastshell.workbench.desktop";

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let status = Command::new("/usr/bin/security")
            .args([
                "add-generic-password",
                "-U",
                "-s",
                SERVICE,
                "-a",
                account,
                "-w",
                secret,
            ])
            .status()
            .map_err(|e| e.to_string())?;
        if status.success() {
            Ok(())
        } else {
            Err("Keychain write failed".to_string())
        }
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let output = Command::new("/usr/bin/security")
            .args(["find-generic-password", "-s", SERVICE, "-a", account, "-w"])
            .output()
            .map_err(|e| e.to_string())?;
        if !output.status.success() {
            return Ok(None);
        }
        let mut s = String::from_utf8_lossy(&output.stdout).into_owned();
        while s.ends_with('\n') || s.ends_with('\r') {
            s.pop();
        }
        Ok(Some(s))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let _ = Command::new("/usr/bin/security")
            .args(["delete-generic-password", "-s", SERVICE, "-a", account])
            .output();
        Ok(())
    }
}

#[cfg(windows)]
mod win32_cred {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    const CRED_TYPE_GENERIC: u32 = 1;
    const CRED_PERSIST_LOCAL_MACHINE: u32 = 2;
    const ERROR_NOT_FOUND: u32 = 1168;

    #[repr(C)]
    struct FILETIME {
        dw_low_date_time: u32,
        dw_high_date_time: u32,
    }

    #[repr(C)]
    struct CREDENTIALW {
        flags: u32,
        cred_type: u32,
        target_name: *mut u16,
        comment: *mut u16,
        last_written: FILETIME,
        credential_blob_size: u32,
        credential_blob: *mut u8,
        persist: u32,
        attribute_count: u32,
        attributes: *mut core::ffi::c_void,
        target_alias: *mut u16,
        user_name: *mut u16,
    }

    #[link(name = "Advapi32")]
    extern "system" {
        fn CredWriteW(credential: *const CREDENTIALW, flags: u32) -> i32;
        fn CredReadW(target_name: *const u16, cred_type: u32, flags: u32, credential: *mut *mut CREDENTIALW) -> i32;
        fn CredDeleteW(target_name: *const u16, cred_type: u32, flags: u32) -> i32;
        fn CredFree(buffer: *mut core::ffi::c_void);
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn GetLastError() -> u32;
    }

    fn target_wide(account: &str) -> Vec<u16> {
        let name = format!("FastShell/{account}");
        OsStr::new(&name).encode_wide().chain(std::iter::once(0)).collect()
    }

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let mut target = target_wide(account);
        let mut user: Vec<u16> = OsStr::new(account).encode_wide().chain(std::iter::once(0)).collect();
        let mut blob = secret.as_bytes().to_vec();
        let cred = CREDENTIALW {
            flags: 0,
            cred_type: CRED_TYPE_GENERIC,
            target_name: target.as_mut_ptr(),
            comment: ptr::null_mut(),
            last_written: FILETIME {
                dw_low_date_time: 0,
                dw_high_date_time: 0,
            },
            credential_blob_size: blob.len() as u32,
            credential_blob: blob.as_mut_ptr(),
            persist: CRED_PERSIST_LOCAL_MACHINE,
            attribute_count: 0,
            attributes: ptr::null_mut(),
            target_alias: ptr::null_mut(),
            user_name: user.as_mut_ptr(),
        };
        // SAFETY: All pointers in `cred` reference live stack buffers valid for the duration of `CredWriteW`.
        let ok = unsafe { CredWriteW(&cred, 0) };
        if ok != 0 {
            Ok(())
        } else {
            let code = unsafe { GetLastError() };
            Err(format!("Windows Credential Manager write failed ({code})"))
        }
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let target = target_wide(account);
        let mut pcred: *mut CREDENTIALW = ptr::null_mut();
        // SAFETY: `target` is NUL-terminated UTF-16 and `pcred` receives an OS-allocated CREDENTIALW freed via `CredFree`.
        let ok = unsafe { CredReadW(target.as_ptr(), CRED_TYPE_GENERIC, 0, &mut pcred) };
        if ok == 0 {
            let code = unsafe { GetLastError() };
            if code == ERROR_NOT_FOUND {
                return Ok(None);
            }
            return Err(format!("Windows Credential Manager read failed ({code})"));
        }
        let result = unsafe {
            let cred = &*pcred;
            let bytes = if cred.credential_blob.is_null() || cred.credential_blob_size == 0 {
                &[][..]
            } else {
                std::slice::from_raw_parts(cred.credential_blob, cred.credential_blob_size as usize)
            };
            let text = String::from_utf8_lossy(bytes).into_owned();
            CredFree(pcred.cast());
            text
        };
        Ok(Some(result))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let target = target_wide(account);
        // SAFETY: `target` is NUL-terminated UTF-16.
        let ok = unsafe { CredDeleteW(target.as_ptr(), CRED_TYPE_GENERIC, 0) };
        if ok != 0 {
            return Ok(());
        }
        let code = unsafe { GetLastError() };
        if code == ERROR_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("Windows Credential Manager delete failed ({code})"))
        }
    }
}

/// Parses an OpenSSH `~/.ssh/config` text into `ConnectionProfile` entries.
pub fn parse_openssh_config(content: &str) -> Vec<ConnectionProfile> {
    #[derive(Default)]
    struct RawHost {
        aliases: Vec<String>,
        hostname: Option<String>,
        user: Option<String>,
        port: Option<u16>,
        identity_file: Option<String>,
        proxy_jump: Option<String>,
    }

    let mut blocks: Vec<RawHost> = Vec::new();
    let mut current: Option<RawHost> = None;

    for raw_line in content.lines() {
        let trimmed = raw_line.split('#').next().unwrap_or("").trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.splitn(2, |c: char| c.is_whitespace() || c == '=');
        let Some(key) = parts.next().map(|s| s.trim().to_ascii_lowercase()) else {
            continue;
        };
        let Some(val) = parts.next().map(|s| s.trim().trim_matches('"').to_string()) else {
            continue;
        };
        if val.is_empty() {
            continue;
        }
        if key == "host" {
            if let Some(prev) = current.take() {
                blocks.push(prev);
            }
            let aliases: Vec<String> = val
                .split_whitespace()
                .filter(|a| !a.contains('*') && !a.contains('?') && !a.starts_with('!'))
                .map(|s| s.to_string())
                .collect();
            if !aliases.is_empty() {
                current = Some(RawHost {
                    aliases,
                    ..Default::default()
                });
            }
        } else if let Some(cur) = current.as_mut() {
            match key.as_str() {
                "hostname" => cur.hostname = Some(val),
                "user" => cur.user = Some(val),
                "port" => cur.port = val.parse::<u16>().ok(),
                "identityfile" => cur.identity_file = Some(expand_tilde(&val)),
                "proxyjump" => cur.proxy_jump = Some(val),
                _ => {}
            }
        }
    }
    if let Some(prev) = current {
        blocks.push(prev);
    }

    let mut by_alias: BTreeMap<String, usize> = BTreeMap::new();
    for (idx, b) in blocks.iter().enumerate() {
        for a in &b.aliases {
            by_alias.insert(a.clone(), idx);
        }
    }

    let default_user = std::env::var("USERNAME")
        .or_else(|_| std::env::var("USER"))
        .unwrap_or_else(|_| "root".to_string());

    let mut out = Vec::new();
    for b in &blocks {
        for alias in &b.aliases {
            let host = b.hostname.clone().unwrap_or_else(|| alias.clone());
            let port = b.port.unwrap_or(22);
            let user = b.user.clone().unwrap_or_else(|| default_user.clone());
            let (auth_mode, key_path) = if let Some(ref kf) = b.identity_file {
                ("privateKey".to_string(), kf.clone())
            } else {
                ("password".to_string(), String::new())
            };

            let mut hops = Vec::new();
            if let Some(ref pj) = b.proxy_jump {
                for jump_spec in pj.split(',').take(2) {
                    let jump_spec = jump_spec.trim();
                    if jump_spec.is_empty() || jump_spec.eq_ignore_ascii_case("none") {
                        continue;
                    }
                    if let Some(&j_idx) = by_alias.get(jump_spec) {
                        let jb = &blocks[j_idx];
                        let j_host = jb.hostname.clone().unwrap_or_else(|| jump_spec.to_string());
                        let j_port = jb.port.unwrap_or(22);
                        let j_user = jb.user.clone().unwrap_or_else(|| default_user.clone());
                        let (j_auth, j_key) = if let Some(ref jkf) = jb.identity_file {
                            ("privateKey".to_string(), jkf.clone())
                        } else {
                            ("agent".to_string(), String::new())
                        };
                        hops.push(SshHopConfig {
                            host: j_host,
                            port: j_port,
                            user: j_user,
                            auth_type: j_auth,
                            private_key_path: j_key,
                            agent_path: String::new(),
                            secret_id: String::new(),
                        });
                    } else {
                        let (j_user, host_port) = jump_spec
                            .split_once('@')
                            .map(|(u, hp)| (u.to_string(), hp))
                            .unwrap_or_else(|| (default_user.clone(), jump_spec));
                        let (j_host, j_port) = host_port
                            .rsplit_once(':')
                            .and_then(|(h, p)| p.parse::<u16>().ok().map(|port| (h.to_string(), port)))
                            .unwrap_or_else(|| (host_port.to_string(), 22));
                        hops.push(SshHopConfig {
                            host: j_host,
                            port: j_port,
                            user: j_user,
                            auth_type: "agent".to_string(),
                            private_key_path: String::new(),
                            agent_path: String::new(),
                            secret_id: String::new(),
                        });
                    }
                }
            }

            out.push(ConnectionProfile {
                id: format!("ssh-import-{}", sanitize_id(alias)),
                name: alias.clone(),
                group: "SSH Config".to_string(),
                group_id: None,
                icon: "terminal".to_string(),
                kind: "ssh".to_string(),
                engine: String::new(),
                host,
                port,
                user,
                database: String::new(),
                file_path: key_path,
                tls_mode: "automatic".to_string(),
                ca_pem: String::new(),
                ssh_tunnel_profile_id: String::new(),
                ssh_hops: hops,
                auth_mode,
                options: BTreeMap::new(),
                updated_at: now_epoch_secs(),
            });
        }
    }
    out
}

/// Parses a Navicat `.ncx` XML export into `(ConnectionProfile, Option<String>)` pairs
/// (the optional second item is the raw hex ciphertext when `Password` / `EncryptedPassword` is present).
pub fn parse_navicat_ncx_entries(
    xml_text: &str,
) -> Result<Vec<(ConnectionProfile, Option<String>)>, String> {
    let doc = roxmltree::Document::parse(xml_text).map_err(|e| format!("Invalid NCX XML: {e}"))?;
    let mut out = Vec::new();
    for node in doc.descendants().filter(|n| n.has_tag_name("Connection")) {
        let name = node.attribute("ConnectionName").unwrap_or("").trim();
        if name.is_empty() {
            continue;
        }
        let conn_type = node.attribute("ConnType").unwrap_or("MYSQL").to_ascii_uppercase();
        let engine = match conn_type.as_str() {
            "MYSQL" => "mysql",
            "MARIADB" => "mariadb",
            "PGSQL" | "POSTGRESQL" => "postgres",
            "SQLITE" => "sqlite",
            "MSSQL" | "SQLSERVER" => "sqlserver",
            "ORACLE" => "oracle",
            _ => "mysql",
        };
        let default_port = match engine {
            "postgres" => 5432,
            "sqlserver" => 1433,
            "oracle" => 1521,
            _ => 3306,
        };
        let host = node.attribute("Host").unwrap_or("127.0.0.1").to_string();
        let port = node
            .attribute("Port")
            .and_then(|p| p.parse::<u16>().ok())
            .unwrap_or(default_port);
        let user = node.attribute("UserName").unwrap_or("").to_string();
        let database = node
            .attribute("Database")
            .or_else(|| node.attribute("InitialDatabase"))
            .unwrap_or("")
            .to_string();
        let file_path = node
            .attribute("DatabaseFileName")
            .or_else(|| node.attribute("DatabaseFile"))
            .unwrap_or("")
            .to_string();
        let cipher_hex = node
            .attribute("EncryptedPassword")
            .or_else(|| node.attribute("Password"))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);

        let mut options = BTreeMap::new();
        if cipher_hex.is_some() {
            options.insert("ncxHasPassword".into(), "true".into());
        }

        out.push((
            ConnectionProfile {
                id: format!("ncx-{}-{}", engine, sanitize_id(name)),
                name: name.to_string(),
                group: "Navicat".to_string(),
                group_id: None,
                icon: "database".to_string(),
                kind: "database".to_string(),
                engine: engine.to_string(),
                host,
                port,
                user,
                database,
                file_path,
                tls_mode: "automatic".to_string(),
                ca_pem: String::new(),
                ssh_tunnel_profile_id: String::new(),
                ssh_hops: Vec::new(),
                auth_mode: "password".to_string(),
                options,
                updated_at: now_epoch_secs(),
            },
            cipher_hex,
        ));
    }
    Ok(out)
}

pub fn parse_navicat_ncx(xml_text: &str) -> Result<Vec<ConnectionProfile>, String> {
    Ok(parse_navicat_ncx_entries(xml_text)?
        .into_iter()
        .map(|(p, _)| p)
        .collect())
}

fn expand_tilde(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
            return PathBuf::from(home).join(rest).to_string_lossy().into_owned();
        }
    }
    path.to_string()
}

fn sanitize_id(raw: &str) -> String {
    raw.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
        .collect()
}
