//! Vault, Profiles, Window, Settings, Backup/Sync, System, Diagnostics, Audit, Plugins & Remote Desktop (VNC/RDP) Commands.

use crate::plugin_manager::{
    self, list_plugin_statuses, remove_installed_plugin, PluginStatusItem,
};
use crate::rdp_vnc_host::{FsRdpInput, RemoteDesktopHost};
use crate::sync_migration::{
    export_encrypted_backup_file, import_encrypted_backup_file, parse_competitor_connections,
    sync_e2ee_pull_snapshot, sync_e2ee_push_snapshot,
};
use crate::system_and_diagnostics::{
    audit_append_record, audit_clear_records, audit_search_records, check_github_software_updates,
    decrypt_navicat_ncx_password, diag_append_record, diag_clear_logs, diag_get_status,
    diag_preview_records, get_system_environment_info, system_open_target, system_reveal_path,
    DiagnosticsEntry, DiagnosticsStatusInfo, SoftwareUpdateStatus, SystemEnvironmentInfo,
    TerminalAuditRecord,
};
use crate::vault::{
    import_connections_archive, parse_navicat_ncx_entries_with_existing, parse_openssh_config,
    read_import_file_lossless, ApiSavedRequest, CommandSnippet, ConnectionGroup, ConnectionProfile,
    SavedWorkspaceLayout, SecretVault, WorkbenchSettings,
};
use crate::{find_profile, AppState};
use base64::Engine as _;
use std::path::PathBuf;
use tauri::{AppHandle, Manager, State};

// ============================================================================
// Vault, Profiles & Settings Commands
// ============================================================================

#[tauri::command]
pub(crate) fn workbench_bootstrap(state: State<'_, AppState>) -> Result<serde_json::Value, String> {
    let platform = if cfg!(windows) {
        "windows"
    } else if cfg!(target_os = "macos") {
        "macos"
    } else {
        "linux"
    };
    let mut profiles = state.store.load_profiles();
    let stale_ephemeral_ids: Vec<String> = profiles
        .iter()
        .filter(|p| p.options.get("ephemeral").is_some_and(|v| v == "true"))
        .map(|p| p.id.clone())
        .collect();
    if !stale_ephemeral_ids.is_empty() {
        for eid in &stale_ephemeral_ids {
            let _ = state.store.delete_profile(eid);
        }
        profiles = state.store.load_profiles();
    }
    Ok(serde_json::json!({
        "platform": platform,
        "version": plugin_manager::APP_VERSION,
        "settings": state.store.load_settings(),
        "profiles": profiles,
        "groups": state.store.load_groups(),
        "workspaces": state.store.load_workspaces(),
        "snippets": state.store.load_snippets(),
        "apiRequests": state.store.load_api_requests(),
        "apiLibrary": state.store.load_api_library(),
        "plugins": list_plugin_statuses(),
    }))
}

#[tauri::command]
pub(crate) fn save_connection_profile(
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
pub(crate) fn delete_connection_profile(
    state: State<'_, AppState>,
    id: String,
) -> Result<Vec<ConnectionProfile>, String> {
    state.store.delete_profile(&id)
}

#[tauri::command]
pub(crate) fn get_profile_secret(id: String, field: String) -> Result<Option<String>, String> {
    SecretVault::get(&format!("profile:{id}:{field}"))
}

#[tauri::command]
pub(crate) fn delete_profile_secret(id: String, field: String) -> Result<(), String> {
    SecretVault::delete(&format!("profile:{id}:{field}"))
}

pub(crate) fn apply_native_window_theme_one(win: &tauri::WebviewWindow, theme: &str) {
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

pub(crate) fn apply_native_window_theme(app: &AppHandle, theme: &str) {
    for win in app.webview_windows().values() {
        apply_native_window_theme_one(win, theme);
    }
}

#[tauri::command]
pub(crate) fn window_minimize(window: tauri::WebviewWindow) -> Result<(), String> {
    window.minimize().map_err(|e| e.to_string())
}

#[tauri::command]
pub(crate) fn window_toggle_maximize(window: tauri::WebviewWindow) -> Result<bool, String> {
    let currently_max = window.is_maximized().map_err(|e| e.to_string())?;
    if currently_max {
        window.unmaximize().map_err(|e| e.to_string())?;
        Ok(false)
    } else {
        window.maximize().map_err(|e| e.to_string())?;
        Ok(true)
    }
}

#[tauri::command]
pub(crate) fn window_is_maximized(window: tauri::WebviewWindow) -> Result<bool, String> {
    window.is_maximized().map_err(|e| e.to_string())
}

#[tauri::command]
pub(crate) fn window_start_dragging(window: tauri::WebviewWindow) -> Result<(), String> {
    window.start_dragging().map_err(|e| e.to_string())
}

#[tauri::command]
pub(crate) fn window_close(window: tauri::WebviewWindow) -> Result<(), String> {
    window.close().map_err(|e| e.to_string())
}

#[tauri::command]
pub(crate) fn save_workbench_settings(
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
pub(crate) fn save_connection_groups(
    state: State<'_, AppState>,
    groups: Vec<ConnectionGroup>,
) -> Result<Vec<ConnectionGroup>, String> {
    state.store.save_groups(&groups)
}

#[tauri::command]
pub(crate) fn save_saved_workspaces(
    state: State<'_, AppState>,
    workspaces: Vec<SavedWorkspaceLayout>,
) -> Result<Vec<SavedWorkspaceLayout>, String> {
    state.store.save_workspaces(&workspaces)
}

#[tauri::command]
pub(crate) fn save_api_library(
    state: State<'_, AppState>,
    library: serde_json::Value,
) -> Result<(), String> {
    state.store.save_api_library(&library)
}

#[tauri::command]
pub(crate) fn api_secret_set(id: String, value: String) -> Result<(), String> {
    SecretVault::set(&format!("api_secret:{id}"), &value)
}

#[tauri::command]
pub(crate) fn api_secret_get(id: String) -> Result<Option<String>, String> {
    SecretVault::get(&format!("api_secret:{id}"))
}

#[tauri::command]
pub(crate) fn save_command_snippets(
    state: State<'_, AppState>,
    snippets: Vec<CommandSnippet>,
) -> Result<(), String> {
    state.store.save_snippets(&snippets)
}

#[tauri::command]
pub(crate) fn save_api_requests(
    state: State<'_, AppState>,
    requests: Vec<ApiSavedRequest>,
) -> Result<(), String> {
    state.store.save_api_requests(&requests)
}

#[tauri::command]
pub(crate) fn kv_get(state: State<'_, AppState>, key: String) -> Result<Option<String>, String> {
    state.store.kv_get(&key)
}

#[tauri::command]
pub(crate) fn kv_set(state: State<'_, AppState>, key: String, value: String) -> Result<(), String> {
    let trimmed = key.trim();
    if trimmed == "e2ee_sync_config" || trimmed == "e2ee_sync_config_v1" {
        if let Ok(mut parsed) = serde_json::from_str::<serde_json::Value>(&value) {
            if let Some(obj) = parsed.as_object_mut() {
                if let Some(pw) = obj
                    .get("password")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                {
                    SecretVault::set("api_secret:sync_webdav_password", &pw)?;
                    obj.insert("password".into(), serde_json::Value::String(String::new()));
                }
                if let Some(sk) = obj
                    .get("secretKey")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                {
                    SecretVault::set("api_secret:sync_s3_secret_key", &sk)?;
                    obj.insert("secretKey".into(), serde_json::Value::String(String::new()));
                }
                let sanitized = serde_json::to_string(&parsed).map_err(|e| e.to_string())?;
                state.store.kv_set("e2ee_sync_config_v1", &sanitized)?;
                return state.store.kv_set("e2ee_sync_config", &sanitized);
            }
        }
    }
    state.store.kv_set(&key, &value)
}

#[tauri::command]
pub(crate) fn export_encrypted_backup(
    state: State<'_, AppState>,
    file_path: String,
    master_password: String,
    extra_state_json: Option<String>,
) -> Result<(), String> {
    export_encrypted_backup_file(&state.store, &file_path, &master_password, extra_state_json)
}

#[tauri::command]
pub(crate) fn import_encrypted_backup(
    state: State<'_, AppState>,
    file_path: String,
    master_password: String,
) -> Result<serde_json::Value, String> {
    import_encrypted_backup_file(&state.store, &file_path, &master_password)
}

#[tauri::command]
pub(crate) async fn sync_e2ee_push(
    state: State<'_, AppState>,
    config: serde_json::Value,
    master_password: String,
    extra_state_json: Option<String>,
) -> Result<serde_json::Value, String> {
    sync_e2ee_push_snapshot(&state.store, config, master_password, extra_state_json).await
}

#[tauri::command]
pub(crate) async fn sync_e2ee_pull(
    state: State<'_, AppState>,
    config: serde_json::Value,
    master_password: String,
) -> Result<serde_json::Value, String> {
    sync_e2ee_pull_snapshot(&state.store, config, master_password).await
}

#[tauri::command]
pub(crate) fn import_connections_file(
    state: State<'_, AppState>,
    kind: String,
    file_path: Option<String>,
    save_passwords: Option<bool>,
) -> Result<Vec<ConnectionProfile>, String> {
    let kind_norm = kind.trim().to_ascii_lowercase();
    let path = match file_path.filter(|s| !s.trim().is_empty()) {
        Some(p) => PathBuf::from(p),
        None if kind_norm == "openssh" => {
            let home = std::env::var("USERPROFILE")
                .or_else(|_| std::env::var("HOME"))
                .map_err(|_| "Cannot determine user home directory".to_string())?;
            PathBuf::from(home).join(".ssh").join("config")
        }
        None => return Err("File path is required".into()),
    };

    let existing_profiles = state.store.load_profiles();
    if matches!(
        kind_norm.as_str(),
        "xshell" | "finalshell" | "termius" | "securecrt" | "dbeaver" | "ardm"
    ) {
        let existing_groups = state.store.load_groups();
        let parsed = parse_competitor_connections(
            &kind_norm,
            &path,
            &existing_profiles,
            &existing_groups,
        )?;
        if !parsed.groups.is_empty() {
            let mut merged_groups = existing_groups;
            for g in parsed.groups {
                if !merged_groups.iter().any(|eg| {
                    eg.id == g.id || (eg.name == g.name && eg.parent_id == g.parent_id)
                }) {
                    merged_groups.push(g);
                }
            }
            let _ = state.store.save_groups(&merged_groups);
        }
        if !parsed.forwards.is_empty() {
            let mut settings = state.store.load_settings();
            if settings.forward_templates_json.trim().is_empty()
                || settings.forward_templates_json.trim() == "[]"
            {
                if let Ok(json_str) = serde_json::to_string(&parsed.forwards) {
                    settings.forward_templates_json = json_str;
                    let _ = state.store.save_settings(&settings);
                }
            }
        }
        if save_passwords.unwrap_or(true) {
            for (acc, secret) in parsed.secrets {
                let _ = SecretVault::set(&acc, &secret);
            }
        }
        return state.store.save_profiles_bulk(&parsed.profiles);
    }

    let text = read_import_file_lossless(&path)?;
    let imported = match kind_norm.as_str() {
        "openssh" => parse_openssh_config(&text),
        "navicat" => {
            let entries = parse_navicat_ncx_entries_with_existing(&text, &existing_profiles)?;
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
            let parsed = import_connections_archive(&text)?;
            if !parsed.groups.is_empty() {
                let mut existing_groups = state.store.load_groups();
                for g in parsed.groups {
                    if !existing_groups.iter().any(|eg| {
                        eg.id == g.id || (eg.name == g.name && eg.parent_id == g.parent_id)
                    }) {
                        existing_groups.push(g);
                    }
                }
                let _ = state.store.save_groups(&existing_groups);
            }
            if !parsed.forwards.is_empty() {
                let mut settings = state.store.load_settings();
                if settings.forward_templates_json.trim().is_empty()
                    || settings.forward_templates_json.trim() == "[]"
                {
                    if let Ok(json_str) = serde_json::to_string(&parsed.forwards) {
                        settings.forward_templates_json = json_str;
                        let _ = state.store.save_settings(&settings);
                    }
                }
            }
            parsed.profiles
        }
        _ => return Err(format!("Unsupported import kind: {kind}")),
    };
    state.store.save_profiles_bulk(&imported)
}

#[tauri::command]
pub(crate) fn preview_connections_file(
    state: State<'_, AppState>,
    kind: String,
    file_path: Option<String>,
) -> Result<serde_json::Value, String> {
    let kind_norm = kind.trim().to_ascii_lowercase();
    let path = match file_path.filter(|s| !s.trim().is_empty()) {
        Some(p) => PathBuf::from(p),
        None if kind_norm == "openssh" => {
            let home = std::env::var("USERPROFILE")
                .or_else(|_| std::env::var("HOME"))
                .map_err(|_| "Cannot determine user home directory".to_string())?;
            PathBuf::from(home).join(".ssh").join("config")
        }
        None => return Err("File path is required".into()),
    };

    if matches!(
        kind_norm.as_str(),
        "xshell" | "finalshell" | "termius" | "securecrt" | "dbeaver" | "ardm"
    ) {
        let existing_profiles = state.store.load_profiles();
        let existing_groups = state.store.load_groups();
        let parsed = parse_competitor_connections(
            &kind_norm,
            &path,
            &existing_profiles,
            &existing_groups,
        )?;
        return Ok(serde_json::json!({
            "kind": kind_norm,
            "profiles": parsed.profiles,
            "groups": parsed.groups,
            "forwards": parsed.forwards,
            "hasPasswords": !parsed.secrets.is_empty(),
        }));
    }

    let text = read_import_file_lossless(&path)?;
    match kind_norm.as_str() {
        "openssh" => Ok(serde_json::json!({
            "kind": "openssh",
            "profiles": parse_openssh_config(&text),
            "groups": [],
        })),
        "navicat" => {
            let existing = state.store.load_profiles();
            let profiles: Vec<ConnectionProfile> =
                parse_navicat_ncx_entries_with_existing(&text, &existing)?
                    .into_iter()
                    .map(|(p, _)| p)
                    .collect();
            Ok(serde_json::json!({
                "kind": "navicat",
                "profiles": profiles,
                "groups": [],
            }))
        }
        "fastshell" => {
            let parsed = import_connections_archive(&text)?;
            Ok(serde_json::json!({
                "kind": "fastshell",
                "version": parsed.version,
                "profiles": parsed.profiles,
                "groups": parsed.groups,
            }))
        }
        _ => Err(format!("Unsupported import kind: {kind}")),
    }
}

#[tauri::command]
pub(crate) fn export_connections_file(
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
pub(crate) fn write_local_binary_base64(file_path: String, data_base64: String) -> Result<(), String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64)
        .map_err(|e| format!("Invalid Base64 data: {e}"))?;
    std::fs::write(&file_path, &bytes).map_err(|e| e.to_string())
}

#[tauri::command]
pub(crate) fn sys_environment_info() -> SystemEnvironmentInfo {
    get_system_environment_info()
}

#[tauri::command]
pub(crate) fn sys_open_target(target: String) -> Result<(), String> {
    system_open_target(&target)
}

#[tauri::command]
pub(crate) fn sys_reveal_path(file_path: String) -> Result<(), String> {
    system_reveal_path(&file_path)
}

#[tauri::command]
pub(crate) fn sys_reload_settings_disk(state: State<'_, AppState>) -> WorkbenchSettings {
    state.store.load_settings()
}

#[tauri::command]
pub(crate) fn diag_status() -> DiagnosticsStatusInfo {
    diag_get_status()
}

#[tauri::command]
pub(crate) fn diag_record(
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
pub(crate) fn diag_preview() -> Result<Vec<DiagnosticsEntry>, String> {
    diag_preview_records()
}

#[tauri::command]
pub(crate) fn diag_clear() -> Result<DiagnosticsStatusInfo, String> {
    diag_clear_logs()
}

#[tauri::command]
pub(crate) fn audit_record(record: TerminalAuditRecord) -> Result<(), String> {
    audit_append_record(record)
}

#[tauri::command]
pub(crate) fn audit_search(
    keyword: String,
    decision: String,
    since_epoch_ms: Option<u64>,
) -> Result<Vec<TerminalAuditRecord>, String> {
    audit_search_records(&keyword, &decision, since_epoch_ms, 100)
}

#[tauri::command]
pub(crate) fn audit_export(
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
pub(crate) fn audit_clear() -> Result<(), String> {
    audit_clear_records()
}

#[tauri::command]
pub(crate) fn copy_concealed_secret(
    app: AppHandle,
    text: String,
    check_unchanged: Option<bool>,
) -> Result<(), String> {
    let only_if_unchanged = check_unchanged.unwrap_or(false);
    if text.is_empty() && only_if_unchanged {
        #[cfg(target_os = "macos")]
        {
            let _ = &app;
            let cur = crate::system_and_diagnostics::macos_clipboard_change_count();
            if crate::system_and_diagnostics::take_matching_concealed_stamp_for_clear(cur, None) {
                let _ = crate::system_and_diagnostics::copy_concealed_secret_macos("");
            }
            return Ok(());
        }
        #[cfg(windows)]
        {
            let _ = &app;
            let cur = crate::system_and_diagnostics::win32_clipboard_sequence_number();
            if crate::system_and_diagnostics::take_matching_concealed_stamp_for_clear(cur, None) {
                let _ = crate::system_and_diagnostics::copy_concealed_secret_win32("");
            }
            return Ok(());
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            use tauri_plugin_clipboard_manager::ClipboardExt;
            let cur_txt = app.clipboard().read_text().ok();
            if crate::system_and_diagnostics::take_matching_concealed_stamp_for_clear(
                None,
                cur_txt.as_deref(),
            ) {
                let _ = app.clipboard().write_text(String::new());
            }
            return Ok(());
        }
    }

    #[cfg(windows)]
    {
        let _ = &app;
        crate::system_and_diagnostics::copy_concealed_secret_win32(&text)?;
        if !text.is_empty() {
            let seq = crate::system_and_diagnostics::win32_clipboard_sequence_number();
            crate::system_and_diagnostics::record_concealed_clipboard_stamp(seq, &text);
        }
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        let _ = &app;
        let seq = crate::system_and_diagnostics::copy_concealed_secret_macos(&text)?;
        if !text.is_empty() {
            crate::system_and_diagnostics::record_concealed_clipboard_stamp(Some(seq), &text);
        }
        Ok(())
    }
    #[cfg(all(not(windows), not(target_os = "macos")))]
    {
        use tauri_plugin_clipboard_manager::ClipboardExt;
        app.clipboard()
            .write_text(text.clone())
            .map_err(|e| e.to_string())?;
        if !text.is_empty() {
            crate::system_and_diagnostics::record_concealed_clipboard_stamp(None, &text);
        }
        Ok(())
    }
}

#[tauri::command]
pub(crate) async fn software_check_updates(page: Option<u32>) -> Result<SoftwareUpdateStatus, String> {
    check_github_software_updates(page.unwrap_or(1)).await
}

#[tauri::command]
pub(crate) fn read_local_text_file(file_path: String) -> Result<String, String> {
    let meta = std::fs::metadata(&file_path).map_err(|e| e.to_string())?;
    if meta.len() > 4 * 1024 * 1024 {
        return Err("File exceeds 4 MiB limit".into());
    }
    std::fs::read_to_string(&file_path).map_err(|e| e.to_string())
}

#[tauri::command]
pub(crate) fn write_local_text_file(file_path: String, content: String) -> Result<(), String> {
    std::fs::write(&file_path, content.as_bytes()).map_err(|e| e.to_string())
}

// ============================================================================
// Plugin Manager Commands
// ============================================================================

async fn shutdown_pooled_plugin_daemons(state: &AppState, id: &str) {
    match id.trim() {
        "sql" => state.db.shutdown_idle_sql_plugins().await,
        "mongo" => state.mongo.shutdown().await,
        "kafka" => state.services.kafka_daemon().shutdown().await,
        "duckdb" => fastshell_filesql_client::DuckdbPluginClient::global().shutdown_all(),
        _ => {}
    }
}

#[tauri::command]
pub(crate) fn plugin_list_statuses() -> Vec<PluginStatusItem> {
    list_plugin_statuses()
}

#[tauri::command]
pub(crate) async fn check_plugin_updates() -> Result<Vec<PluginStatusItem>, String> {
    crate::plugin_manager::check_plugin_updates_remote().await
}

#[tauri::command]
pub(crate) async fn plugin_import_offline(
    state: State<'_, AppState>,
    path: String,
    expected_id: Option<String>,
) -> Result<PluginStatusItem, String> {
    let staged = crate::plugin_manager::stage_plugin_from_path(
        &PathBuf::from(path),
        expected_id.as_deref(),
    )?;
    shutdown_pooled_plugin_daemons(&state, &staged.id).await;
    crate::plugin_manager::commit_staged_plugin(staged)
}

#[tauri::command]
pub(crate) async fn plugin_download_install(
    app: AppHandle,
    state: State<'_, AppState>,
    id: String,
) -> Result<PluginStatusItem, String> {
    let staged = crate::plugin_manager::download_and_stage_plugin(Some(&app), &id).await?;
    shutdown_pooled_plugin_daemons(&state, &staged.id).await;
    crate::plugin_manager::commit_staged_plugin(staged)
}

#[tauri::command]
pub(crate) async fn plugin_remove(
    state: State<'_, AppState>,
    id: String,
) -> Result<Vec<PluginStatusItem>, String> {
    shutdown_pooled_plugin_daemons(&state, &id).await;
    remove_installed_plugin(&id)?;
    Ok(list_plugin_statuses())
}

#[tauri::command]
pub(crate) async fn vnc_connect(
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
pub(crate) async fn vnc_pointer(
    state: State<'_, AppState>,
    session_id: u64,
    mask: u8,
    x: u16,
    y: u16,
) -> Result<(), String> {
    state.desktop.vnc_pointer(session_id, mask, x, y).await
}

#[tauri::command]
pub(crate) async fn vnc_key(
    state: State<'_, AppState>,
    session_id: u64,
    down: bool,
    keysym: u32,
) -> Result<(), String> {
    state.desktop.vnc_key(session_id, down, keysym).await
}

#[tauri::command]
pub(crate) async fn vnc_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.desktop.vnc_disconnect(session_id).await
}

#[tauri::command]
pub(crate) async fn vnc_clipboard_send(
    state: State<'_, AppState>,
    session_id: u64,
    text: String,
) -> Result<(), String> {
    state.desktop.vnc_clipboard_send(session_id, text).await
}

#[tauri::command]
pub(crate) fn rdp_open_system_client(state: State<'_, AppState>, profile_id: String) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    RemoteDesktopHost::launch_system_rdp(&profile)
}

#[tauri::command]
pub(crate) async fn rdp_connect(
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
pub(crate) async fn rdp_confirm_cert(
    state: State<'_, AppState>,
    session_id: u64,
    fingerprint: String,
) -> Result<(), String> {
    state.desktop.rdp_confirm_cert(session_id, fingerprint).await
}

#[tauri::command]
pub(crate) async fn rdp_input(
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
pub(crate) async fn rdp_clipboard_focus(
    state: State<'_, AppState>,
    session_id: u64,
    focused: Option<bool>,
) -> Result<(), String> {
    state
        .desktop
        .rdp_clipboard_focus(session_id, focused.unwrap_or(true))
        .await
}

#[tauri::command]
pub(crate) async fn rdp_clipboard_send(
    state: State<'_, AppState>,
    session_id: u64,
    text: String,
    paste: bool,
) -> Result<(), String> {
    state.desktop.rdp_clipboard_send(session_id, text, paste).await
}

#[tauri::command]
pub(crate) async fn rdp_clipboard_send_files(
    state: State<'_, AppState>,
    session_id: u64,
    paths: Vec<String>,
    paste: Option<bool>,
) -> Result<(), String> {
    state
        .desktop
        .rdp_clipboard_send_files(session_id, paths, paste.unwrap_or(false))
        .await
}

#[tauri::command]
pub(crate) async fn rdp_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.desktop.rdp_disconnect(session_id).await
}

#[tauri::command]
pub(crate) async fn rdp_resize(
    state: State<'_, AppState>,
    session_id: u64,
    width: u16,
    height: u16,
    scale: Option<u16>,
) -> Result<bool, String> {
    state
        .desktop
        .rdp_resize(session_id, width, height, scale)
        .await
}
