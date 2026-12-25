//! Pure-Rust MQTT v3.1 / v3.1.1 / v5.0 Client over TCP / TLS / WebSocket (`ws://` / `wss://`).

use super::tls_ws_wire::upgrade_mqtt_websocket;
use super::{
    wrap_tls_stream, AsyncReadWrite, MqttCmd, MqttMessageEvent, MqttSession, ServicesHost,
};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tauri::{AppHandle, Emitter};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::mpsc;

impl ServicesHost {
    // -------------------------------------------------------------------------
    // MQTT v3.1 / v3.1.1 / v5.0 over TCP / TLS / WS / WSS + QoS 0/1/2
    // -------------------------------------------------------------------------

    pub async fn mqtt_connect(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        app: AppHandle,
    ) -> Result<u64, String> {
        let host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let transport = profile
            .options
            .get("transport")
            .map(|s| s.trim().to_ascii_lowercase())
            .unwrap_or_else(|| "tcp".to_string());
        let use_ws = matches!(transport.as_str(), "ws" | "wss");
        let use_tls = transport == "tls"
            || transport == "wss"
            || (!use_ws
                && (matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly")
                    || profile.port == 8883));
        let skip_verify = profile.tls_mode == "encryptOnly";
        let port = if profile.port == 0 {
            match (use_ws, use_tls) {
                (true, true) => 8084,
                (true, false) => 8083,
                (false, true) => 8883,
                (false, false) => 1883,
            }
        } else {
            profile.port
        };
        let password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (host.clone(), port)
        };

        let tcp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| "MQTT broker connection timed out".to_string())?
        .map_err(|e| format!("MQTT broker connection failed: {e}"))?;
        let _ = tcp.set_nodelay(true);

        let raw_stream: Box<dyn AsyncReadWrite> = if use_tls {
            Box::new(wrap_tls_stream(tcp, &host, &profile.ca_pem, skip_verify).await?)
        } else {
            Box::new(tcp)
        };

        let mut stream: Box<dyn AsyncReadWrite> = if use_ws {
            let ws_path = profile
                .options
                .get("wsPath")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or("/mqtt");
            let normalized_path = if ws_path.starts_with('/') {
                ws_path.to_string()
            } else {
                format!("/{ws_path}")
            };
            Box::new(upgrade_mqtt_websocket(raw_stream, &host, port, &normalized_path).await?)
        } else {
            raw_stream
        };

        let session_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let client_id = profile
            .options
            .get("mqttClientId")
            .or_else(|| profile.options.get("clientId"))
            .cloned()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("fastshell-{session_id}"));

        let proto_ver_str = profile
            .options
            .get("mqttProtocol")
            .or_else(|| profile.options.get("mqttVersion"))
            .map(|s| s.trim())
            .unwrap_or("3.1.1");
        let proto_level: u8 = match proto_ver_str {
            "3.1" | "3" => 3,
            "5.0" | "5" => 5,
            _ => 4,
        };
        let keep_alive_secs = profile
            .options
            .get("mqttKeepAlive")
            .and_then(|s| s.trim().parse::<u16>().ok())
            .unwrap_or(60);
        let clean_start = profile
            .options
            .get("mqttCleanStart")
            .map(|s| s != "false" && s != "0")
            .unwrap_or(true);
        let session_expiry = profile
            .options
            .get("mqttExpiry")
            .and_then(|s| s.trim().parse::<u32>().ok())
            .unwrap_or(0);

        let use_will = profile
            .options
            .get("mqttUseWill")
            .map(|s| s == "true" || s == "1")
            .unwrap_or_else(|| {
                profile
                    .options
                    .get("mqttWillTopic")
                    .is_some_and(|t| !t.trim().is_empty())
            });
        let will_cfg = if use_will {
            profile
                .options
                .get("mqttWillTopic")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(|topic| {
                    let payload = profile
                        .options
                        .get("mqttWillPayload")
                        .cloned()
                        .unwrap_or_default()
                        .into_bytes();
                    let qos = profile
                        .options
                        .get("mqttWillQos")
                        .and_then(|s| s.trim().parse::<u8>().ok())
                        .unwrap_or(0)
                        .min(2);
                    let retain = profile
                        .options
                        .get("mqttWillRetain")
                        .is_some_and(|s| s == "true" || s == "1");
                    MqttWillSpec {
                        topic,
                        payload,
                        qos,
                        retain,
                    }
                })
        } else {
            None
        };

        let connect_user_props = parse_mqtt_user_props_option(
            profile
                .options
                .get("mqttUserProperties")
                .map(String::as_str)
                .unwrap_or(""),
        );
        let connect_pkt = build_mqtt_connect(&MqttConnectSpec {
            proto_level,
            client_id: &client_id,
            username: profile.user.trim(),
            password: &password,
            keep_alive_secs,
            clean_start,
            session_expiry,
            will: will_cfg.as_ref(),
            user_properties: &connect_user_props,
        });
        stream
            .write_all(&connect_pkt)
            .await
            .map_err(|e| e.to_string())?;
        stream.flush().await.map_err(|e| e.to_string())?;

        // Read CONNACK (supports both fixed 2-byte v3.1.1 and variable-property v5.0 CONNACK!)
        let (connack_hdr, connack_body) = tokio::time::timeout(
            std::time::Duration::from_secs(8),
            read_mqtt_packet(&mut stream),
        )
        .await
        .map_err(|_| "MQTT CONNACK timed out".to_string())??;
        if (connack_hdr >> 4) != 2 || connack_body.len() < 2 {
            return Err("Invalid MQTT CONNACK frame".into());
        }
        if connack_body[1] != 0 {
            return Err(format!(
                "MQTT broker rejected connection (code 0x{:02X})",
                connack_body[1]
            ));
        }

        let ping_secs = if keep_alive_secs == 0 {
            30
        } else {
            (keep_alive_secs / 2).clamp(5, 300) as u64
        };
        let (tx, mut rx) = mpsc::channel::<MqttCmd>(64);
        let sessions_ref = Arc::clone(&self.mqtt_sessions);
        tokio::spawn(async move {
            let mut pkt_id: u16 = 1;
            let mut inbound_qos2: HashMap<u16, MqttMessageEvent> = HashMap::new();
            let mut keepalive = tokio::time::interval(std::time::Duration::from_secs(ping_secs));
            keepalive.tick().await;
            let disconnect_reason: String;
            loop {
                tokio::select! {
                    _ = keepalive.tick(), if keep_alive_secs > 0 => {
                        if let Err(e) = stream.write_all(&[0xC0, 0x00]).await {
                            disconnect_reason = format!("Keepalive failed: {e}");
                            break;
                        }
                        let _ = stream.flush().await;
                    }
                    cmd = rx.recv() => {
                        let Some(cmd) = cmd else {
                            disconnect_reason = "Client closed session".into();
                            break;
                        };
                        match cmd {
                            MqttCmd::Subscribe(topic, qos) => {
                                pkt_id = next_mqtt_pkt_id(&mut pkt_id);
                                let pkt = build_mqtt_subscribe(proto_level, pkt_id, &topic, qos.min(2));
                                if let Err(e) = stream.write_all(&pkt).await {
                                    disconnect_reason = e.to_string();
                                    break;
                                }
                            }
                            MqttCmd::Unsubscribe(topic) => {
                                pkt_id = next_mqtt_pkt_id(&mut pkt_id);
                                let pkt = build_mqtt_unsubscribe(proto_level, pkt_id, &topic);
                                if let Err(e) = stream.write_all(&pkt).await {
                                    disconnect_reason = e.to_string();
                                    break;
                                }
                            }
                            MqttCmd::Publish { topic, payload, qos, retain, user_properties } => {
                                let clamped_qos = qos.min(2);
                                if clamped_qos > 0 {
                                    pkt_id = next_mqtt_pkt_id(&mut pkt_id);
                                }
                                let pkt = build_mqtt_publish(
                                    proto_level,
                                    pkt_id,
                                    &topic,
                                    &payload,
                                    clamped_qos,
                                    retain,
                                    &user_properties,
                                );
                                if let Err(e) = stream.write_all(&pkt).await {
                                    disconnect_reason = e.to_string();
                                    break;
                                }
                            }
                            MqttCmd::Disconnect => {
                                disconnect_reason = "Disconnected by user".into();
                                let _ = stream.write_all(&[0xE0, 0x00]).await;
                                let _ = stream.flush().await;
                                break;
                            }
                        }
                        let _ = stream.flush().await;
                    }
                    incoming = read_mqtt_packet(&mut stream) => {
                        let (header, body) = match incoming {
                            Ok(pkt) => pkt,
                            Err(e) => {
                                disconnect_reason = e;
                                break;
                            }
                        };
                        let packet_type = header >> 4;
                        match packet_type {
                            3 => {
                                // PUBLISH (QoS 0, 1, or 2)
                                let qos = ((header >> 1) & 0x03).min(2);
                                let retain = (header & 0x01) != 0;
                                if body.len() >= 2 {
                                    let tlen = u16::from_be_bytes([body[0], body[1]]) as usize;
                                    if body.len() >= 2 + tlen {
                                        let topic = String::from_utf8_lossy(&body[2..2 + tlen]).into_owned();
                                        let mut pos = 2 + tlen;
                                        let mut msg_pid: u16 = 0;
                                        if qos > 0 {
                                            if body.len() < pos + 2 {
                                                continue;
                                            }
                                            msg_pid = u16::from_be_bytes([body[pos], body[pos + 1]]);
                                            pos += 2;
                                        }
                                        let mut user_properties = Vec::new();
                                        if proto_level == 5 {
                                            if let Some((props_len, var_bytes)) = decode_mqtt_varint(&body[pos..]) {
                                                let p_start = (pos + var_bytes).min(body.len());
                                                let p_end = (p_start + props_len).min(body.len());
                                                user_properties = decode_mqtt_v5_user_properties(&body[p_start..p_end]);
                                                pos = p_end;
                                            }
                                        }
                                        let raw_payload = &body[pos..];
                                        let payload_b64 = base64::engine::general_purpose::STANDARD.encode(raw_payload);
                                        let payload_str = String::from_utf8_lossy(raw_payload).into_owned();
                                        let now_ms = std::time::SystemTime::now()
                                            .duration_since(std::time::UNIX_EPOCH)
                                            .map(|d| d.as_millis() as u64)
                                            .unwrap_or(0);
                                        let ev = MqttMessageEvent {
                                            session_id,
                                            topic,
                                            payload: payload_str,
                                            payload_base64: payload_b64,
                                            qos,
                                            retain,
                                            timestamp_ms: now_ms,
                                            user_properties,
                                        };
                                        if qos == 1 {
                                            let [hi, lo] = msg_pid.to_be_bytes();
                                            let _ = stream.write_all(&[0x40, 0x02, hi, lo]).await;
                                            let _ = stream.flush().await;
                                            let _ = app.emit("mqtt://message", ev);
                                        } else if qos == 2 {
                                            if inbound_qos2.len() >= 1024 {
                                                inbound_qos2.clear();
                                            }
                                            inbound_qos2.insert(msg_pid, ev);
                                            let [hi, lo] = msg_pid.to_be_bytes();
                                            let _ = stream.write_all(&[0x50, 0x02, hi, lo]).await;
                                            let _ = stream.flush().await;
                                        } else {
                                            let _ = app.emit("mqtt://message", ev);
                                        }
                                    }
                                }
                            }
                            5 => {
                                if body.len() >= 2 {
                                    let rejected = proto_level == 5 && body.len() >= 3 && body[2] >= 0x80;
                                    if !rejected {
                                        let _ = stream.write_all(&[0x62, 0x02, body[0], body[1]]).await;
                                        let _ = stream.flush().await;
                                    }
                                }
                            }
                            6 => {
                                if body.len() >= 2 {
                                    let pid = u16::from_be_bytes([body[0], body[1]]);
                                    if let Some(ev) = inbound_qos2.remove(&pid) {
                                        let _ = app.emit("mqtt://message", ev);
                                    }
                                    let _ = stream.write_all(&[0x70, 0x02, body[0], body[1]]).await;
                                    let _ = stream.flush().await;
                                }
                            }
                            7 => {}
                            9 => {
                                // SUBACK (decode v5 User Properties if present so diagnostic/events stay aligned)
                                if proto_level == 5 && body.len() > 2 {
                                    if let Some((plen, vb)) = decode_mqtt_varint(&body[2..]) {
                                        let ps = (2 + vb).min(body.len());
                                        let pe = (ps + plen).min(body.len());
                                        let _ = decode_mqtt_v5_user_properties(&body[ps..pe]);
                                    }
                                }
                            }
                            14 => {
                                // Server DISCONNECT (extract v5 reason code + User Properties)
                                let code = body.first().copied().unwrap_or(0);
                                let mut props_summary = String::new();
                                if proto_level == 5 && body.len() > 1 {
                                    if let Some((plen, vb)) = decode_mqtt_varint(&body[1..]) {
                                        let ps = (1 + vb).min(body.len());
                                        let pe = (ps + plen).min(body.len());
                                        let uprops = decode_mqtt_v5_user_properties(&body[ps..pe]);
                                        if !uprops.is_empty() {
                                            props_summary = format!(
                                                " [{}]",
                                                uprops
                                                    .into_iter()
                                                    .map(|(k, v)| format!("{k}={v}"))
                                                    .collect::<Vec<_>>()
                                                    .join(", ")
                                            );
                                        }
                                    }
                                }
                                disconnect_reason = format!("Broker sent DISCONNECT (0x{code:02X}){props_summary}");
                                break;
                            }
                            _ => {}
                        }
                    }
                }
            }
            sessions_ref.lock().await.remove(&session_id);
            let _ = app.emit(
                "mqtt:disconnected",
                serde_json::json!({
                    "sessionId": session_id,
                    "reason": disconnect_reason,
                }),
            );
        });

        self.mqtt_sessions.lock().await.insert(
            session_id,
            MqttSession {
                tx,
                _tunnel: tunnel,
            },
        );
        Ok(session_id)
    }

    pub async fn mqtt_subscribe(
        &self,
        session_id: u64,
        topic: String,
        qos: u8,
    ) -> Result<(), String> {
        let tx = self
            .mqtt_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("MQTT session not connected")?;
        tx.send(MqttCmd::Subscribe(topic, qos.min(2)))
            .await
            .map_err(|_| "MQTT session closed".into())
    }

    pub async fn mqtt_unsubscribe(&self, session_id: u64, topic: String) -> Result<(), String> {
        let tx = self
            .mqtt_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("MQTT session not connected")?;
        tx.send(MqttCmd::Unsubscribe(topic))
            .await
            .map_err(|_| "MQTT session closed".into())
    }

    pub async fn mqtt_publish(
        &self,
        session_id: u64,
        topic: String,
        payload: String,
        payload_base64: Option<String>,
        qos: u8,
        retain: bool,
        user_properties: Option<Vec<(String, String)>>,
    ) -> Result<(), String> {
        let bytes = if let Some(b64) = payload_base64.filter(|s| !s.is_empty()) {
            base64::engine::general_purpose::STANDARD
                .decode(b64)
                .map_err(|e| format!("Invalid Base64 MQTT payload: {e}"))?
        } else {
            payload.into_bytes()
        };
        let tx = self
            .mqtt_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("MQTT session not connected")?;
        tx.send(MqttCmd::Publish {
            topic,
            payload: bytes,
            qos: qos.min(2),
            retain,
            user_properties: user_properties.unwrap_or_default(),
        })
        .await
        .map_err(|_| "MQTT session closed".into())
    }

    pub async fn mqtt_disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(sess) = self.mqtt_sessions.lock().await.remove(&session_id) {
            let _ = sess.tx.send(MqttCmd::Disconnect).await;
        }
        Ok(())
    }
}

// ----------------------------------------------------------------------------
// MQTT 3.1 / 3.1.1 / 5.0 Packet Builders & Parsers
// ----------------------------------------------------------------------------

struct MqttWillSpec {
    topic: String,
    payload: Vec<u8>,
    qos: u8,
    retain: bool,
}

struct MqttConnectSpec<'a> {
    proto_level: u8,
    client_id: &'a str,
    username: &'a str,
    password: &'a str,
    keep_alive_secs: u16,
    clean_start: bool,
    session_expiry: u32,
    will: Option<&'a MqttWillSpec>,
    user_properties: &'a [(String, String)],
}

fn parse_mqtt_user_props_option(raw: &str) -> Vec<(String, String)> {
    let t = raw.trim();
    if t.is_empty() {
        return Vec::new();
    }
    if let Ok(pairs) = serde_json::from_str::<Vec<(String, String)>>(t) {
        return pairs;
    }
    if let Ok(obj) = serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(t) {
        return obj
            .into_iter()
            .filter_map(|(k, v)| v.as_str().map(|s| (k, s.to_string())))
            .collect();
    }
    t.lines()
        .filter_map(|l| {
            let (k, v) = l.split_once(['=', ':'])?;
            let kt = k.trim();
            (!kt.is_empty()).then(|| (kt.to_string(), v.trim().to_string()))
        })
        .collect()
}

fn encode_mqtt_user_properties(props_buf: &mut Vec<u8>, user_props: &[(String, String)]) {
    for (k, v) in user_props {
        if !k.is_empty() {
            props_buf.push(0x26);
            write_mqtt_str(props_buf, k);
            write_mqtt_str(props_buf, v);
        }
    }
}

fn decode_mqtt_v5_user_properties(props: &[u8]) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < props.len() {
        let pid = props[i];
        i += 1;
        match pid {
            // 1-byte Byte properties
            0x01 | 0x17 | 0x19 | 0x24 | 0x25 | 0x28 | 0x29 | 0x2A => {
                i = i.saturating_add(1);
            }
            // 2-byte Integer properties
            0x13 | 0x21 | 0x22 | 0x23 => {
                i = i.saturating_add(2);
            }
            // 4-byte Integer properties
            0x02 | 0x11 | 0x18 | 0x27 => {
                i = i.saturating_add(4);
            }
            // Varint property (Subscription Identifier)
            0x0B => {
                let Some((_, vb)) = decode_mqtt_varint(props.get(i..).unwrap_or(&[])) else {
                    break;
                };
                i += vb;
            }
            // UTF-8 String or Binary Data (2-byte len + bytes)
            0x03 | 0x08 | 0x09 | 0x12 | 0x15 | 0x16 | 0x1A | 0x1C | 0x1F => {
                let Some(lb) = props.get(i..i + 2) else { break };
                let slen = u16::from_be_bytes([lb[0], lb[1]]) as usize;
                i = i.saturating_add(2 + slen);
            }
            // 0x26: User Property (UTF-8 String Pair)
            0x26 => {
                let Some(klb) = props.get(i..i + 2) else { break };
                let klen = u16::from_be_bytes([klb[0], klb[1]]) as usize;
                i += 2;
                let Some(kb) = props.get(i..i + klen) else { break };
                i += klen;
                let Some(vlb) = props.get(i..i + 2) else { break };
                let vlen = u16::from_be_bytes([vlb[0], vlb[1]]) as usize;
                i += 2;
                let Some(vb) = props.get(i..i + vlen) else { break };
                i += vlen;
                out.push((
                    String::from_utf8_lossy(kb).into_owned(),
                    String::from_utf8_lossy(vb).into_owned(),
                ));
            }
            _ => break,
        }
    }
    out
}

fn next_mqtt_pkt_id(pkt_id: &mut u16) -> u16 {
    *pkt_id = pkt_id.wrapping_add(1);
    if *pkt_id == 0 {
        *pkt_id = 1;
    }
    *pkt_id
}

fn write_mqtt_str(buf: &mut Vec<u8>, s: &str) {
    let b = s.as_bytes();
    buf.extend_from_slice(&(b.len() as u16).to_be_bytes());
    buf.extend_from_slice(b);
}

fn write_mqtt_bin(buf: &mut Vec<u8>, b: &[u8]) {
    buf.extend_from_slice(&(b.len() as u16).to_be_bytes());
    buf.extend_from_slice(b);
}

fn encode_mqtt_varint(buf: &mut Vec<u8>, mut val: usize) {
    loop {
        let mut encoded = (val % 128) as u8;
        val /= 128;
        if val > 0 {
            encoded |= 0x80;
        }
        buf.push(encoded);
        if val == 0 {
            break;
        }
    }
}

fn decode_mqtt_varint(data: &[u8]) -> Option<(usize, usize)> {
    let mut multiplier = 1usize;
    let mut value = 0usize;
    for (idx, &b) in data.iter().take(4).enumerate() {
        value += ((b & 0x7F) as usize) * multiplier;
        if (b & 0x80) == 0 {
            return Some((value, idx + 1));
        }
        multiplier *= 128;
    }
    None
}

fn wrap_mqtt_packet(header: u8, body: &[u8]) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(5 + body.len());
    pkt.push(header);
    encode_mqtt_varint(&mut pkt, body.len());
    pkt.extend_from_slice(body);
    pkt
}

fn build_mqtt_connect(spec: &MqttConnectSpec<'_>) -> Vec<u8> {
    let mut body = Vec::with_capacity(128);
    if spec.proto_level == 3 {
        write_mqtt_str(&mut body, "MQIsdp");
        body.push(3); // MQTT 3.1
    } else {
        write_mqtt_str(&mut body, "MQTT");
        body.push(if spec.proto_level == 5 { 5 } else { 4 });
    }

    let mut flags = 0u8;
    if spec.clean_start {
        flags |= 0x02;
    }
    if let Some(w) = spec.will {
        flags |= 0x04;
        flags |= (w.qos.min(2) & 0x03) << 3;
        if w.retain {
            flags |= 0x20;
        }
    }
    if !spec.username.is_empty() {
        flags |= 0x80;
    }
    if !spec.password.is_empty() {
        flags |= 0x40;
    }
    body.push(flags);
    body.extend_from_slice(&spec.keep_alive_secs.to_be_bytes());

    if spec.proto_level == 5 {
        let mut props = Vec::new();
        if spec.session_expiry > 0 {
            props.push(0x11);
            props.extend_from_slice(&spec.session_expiry.to_be_bytes());
        }
        encode_mqtt_user_properties(&mut props, spec.user_properties);
        encode_mqtt_varint(&mut body, props.len());
        body.extend_from_slice(&props);
    }

    write_mqtt_str(&mut body, spec.client_id);
    if let Some(w) = spec.will {
        if spec.proto_level == 5 {
            body.push(0); // Will Properties Length = 0
        }
        write_mqtt_str(&mut body, &w.topic);
        write_mqtt_bin(&mut body, &w.payload);
    }
    if !spec.username.is_empty() {
        write_mqtt_str(&mut body, spec.username);
    }
    if !spec.password.is_empty() {
        write_mqtt_str(&mut body, spec.password);
    }
    wrap_mqtt_packet(0x10, &body)
}

fn build_mqtt_subscribe(proto_level: u8, packet_id: u16, topic: &str, qos: u8) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(&packet_id.to_be_bytes());
    if proto_level == 5 {
        body.push(0); // Properties Length = 0
    }
    write_mqtt_str(&mut body, topic);
    body.push(qos.min(2));
    wrap_mqtt_packet(0x82, &body)
}

fn build_mqtt_unsubscribe(proto_level: u8, packet_id: u16, topic: &str) -> Vec<u8> {
    let mut body = Vec::new();
    body.extend_from_slice(&packet_id.to_be_bytes());
    if proto_level == 5 {
        body.push(0); // Properties Length = 0
    }
    write_mqtt_str(&mut body, topic);
    wrap_mqtt_packet(0xA2, &body)
}

fn build_mqtt_publish(
    proto_level: u8,
    packet_id: u16,
    topic: &str,
    payload: &[u8],
    qos: u8,
    retain: bool,
    user_properties: &[(String, String)],
) -> Vec<u8> {
    let clamped_qos = qos.min(2);
    let mut body = Vec::with_capacity(8 + topic.len() + payload.len());
    write_mqtt_str(&mut body, topic);
    if clamped_qos > 0 {
        body.extend_from_slice(&packet_id.to_be_bytes());
    }
    if proto_level == 5 {
        let mut props = Vec::new();
        encode_mqtt_user_properties(&mut props, user_properties);
        encode_mqtt_varint(&mut body, props.len());
        body.extend_from_slice(&props);
    }
    body.extend_from_slice(payload);
    let mut hdr = 0x30u8 | ((clamped_qos & 0x03) << 1);
    if retain {
        hdr |= 0x01;
    }
    wrap_mqtt_packet(hdr, &body)
}

async fn read_mqtt_packet<S: AsyncReadWrite + ?Sized>(
    stream: &mut Box<S>,
) -> Result<(u8, Vec<u8>), String> {
    let mut hdr = [0u8; 1];
    stream.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
    let mut multiplier: usize = 1;
    let mut value: usize = 0;
    loop {
        let mut b = [0u8; 1];
        stream.read_exact(&mut b).await.map_err(|e| e.to_string())?;
        value += ((b[0] & 0x7F) as usize) * multiplier;
        if (b[0] & 0x80) == 0 {
            break;
        }
        multiplier *= 128;
        if multiplier > 128 * 128 * 128 {
            return Err("Malformed MQTT remaining length".into());
        }
    }
    if value > 8 * 1024 * 1024 {
        return Err("MQTT packet exceeds 8 MiB".into());
    }
    let mut body = vec![0u8; value];
    if value > 0 {
        stream
            .read_exact(&mut body)
            .await
            .map_err(|e| e.to_string())?;
    }
    Ok((hdr[0], body))
}
