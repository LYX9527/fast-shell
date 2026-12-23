#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod db_host;
mod plugin_manager;
mod proc_util;
mod rdp_vnc_host;
mod services_host;
mod sql_wire;
mod system_and_diagnostics;
mod terminal_ssh;
mod vault;
mod vectordb_api_host;

use base64::Engine as _;
use db_host::{CreateTableDraft, DatabaseHost, DbSessionSummary, DbUserAccount};
use plugin_manager::{
    download_and_install_plugin, import_plugin_from_path, list_plugin_statuses,
    remove_installed_plugin, PluginStatusItem,
};
use rdp_vnc_host::{FsRdpInput, RemoteDesktopHost};
use services_host::{
    run_kafka_op, KafkaBrokerInfo, KafkaConfigEntry, KafkaGroupDetail, KafkaGroupSummary,
    KafkaHealthSummary, KafkaPartitionInfo, KafkaRecordItem, KafkaTopicSummary, RedisKeyDetail,
    RedisScanPage, ServicesHost,
};
use sql_wire::{
    BatchCellEditItem, DbColumnInfo, DbDdlInfo, DbFilterRule, DbObjectEntry, DbQueryResult,
    DbSortRule, DbTablePage, InsertColumnAssignment,
};
use std::path::PathBuf;
use std::sync::Arc;
use system_and_diagnostics::{
    audit_append_record, audit_search_records, check_github_software_updates,
    decrypt_navicat_ncx_password, diag_append_record, diag_clear_logs, diag_get_status,
    diag_preview_records, get_system_environment_info, system_open_target, system_reveal_path,
    DiagnosticsEntry, DiagnosticsStatusInfo, SoftwareUpdateStatus, SystemEnvironmentInfo,
    TerminalAuditRecord,
};
use tauri::{AppHandle, Manager, State};
use terminal_ssh::{
    list_local_directory, run_local_agent_exec, stat_local_paths, AgentExecOutput,
    DockerContainerPage, ForwardRuleInfo, RemoteTextSnapshot, ServerFactsSnapshot,
    ServerMetricsSnapshot, SftpDirListing, SftpEntry, TerminalManager,
};
use vault::{
    parse_navicat_ncx, parse_navicat_ncx_entries, parse_openssh_config, ApiSavedRequest,
    CommandSnippet, ConnectionGroup, ConnectionProfile, SavedWorkspaceLayout, SecretVault,
    WorkbenchSettings, WorkbenchStore,
};
use vectordb_api_host::{
    ai_chat_complete, ai_draft_assistant, ai_fetch_models_list, ai_probe_service_latency,
    ai_query_account_balance, cancel_api_request, execute_api_request, parse_curl_command,
    start_api_sse_stream, stop_api_sse_stream, vectordb_collection_memory,
    vectordb_create_collection, vectordb_delete_collection, vectordb_delete_entities,
    vectordb_describe_collection, vectordb_insert_entities, vectordb_list_collections,
    vectordb_query_points, ApiExecutionRequest, ApiExecutionResponse, VectorCollectionSummary,
    VectorPointItem,
};

pub struct AppState {
    pub store: Arc<WorkbenchStore>,
    pub terminal: Arc<TerminalManager>,
    pub db: DatabaseHost,
    pub services: ServicesHost,
    pub desktop: RemoteDesktopHost,
}

// ============================================================================
// Vault, Profiles & Settings Commands
// ============================================================================

#[tauri::command]
fn workbench_bootstrap(state: State<'_, AppState>) -> Result<serde_json::Value, String> {
    let platform = if cfg!(windows) {
        "windows"
    } else if cfg!(target_os = "macos") {
        "macos"
    } else {
        "linux"
    };
    Ok(serde_json::json!({
        "platform": platform,
        "version": plugin_manager::APP_VERSION,
        "settings": state.store.load_settings(),
        "profiles": state.store.load_profiles(),
        "groups": state.store.load_groups(),
        "workspaces": state.store.load_workspaces(),
        "snippets": state.store.load_snippets(),
        "apiRequests": state.store.load_api_requests(),
        "apiLibrary": state.store.load_api_library(),
        "plugins": list_plugin_statuses(),
    }))
}

#[tauri::command]
fn save_connection_profile(
    state: State<'_, AppState>,
    profile: ConnectionProfile,
    password: Option<String>,
    passphrase: Option<String>,
) -> Result<Vec<ConnectionProfile>, String> {
    if let Some(pw) = password {
        SecretVault::set(&format!("profile:{}:password", profile.id), &pw)?;
    }
    if let Some(pp) = passphrase {
        SecretVault::set(&format!("profile:{}:passphrase", profile.id), &pp)?;
    }
    state.store.save_profile(profile)
}

#[tauri::command]
fn delete_connection_profile(
    state: State<'_, AppState>,
    id: String,
) -> Result<Vec<ConnectionProfile>, String> {
    state.store.delete_profile(&id)
}

#[tauri::command]
fn get_profile_secret(id: String, field: String) -> Result<Option<String>, String> {
    SecretVault::get(&format!("profile:{id}:{field}"))
}

#[tauri::command]
fn delete_profile_secret(id: String, field: String) -> Result<(), String> {
    SecretVault::delete(&format!("profile:{id}:{field}"))
}

fn apply_native_window_theme(app: &AppHandle, theme: &str) {
    if let Some(win) = app.get_webview_window("main") {
        let resolved = match theme {
            "light" => Some(tauri::Theme::Light),
            "system" => None,
            _ => Some(tauri::Theme::Dark),
        };
        let bg = match theme {
            "light" => tauri::window::Color(0xf7, 0xf7, 0xfa, 0xff),
            _ => tauri::window::Color(0x26, 0x26, 0x28, 0xff),
        };
        let _ = win.set_theme(resolved);
        let _ = win.set_background_color(Some(bg));
    }
}

#[tauri::command]
fn window_minimize(app: AppHandle) -> Result<(), String> {
    let win = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;
    win.minimize().map_err(|e| e.to_string())
}

#[tauri::command]
fn window_toggle_maximize(app: AppHandle) -> Result<bool, String> {
    let win = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;
    let currently_max = win.is_maximized().map_err(|e| e.to_string())?;
    if currently_max {
        win.unmaximize().map_err(|e| e.to_string())?;
        Ok(false)
    } else {
        win.maximize().map_err(|e| e.to_string())?;
        Ok(true)
    }
}

#[tauri::command]
fn window_is_maximized(app: AppHandle) -> Result<bool, String> {
    let win = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;
    win.is_maximized().map_err(|e| e.to_string())
}

#[tauri::command]
fn window_start_dragging(app: AppHandle) -> Result<(), String> {
    let win = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;
    win.start_dragging().map_err(|e| e.to_string())
}

#[tauri::command]
fn window_close(app: AppHandle) -> Result<(), String> {
    let win = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;
    win.close().map_err(|e| e.to_string())
}

#[tauri::command]
fn save_workbench_settings(
    app: AppHandle,
    state: State<'_, AppState>,
    settings: WorkbenchSettings,
    ai_api_key: Option<String>,
) -> Result<(), String> {
    if let Some(k) = ai_api_key {
        SecretVault::set("global:ai_api_key", &k)?;
    }
    apply_native_window_theme(&app, &settings.theme);
    state.store.save_settings(&settings)
}

#[tauri::command]
fn save_connection_groups(
    state: State<'_, AppState>,
    groups: Vec<ConnectionGroup>,
) -> Result<Vec<ConnectionGroup>, String> {
    state.store.save_groups(&groups)
}

#[tauri::command]
fn save_saved_workspaces(
    state: State<'_, AppState>,
    workspaces: Vec<SavedWorkspaceLayout>,
) -> Result<Vec<SavedWorkspaceLayout>, String> {
    state.store.save_workspaces(&workspaces)
}

#[tauri::command]
fn save_api_library(
    state: State<'_, AppState>,
    library: serde_json::Value,
) -> Result<(), String> {
    state.store.save_api_library(&library)
}

#[tauri::command]
fn api_secret_set(id: String, value: String) -> Result<(), String> {
    SecretVault::set(&format!("api_secret:{id}"), &value)
}

#[tauri::command]
fn api_secret_get(id: String) -> Result<Option<String>, String> {
    SecretVault::get(&format!("api_secret:{id}"))
}

#[tauri::command]
fn save_command_snippets(
    state: State<'_, AppState>,
    snippets: Vec<CommandSnippet>,
) -> Result<(), String> {
    state.store.save_snippets(&snippets)
}

#[tauri::command]
fn save_api_requests(
    state: State<'_, AppState>,
    requests: Vec<ApiSavedRequest>,
) -> Result<(), String> {
    state.store.save_api_requests(&requests)
}

#[tauri::command]
fn import_connections_file(
    state: State<'_, AppState>,
    kind: String,
    file_path: Option<String>,
    save_passwords: Option<bool>,
) -> Result<Vec<ConnectionProfile>, String> {
    let path = match file_path.filter(|s| !s.trim().is_empty()) {
        Some(p) => PathBuf::from(p),
        None if kind == "openssh" => {
            let home = std::env::var("USERPROFILE")
                .or_else(|_| std::env::var("HOME"))
                .map_err(|_| "Cannot determine user home directory".to_string())?;
            PathBuf::from(home).join(".ssh").join("config")
        }
        None => return Err("File path is required".into()),
    };
    let text = std::fs::read_to_string(&path)
        .map_err(|e| format!("Cannot read {}: {e}", path.display()))?;
    let imported = match kind.as_str() {
        "openssh" => parse_openssh_config(&text),
        "navicat" => {
            let entries = parse_navicat_ncx_entries(&text)?;
            let decrypt_pw = save_passwords.unwrap_or(true);
            let mut list = Vec::with_capacity(entries.len());
            for (prof, cipher_opt) in entries {
                if decrypt_pw {
                    if let Some(hex) = cipher_opt {
                        if let Some(plain_pw) = decrypt_navicat_ncx_password(&hex) {
                            let _ = SecretVault::set(
                                &format!("profile:{}:password", prof.id),
                                &plain_pw,
                            );
                        }
                    }
                }
                list.push(prof);
            }
            list
        }
        "fastshell" => {
            let v: serde_json::Value =
                serde_json::from_str(&text).map_err(|e| format!("Invalid FastShell JSON: {e}"))?;
            if let Some(arr) = v.get("groups") {
                if let Ok(incoming_groups) = serde_json::from_value::<Vec<ConnectionGroup>>(arr.clone()) {
                    let mut existing_groups = state.store.load_groups();
                    for g in incoming_groups {
                        if !existing_groups.iter().any(|eg| eg.id == g.id || (eg.name == g.name && eg.parent_id == g.parent_id)) {
                            existing_groups.push(g);
                        }
                    }
                    let _ = state.store.save_groups(&existing_groups);
                }
            }
            if let Some(arr) = v.get("profiles") {
                serde_json::from_value::<Vec<ConnectionProfile>>(arr.clone())
                    .map_err(|e| format!("Invalid profiles array: {e}"))?
            } else {
                serde_json::from_str::<Vec<ConnectionProfile>>(&text)
                    .map_err(|e| format!("Invalid FastShell JSON profiles: {e}"))?
            }
        }
        _ => return Err(format!("Unsupported import kind: {kind}")),
    };
    let mut latest = state.store.load_profiles();
    for p in imported {
        latest = state.store.save_profile(p)?;
    }
    Ok(latest)
}

#[tauri::command]
fn preview_connections_file(
    kind: String,
    file_path: Option<String>,
) -> Result<serde_json::Value, String> {
    let path = match file_path.filter(|s| !s.trim().is_empty()) {
        Some(p) => PathBuf::from(p),
        None if kind == "openssh" => {
            let home = std::env::var("USERPROFILE")
                .or_else(|_| std::env::var("HOME"))
                .map_err(|_| "Cannot determine user home directory".to_string())?;
            PathBuf::from(home).join(".ssh").join("config")
        }
        None => return Err("File path is required".into()),
    };
    let text = std::fs::read_to_string(&path)
        .map_err(|e| format!("Cannot read {}: {e}", path.display()))?;
    match kind.as_str() {
        "openssh" => Ok(serde_json::json!({
            "kind": "openssh",
            "profiles": parse_openssh_config(&text),
            "groups": [],
        })),
        "navicat" => Ok(serde_json::json!({
            "kind": "navicat",
            "profiles": parse_navicat_ncx(&text)?,
            "groups": [],
        })),
        "fastshell" => {
            let v: serde_json::Value =
                serde_json::from_str(&text).map_err(|e| format!("Invalid FastShell JSON: {e}"))?;
            let groups: Vec<ConnectionGroup> = v
                .get("groups")
                .and_then(|g| serde_json::from_value(g.clone()).ok())
                .unwrap_or_default();
            let profiles: Vec<ConnectionProfile> = if let Some(p) = v.get("profiles") {
                serde_json::from_value(p.clone())
                    .map_err(|e| format!("Invalid profiles array: {e}"))?
            } else {
                serde_json::from_str(&text)
                    .map_err(|e| format!("Invalid FastShell JSON: {e}"))?
            };
            Ok(serde_json::json!({
                "kind": "fastshell",
                "version": v.get("version").and_then(|n| n.as_u64()).unwrap_or(1),
                "profiles": profiles,
                "groups": groups,
            }))
        }
        _ => Err(format!("Unsupported import kind: {kind}")),
    }
}

#[tauri::command]
fn export_connections_file(
    state: State<'_, AppState>,
    file_path: String,
) -> Result<(), String> {
    let settings = state.store.load_settings();
    let forwards: serde_json::Value = serde_json::from_str(&settings.forward_templates_json)
        .unwrap_or_else(|_| serde_json::json!([]));
    let payload = serde_json::json!({
        "format": "FastShell.connections",
        "version": 2,
        "profiles": state.store.load_profiles(),
        "groups": state.store.load_groups(),
        "forwards": forwards,
    });
    let bytes = serde_json::to_vec_pretty(&payload).map_err(|e| e.to_string())?;
    std::fs::write(&file_path, bytes).map_err(|e| e.to_string())
}

#[tauri::command]
fn write_local_binary_base64(file_path: String, data_base64: String) -> Result<(), String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64)
        .map_err(|e| format!("Invalid Base64 data: {e}"))?;
    std::fs::write(&file_path, &bytes).map_err(|e| e.to_string())
}

#[tauri::command]
fn sys_environment_info() -> SystemEnvironmentInfo {
    get_system_environment_info()
}

#[tauri::command]
fn sys_open_target(target: String) -> Result<(), String> {
    system_open_target(&target)
}

#[tauri::command]
fn sys_reveal_path(file_path: String) -> Result<(), String> {
    system_reveal_path(&file_path)
}

#[tauri::command]
fn sys_reload_settings_disk(state: State<'_, AppState>) -> WorkbenchSettings {
    state.store.load_settings()
}

#[tauri::command]
fn diag_status() -> DiagnosticsStatusInfo {
    diag_get_status()
}

#[tauri::command]
fn diag_record(
    state: State<'_, AppState>,
    category: String,
    level: String,
    message: String,
) -> Result<(), String> {
    if !state.store.load_settings().diagnostics_enabled {
        return Ok(());
    }
    diag_append_record(&category, &level, &message)
}

#[tauri::command]
fn diag_preview() -> Result<Vec<DiagnosticsEntry>, String> {
    diag_preview_records()
}

#[tauri::command]
fn diag_clear() -> Result<DiagnosticsStatusInfo, String> {
    diag_clear_logs()
}

#[tauri::command]
fn audit_record(record: TerminalAuditRecord) -> Result<(), String> {
    audit_append_record(record)
}

#[tauri::command]
fn audit_search(
    keyword: String,
    decision: String,
    since_epoch_ms: Option<u64>,
) -> Result<Vec<TerminalAuditRecord>, String> {
    audit_search_records(&keyword, &decision, since_epoch_ms, 100)
}

#[tauri::command]
fn audit_export(
    keyword: String,
    decision: String,
    since_epoch_ms: Option<u64>,
    file_path: String,
) -> Result<usize, String> {
    let matched = audit_search_records(&keyword, &decision, since_epoch_ms, 2000)?;
    let count = matched.len();
    let bytes = serde_json::to_vec_pretty(&matched).map_err(|e| e.to_string())?;
    std::fs::write(&file_path, bytes).map_err(|e| e.to_string())?;
    Ok(count)
}

#[tauri::command]
async fn software_check_updates(page: Option<u32>) -> Result<SoftwareUpdateStatus, String> {
    check_github_software_updates(page.unwrap_or(1)).await
}

#[tauri::command]
fn read_local_text_file(file_path: String) -> Result<String, String> {
    let meta = std::fs::metadata(&file_path).map_err(|e| e.to_string())?;
    if meta.len() > 4 * 1024 * 1024 {
        return Err("File exceeds 4 MiB limit".into());
    }
    std::fs::read_to_string(&file_path).map_err(|e| e.to_string())
}

#[tauri::command]
fn write_local_text_file(file_path: String, content: String) -> Result<(), String> {
    std::fs::write(&file_path, content.as_bytes()).map_err(|e| e.to_string())
}

// ============================================================================
// Plugin Manager Commands
// ============================================================================

#[tauri::command]
fn plugin_list_statuses() -> Vec<PluginStatusItem> {
    list_plugin_statuses()
}

#[tauri::command]
fn plugin_import_offline(
    path: String,
    expected_id: Option<String>,
) -> Result<PluginStatusItem, String> {
    import_plugin_from_path(&PathBuf::from(path), expected_id.as_deref())
}

#[tauri::command]
async fn plugin_download_install(id: String) -> Result<PluginStatusItem, String> {
    download_and_install_plugin(&id).await
}

#[tauri::command]
fn plugin_remove(id: String) -> Result<Vec<PluginStatusItem>, String> {
    remove_installed_plugin(&id)?;
    Ok(list_plugin_statuses())
}

// ============================================================================
// Terminal, SSH, Port Forwarding, Metrics & SFTP Commands
// ============================================================================

#[tauri::command]
fn term_open_local(
    state: State<'_, AppState>,
    rows: u16,
    cols: u16,
    shell: Option<String>,
) -> Result<u64, String> {
    state.terminal.open_local(rows, cols, shell)
}

#[tauri::command]
fn term_open_ssh(
    state: State<'_, AppState>,
    profile_id: String,
    rows: u16,
    cols: u16,
) -> Result<u64, String> {
    let profiles = state.store.load_profiles();
    let profile = profiles
        .iter()
        .find(|p| p.id == profile_id)
        .ok_or_else(|| "SSH connection profile not found".to_string())?;
    state.terminal.open_ssh_profile(profile, rows, cols)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
fn term_reply_challenge(
    state: State<'_, AppState>,
    session_id: u64,
    challenge_id: i32,
    hop: u8,
    prompt: String,
    secret: Option<String>,
    key_path: Option<String>,
    passphrase: Option<String>,
    responses: Option<Vec<String>>,
    remember_host: bool,
    fingerprint: Option<String>,
) -> Result<(), String> {
    state.terminal.reply_challenge(
        session_id,
        challenge_id,
        hop,
        &prompt,
        secret,
        key_path,
        passphrase,
        responses,
        remember_host,
        fingerprint,
    )
}

#[tauri::command]
fn term_write(state: State<'_, AppState>, session_id: u64, data_base64: String) -> Result<(), String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64)
        .map_err(|e| e.to_string())?;
    state.terminal.write(session_id, &bytes)
}

#[tauri::command]
fn term_broadcast_write(
    state: State<'_, AppState>,
    session_ids: Vec<u64>,
    data_base64: String,
) -> Result<usize, String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64)
        .map_err(|e| e.to_string())?;
    state.terminal.broadcast_write(&session_ids, &bytes)
}

#[tauri::command]
fn term_resize(state: State<'_, AppState>, session_id: u64, rows: u16, cols: u16) -> Result<(), String> {
    state.terminal.resize(session_id, rows, cols)
}

#[tauri::command]
fn term_close(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.terminal.close(session_id)
}

#[tauri::command]
fn term_start_recording(
    state: State<'_, AppState>,
    session_id: u64,
    rows: u16,
    cols: u16,
) -> Result<(), String> {
    state.terminal.start_recording(session_id, rows, cols)
}

#[tauri::command]
fn term_stop_recording(state: State<'_, AppState>, session_id: u64) -> Result<String, String> {
    state.terminal.stop_recording(session_id)
}

#[tauri::command]
fn ssh_start_forward(
    state: State<'_, AppState>,
    session_id: u64,
    kind: String,
    local_port: u16,
    target_host: String,
    target_port: u16,
    ipv6: Option<bool>,
) -> Result<ForwardRuleInfo, String> {
    state.terminal.start_forward(
        session_id,
        &kind,
        local_port,
        target_host,
        target_port,
        ipv6.unwrap_or(false),
    )
}

#[tauri::command]
fn ssh_stop_forward(
    state: State<'_, AppState>,
    session_id: u64,
    forward_id: i32,
) -> Result<(), String> {
    state.terminal.stop_forward(session_id, forward_id)
}

#[tauri::command]
fn ssh_list_forwards(state: State<'_, AppState>, session_id: u64) -> Vec<ForwardRuleInfo> {
    state.terminal.list_forwards(session_id)
}

#[tauri::command]
async fn ssh_probe_metrics(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<ServerMetricsSnapshot, String> {
    state.terminal.probe_metrics(session_id).await
}

#[tauri::command]
async fn ssh_probe_facts(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<ServerFactsSnapshot, String> {
    state.terminal.probe_facts(session_id).await
}

#[tauri::command]
fn local_fs_list_dir(path: Option<String>) -> Result<SftpDirListing, String> {
    list_local_directory(path)
}

#[tauri::command]
fn local_fs_stat_paths(paths: Vec<String>) -> Vec<SftpEntry> {
    stat_local_paths(paths)
}

#[tauri::command]
async fn sftp_list_dir(
    state: State<'_, AppState>,
    session_id: u64,
    path: String,
    cursor: Option<String>,
) -> Result<SftpDirListing, String> {
    state.terminal.sftp_list_dir(session_id, path, cursor).await
}

#[tauri::command]
fn sftp_cancel_active(state: State<'_, AppState>, session_id: u64) -> usize {
    state.terminal.cancel_active_tools(session_id)
}

#[tauri::command]
async fn sftp_remote_copy(
    state: State<'_, AppState>,
    session_id: u64,
    source_path: String,
    dest_path: String,
) -> Result<(), String> {
    state
        .terminal
        .sftp_remote_copy(session_id, source_path, dest_path)
        .await
}

#[tauri::command]
async fn sftp_upload_dir(
    state: State<'_, AppState>,
    session_id: u64,
    local_dir: String,
    remote_parent_dir: String,
) -> Result<u32, String> {
    state
        .terminal
        .sftp_upload_dir(session_id, local_dir, remote_parent_dir)
        .await
}

#[tauri::command]
async fn sftp_download_dir(
    state: State<'_, AppState>,
    session_id: u64,
    remote_dir: String,
    local_parent_dir: String,
) -> Result<u32, String> {
    state
        .terminal
        .sftp_download_dir(session_id, remote_dir, local_parent_dir)
        .await
}

#[tauri::command]
async fn sftp_read_text(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<RemoteTextSnapshot, String> {
    state.terminal.sftp_read_text(session_id, remote_path).await
}

#[tauri::command]
async fn sftp_save_text(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
    expected_digest: String,
    content: String,
    encoding: Option<String>,
    line_ending: Option<String>,
) -> Result<String, String> {
    state
        .terminal
        .sftp_save_text(
            session_id,
            remote_path,
            expected_digest,
            content,
            encoding,
            line_ending,
        )
        .await
}

#[tauri::command]
async fn ssh_docker_probe(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Option<String>, String> {
    state.terminal.docker_probe(session_id).await
}

#[tauri::command]
async fn ssh_docker_list(
    state: State<'_, AppState>,
    session_id: u64,
    socket: String,
    offset: usize,
) -> Result<DockerContainerPage, String> {
    state.terminal.docker_list(session_id, socket, offset).await
}

#[tauri::command]
async fn ssh_docker_inspect(
    state: State<'_, AppState>,
    session_id: u64,
    socket: String,
    container_id: String,
) -> Result<serde_json::Value, String> {
    state
        .terminal
        .docker_inspect(session_id, socket, container_id)
        .await
}

#[tauri::command]
async fn ssh_docker_action(
    state: State<'_, AppState>,
    session_id: u64,
    socket: String,
    container_id: String,
    action: String,
) -> Result<String, String> {
    state
        .terminal
        .docker_action(session_id, socket, container_id, &action)
        .await
}

#[tauri::command]
fn ssh_docker_open_stream(
    state: State<'_, AppState>,
    session_id: u64,
    container_id: String,
    socket: String,
    interactive: bool,
    rows: u16,
    cols: u16,
) -> Result<u64, String> {
    state.terminal.open_docker_stream(
        session_id,
        container_id,
        socket,
        interactive,
        rows,
        cols,
    )
}

#[tauri::command]
async fn ssh_agent_exec(
    state: State<'_, AppState>,
    session_id: u64,
    argv: Vec<String>,
) -> Result<AgentExecOutput, String> {
    state.terminal.ssh_agent_exec(session_id, argv).await
}

#[tauri::command]
async fn local_agent_exec(argv: Vec<String>) -> Result<AgentExecOutput, String> {
    run_local_agent_exec(argv).await
}

#[tauri::command]
async fn sftp_mkdir(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<(), String> {
    state.terminal.sftp_mkdir(session_id, remote_path).await
}

#[tauri::command]
async fn sftp_rename(
    state: State<'_, AppState>,
    session_id: u64,
    from_path: String,
    to_path: String,
) -> Result<(), String> {
    state
        .terminal
        .sftp_rename(session_id, from_path, to_path)
        .await
}

#[tauri::command]
async fn sftp_delete(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<(), String> {
    state.terminal.sftp_delete(session_id, remote_path).await
}

#[tauri::command]
async fn sftp_download(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
    local_path: String,
) -> Result<(), String> {
    state
        .terminal
        .sftp_download(session_id, remote_path, local_path)
        .await
}

#[tauri::command]
async fn sftp_upload(
    state: State<'_, AppState>,
    session_id: u64,
    local_path: String,
    remote_path: String,
) -> Result<(), String> {
    state
        .terminal
        .sftp_upload(session_id, local_path, remote_path)
        .await
}

// ============================================================================
// Database Workbench Commands (All 9 SQL Engines + Batch Mutations + Admin)
// ============================================================================

#[tauri::command]
async fn db_connect(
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
        .connect(profile, password_override, &state.terminal)
        .await
}

#[tauri::command]
async fn db_test_connection(
    state: State<'_, AppState>,
    profile: ConnectionProfile,
    password_override: Option<String>,
) -> Result<String, String> {
    let summary = state
        .db
        .connect(&profile, password_override, &state.terminal)
        .await?;
    let _ = state.db.disconnect(summary.session_id).await;
    Ok(summary.address_display)
}

#[tauri::command]
async fn db_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.db.disconnect(session_id).await
}

#[tauri::command]
async fn db_toggle_sqlite_writable(
    state: State<'_, AppState>,
    session_id: u64,
    writable: bool,
) -> Result<DbSessionSummary, String> {
    state.db.toggle_sqlite_writable(session_id, writable).await
}

#[tauri::command]
async fn db_switch_database(
    state: State<'_, AppState>,
    session_id: u64,
    database: String,
) -> Result<DbSessionSummary, String> {
    state.db.switch_database(session_id, database).await
}

#[tauri::command]
async fn db_list_databases(state: State<'_, AppState>, session_id: u64) -> Result<Vec<String>, String> {
    state.db.list_databases(session_id).await
}

#[tauri::command]
async fn db_list_objects(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Vec<DbObjectEntry>, String> {
    state.db.list_objects(session_id).await
}

#[tauri::command]
async fn db_get_columns(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
) -> Result<Vec<DbColumnInfo>, String> {
    state.db.get_columns(session_id, handle).await
}

#[tauri::command]
async fn db_get_ddl(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
) -> Result<DbDdlInfo, String> {
    state.db.get_ddl(session_id, handle).await
}

#[tauri::command]
async fn db_fetch_table_data(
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

#[tauri::command]
async fn db_execute_sql(
    state: State<'_, AppState>,
    session_id: u64,
    sql: String,
) -> Result<DbQueryResult, String> {
    state.db.execute_sql(session_id, sql).await
}

#[tauri::command]
async fn db_mutate_cell(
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
async fn db_mutate_batch_edit(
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
async fn db_mutate_insert(
    state: State<'_, AppState>,
    session_id: u64,
    handle: i32,
    cols: Vec<InsertColumnAssignment>,
    apply: bool,
) -> Result<(String, i64), String> {
    state.db.mutate_insert(session_id, handle, cols, apply).await
}

#[tauri::command]
async fn db_mutate_batch_insert(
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
async fn db_mutate_delete(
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
async fn db_admin_database(
    state: State<'_, AppState>,
    session_id: u64,
    action: String,
    db_name: String,
    charset: String,
    collation: String,
    apply: bool,
) -> Result<String, String> {
    state
        .db
        .admin_database_ddl(session_id, &action, &db_name, &charset, &collation, apply)
        .await
}

#[tauri::command]
async fn db_list_users(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Vec<DbUserAccount>, String> {
    state.db.list_users(session_id).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
async fn db_admin_user(
    state: State<'_, AppState>,
    session_id: u64,
    action: String,
    username: String,
    host: String,
    password: String,
    privilege: String,
    target_db: String,
    apply: bool,
) -> Result<String, String> {
    state
        .db
        .admin_user_ddl(
            session_id, &action, &username, &host, &password, &privilege, &target_db, apply,
        )
        .await
}

#[tauri::command]
async fn db_create_table(
    state: State<'_, AppState>,
    session_id: u64,
    draft: CreateTableDraft,
    apply: bool,
) -> Result<String, String> {
    state.db.create_table_ddl(session_id, draft, apply).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
async fn db_admin_table(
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

// ============================================================================
// Kafka, Redis & MQTT Commands
// ============================================================================

fn find_profile(state: &AppState, profile_id: &str) -> Result<ConnectionProfile, String> {
    state
        .store
        .load_profiles()
        .into_iter()
        .find(|p| p.id == profile_id)
        .ok_or_else(|| "Connection profile not found".to_string())
}

#[tauri::command]
async fn kafka_health(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<KafkaHealthSummary, String> {
    let profile = find_profile(&state, &profile_id)?;
    let rows = run_kafka_op(&profile, "health", &[], &state.terminal).await?;
    let mut cluster_id = String::new();
    let mut controller_id = String::new();
    let mut brokers = Vec::new();
    for (kind, cols) in rows {
        if kind == "health" && cols.len() >= 2 {
            cluster_id = String::from_utf8_lossy(&cols[0]).into_owned();
            controller_id = String::from_utf8_lossy(&cols[1]).into_owned();
        } else if kind == "broker" && cols.len() >= 4 {
            brokers.push(KafkaBrokerInfo {
                node_id: String::from_utf8_lossy(&cols[0]).into_owned(),
                host: String::from_utf8_lossy(&cols[1]).into_owned(),
                port: String::from_utf8_lossy(&cols[2]).into_owned(),
                rack: String::from_utf8_lossy(&cols[3]).into_owned(),
            });
        }
    }
    Ok(KafkaHealthSummary {
        cluster_id,
        controller_id,
        brokers,
    })
}

#[tauri::command]
async fn kafka_list_topics(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<Vec<KafkaTopicSummary>, String> {
    let profile = find_profile(&state, &profile_id)?;
    let rows = run_kafka_op(&profile, "topics", &[], &state.terminal).await?;
    let mut out = Vec::new();
    for (kind, cols) in rows {
        if kind == "topic" && cols.len() >= 2 {
            out.push(KafkaTopicSummary {
                name: String::from_utf8_lossy(&cols[0]).into_owned(),
                internal: String::from_utf8_lossy(&cols[1]) == "true",
            });
        }
    }
    Ok(out)
}

#[tauri::command]
async fn kafka_describe_topic(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
) -> Result<(Vec<KafkaPartitionInfo>, Vec<KafkaConfigEntry>), String> {
    let profile = find_profile(&state, &profile_id)?;
    let p_rows = run_kafka_op(&profile, "topic", &[topic.as_bytes()], &state.terminal).await?;
    let c_rows = run_kafka_op(&profile, "configs", &[topic.as_bytes()], &state.terminal).await?;
    let mut parts = Vec::new();
    for (kind, cols) in p_rows {
        if kind == "partition" && cols.len() >= 6 {
            parts.push(KafkaPartitionInfo {
                partition: String::from_utf8_lossy(&cols[0]).parse().unwrap_or(0),
                leader: String::from_utf8_lossy(&cols[1]).into_owned(),
                replicas: String::from_utf8_lossy(&cols[2]).into_owned(),
                isr: String::from_utf8_lossy(&cols[3]).into_owned(),
                start_offset: String::from_utf8_lossy(&cols[4]).parse().unwrap_or(0),
                end_offset: String::from_utf8_lossy(&cols[5]).parse().unwrap_or(0),
            });
        }
    }
    let mut configs = Vec::new();
    for (kind, cols) in c_rows {
        if kind == "config" && cols.len() >= 4 {
            configs.push(KafkaConfigEntry {
                key: String::from_utf8_lossy(&cols[0]).into_owned(),
                value: String::from_utf8_lossy(&cols[1]).into_owned(),
                source: String::from_utf8_lossy(&cols[2]).into_owned(),
                sensitive: String::from_utf8_lossy(&cols[3]) == "true",
            });
        }
    }
    Ok((parts, configs))
}

#[tauri::command]
async fn kafka_create_topic(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
    partitions: u32,
    replication_factor: u16,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    let p_str = partitions.to_string();
    let r_str = replication_factor.to_string();
    run_kafka_op(
        &profile,
        "createTopic",
        &[topic.as_bytes(), p_str.as_bytes(), r_str.as_bytes()],
        &state.terminal,
    )
    .await
    .map(|_| ())
}

#[tauri::command]
async fn kafka_delete_topic(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    run_kafka_op(&profile, "deleteTopic", &[topic.as_bytes()], &state.terminal)
        .await
        .map(|_| ())
}

#[tauri::command]
async fn kafka_list_groups(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<Vec<KafkaGroupSummary>, String> {
    let profile = find_profile(&state, &profile_id)?;
    let rows = run_kafka_op(&profile, "groups", &[], &state.terminal).await?;
    let mut out = Vec::new();
    for (kind, cols) in rows {
        if kind == "group" && cols.len() >= 2 {
            out.push(KafkaGroupSummary {
                group_id: String::from_utf8_lossy(&cols[0]).into_owned(),
                state: String::from_utf8_lossy(&cols[1]).into_owned(),
            });
        }
    }
    Ok(out)
}

#[tauri::command]
async fn kafka_describe_group(
    state: State<'_, AppState>,
    profile_id: String,
    group_id: String,
) -> Result<KafkaGroupDetail, String> {
    let profile = find_profile(&state, &profile_id)?;
    let rows = run_kafka_op(&profile, "group", &[group_id.as_bytes()], &state.terminal).await?;
    let mut members = Vec::new();
    let mut offsets = Vec::new();
    for (kind, cols) in rows {
        if kind == "member" && cols.len() >= 4 {
            members.push((
                String::from_utf8_lossy(&cols[0]).into_owned(),
                String::from_utf8_lossy(&cols[1]).into_owned(),
                String::from_utf8_lossy(&cols[2]).into_owned(),
                String::from_utf8_lossy(&cols[3]).into_owned(),
            ));
        } else if kind == "offset" && cols.len() >= 5 {
            offsets.push((
                String::from_utf8_lossy(&cols[0]).into_owned(),
                String::from_utf8_lossy(&cols[1]).parse().unwrap_or(0),
                String::from_utf8_lossy(&cols[2]).into_owned(),
                String::from_utf8_lossy(&cols[3]).into_owned(),
                String::from_utf8_lossy(&cols[4]).into_owned(),
            ));
        }
    }
    Ok(KafkaGroupDetail { members, offsets })
}

#[tauri::command]
async fn kafka_fetch_messages(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
    partition: Option<i32>,
    mode: String,
    position: String,
    limit: u32,
) -> Result<Vec<KafkaRecordItem>, String> {
    let profile = find_profile(&state, &profile_id)?;
    let p_str = partition.map(|p| p.to_string()).unwrap_or_default();
    let pos_str = if matches!(mode.as_str(), "earliest" | "latest") {
        String::new()
    } else {
        position
    };
    let lim_str = limit.clamp(1, 500).to_string();
    let rows = run_kafka_op(
        &profile,
        "fetch",
        &[
            topic.as_bytes(),
            p_str.as_bytes(),
            mode.as_bytes(),
            pos_str.as_bytes(),
            lim_str.as_bytes(),
        ],
        &state.terminal,
    )
    .await?;

    let mut out = Vec::new();
    for (kind, cols) in rows {
        if kind == "record" && cols.len() >= 8 {
            let key_null = String::from_utf8_lossy(&cols[5]) == "true";
            let val_null = String::from_utf8_lossy(&cols[6]) == "true";
            out.push(KafkaRecordItem {
                partition: String::from_utf8_lossy(&cols[0]).parse().unwrap_or(0),
                offset: String::from_utf8_lossy(&cols[1]).parse().unwrap_or(0),
                timestamp_ms: String::from_utf8_lossy(&cols[2]).parse().unwrap_or(0),
                key: (!key_null).then(|| String::from_utf8_lossy(&cols[3]).into_owned()),
                value: (!val_null).then(|| String::from_utf8_lossy(&cols[4]).into_owned()),
                headers: String::from_utf8_lossy(&cols[7]).into_owned(),
            });
        }
    }
    Ok(out)
}

#[tauri::command]
async fn kafka_produce_message(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
    partition: Option<i32>,
    key: Option<String>,
    value: Option<String>,
) -> Result<(i32, i64), String> {
    let profile = find_profile(&state, &profile_id)?;
    let p_str = partition.map(|p| p.to_string()).unwrap_or_default();
    let k_null = if key.is_none() { "true" } else { "false" };
    let v_null = if value.is_none() { "true" } else { "false" };
    let k_bytes = key.unwrap_or_default();
    let v_bytes = value.unwrap_or_default();
    let rows = run_kafka_op(
        &profile,
        "produce",
        &[
            topic.as_bytes(),
            p_str.as_bytes(),
            k_null.as_bytes(),
            v_null.as_bytes(),
            k_bytes.as_bytes(),
            v_bytes.as_bytes(),
        ],
        &state.terminal,
    )
    .await?;
    for (kind, cols) in rows {
        if kind == "produced" && cols.len() >= 2 {
            let part = String::from_utf8_lossy(&cols[0]).parse().unwrap_or(0);
            let off = String::from_utf8_lossy(&cols[1]).parse().unwrap_or(0);
            return Ok((part, off));
        }
    }
    Ok((0, 0))
}

#[tauri::command]
async fn redis_connect(state: State<'_, AppState>, profile_id: String) -> Result<u64, String> {
    let profile = find_profile(&state, &profile_id)?;
    state.services.redis_connect(&profile, &state.terminal).await
}

#[tauri::command]
async fn redis_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.services.redis_disconnect(session_id).await
}

#[tauri::command]
async fn redis_scan(
    state: State<'_, AppState>,
    session_id: u64,
    cursor: String,
    pattern: String,
    count: u32,
) -> Result<RedisScanPage, String> {
    state.services.redis_scan(session_id, cursor, pattern, count).await
}

#[tauri::command]
async fn redis_get_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    cursor: Option<String>,
) -> Result<RedisKeyDetail, String> {
    state.services.redis_get_key(session_id, key, cursor).await
}

#[tauri::command]
async fn redis_mutate_entry(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    action: String,
    target: String,
    value: Option<String>,
) -> Result<(), String> {
    state
        .services
        .redis_mutate_entry(session_id, key, action, target, value.unwrap_or_default())
        .await
}

#[tauri::command]
async fn redis_set_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    key_type: String,
    value: String,
    field_or_score: String,
    ttl_seconds: Option<i64>,
) -> Result<(), String> {
    state
        .services
        .redis_set_key(session_id, key, key_type, value, field_or_score, ttl_seconds)
        .await
}

#[tauri::command]
async fn redis_delete_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
) -> Result<(), String> {
    state.services.redis_delete_key(session_id, key).await
}

#[tauri::command]
async fn redis_raw_command(
    state: State<'_, AppState>,
    session_id: u64,
    command_line: String,
) -> Result<String, String> {
    state.services.redis_raw_command(session_id, command_line).await
}

#[tauri::command]
async fn mqtt_connect(
    app: AppHandle,
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<u64, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .mqtt_connect(&profile, &state.terminal, app)
        .await
}

#[tauri::command]
async fn mqtt_subscribe(
    state: State<'_, AppState>,
    session_id: u64,
    topic: String,
    qos: u8,
) -> Result<(), String> {
    state.services.mqtt_subscribe(session_id, topic, qos).await
}

#[tauri::command]
async fn mqtt_unsubscribe(
    state: State<'_, AppState>,
    session_id: u64,
    topic: String,
) -> Result<(), String> {
    state.services.mqtt_unsubscribe(session_id, topic).await
}

#[tauri::command]
async fn mqtt_publish(
    state: State<'_, AppState>,
    session_id: u64,
    topic: String,
    payload: String,
    payload_base64: Option<String>,
    qos: u8,
    retain: bool,
) -> Result<(), String> {
    state
        .services
        .mqtt_publish(session_id, topic, payload, payload_base64, qos, retain)
        .await
}

#[tauri::command]
async fn mqtt_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.services.mqtt_disconnect(session_id).await
}

// ============================================================================
// VectorDB, API Workbench, AI Assistant & Remote Desktop Commands
// ============================================================================

#[tauri::command]
async fn vdb_list_collections(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<Vec<VectorCollectionSummary>, String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_list_collections(&profile).await
}

#[tauri::command]
async fn vdb_create_collection(
    state: State<'_, AppState>,
    profile_id: String,
    name: String,
    dimension: u32,
    distance: String,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_create_collection(&profile, name, dimension, distance).await
}

#[tauri::command]
async fn vdb_delete_collection(
    state: State<'_, AppState>,
    profile_id: String,
    name: String,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_delete_collection(&profile, name).await
}

#[tauri::command]
async fn vdb_query_points(
    state: State<'_, AppState>,
    profile_id: String,
    collection: String,
    vector: Vec<f32>,
    filter_json: String,
    top_k: u32,
) -> Result<Vec<VectorPointItem>, String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_query_points(&profile, collection, vector, filter_json, top_k).await
}

#[tauri::command]
async fn vdb_describe_collection(
    state: State<'_, AppState>,
    profile_id: String,
    collection: String,
) -> Result<serde_json::Value, String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_describe_collection(&profile, collection).await
}

#[tauri::command]
async fn vdb_insert_entities(
    state: State<'_, AppState>,
    profile_id: String,
    collection: String,
    payload_json: String,
) -> Result<u32, String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_insert_entities(&profile, collection, payload_json).await
}

#[tauri::command]
async fn vdb_delete_entities(
    state: State<'_, AppState>,
    profile_id: String,
    collection: String,
    ids: Vec<String>,
) -> Result<u32, String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_delete_entities(&profile, collection, ids).await
}

#[tauri::command]
async fn vdb_collection_memory(
    state: State<'_, AppState>,
    profile_id: String,
    collection: String,
    action: String,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    vectordb_collection_memory(&profile, collection, action).await
}

#[tauri::command]
async fn api_send_request(req: ApiExecutionRequest) -> Result<ApiExecutionResponse, String> {
    execute_api_request(req).await
}

#[tauri::command]
fn api_cancel_request(request_id: String) -> bool {
    cancel_api_request(&request_id)
}

#[tauri::command]
fn api_sse_connect(
    app: AppHandle,
    stream_id: String,
    url: String,
    headers: Vec<(String, String)>,
) -> Result<(), String> {
    start_api_sse_stream(app, stream_id, url, headers)
}

#[tauri::command]
fn api_sse_disconnect(stream_id: String) {
    stop_api_sse_stream(&stream_id);
}

#[tauri::command]
fn api_parse_curl(curl: String) -> Result<ApiExecutionRequest, String> {
    parse_curl_command(&curl)
}

#[tauri::command]
async fn ai_fetch_models(
    provider: String,
    endpoint: String,
    api_key: Option<String>,
) -> Result<Vec<String>, String> {
    let key = match api_key.filter(|s| !s.trim().is_empty()) {
        Some(k) => k,
        None => SecretVault::get("global:ai_api_key")
            .ok()
            .flatten()
            .unwrap_or_default(),
    };
    ai_fetch_models_list(&provider, &endpoint, &key).await
}

#[tauri::command]
async fn ai_probe_service(
    provider: String,
    endpoint: String,
    api_key: Option<String>,
) -> Result<u64, String> {
    let key = match api_key.filter(|s| !s.trim().is_empty()) {
        Some(k) => k,
        None => SecretVault::get("global:ai_api_key")
            .ok()
            .flatten()
            .unwrap_or_default(),
    };
    ai_probe_service_latency(&provider, &endpoint, &key).await
}

#[tauri::command]
async fn ai_query_balance(
    provider: String,
    endpoint: String,
    api_key: Option<String>,
) -> Result<String, String> {
    let key = match api_key.filter(|s| !s.trim().is_empty()) {
        Some(k) => k,
        None => SecretVault::get("global:ai_api_key")
            .ok()
            .flatten()
            .unwrap_or_default(),
    };
    ai_query_account_balance(&provider, &endpoint, &key).await
}

#[tauri::command]
async fn ai_assistant_chat(
    state: State<'_, AppState>,
    provider: Option<String>,
    endpoint: Option<String>,
    model: Option<String>,
    api_key: Option<String>,
    system_prompt: String,
    user_prompt: String,
) -> Result<String, String> {
    let settings = state.store.load_settings();
    let prov = provider.unwrap_or_else(|| "compatible".into());
    let ep = endpoint
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(settings.ai_endpoint);
    let mdl = model
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(settings.ai_model);
    let key = match api_key.filter(|s| !s.trim().is_empty()) {
        Some(k) => k,
        None => SecretVault::get("global:ai_api_key")
            .ok()
            .flatten()
            .unwrap_or_default(),
    };
    ai_chat_complete(&prov, &ep, &key, &mdl, &system_prompt, &user_prompt).await
}

#[tauri::command]
async fn ai_draft_query(
    state: State<'_, AppState>,
    engine: String,
    schema_context: String,
    prompt: String,
) -> Result<String, String> {
    let settings = state.store.load_settings();
    let api_key = SecretVault::get("global:ai_api_key")
        .ok()
        .flatten()
        .unwrap_or_default();
    ai_draft_assistant(
        &settings.ai_endpoint,
        &settings.ai_model,
        &api_key,
        &engine,
        &schema_context,
        &prompt,
    )
    .await
}

#[tauri::command]
async fn vnc_connect(
    app: AppHandle,
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<u64, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .desktop
        .vnc_connect(&profile, &state.terminal, app)
        .await
}

#[tauri::command]
async fn vnc_pointer(
    state: State<'_, AppState>,
    session_id: u64,
    mask: u8,
    x: u16,
    y: u16,
) -> Result<(), String> {
    state.desktop.vnc_pointer(session_id, mask, x, y).await
}

#[tauri::command]
async fn vnc_key(
    state: State<'_, AppState>,
    session_id: u64,
    down: bool,
    keysym: u32,
) -> Result<(), String> {
    state.desktop.vnc_key(session_id, down, keysym).await
}

#[tauri::command]
async fn vnc_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.desktop.vnc_disconnect(session_id).await
}

#[tauri::command]
fn rdp_open_system_client(state: State<'_, AppState>, profile_id: String) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    RemoteDesktopHost::launch_system_rdp(&profile)
}

#[tauri::command]
async fn rdp_connect(
    app: AppHandle,
    state: State<'_, AppState>,
    profile_id: String,
    password_override: Option<String>,
) -> Result<u64, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .desktop
        .rdp_connect(&profile, password_override, &state.terminal, app)
        .await
}

#[tauri::command]
async fn rdp_confirm_cert(
    state: State<'_, AppState>,
    session_id: u64,
    fingerprint: String,
) -> Result<(), String> {
    state.desktop.rdp_confirm_cert(session_id, fingerprint).await
}

#[tauri::command]
async fn rdp_input(
    state: State<'_, AppState>,
    session_id: u64,
    kind: u8,
    flags: u8,
    code: u16,
    x: u16,
    y: u16,
    delta: i16,
) -> Result<(), String> {
    state
        .desktop
        .rdp_send_input(
            session_id,
            FsRdpInput {
                kind,
                flags,
                code,
                x,
                y,
                delta,
            },
        )
        .await
}

#[tauri::command]
async fn rdp_clipboard_send(
    state: State<'_, AppState>,
    session_id: u64,
    text: String,
    paste: bool,
) -> Result<(), String> {
    state.desktop.rdp_clipboard_send(session_id, text, paste).await
}

#[tauri::command]
async fn rdp_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.desktop.rdp_disconnect(session_id).await
}

fn main() {
    let store = Arc::new(WorkbenchStore::new());
    let terminal = TerminalManager::new(Arc::clone(&store));
    let app_state = AppState {
        store,
        terminal: Arc::clone(&terminal),
        db: DatabaseHost::new(),
        services: ServicesHost::new(),
        desktop: RemoteDesktopHost::new(),
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_clipboard_manager::init())
        .manage(app_state)
        .setup(move |app| {
            if let Some(win) = app.get_webview_window("main") {
                let _ = win.set_decorations(false);
                let _ = win.set_shadow(true);
            }
            let initial_theme = app
                .state::<AppState>()
                .store
                .load_settings()
                .theme;
            apply_native_window_theme(app.handle(), &initial_theme);
            terminal.attach_app(app.handle().clone());
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            workbench_bootstrap,
            window_minimize,
            window_toggle_maximize,
            window_is_maximized,
            window_start_dragging,
            window_close,
            save_connection_profile,
            delete_connection_profile,
            get_profile_secret,
            delete_profile_secret,
            save_workbench_settings,
            save_connection_groups,
            save_saved_workspaces,
            save_command_snippets,
            save_api_requests,
            save_api_library,
            api_secret_set,
            api_secret_get,
            import_connections_file,
            preview_connections_file,
            export_connections_file,
            read_local_text_file,
            write_local_text_file,
            write_local_binary_base64,
            sys_environment_info,
            sys_open_target,
            sys_reveal_path,
            sys_reload_settings_disk,
            diag_status,
            diag_record,
            diag_preview,
            diag_clear,
            audit_record,
            audit_search,
            audit_export,
            software_check_updates,
            plugin_list_statuses,
            plugin_import_offline,
            plugin_download_install,
            plugin_remove,
            term_open_local,
            term_open_ssh,
            term_reply_challenge,
            term_write,
            term_broadcast_write,
            term_resize,
            term_close,
            term_start_recording,
            term_stop_recording,
            ssh_start_forward,
            ssh_stop_forward,
            ssh_list_forwards,
            ssh_probe_metrics,
            ssh_probe_facts,
            local_fs_list_dir,
            local_fs_stat_paths,
            sftp_list_dir,
            sftp_cancel_active,
            sftp_remote_copy,
            sftp_upload_dir,
            sftp_download_dir,
            sftp_read_text,
            sftp_save_text,
            sftp_mkdir,
            sftp_rename,
            sftp_delete,
            sftp_download,
            sftp_upload,
            ssh_docker_probe,
            ssh_docker_list,
            ssh_docker_inspect,
            ssh_docker_action,
            ssh_docker_open_stream,
            ssh_agent_exec,
            local_agent_exec,
            db_connect,
            db_test_connection,
            db_disconnect,
            db_toggle_sqlite_writable,
            db_switch_database,
            db_list_databases,
            db_list_objects,
            db_get_columns,
            db_get_ddl,
            db_fetch_table_data,
            db_execute_sql,
            db_mutate_cell,
            db_mutate_batch_edit,
            db_mutate_insert,
            db_mutate_batch_insert,
            db_mutate_delete,
            db_admin_database,
            db_list_users,
            db_admin_user,
            db_create_table,
            db_admin_table,
            kafka_health,
            kafka_list_topics,
            kafka_describe_topic,
            kafka_create_topic,
            kafka_delete_topic,
            kafka_list_groups,
            kafka_describe_group,
            kafka_fetch_messages,
            kafka_produce_message,
            redis_connect,
            redis_disconnect,
            redis_scan,
            redis_get_key,
            redis_mutate_entry,
            redis_set_key,
            redis_delete_key,
            redis_raw_command,
            mqtt_connect,
            mqtt_subscribe,
            mqtt_unsubscribe,
            mqtt_publish,
            mqtt_disconnect,
            vdb_list_collections,
            vdb_create_collection,
            vdb_delete_collection,
            vdb_query_points,
            vdb_describe_collection,
            vdb_insert_entities,
            vdb_delete_entities,
            vdb_collection_memory,
            api_send_request,
            api_cancel_request,
            api_sse_connect,
            api_sse_disconnect,
            api_parse_curl,
            ai_draft_query,
            ai_fetch_models,
            ai_probe_service,
            ai_query_balance,
            ai_assistant_chat,
            vnc_connect,
            vnc_pointer,
            vnc_key,
            vnc_disconnect,
            rdp_open_system_client,
            rdp_connect,
            rdp_confirm_cert,
            rdp_input,
            rdp_clipboard_send,
            rdp_disconnect,
        ])
        .run(tauri::generate_context!())
        .expect("error while running FastShell desktop workbench");
}
