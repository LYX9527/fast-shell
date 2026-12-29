//! Terminal, Multi-Hop SSH, Telnet, Serial, Mosh, Port Forwarding, Server Ops, SFTP, Docker & SSH Key Vault Commands.

use crate::ssh_ops_vault::{
    vault_delete_key, vault_generate_key, vault_import_key, vault_list_keys, SshVaultKeyItem,
};
use crate::terminal_ssh::{
    list_local_directory, list_serial_ports, run_local_agent_exec, stat_local_paths,
    AgentExecOutput, DockerContainerPage, ForwardRuleInfo, RemoteListeningPortItem,
    RemoteProcessItem, RemoteTextSnapshot, ServerFactsSnapshot, ServerMetricsSnapshot,
    SftpDirListing, SftpEntry,
};
use crate::vault::ConnectionProfile;
use crate::{resolve_profile_arg, AppState};
use base64::Engine as _;
use std::sync::Arc;
use tauri::State;

// ============================================================================
// Terminal, SSH, Port Forwarding, Metrics & SFTP Commands
// ============================================================================

#[tauri::command]
pub(crate) fn term_open_local(
    state: State<'_, AppState>,
    rows: u16,
    cols: u16,
    shell: Option<String>,
) -> Result<u64, String> {
    state.terminal.open_local(rows, cols, shell)
}

#[tauri::command]
pub(crate) fn term_open_ssh(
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
pub(crate) async fn term_open_telnet(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
) -> Result<u64, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .terminal
        .open_telnet(&prof, cols.unwrap_or(80), rows.unwrap_or(24))
        .await
}

#[tauri::command]
pub(crate) fn term_open_serial(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
) -> Result<u64, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .terminal
        .open_serial(&prof, cols.unwrap_or(80), rows.unwrap_or(24))
}

#[tauri::command]
pub(crate) fn term_list_serial_ports() -> Result<Vec<String>, String> {
    list_serial_ports()
}

#[tauri::command]
pub(crate) fn term_open_mosh(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
) -> Result<u64, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .terminal
        .open_mosh(&prof, cols.unwrap_or(80), rows.unwrap_or(24))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) fn term_reply_challenge(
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
pub(crate) fn term_write(state: State<'_, AppState>, session_id: u64, data_base64: String) -> Result<(), String> {
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data_base64)
        .map_err(|e| e.to_string())?;
    state.terminal.write(session_id, &bytes)
}

#[tauri::command]
pub(crate) fn term_broadcast_write(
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
pub(crate) fn term_resize(state: State<'_, AppState>, session_id: u64, rows: u16, cols: u16) -> Result<(), String> {
    state.terminal.resize(session_id, rows, cols)
}

#[tauri::command]
pub(crate) fn term_close(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.terminal.close(session_id)
}

#[tauri::command]
pub(crate) fn term_start_recording(
    state: State<'_, AppState>,
    session_id: u64,
    rows: u16,
    cols: u16,
) -> Result<(), String> {
    state.terminal.start_recording(session_id, rows, cols)
}

#[tauri::command]
pub(crate) fn term_stop_recording(state: State<'_, AppState>, session_id: u64) -> Result<String, String> {
    state.terminal.stop_recording(session_id)
}

#[tauri::command]
pub(crate) fn ssh_start_forward(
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
pub(crate) fn ssh_stop_forward(
    state: State<'_, AppState>,
    session_id: u64,
    forward_id: i32,
) -> Result<(), String> {
    state.terminal.stop_forward(session_id, forward_id)
}

#[tauri::command]
pub(crate) fn ssh_list_forwards(state: State<'_, AppState>, session_id: u64) -> Vec<ForwardRuleInfo> {
    state.terminal.list_forwards(session_id)
}

#[tauri::command]
pub(crate) async fn ssh_probe_metrics(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<ServerMetricsSnapshot, String> {
    state.terminal.probe_metrics(session_id).await
}

#[tauri::command]
pub(crate) async fn ssh_probe_facts(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<ServerFactsSnapshot, String> {
    state.terminal.probe_facts(session_id).await
}

#[tauri::command]
pub(crate) fn local_fs_list_dir(path: Option<String>) -> Result<SftpDirListing, String> {
    list_local_directory(path)
}

#[tauri::command]
pub(crate) fn local_fs_stat_paths(paths: Vec<String>) -> Vec<SftpEntry> {
    stat_local_paths(paths)
}

#[tauri::command]
pub(crate) async fn sftp_list_dir(
    state: State<'_, AppState>,
    session_id: u64,
    path: String,
    cursor: Option<String>,
) -> Result<SftpDirListing, String> {
    state.terminal.sftp_list_dir(session_id, path, cursor).await
}

#[tauri::command]
pub(crate) fn sftp_cancel_active(state: State<'_, AppState>, session_id: u64) -> usize {
    state.terminal.cancel_active_tools(session_id)
}

#[tauri::command]
pub(crate) async fn sftp_remote_copy(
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
pub(crate) async fn sftp_upload_dir(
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
pub(crate) async fn sftp_download_dir(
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
pub(crate) async fn sftp_read_text(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<RemoteTextSnapshot, String> {
    state.terminal.sftp_read_text(session_id, remote_path).await
}

#[tauri::command]
pub(crate) async fn sftp_save_text(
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
pub(crate) async fn ssh_docker_probe(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Option<String>, String> {
    state.terminal.docker_probe(session_id).await
}

#[tauri::command]
pub(crate) async fn ssh_docker_list(
    state: State<'_, AppState>,
    session_id: u64,
    socket: String,
    offset: usize,
) -> Result<DockerContainerPage, String> {
    state.terminal.docker_list(session_id, socket, offset).await
}

#[tauri::command]
pub(crate) async fn ssh_docker_inspect(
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
pub(crate) async fn ssh_docker_action(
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
pub(crate) fn ssh_docker_open_stream(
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
pub(crate) async fn ssh_agent_exec(
    state: State<'_, AppState>,
    session_id: u64,
    argv: Vec<String>,
) -> Result<AgentExecOutput, String> {
    state.terminal.ssh_agent_exec(session_id, argv).await
}

#[tauri::command]
pub(crate) async fn local_agent_exec(argv: Vec<String>) -> Result<AgentExecOutput, String> {
    run_local_agent_exec(argv).await
}

#[tauri::command]
pub(crate) async fn sftp_mkdir(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<(), String> {
    state.terminal.sftp_mkdir(session_id, remote_path).await
}

#[tauri::command]
pub(crate) async fn sftp_rename(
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
pub(crate) async fn sftp_delete(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<(), String> {
    state.terminal.sftp_delete(session_id, remote_path).await
}

#[tauri::command]
pub(crate) async fn sftp_delete_recursive(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
) -> Result<(), String> {
    state
        .terminal
        .sftp_delete_recursive(session_id, remote_path)
        .await
}

#[tauri::command]
pub(crate) async fn sftp_download(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
    local_path: String,
    resume: Option<bool>,
) -> Result<(), String> {
    state
        .terminal
        .sftp_download_with_resume(session_id, remote_path, local_path, resume.unwrap_or(false))
        .await
}

#[tauri::command]
pub(crate) async fn sftp_upload(
    state: State<'_, AppState>,
    session_id: u64,
    local_path: String,
    remote_path: String,
    overwrite: Option<bool>,
) -> Result<(), String> {
    state
        .terminal
        .sftp_upload(session_id, local_path, remote_path, overwrite)
        .await
}

#[tauri::command]
pub(crate) async fn sftp_upload_file(
    state: State<'_, AppState>,
    session_id: u64,
    local_path: String,
    remote_path: String,
    overwrite: Option<bool>,
) -> Result<(), String> {
    state
        .terminal
        .sftp_upload(session_id, local_path, remote_path, overwrite)
        .await
}

#[tauri::command]
pub(crate) async fn sftp_chmod(
    state: State<'_, AppState>,
    session_id: u64,
    remote_path: String,
    mode_octal: String,
) -> Result<(), String> {
    state
        .terminal
        .sftp_chmod(session_id, remote_path, mode_octal)
        .await
}

#[tauri::command]
pub(crate) async fn ssh_deploy_public_key(
    state: State<'_, AppState>,
    session_id: Option<u64>,
    profile_id: Option<String>,
    public_key: String,
) -> Result<String, String> {
    state
        .terminal
        .deploy_public_key(session_id, profile_id, public_key)
        .await
}

#[tauri::command]
pub(crate) async fn ssh_server_processes(
    state: State<'_, AppState>,
    session_id: u64,
    sort_by: Option<String>,
) -> Result<Vec<RemoteProcessItem>, String> {
    state.terminal.server_processes(session_id, sort_by).await
}

#[tauri::command]
pub(crate) async fn ssh_server_ports(
    state: State<'_, AppState>,
    session_id: u64,
) -> Result<Vec<RemoteListeningPortItem>, String> {
    state.terminal.server_ports(session_id).await
}

#[tauri::command]
pub(crate) async fn ssh_server_kill(
    state: State<'_, AppState>,
    session_id: u64,
    pid: u32,
    signal: String,
) -> Result<(), String> {
    state.terminal.server_kill(session_id, pid, signal).await
}

#[tauri::command]
pub(crate) async fn ssh_docker_stats(
    state: State<'_, AppState>,
    session_id: u64,
    socket: String,
) -> Result<serde_json::Value, String> {
    state.terminal.docker_stats(session_id, socket).await
}

#[tauri::command]
pub(crate) fn ssh_key_vault_list(state: State<'_, AppState>) -> Result<Vec<SshVaultKeyItem>, String> {
    vault_list_keys(&state.store)
}

#[tauri::command]
pub(crate) async fn ssh_key_vault_generate(
    state: State<'_, AppState>,
    name: String,
    algorithm: String,
    passphrase: Option<String>,
    bits: Option<usize>,
) -> Result<SshVaultKeyItem, String> {
    vault_generate_key(Arc::clone(&state.store), name, algorithm, passphrase, bits).await
}

#[tauri::command]
pub(crate) async fn ssh_key_vault_import(
    state: State<'_, AppState>,
    name: String,
    content_or_path: String,
    passphrase: Option<String>,
) -> Result<SshVaultKeyItem, String> {
    vault_import_key(Arc::clone(&state.store), name, content_or_path, passphrase).await
}

#[tauri::command]
pub(crate) fn ssh_key_vault_delete(state: State<'_, AppState>, id: String) -> Result<(), String> {
    vault_delete_key(&state.store, &id)
}
