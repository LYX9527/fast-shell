//! Tier 3 Tauri IPC Commands (`tier3_commands.rs`):
//! - Kafka Search/Replay/Decode, MongoDB Daemon, Redis Prefix Batch, Dedicated Embedding Vault,
//!   Kubernetes, gRPC, S3/OSS, Dual-Vantage NetDiag, and Zero-Trust Incident Postmortem export.

use crate::grpc_host::{invoke_grpc_method, reflect_grpc_services, GrpcInvokeResponse, GrpcServiceDescriptor};
use crate::incident_report::export_incident_report as render_incident_report;
use crate::k8s_host::{list_kubeconfig_contexts, K8sContextInfo, K8sPortForwardItem, K8sResourceItem};
use crate::net_diag_host::{run_network_diagnostic as exec_net_diag, NetworkDiagnosticResult};
use crate::s3_oss_host::{S3BucketItem, S3ListObjectsResult, S3ObjectPreviewResult};
use crate::vault::{ConnectionProfile, SecretVault};
use crate::{resolve_profile_arg, AppState};
use tauri::State;

#[tauri::command]
pub async fn kafka_search_records(state: State<'_, AppState>, profile: Option<ConnectionProfile>, profile_id: Option<String>, params: serde_json::Value) -> Result<serde_json::Value, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state.services.kafka_daemon().search_records(&prof, params, &state.terminal, Some(&state.k8s), Some(&state.store)).await
}

#[tauri::command]
pub async fn kafka_replay_record(state: State<'_, AppState>, profile: Option<ConnectionProfile>, profile_id: Option<String>, params: serde_json::Value) -> Result<serde_json::Value, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state.services.kafka_daemon().replay_record(&prof, params, &state.terminal, Some(&state.k8s), Some(&state.store)).await
}

#[tauri::command]
pub async fn kafka_decode_payload(state: State<'_, AppState>, profile: Option<ConnectionProfile>, profile_id: Option<String>, params: serde_json::Value) -> Result<String, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state.services.kafka_daemon().decode_payload(&prof, params, &state.terminal, Some(&state.k8s), Some(&state.store)).await
}

#[tauri::command]
pub async fn mongo_execute(state: State<'_, AppState>, profile: Option<ConnectionProfile>, profile_id: Option<String>, op: String, params: Option<serde_json::Value>) -> Result<serde_json::Value, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state.mongo.execute(&prof, &op, params.unwrap_or_else(|| serde_json::json!({})), &state.store, &state.terminal, &state.k8s).await
}

#[tauri::command]
pub async fn redis_prefix_stats_and_batch(
    state: State<'_, AppState>, session_id: u64, prefix: String, action: String,
    ttl_seconds: Option<i64>, sample_limit: Option<usize>, output_path: Option<String>,
) -> Result<serde_json::Value, String> {
    state.services.redis_prefix_stats_and_batch(session_id, prefix, action, ttl_seconds, sample_limit, output_path).await
}

#[tauri::command]
pub fn save_embedding_api_key(api_key: String) -> Result<(), String> {
    if api_key.trim().is_empty() {
        let _ = SecretVault::delete("global:embedding_api_key");
        Ok(())
    } else {
        SecretVault::set("global:embedding_api_key", api_key.trim())
    }
}

#[tauri::command]
pub fn has_embedding_api_key() -> Result<bool, String> {
    Ok(SecretVault::get("global:embedding_api_key")?.is_some_and(|s| !s.trim().is_empty()))
}

#[tauri::command]
pub fn k8s_list_contexts(kubeconfig_path: Option<String>) -> Result<Vec<K8sContextInfo>, String> {
    list_kubeconfig_contexts(kubeconfig_path)
}

#[tauri::command]
pub async fn k8s_list_resources(state: State<'_, AppState>, profile_id: String, kind: String, namespace: Option<String>) -> Result<Vec<K8sResourceItem>, String> {
    state.k8s.list_resources(&state.store, &state.terminal, &profile_id, &kind, namespace).await
}

#[tauri::command]
pub async fn k8s_pod_logs(state: State<'_, AppState>, profile_id: String, namespace: String, pod: String, container: Option<String>, tail_lines: Option<u32>) -> Result<String, String> {
    state.k8s.pod_logs(&state.store, &state.terminal, &profile_id, &namespace, &pod, container, tail_lines).await
}

#[tauri::command]
pub async fn k8s_get_manifest(state: State<'_, AppState>, profile_id: String, kind: String, namespace: String, name: String) -> Result<String, String> {
    state.k8s.get_manifest(&state.store, &state.terminal, &profile_id, &kind, &namespace, &name).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn k8s_apply_manifest(
    state: State<'_, AppState>,
    profile_id: String,
    kind: String,
    namespace: String,
    name: String,
    manifest_json: String,
    dry_run: Option<bool>,
    force: Option<bool>,
) -> Result<String, String> {
    state
        .k8s
        .apply_manifest(
            &state.store,
            &state.terminal,
            &profile_id,
            &kind,
            &namespace,
            &name,
            &manifest_json,
            dry_run.unwrap_or(false),
            force.unwrap_or(false),
        )
        .await
}

#[tauri::command]
pub async fn k8s_restart_deployment(state: State<'_, AppState>, profile_id: String, namespace: String, name: String) -> Result<String, String> {
    state.k8s.restart_deployment(&state.store, &state.terminal, &profile_id, &namespace, &name).await
}

#[tauri::command]
pub async fn k8s_delete_pod(state: State<'_, AppState>, profile_id: String, namespace: String, name: String) -> Result<String, String> {
    state.k8s.delete_pod(&state.store, &state.terminal, &profile_id, &namespace, &name).await
}

#[tauri::command]
pub async fn k8s_exec_command(state: State<'_, AppState>, profile_id: String, namespace: String, pod: String, container: Option<String>, command: String) -> Result<String, String> {
    state.k8s.exec_command(&state.store, &state.terminal, &profile_id, &namespace, &pod, container, &command).await
}

#[tauri::command]
pub async fn k8s_start_port_forward(state: State<'_, AppState>, profile_id: String, namespace: String, target_kind: String, target_name: String, remote_port: u16, local_port: Option<u16>) -> Result<K8sPortForwardItem, String> {
    state.k8s.start_port_forward(&state.store, &state.terminal, &profile_id, &namespace, &target_kind, &target_name, remote_port, local_port).await
}

#[tauri::command]
pub fn k8s_stop_port_forward(state: State<'_, AppState>, forward_id: String) -> Result<(), String> {
    state.k8s.stop_port_forward(&forward_id)
}

#[tauri::command]
pub fn k8s_list_port_forwards(state: State<'_, AppState>) -> Vec<K8sPortForwardItem> {
    state.k8s.list_port_forwards()
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub async fn grpc_reflect_services(
    state: State<'_, AppState>, endpoint: String, tls_mode: Option<String>, ca_pem: Option<String>,
    metadata: Option<serde_json::Value>, ssh_tunnel_profile_id: Option<String>,
    k8s_tunnel_spec: Option<serde_json::Value>, proto_text: Option<String>,
) -> Result<Vec<GrpcServiceDescriptor>, String> {
    reflect_grpc_services(endpoint, tls_mode, ca_pem, metadata, ssh_tunnel_profile_id, k8s_tunnel_spec, proto_text, &state.store, &state.terminal, &state.k8s).await
}

#[tauri::command]
pub async fn grpc_invoke(state: State<'_, AppState>, params: serde_json::Value) -> Result<GrpcInvokeResponse, String> {
    invoke_grpc_method(params, &state.store, &state.terminal, &state.k8s).await
}

#[tauri::command]
pub async fn s3_list_buckets(state: State<'_, AppState>, profile_id: String) -> Result<Vec<S3BucketItem>, String> {
    crate::s3_oss_host::list_buckets(&state.store, &state.terminal, &state.k8s, &profile_id).await
}

#[tauri::command]
pub async fn s3_list_objects(state: State<'_, AppState>, profile_id: String, bucket: String, prefix: Option<String>, continuation_token: Option<String>) -> Result<S3ListObjectsResult, String> {
    crate::s3_oss_host::list_objects(&state.store, &state.terminal, &state.k8s, &profile_id, &bucket, prefix, continuation_token).await
}

#[tauri::command]
pub async fn s3_get_object_preview(state: State<'_, AppState>, profile_id: String, bucket: String, key: String) -> Result<S3ObjectPreviewResult, String> {
    crate::s3_oss_host::get_object_preview(&state.store, &state.terminal, &state.k8s, &profile_id, &bucket, &key).await
}

#[tauri::command]
pub async fn s3_put_object(state: State<'_, AppState>, profile_id: String, bucket: String, key: String, local_path: Option<String>, inline_text: Option<String>, content_type: Option<String>) -> Result<(), String> {
    crate::s3_oss_host::put_object(&state.store, &state.terminal, &state.k8s, &profile_id, &bucket, &key, local_path, inline_text, content_type).await.map(|_| ())
}

#[tauri::command]
pub async fn s3_download_object(state: State<'_, AppState>, profile_id: String, bucket: String, key: String, local_path: String) -> Result<(), String> {
    crate::s3_oss_host::download_object(&state.store, &state.terminal, &state.k8s, &profile_id, &bucket, &key, &local_path).await
}

#[tauri::command]
pub async fn s3_delete_objects(state: State<'_, AppState>, profile_id: String, bucket: String, keys: Vec<String>) -> Result<usize, String> {
    crate::s3_oss_host::delete_objects(&state.store, &state.terminal, &state.k8s, &profile_id, &bucket, keys).await
}

#[tauri::command]
pub fn s3_presign_url(state: State<'_, AppState>, profile_id: String, bucket: String, key: String, method: Option<String>, expires_seconds: Option<u64>) -> Result<String, String> {
    crate::s3_oss_host::presign_url(&state.store, &profile_id, &bucket, &key, method, expires_seconds)
}

#[tauri::command]
pub async fn s3_transfer_from_sftp(state: State<'_, AppState>, ssh_session_id: u64, remote_path: String, s3_profile_id: String, bucket: String, key: String) -> Result<u64, String> {
    crate::s3_oss_host::transfer_from_sftp(&state.store, &state.terminal, &state.k8s, ssh_session_id, &remote_path, &s3_profile_id, &bucket, &key).await
}

#[tauri::command]
pub async fn run_network_diagnostic(
    state: State<'_, AppState>, vantage: String, ssh_session_id: Option<u64>,
    mode: String, host: String, port: Option<u16>, sni: Option<String>,
) -> Result<NetworkDiagnosticResult, String> {
    exec_net_diag(&state.terminal, vantage, ssh_session_id, mode, host, port, sni).await
}

#[tauri::command]
pub fn export_incident_report(output_path: String, format: String, redact_secrets: bool, report_json: String) -> Result<String, String> {
    render_incident_report(output_path, format, redact_secrets, report_json)
}
