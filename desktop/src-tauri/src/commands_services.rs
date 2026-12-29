//! Kafka, Redis & MQTT Commands and Profile Lookup Helpers.

use crate::services_host::{
    KafkaConfigEntry, KafkaGroupDetail, KafkaGroupSummary, KafkaHealthSummary, KafkaPartitionInfo,
    KafkaReceiveResult, KafkaRecordItem, KafkaTopicSummary, RedisKeyDetail, RedisScanPage,
    RedisSlowlogEntry,
};
use crate::vault::ConnectionProfile;
use crate::AppState;
use std::collections::BTreeMap;
use tauri::{AppHandle, State};

// ============================================================================
// Kafka, Redis & MQTT Commands
// ============================================================================

pub(crate) fn find_profile(state: &AppState, profile_id: &str) -> Result<ConnectionProfile, String> {
    state
        .store
        .load_profiles()
        .into_iter()
        .find(|p| p.id == profile_id)
        .ok_or_else(|| "Connection profile not found".to_string())
}

pub(crate) fn resolve_profile_arg(
    state: &AppState,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
) -> Result<ConnectionProfile, String> {
    if let Some(p) = profile {
        return Ok(p);
    }
    if let Some(pid) = profile_id.filter(|s| !s.trim().is_empty()) {
        return find_profile(state, &pid);
    }
    Err("Connection profile is required".to_string())
}

#[tauri::command]
pub(crate) async fn kafka_health(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<KafkaHealthSummary, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .health(&profile, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_list_topics(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<Vec<KafkaTopicSummary>, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .list_topics(&profile, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_describe_topic(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
) -> Result<(Vec<KafkaPartitionInfo>, Vec<KafkaConfigEntry>), String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .describe_topic(&profile, &topic, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_create_topic(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
    partitions: u32,
    replication_factor: u16,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .create_topic(
            &profile,
            &topic,
            partitions,
            replication_factor,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
pub(crate) async fn kafka_delete_topic(
    state: State<'_, AppState>,
    profile_id: String,
    topic: String,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .delete_topic(&profile, &topic, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_list_groups(
    state: State<'_, AppState>,
    profile_id: String,
) -> Result<Vec<KafkaGroupSummary>, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .list_groups(&profile, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_describe_group(
    state: State<'_, AppState>,
    profile_id: String,
    group_id: String,
) -> Result<KafkaGroupDetail, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .kafka_daemon()
        .describe_group(&profile, &group_id, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_delete_group(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    group_id: String,
) -> Result<(), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .services
        .kafka_daemon()
        .delete_group(&prof, &group_id, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

fn normalize_kafka_cursors_csv(
    cursors: Option<serde_json::Value>,
    selected_partition: Option<i32>,
) -> String {
    let mut map: BTreeMap<i32, i64> = BTreeMap::new();
    match cursors {
        Some(serde_json::Value::String(s)) => {
            for part in s.split(',') {
                let part = part.trim();
                if let Some((p_str, o_str)) = part.split_once(':') {
                    if let (Ok(p), Ok(o)) = (p_str.trim().parse::<i32>(), o_str.trim().parse::<i64>()) {
                        if p >= 0 && o >= 0 && selected_partition.is_none_or(|sel| sel == p) {
                            map.insert(p, o);
                        }
                    }
                }
            }
        }
        Some(serde_json::Value::Object(obj)) => {
            for (k, v) in obj {
                if let Ok(p) = k.trim().parse::<i32>() {
                    let off_opt = v
                        .as_i64()
                        .or_else(|| v.as_str().and_then(|s| s.trim().parse::<i64>().ok()));
                    if let Some(o) = off_opt {
                        if p >= 0 && o >= 0 && selected_partition.is_none_or(|sel| sel == p) {
                            map.insert(p, o);
                        }
                    }
                }
            }
        }
        _ => {}
    }
    map.into_iter()
        .map(|(p, o)| format!("{p}:{o}"))
        .collect::<Vec<_>>()
        .join(",")
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn kafka_receive(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    topic: String,
    partition: Option<i32>,
    mode: Option<String>,
    position: Option<String>,
    limit: Option<u32>,
    cursors: Option<serde_json::Value>,
) -> Result<KafkaReceiveResult, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    let mode_str = mode.unwrap_or_else(|| "latest".to_string());
    let pos_str = if matches!(mode_str.as_str(), "earliest" | "latest") {
        String::new()
    } else {
        position.unwrap_or_default()
    };
    let lim = limit.unwrap_or(100).clamp(1, 500);
    let cursors_csv = normalize_kafka_cursors_csv(cursors, partition);
    state
        .services
        .kafka_daemon()
        .receive(
            &prof,
            &topic,
            partition,
            &mode_str,
            &pos_str,
            lim,
            &cursors_csv,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
pub(crate) async fn kafka_fetch_messages(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    topic: String,
    partition: Option<i32>,
    mode: String,
    position: String,
    limit: u32,
) -> Result<Vec<KafkaRecordItem>, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .services
        .kafka_daemon()
        .fetch(
            &prof,
            &topic,
            partition,
            &mode,
            &position,
            limit.clamp(1, 500),
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn kafka_produce_message(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    topic: String,
    partition: Option<i32>,
    key: Option<String>,
    value: Option<String>,
    key_encoding: Option<String>,
    value_encoding: Option<String>,
    headers: Option<Vec<serde_json::Value>>,
) -> Result<(i32, i64), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .services
        .kafka_daemon()
        .produce(
            &prof,
            &topic,
            partition,
            key,
            value,
            key_encoding,
            value_encoding,
            headers,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn kafka_produce(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    topic: String,
    partition: Option<i32>,
    key: Option<String>,
    value: Option<String>,
    key_encoding: Option<String>,
    value_encoding: Option<String>,
    headers: Option<Vec<serde_json::Value>>,
) -> Result<(i32, i64), String> {
    kafka_produce_message(
        state,
        profile,
        profile_id,
        topic,
        partition,
        key,
        value,
        key_encoding,
        value_encoding,
        headers,
    )
    .await
}

#[derive(Debug, serde::Deserialize)]
#[serde(untagged)]
pub(crate) enum FlexibleI64 {
    Num(i64),
    Str(String),
}

impl FlexibleI64 {
    fn into_opt_i64(self) -> Result<Option<i64>, String> {
        match self {
            Self::Num(n) => Ok(Some(n)),
            Self::Str(s) => {
                let t = s.trim();
                if t.is_empty() {
                    Ok(None)
                } else {
                    t.parse::<i64>()
                        .map(Some)
                        .map_err(|_| format!("Invalid integer value '{s}'"))
                }
            }
        }
    }
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn kafka_reset_group_offsets(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    group_id: String,
    topic: String,
    partitions: Option<Vec<i32>>,
    mode: String,
    value: Option<FlexibleI64>,
) -> Result<serde_json::Value, String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    let parsed_val = match value {
        Some(v) => v.into_opt_i64()?,
        None => None,
    };
    state
        .services
        .kafka_daemon()
        .reset_group_offsets(
            &prof,
            &group_id,
            &topic,
            partitions,
            &mode,
            parsed_val,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
pub(crate) async fn kafka_alter_topic_configs(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    topic: String,
    configs: serde_json::Value,
) -> Result<(), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .services
        .kafka_daemon()
        .alter_topic_configs(&prof, &topic, configs, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn kafka_create_partitions(
    state: State<'_, AppState>,
    profile: Option<ConnectionProfile>,
    profile_id: Option<String>,
    topic: String,
    total_partitions: i32,
) -> Result<(), String> {
    let prof = resolve_profile_arg(&state, profile, profile_id)?;
    state
        .services
        .kafka_daemon()
        .create_partitions(&prof, &topic, total_partitions, &state.terminal, Some(&state.k8s), Some(&state.store))
        .await
}

#[tauri::command]
pub(crate) async fn redis_connect(state: State<'_, AppState>, profile_id: String) -> Result<u64, String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .redis_connect_with_k8s(
            &profile,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
        )
        .await
}

#[tauri::command]
pub(crate) async fn redis_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.services.redis_disconnect(session_id).await
}

#[tauri::command]
pub(crate) async fn redis_scan(
    state: State<'_, AppState>,
    session_id: u64,
    cursor: String,
    pattern: String,
    count: u32,
) -> Result<RedisScanPage, String> {
    state.services.redis_scan(session_id, cursor, pattern, count).await
}

#[tauri::command]
pub(crate) async fn redis_get_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    cursor: Option<String>,
) -> Result<RedisKeyDetail, String> {
    state.services.redis_get_key(session_id, key, cursor).await
}

#[tauri::command]
pub(crate) async fn redis_mutate_entry(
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
#[allow(clippy::too_many_arguments)]
pub(crate) async fn redis_set_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    key_type: String,
    value: String,
    value_base64: Option<String>,
    field_or_score: String,
    ttl_seconds: Option<i64>,
) -> Result<(), String> {
    state
        .services
        .redis_set_key(
            session_id,
            key,
            key_type,
            value,
            value_base64,
            field_or_score,
            ttl_seconds,
        )
        .await
}

#[tauri::command]
pub(crate) async fn redis_rename_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    new_key: String,
    overwrite: Option<bool>,
) -> Result<(), String> {
    state
        .services
        .redis_rename_key(session_id, key, new_key, overwrite.unwrap_or(false))
        .await
}

#[tauri::command]
pub(crate) async fn redis_expire_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
    ttl_seconds: i64,
) -> Result<(), String> {
    state
        .services
        .redis_expire_key(session_id, key, ttl_seconds)
        .await
}

#[tauri::command]
pub(crate) async fn redis_delete_key(
    state: State<'_, AppState>,
    session_id: u64,
    key: String,
) -> Result<(), String> {
    state.services.redis_delete_key(session_id, key).await
}

#[tauri::command]
pub(crate) async fn redis_raw_command(
    state: State<'_, AppState>,
    session_id: u64,
    command_line: String,
) -> Result<String, String> {
    state.services.redis_raw_command(session_id, command_line).await
}

#[tauri::command]
pub(crate) async fn redis_slowlog(
    state: State<'_, AppState>,
    session_id: u64,
    count: Option<u32>,
) -> Result<Vec<RedisSlowlogEntry>, String> {
    state.services.redis_slowlog(session_id, count).await
}

#[tauri::command]
pub(crate) async fn redis_pubsub_start(
    app: AppHandle,
    state: State<'_, AppState>,
    sub_id: String,
    profile_id: String,
    pattern: String,
) -> Result<(), String> {
    let profile = find_profile(&state, &profile_id)?;
    state
        .services
        .redis_pubsub_start(
            app,
            sub_id,
            &profile,
            &state.terminal,
            Some(&state.k8s),
            Some(&state.store),
            pattern,
        )
        .await
}

#[tauri::command]
pub(crate) async fn redis_pubsub_stop(
    state: State<'_, AppState>,
    sub_id: String,
) -> Result<(), String> {
    state.services.redis_pubsub_stop(&sub_id).await
}

#[tauri::command]
pub(crate) async fn redis_publish(
    state: State<'_, AppState>,
    session_id: u64,
    channel: String,
    message: String,
) -> Result<i64, String> {
    state
        .services
        .redis_publish(session_id, channel, message)
        .await
}

#[tauri::command]
pub(crate) async fn mqtt_connect(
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
pub(crate) async fn mqtt_subscribe(
    state: State<'_, AppState>,
    session_id: u64,
    topic: String,
    qos: u8,
) -> Result<(), String> {
    state.services.mqtt_subscribe(session_id, topic, qos).await
}

#[tauri::command]
pub(crate) async fn mqtt_unsubscribe(
    state: State<'_, AppState>,
    session_id: u64,
    topic: String,
) -> Result<(), String> {
    state.services.mqtt_unsubscribe(session_id, topic).await
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn mqtt_publish(
    state: State<'_, AppState>,
    session_id: u64,
    topic: String,
    payload: String,
    payload_base64: Option<String>,
    qos: u8,
    retain: bool,
    user_properties: Option<Vec<(String, String)>>,
) -> Result<(), String> {
    state
        .services
        .mqtt_publish(
            session_id,
            topic,
            payload,
            payload_base64,
            qos,
            retain,
            user_properties,
        )
        .await
}

#[tauri::command]
pub(crate) async fn mqtt_disconnect(state: State<'_, AppState>, session_id: u64) -> Result<(), String> {
    state.services.mqtt_disconnect(session_id).await
}
