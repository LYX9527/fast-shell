//! VectorDB, API Workbench (HTTP/REST/SSE/WebSocket/cURL/E2E Assertions) & AI Assistant Commands.

use crate::api_ws_vdb_ext::{
    ai_embed_text_complete, run_e2e_assert_sql, send_api_ws_message, start_api_ws_stream,
    stop_api_ws_stream,
};
use crate::vault::{ConnectionProfile, SecretVault};
use crate::vectordb_api_host::{
    self, ai_chat_complete, ai_draft_assistant, ai_fetch_models_list, ai_probe_service_latency,
    ai_query_account_balance, cancel_api_request, clear_api_cookie_jar,
    execute_api_request_with_k8s, parse_curl_command, save_cached_api_binary, start_api_sse_stream,
    stop_api_sse_stream, ApiExecutionRequest, ApiExecutionResponse, VdbCreateExtraOptions,
    VectorCollectionSummary, VectorPointItem,
};
use crate::{find_profile, resolve_profile_arg, AppState};
use std::sync::Arc;
use tauri::{AppHandle, State};

// ============================================================================
// VectorDB, API Workbench, AI Assistant & Remote Desktop Commands
// ============================================================================

#[tauri::command]
pub(crate) async fn vdb_test_connection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    password_override: Option<String>,
) -> Result<String, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_test_connection(
        &prof,
        password_override.as_deref(),
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vectordb_test_connection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    password_override: Option<String>,
) -> Result<String, String> {
    vdb_test_connection(state, profile, profile_id, password_override).await
}

#[tauri::command]
pub(crate) async fn vdb_list_collections(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    password_override: Option<String>,
) -> Result<Vec<VectorCollectionSummary>, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_list_collections(
        &prof,
        password_override.as_deref(),
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vectordb_list_collections(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    password_override: Option<String>,
) -> Result<Vec<VectorCollectionSummary>, String> {
    vdb_list_collections(state, profile, profile_id, password_override).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn vdb_create_collection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    name: String,
    dimension: u32,
    distance: String,
    primary_field: Option<String>,
    id_type: Option<String>,
    vector_field: Option<String>,
    auto_id: Option<bool>,
    dynamic_field: Option<bool>,
) -> Result<(), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    let extra = VdbCreateExtraOptions {
        primary_field,
        id_type,
        vector_field,
        auto_id,
        dynamic_field,
    };
    vectordb_api_host::vectordb_create_collection(
        &prof,
        name,
        dimension,
        distance,
        Some(extra),
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn vectordb_create_collection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    name: String,
    dimension: u32,
    distance: String,
    primary_field: Option<String>,
    id_type: Option<String>,
    vector_field: Option<String>,
    auto_id: Option<bool>,
    dynamic_field: Option<bool>,
) -> Result<(), String> {
    vdb_create_collection(
        state,
        profile,
        profile_id,
        name,
        dimension,
        distance,
        primary_field,
        id_type,
        vector_field,
        auto_id,
        dynamic_field,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vdb_delete_collection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    name: String,
) -> Result<(), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_delete_collection(
        &prof,
        name,
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vectordb_drop_collection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    name: String,
) -> Result<(), String> {
    vdb_delete_collection(state, profile, profile_id, name).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn vdb_query_points(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    vector: Vec<f32>,
    filter_json: Option<String>,
    top_k: u32,
    include_vectors: Option<bool>,
    vector_name: Option<String>,
) -> Result<Vec<VectorPointItem>, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_query_points(
        &prof,
        collection,
        vector,
        filter_json.unwrap_or_default(),
        top_k,
        include_vectors,
        vector_name,
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn vectordb_query_points(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    vector: Vec<f32>,
    filter_json: Option<String>,
    top_k: u32,
    include_vectors: Option<bool>,
    vector_name: Option<String>,
) -> Result<Vec<VectorPointItem>, String> {
    vdb_query_points(
        state,
        profile,
        profile_id,
        collection,
        vector,
        filter_json,
        top_k,
        include_vectors,
        vector_name,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vdb_describe_collection(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
) -> Result<serde_json::Value, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_describe_collection(
        &prof,
        collection,
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vectordb_collection_detail(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
) -> Result<serde_json::Value, String> {
    vdb_describe_collection(state, profile, profile_id, collection).await
}

#[tauri::command]
pub(crate) async fn vdb_insert_entities(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    payload_json: String,
) -> Result<u32, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_insert_entities(
        &prof,
        collection,
        payload_json,
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vectordb_insert_points(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    payload_json: String,
) -> Result<u32, String> {
    vdb_insert_entities(state, profile, profile_id, collection, payload_json).await
}

#[tauri::command]
pub(crate) async fn vdb_delete_entities(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    ids: Vec<String>,
) -> Result<u32, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_delete_entities(
        &prof,
        collection,
        ids,
        state.db.broker_pool(),
        &state.terminal,
    )
    .await
}

#[tauri::command]
pub(crate) async fn vectordb_delete_points(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    ids: Vec<String>,
) -> Result<u32, String> {
    vdb_delete_entities(state, profile, profile_id, collection, ids).await
}

#[tauri::command]
pub(crate) async fn vdb_collection_memory(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    collection: String,
    action: String,
) -> Result<(), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    vectordb_api_host::vectordb_collection_memory(&prof, collection, action, &state.terminal).await
}

#[tauri::command]
pub(crate) async fn api_send_request(
    state: State<'_, AppState>,
    req: ApiExecutionRequest,
) -> Result<ApiExecutionResponse, String> {
    execute_api_request_with_k8s(
        req,
        Some(Arc::clone(&state.terminal)),
        Some(Arc::clone(&state.k8s)),
        Some(Arc::clone(&state.store)),
    )
    .await
}

#[tauri::command]
pub(crate) async fn api_execute_request(
    state: State<'_, AppState>,
    req: ApiExecutionRequest,
) -> Result<ApiExecutionResponse, String> {
    execute_api_request_with_k8s(
        req,
        Some(Arc::clone(&state.terminal)),
        Some(Arc::clone(&state.k8s)),
        Some(Arc::clone(&state.store)),
    )
    .await
}

#[tauri::command]
pub(crate) fn api_save_binary_response(
    _state: State<'_, AppState>,
    cached_id: String,
    dest_path: String,
) -> Result<(), String> {
    save_cached_api_binary(&cached_id, &dest_path)
}

#[tauri::command]
pub(crate) fn api_cancel_request(request_id: String) -> bool {
    cancel_api_request(&request_id)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) fn api_sse_connect(
    app: AppHandle,
    state: State<'_, AppState>,
    stream_id: String,
    url: String,
    headers: Vec<(String, String)>,
    method: Option<String>,
    body: Option<String>,
    insecure_skip_verify: Option<bool>,
    ca_pem: Option<String>,
    ssh_tunnel_profile_id: Option<String>,
    k8s_tunnel_profile_id: Option<String>,
    k8s_tunnel_spec: Option<String>,
) -> Result<(), String> {
    start_api_sse_stream(
        app,
        stream_id,
        url,
        headers,
        method,
        body,
        insecure_skip_verify.unwrap_or(false),
        ca_pem,
        ssh_tunnel_profile_id,
        k8s_tunnel_profile_id,
        k8s_tunnel_spec,
        Some(Arc::clone(&state.terminal)),
        Some(Arc::clone(&state.k8s)),
        Some(Arc::clone(&state.store)),
    )
}

#[tauri::command]
pub(crate) fn api_sse_disconnect(stream_id: String) {
    stop_api_sse_stream(&stream_id);
}

#[tauri::command]
pub(crate) fn api_parse_curl(curl: String) -> Result<ApiExecutionRequest, String> {
    parse_curl_command(&curl)
}

#[tauri::command]
pub(crate) fn api_clear_cookie_jar(
    _state: State<'_, AppState>,
    cookie_session_id: String,
) -> Result<(), String> {
    clear_api_cookie_jar(&cookie_session_id)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn api_ws_connect(
    app: AppHandle,
    state: State<'_, AppState>,
    stream_id: String,
    url: String,
    headers: Vec<(String, String)>,
    subprotocols: Option<Vec<String>>,
    ca_pem: Option<String>,
    insecure_skip_verify: Option<bool>,
    ssh_tunnel_profile_id: Option<String>,
) -> Result<(), String> {
    start_api_ws_stream(
        app,
        Arc::clone(&state.terminal),
        stream_id,
        url,
        headers,
        subprotocols,
        ca_pem,
        insecure_skip_verify.unwrap_or(false),
        ssh_tunnel_profile_id,
    )
    .await
}

#[tauri::command]
pub(crate) fn api_ws_send(
    _state: State<'_, AppState>,
    stream_id: String,
    payload: String,
    encoding: Option<String>,
) -> Result<(), String> {
    send_api_ws_message(&stream_id, payload, encoding.as_deref())
}

#[tauri::command]
pub(crate) fn api_ws_disconnect(_state: State<'_, AppState>, stream_id: String) -> Result<(), String> {
    stop_api_ws_stream(&stream_id)
}

#[tauri::command]
pub(crate) async fn api_e2e_assert_sql(
    state: State<'_, AppState>,
    profile_id: String,
    sql: String,
) -> Result<String, String> {
    let profile = find_profile(&state, &profile_id)?;
    run_e2e_assert_sql(
        &state.db,
        &profile,
        &state.terminal,
        &state.k8s,
        &state.store,
        sql,
    )
    .await
}

#[tauri::command]
pub(crate) async fn api_e2e_assert_redis(
    state: State<'_, AppState>,
    profile_id: String,
    key: String,
) -> Result<serde_json::Value, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .redis_e2e_assert_key(&profile, &state.terminal, &key)
        .await
}

#[tauri::command]
pub(crate) async fn ai_embed_text(
    state: State<'_, AppState>,
    provider: Option<String>,
    endpoint: Option<String>,
    model: Option<String>,
    api_key: Option<String>,
    input: String,
    dimensions: Option<usize>,
) -> Result<Vec<f64>, String> {
    let settings = state.store.load_settings();
    let prov = provider
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            if settings.embedding_provider.trim().is_empty() {
                "openai".into()
            } else {
                settings.embedding_provider.clone()
            }
        });
    let ep = endpoint
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| settings.embedding_endpoint.clone());
    let mdl = model
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| settings.embedding_model.clone());
    let key = match api_key.filter(|s| !s.trim().is_empty()) {
        Some(k) => k,
        None => SecretVault::get("global:embedding_api_key")
            .ok()
            .flatten()
            .unwrap_or_default(),
    };
    ai_embed_text_complete(&prov, &ep, &key, &mdl, &input, dimensions).await
}

#[tauri::command]
pub(crate) async fn ai_fetch_models(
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
pub(crate) async fn ai_probe_service(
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
pub(crate) async fn ai_query_balance(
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
pub(crate) async fn ai_assistant_chat(
    state: State<'_, AppState>,
    provider: Option<String>,
    endpoint: Option<String>,
    model: Option<String>,
    api_key: Option<String>,
    system_prompt: String,
    user_prompt: String,
) -> Result<String, String> {
    let settings = state.store.load_settings();
    let prov = provider
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            if settings.ai_provider.trim().is_empty() {
                "compatible".into()
            } else {
                settings.ai_provider.clone()
            }
        });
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
pub(crate) async fn ai_draft_query(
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
    let provider = if settings.ai_provider.trim().is_empty() {
        "compatible"
    } else {
        settings.ai_provider.trim()
    };
    ai_draft_assistant(
        provider,
        &settings.ai_endpoint,
        &settings.ai_model,
        &api_key,
        &engine,
        &schema_context,
        &prompt,
    )
    .await
}
