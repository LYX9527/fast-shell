//! Kafka Consumer, Producer, Search, Replay, and Schema Decoding Operations (`KafkaDaemonManager`).

use super::KafkaDaemonManager;
use crate::k8s_host::K8sHost;
use crate::services_host::{
    decode_kafka_payload_bytes, decode_kafka_record_rows, run_kafka_op, KafkaHeaderItem,
    KafkaReceiveResult, KafkaRecordItem,
};
use crate::terminal_ssh::TerminalManager;
use crate::vault::{ConnectionProfile, WorkbenchStore};
use base64::Engine as _;
use std::collections::BTreeMap;
use std::sync::Arc;

impl KafkaDaemonManager {
    #[allow(clippy::too_many_arguments)]
    pub async fn receive(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partition: Option<i32>,
        mode: &str,
        position: &str,
        limit: u32,
        cursors_csv: &str,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<KafkaReceiveResult, String> {
        let point = if matches!(mode, "offset" | "time") {
            position.trim().parse::<i64>().unwrap_or(0)
        } else {
            0
        };
        let decode_fmt = profile
            .options
            .get("kafkaDecodeFormat")
            .cloned()
            .unwrap_or_else(|| "auto".into());
        let mut params = serde_json::json!({
            "topic": topic,
            "mode": mode,
            "point": point,
            "limit": limit.clamp(1, 500),
            "cursorCsv": cursors_csv,
            "decodeFormat": decode_fmt,
        });
        if let Some(p) = partition {
            params["partition"] = serde_json::Value::from(p);
        }
        inject_local_schema_options(profile, &mut params);
        match self
            .request_with_k8s(profile, "receive", Some(params), true, term_mgr, k8s, store)
            .await
        {
            Ok(val) => parse_daemon_consumer_result(&val),
            Err(e) if e.contains("KAFKA_DAEMON_EXITED") => {
                // Fallback to one-shot
                let p_str = partition.map(|p| p.to_string()).unwrap_or_default();
                let pos_str = if matches!(mode, "earliest" | "latest") {
                    ""
                } else {
                    position
                };
                let lim_str = limit.clamp(1, 500).to_string();
                let rows = run_kafka_op(
                    profile,
                    "receive",
                    &[
                        topic.as_bytes(),
                        p_str.as_bytes(),
                        mode.as_bytes(),
                        pos_str.as_bytes(),
                        lim_str.as_bytes(),
                        cursors_csv.as_bytes(),
                    ],
                    term_mgr,
                )
                .await?;
                let records = decode_kafka_record_rows(&rows);
                let mut next_cursors: BTreeMap<i32, i64> = BTreeMap::new();
                for (kind, cols) in &rows {
                    if kind == "cursor" && cols.len() >= 2 {
                        if let (Ok(p), Ok(o)) = (
                            String::from_utf8_lossy(&cols[0]).parse::<i32>(),
                            String::from_utf8_lossy(&cols[1]).parse::<i64>(),
                        ) {
                            next_cursors.insert(p, o);
                        }
                    }
                }
                let cursor_csv = next_cursors
                    .iter()
                    .map(|(p, o)| format!("{p}:{o}"))
                    .collect::<Vec<_>>()
                    .join(",");
                Ok(KafkaReceiveResult {
                    records,
                    cursors: next_cursors,
                    cursor_csv,
                })
            }
            Err(e) => Err(e),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn fetch(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partition: Option<i32>,
        mode: &str,
        position: &str,
        limit: u32,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<Vec<KafkaRecordItem>, String> {
        let point = if matches!(mode, "offset" | "time") {
            position.trim().parse::<i64>().unwrap_or(0)
        } else {
            0
        };
        let decode_fmt = profile
            .options
            .get("kafkaDecodeFormat")
            .cloned()
            .unwrap_or_else(|| "auto".into());
        let mut params = serde_json::json!({
            "topic": topic,
            "mode": mode,
            "point": point,
            "limit": limit.clamp(1, 500),
            "decodeFormat": decode_fmt,
        });
        if let Some(p) = partition {
            params["partition"] = serde_json::Value::from(p);
        }
        inject_local_schema_options(profile, &mut params);
        let val = self
            .request_with_k8s(profile, "fetch", Some(params), true, term_mgr, k8s, store)
            .await?;
        Ok(parse_daemon_consumer_result(&val)?.records)
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn produce(
        &self,
        profile: &ConnectionProfile,
        topic: &str,
        partition: Option<i32>,
        key: Option<String>,
        value: Option<String>,
        key_encoding: Option<String>,
        value_encoding: Option<String>,
        headers: Option<Vec<serde_json::Value>>,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<(i32, i64), String> {
        // Validate encoding locally first for crisp errors
        let _ = decode_kafka_payload_bytes(key.clone(), key_encoding.as_deref())?;
        let _ = decode_kafka_payload_bytes(value.clone(), value_encoding.as_deref())?;

        let mut params = serde_json::json!({
            "topic": topic,
            "key": key,
            "value": value,
            "keyEncoding": key_encoding.unwrap_or_else(|| "utf-8".into()),
            "valueEncoding": value_encoding.unwrap_or_else(|| "utf-8".into()),
        });
        if let Some(p) = partition {
            params["partition"] = serde_json::Value::from(p);
        }
        if let Some(hdrs) = headers.filter(|h| !h.is_empty()) {
            params["headers"] = serde_json::Value::Array(hdrs);
        }

        let val = self
            .request_with_k8s(profile, "produce", Some(params), false, term_mgr, k8s, store)
            .await?;
        let part = val.get("partition").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
        let off = val.get("offset").and_then(|v| v.as_i64()).unwrap_or(0);
        Ok((part, off))
    }

    pub async fn search_records(
        &self,
        profile: &ConnectionProfile,
        mut params: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<serde_json::Value, String> {
        normalize_search_params(&mut params);
        inject_local_schema_options(profile, &mut params);
        let val = self
            .request_with_k8s(
                profile,
                "searchRecords",
                Some(params),
                true,
                term_mgr,
                k8s,
                store,
            )
            .await?;
        let parsed = parse_daemon_consumer_result(&val)?;
        let mut out = val;
        if let Some(obj) = out.as_object_mut() {
            if let Ok(recs) = serde_json::to_value(&parsed.records) {
                obj.insert("records".into(), recs.clone());
                obj.insert("matches".into(), recs);
            }
        }
        Ok(out)
    }

    pub async fn replay_record(
        &self,
        profile: &ConnectionProfile,
        mut params: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<serde_json::Value, String> {
        normalize_replay_params(&mut params);
        self.request_with_k8s(
            profile,
            "replayRecord",
            Some(params),
            false,
            term_mgr,
            k8s,
            store,
        )
        .await
    }

    pub async fn decode_payload(
        &self,
        profile: &ConnectionProfile,
        mut params: serde_json::Value,
        term_mgr: &Arc<TerminalManager>,
        k8s: Option<&Arc<K8sHost>>,
        store: Option<&WorkbenchStore>,
    ) -> Result<String, String> {
        inject_local_schema_options(profile, &mut params);
        let val = self
            .request_with_k8s(
                profile,
                "decodePayload",
                Some(params),
                true,
                term_mgr,
                k8s,
                store,
            )
            .await?;
        if let Some(s) = val
            .get("decodedJson")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            return Ok(s.to_string());
        }
        if let Some(s) = val
            .get("decompressedValue")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            return Ok(s.to_string());
        }
        serde_json::to_string_pretty(&val).map_err(|e| e.to_string())
    }
}

fn normalize_local_schema_kind(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "avsc" | "avro" => "avro".to_string(),
        "proto" | "protobuf" => "proto".to_string(),
        other => other.to_string(),
    }
}

fn inject_local_schema_options(profile: &ConnectionProfile, params: &mut serde_json::Value) {
    let Some(obj) = params.as_object_mut() else {
        return;
    };
    if !obj.contains_key("localSchemaKind") {
        if let Some(k) = obj
            .get("schemaKind")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            obj.insert(
                "localSchemaKind".into(),
                serde_json::Value::String(k.to_string()),
            );
        }
    }
    if !obj.contains_key("localSchemaText") {
        if let Some(t) = obj
            .get("schemaText")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            obj.insert(
                "localSchemaText".into(),
                serde_json::Value::String(t.to_string()),
            );
        }
    }
    if !obj.contains_key("protobufMessageType") {
        if let Some(m) = obj
            .get("protoMessage")
            .or_else(|| obj.get("messageName"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            obj.insert(
                "protobufMessageType".into(),
                serde_json::Value::String(m.to_string()),
            );
        }
    }
    for key in ["localSchemaKind", "localSchemaText", "protobufMessageType"] {
        if !obj.contains_key(key) {
            if let Some(v) = profile.options.get(key).filter(|s| !s.trim().is_empty()) {
                obj.insert(key.into(), serde_json::Value::String(v.clone()));
            }
        }
    }
    if let Some(k_str) = obj
        .get("localSchemaKind")
        .and_then(|v| v.as_str())
        .map(normalize_local_schema_kind)
    {
        obj.insert("localSchemaKind".into(), serde_json::Value::String(k_str));
    }
}

fn normalize_search_params(params: &mut serde_json::Value) {
    let Some(obj) = params.as_object_mut() else {
        return;
    };
    let has_query = obj
        .get("query")
        .and_then(|v| v.as_str())
        .is_some_and(|s| !s.is_empty());
    if !has_query {
        if let Some(kw) = obj.get("keyword").and_then(|v| v.as_str()).map(str::to_owned) {
            obj.insert("query".into(), serde_json::Value::String(kw));
        }
    }
    if !obj.contains_key("maxMatches") || obj.get("maxMatches").is_some_and(|v| v.is_null()) {
        if let Some(lim) = obj.get("limit").cloned().filter(|v| !v.is_null()) {
            obj.insert("maxMatches".into(), lim);
        }
    }
}

fn normalize_replay_params(params: &mut serde_json::Value) {
    let Some(obj) = params.as_object_mut() else {
        return;
    };
    let explicit_null = obj
        .get("valueNull")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if explicit_null {
        return;
    }
    let has_b64 = obj
        .get("valueBase64")
        .and_then(|v| v.as_str())
        .is_some_and(|s| !s.is_empty());
    if !has_b64 {
        if let Some(val_str) = obj.get("value").and_then(|v| v.as_str()) {
            let encoded = base64::engine::general_purpose::STANDARD.encode(val_str.as_bytes());
            obj.insert("valueBase64".into(), serde_json::Value::String(encoded));
        }
    }
}

fn parse_daemon_consumer_result(val: &serde_json::Value) -> Result<KafkaReceiveResult, String> {
    let mut records = Vec::new();
    let arr_opt = val
        .get("records")
        .and_then(|r| r.as_array())
        .or_else(|| val.get("matches").and_then(|r| r.as_array()));
    if let Some(arr) = arr_opt {
        for r in arr {
            let key_null = r.get("keyNull").and_then(|b| b.as_bool()).unwrap_or(false);
            let val_null = r.get("valueNull").and_then(|b| b.as_bool()).unwrap_or(false);
            let headers: Vec<KafkaHeaderItem> = r
                .get("headers")
                .cloned()
                .and_then(|h| serde_json::from_value(h).ok())
                .unwrap_or_default();
            let headers_summary = r
                .get("headersSummary")
                .and_then(|s| s.as_str())
                .unwrap_or("")
                .to_string();
            let decoded_json = r
                .get("decodedJson")
                .and_then(|s| s.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            let schema_id = r
                .get("schemaId")
                .and_then(|n| n.as_u64())
                .and_then(|n| u32::try_from(n).ok());
            let schema_format = r
                .get("schemaFormat")
                .and_then(|s| s.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_owned);

            records.push(KafkaRecordItem {
                partition: r.get("partition").and_then(|v| v.as_i64()).unwrap_or(0) as i32,
                offset: r.get("offset").and_then(|v| v.as_i64()).unwrap_or(0),
                timestamp_ms: r.get("timestampMs").and_then(|v| v.as_i64()).unwrap_or(0),
                key: (!key_null)
                    .then(|| r.get("key").and_then(|v| v.as_str()).map(str::to_owned))
                    .flatten(),
                value: (!val_null)
                    .then(|| r.get("value").and_then(|v| v.as_str()).map(str::to_owned))
                    .flatten(),
                key_base64: r
                    .get("keyBase64")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned),
                value_base64: r
                    .get("valueBase64")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned),
                headers,
                headers_summary,
                decoded_json,
                schema_id,
                schema_format,
            });
        }
    }

    let mut cursors: BTreeMap<i32, i64> = BTreeMap::new();
    if let Some(c_obj) = val.get("cursors").and_then(|c| c.as_object()) {
        for (k, v) in c_obj {
            if let (Ok(p), Some(off)) = (k.parse::<i32>(), v.as_i64()) {
                cursors.insert(p, off);
            }
        }
    }
    let cursor_csv = val
        .get("cursorCsv")
        .and_then(|s| s.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| {
            cursors
                .iter()
                .map(|(p, o)| format!("{p}:{o}"))
                .collect::<Vec<_>>()
                .join(",")
        });

    Ok(KafkaReceiveResult {
        records,
        cursors,
        cursor_csv,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_local_schema_search_and_replay_contracts() {
        let prof: ConnectionProfile = serde_json::from_value(serde_json::json!({
            "id": "kafka-1",
            "name": "kafka-1",
            "kind": "kafka"
        }))
        .expect("valid ConnectionProfile");
        let mut decode_params = serde_json::json!({
            "schemaKind": "avsc",
            "schemaText": "{\"type\":\"record\",\"name\":\"Order\",\"fields\":[]}"
        });
        inject_local_schema_options(&prof, &mut decode_params);
        assert_eq!(decode_params["localSchemaKind"], "avro");
        assert!(decode_params["localSchemaText"]
            .as_str()
            .unwrap()
            .contains("Order"));

        let mut search_params = serde_json::json!({
            "topic": "orders",
            "keyword": "trace-123",
            "limit": 250
        });
        normalize_search_params(&mut search_params);
        assert_eq!(search_params["query"], "trace-123");
        assert_eq!(search_params["maxMatches"], 250);

        let daemon_search_resp = serde_json::json!({
            "matches": [
                {
                    "partition": 1,
                    "offset": 42,
                    "timestampMs": 1700000000000i64,
                    "key": "k1",
                    "value": "{\"id\":\"trace-123\"}"
                }
            ]
        });
        let parsed = parse_daemon_consumer_result(&daemon_search_resp).expect("parse matches");
        assert_eq!(parsed.records.len(), 1);
        assert_eq!(parsed.records[0].offset, 42);

        let mut replay_params = serde_json::json!({
            "targetTopic": "orders-retry",
            "value": "{\"patched\":true}",
            "valueBase64": null
        });
        normalize_replay_params(&mut replay_params);
        let b64 = replay_params["valueBase64"]
            .as_str()
            .expect("must encode valueBase64");
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(b64)
            .unwrap();
        assert_eq!(String::from_utf8(decoded).unwrap(), "{\"patched\":true}");
    }
}
