//! Native Rust RFC 6455 WebSocket Client (`ws://` / `wss://`) and Cross-Protocol E2E SQL Assertion.

use crate::db_host::DatabaseHost;
use crate::services_host::{wrap_tls_stream, AsyncReadWrite};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::ConnectionProfile;
use crate::vectordb_api_host::ApiStreamEventPayload;
use base64::Engine as _;
use sha1::{Digest as _, Sha1};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tauri::{AppHandle, Emitter};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::mpsc;

// ============================================================================
// 4. NATIVE RUST WEBSOCKET CLIENT (`api_ws_connect` / `api_ws_send` / `api_ws_disconnect`)
// ============================================================================

enum WsOutboundCmd {
    Text(String),
    Binary(Vec<u8>),
    Close,
}

struct ActiveWsStream {
    tx: mpsc::UnboundedSender<WsOutboundCmd>,
    abort: tokio::task::AbortHandle,
}

static WS_STREAMS: OnceLock<Mutex<HashMap<String, ActiveWsStream>>> = OnceLock::new();

fn ws_streams_map() -> &'static Mutex<HashMap<String, ActiveWsStream>> {
    WS_STREAMS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn now_epoch_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn encode_ws_client_frame(opcode: u8, payload: &[u8], mask_seed: &mut u64) -> Vec<u8> {
    let mut s = *mask_seed;
    s ^= s << 13;
    s ^= s >> 7;
    s ^= s << 17;
    *mask_seed = s;
    let mask = (s as u32).to_be_bytes();

    let mut frame = Vec::with_capacity(14 + payload.len());
    frame.push(0x80 | (opcode & 0x0F)); // FIN = 1
    let len = payload.len();
    if len < 126 {
        frame.push(0x80 | (len as u8));
    } else if len <= 65535 {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        frame.push(0x80 | 127);
        frame.extend_from_slice(&(len as u64).to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (i, &b) in payload.iter().enumerate() {
        frame.push(b ^ mask[i & 3]);
    }
    frame
}

fn try_pop_ws_server_frame(raw_in: &mut Vec<u8>) -> Result<Option<(bool, u8, Vec<u8>)>, String> {
    if raw_in.len() < 2 {
        return Ok(None);
    }
    let b0 = raw_in[0];
    let b1 = raw_in[1];
    let fin = (b0 & 0x80) != 0;
    let opcode = b0 & 0x0F;
    let masked = (b1 & 0x80) != 0;
    let mut hdr_len = 2usize;
    let len_code = (b1 & 0x7F) as usize;
    let payload_len = if len_code < 126 {
        len_code
    } else if len_code == 126 {
        if raw_in.len() < 4 {
            return Ok(None);
        }
        hdr_len = 4;
        u16::from_be_bytes([raw_in[2], raw_in[3]]) as usize
    } else {
        if raw_in.len() < 10 {
            return Ok(None);
        }
        hdr_len = 10;
        let l = u64::from_be_bytes(raw_in[2..10].try_into().unwrap());
        if l > 16 * 1024 * 1024 {
            return Err("WebSocket frame exceeds 16 MiB safety limit".into());
        }
        l as usize
    };
    let mask_off = hdr_len;
    if masked {
        hdr_len += 4;
    }
    let total = hdr_len + payload_len;
    if raw_in.len() < total {
        return Ok(None);
    }
    let mut data = raw_in[hdr_len..total].to_vec();
    if masked {
        let mask = [
            raw_in[mask_off],
            raw_in[mask_off + 1],
            raw_in[mask_off + 2],
            raw_in[mask_off + 3],
        ];
        for (i, b) in data.iter_mut().enumerate() {
            *b ^= mask[i & 3];
        }
    }
    raw_in.drain(..total);
    Ok(Some((fin, opcode, data)))
}

#[allow(clippy::too_many_arguments)]
pub async fn start_api_ws_stream(
    app: AppHandle,
    term_mgr: Arc<TerminalManager>,
    stream_id: String,
    url_str: String,
    headers: Vec<(String, String)>,
    subprotocols: Option<Vec<String>>,
    ca_pem: Option<String>,
    insecure_skip_verify: bool,
    ssh_tunnel_profile_id: Option<String>,
) -> Result<(), String> {
    let sid = stream_id.trim().to_string();
    if sid.is_empty() {
        return Err("WebSocket streamId is required".into());
    }
    let _ = stop_api_ws_stream(&sid);

    let parsed = url::Url::parse(url_str.trim())
        .map_err(|e| format!("Invalid WebSocket URL '{}': {e}", url_str.trim()))?;
    let use_tls = match parsed.scheme().to_ascii_lowercase().as_str() {
        "wss" | "https" => true,
        "ws" | "http" => false,
        other => return Err(format!("Unsupported WebSocket URL scheme '{other}://' (use ws:// or wss://)")),
    };
    let orig_host = parsed
        .host_str()
        .ok_or_else(|| "WebSocket URL is missing hostname".to_string())?
        .to_string();
    let orig_port = parsed
        .port()
        .unwrap_or(if use_tls { 443 } else { 80 });
    let mut path_and_query = if parsed.path().is_empty() {
        "/".to_string()
    } else {
        parsed.path().to_string()
    };
    if let Some(q) = parsed.query() {
        path_and_query.push('?');
        path_and_query.push_str(q);
    }

    let mut tunnel: Option<EphemeralTunnel> = None;
    let (dial_host, dial_port) = if let Some(tid) = ssh_tunnel_profile_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let t = term_mgr
            .open_ephemeral_tunnel(tid, &orig_host, orig_port)
            .await?;
        let lp = t.local_port;
        tunnel = Some(t);
        ("127.0.0.1".to_string(), lp)
    } else {
        (orig_host.clone(), orig_port)
    };

    let tcp = tokio::time::timeout(
        Duration::from_secs(12),
        TcpStream::connect((dial_host.as_str(), dial_port)),
    )
    .await
    .map_err(|_| format!("WebSocket TCP connection to {orig_host}:{orig_port} timed out"))?
    .map_err(|e| format!("WebSocket TCP connection failed: {e}"))?;
    let _ = tcp.set_nodelay(true);

    let mut stream: Box<dyn AsyncReadWrite> = if use_tls {
        let ca = ca_pem.unwrap_or_default();
        Box::new(wrap_tls_stream(tcp, &orig_host, &ca, insecure_skip_verify).await?)
    } else {
        Box::new(tcp)
    };

    // RFC 6455 HTTP/1.1 Upgrade Handshake
    let mut nonce = [0u8; 16];
    let mut seed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0x9e37_79b9_7f4a_7c15)
        ^ (std::process::id() as u64);
    for b in &mut nonce {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        *b = (seed & 0xFF) as u8;
    }
    let sec_key = base64::engine::general_purpose::STANDARD.encode(nonce);
    let mut sha = Sha1::new();
    sha.update(sec_key.as_bytes());
    sha.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    let expected_accept = base64::engine::general_purpose::STANDARD.encode(sha.finalize());

    let host_hdr_default = if (use_tls && orig_port == 443) || (!use_tls && orig_port == 80) {
        orig_host.clone()
    } else {
        format!("{orig_host}:{orig_port}")
    };
    let has_custom_host = headers
        .iter()
        .any(|(k, _)| k.trim().eq_ignore_ascii_case("host"));

    let mut req_str = format!("GET {path_and_query} HTTP/1.1\r\n");
    if !has_custom_host {
        req_str.push_str(&format!("Host: {host_hdr_default}\r\n"));
    }
    req_str.push_str("Upgrade: websocket\r\nConnection: Upgrade\r\n");
    req_str.push_str(&format!("Sec-WebSocket-Key: {sec_key}\r\nSec-WebSocket-Version: 13\r\n"));
    if let Some(subs) = subprotocols {
        let clean_subs: Vec<String> = subs
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && !s.contains(['\r', '\n']))
            .collect();
        if !clean_subs.is_empty() {
            req_str.push_str(&format!(
                "Sec-WebSocket-Protocol: {}\r\n",
                clean_subs.join(", ")
            ));
        }
    }
    for (k, v) in headers {
        let kt = k.trim();
        let vt = v.trim();
        if kt.is_empty()
            || kt.contains(['\r', '\n'])
            || vt.contains(['\r', '\n'])
            || matches!(
                kt.to_ascii_lowercase().as_str(),
                "upgrade" | "connection" | "sec-websocket-key" | "sec-websocket-version"
            )
        {
            continue;
        }
        req_str.push_str(&format!("{kt}: {vt}\r\n"));
    }
    req_str.push_str("\r\n");

    stream
        .write_all(req_str.as_bytes())
        .await
        .map_err(|e| format!("WebSocket handshake write failed: {e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("WebSocket handshake flush failed: {e}"))?;

    let mut hdr_buf = Vec::with_capacity(1024);
    let mut chunk = [0u8; 2048];
    let header_end = loop {
        if hdr_buf.len() > 32 * 1024 {
            return Err("WebSocket response headers exceeded 32 KiB".into());
        }
        let n = tokio::time::timeout(Duration::from_secs(12), stream.read(&mut chunk))
            .await
            .map_err(|_| "WebSocket upgrade handshake timed out".to_string())?
            .map_err(|e| format!("WebSocket upgrade read failed: {e}"))?;
        if n == 0 {
            return Err("Server closed connection during WebSocket upgrade".into());
        }
        hdr_buf.extend_from_slice(&chunk[..n]);
        if let Some(pos) = hdr_buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };

    let hdr_text = String::from_utf8_lossy(&hdr_buf[..header_end]);
    let mut lines = hdr_text.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    if !status_line.contains(" 101 ") && !status_line.ends_with(" 101") {
        return Err(format!("WebSocket upgrade rejected: {status_line}"));
    }
    let mut negotiated_proto: Option<String> = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("sec-websocket-accept")
                && v.trim() != expected_accept
            {
                return Err("WebSocket Sec-WebSocket-Accept verification failed".into());
            }
            if k.trim().eq_ignore_ascii_case("sec-websocket-protocol") && !v.trim().is_empty() {
                negotiated_proto = Some(v.trim().to_string());
            }
        }
    }

    let _ = app.emit(
        "api_stream://event",
        ApiStreamEventPayload {
            stream_id: sid.clone(),
            kind: "connected".into(),
            event_name: negotiated_proto,
            event_id: None,
            data: status_line.to_string(),
            timestamp_ms: now_epoch_ms(),
        },
    );

    let leftover = hdr_buf[header_end..].to_vec();
    let (tx, mut rx) = mpsc::unbounded_channel::<WsOutboundCmd>();
    let sid_task = sid.clone();

    let task = tokio::spawn(async move {
        let _keep_tunnel = tunnel;
        let mut raw_in = leftover;
        let mut frag_opcode: u8 = 0;
        let mut frag_buf: Vec<u8> = Vec::new();
        let mut mask_seed = seed ^ 0x517c_c1b7_2722_0a95;
        let mut read_tmp = [0u8; 8192];

        loop {
            // Drain any complete frames already buffered in `raw_in`
            loop {
                match try_pop_ws_server_frame(&mut raw_in) {
                    Ok(Some((fin, opcode, data))) => match opcode {
                        0x01 | 0x02 => {
                            if fin {
                                let (ev_name, body_str) = if opcode == 0x01 {
                                    ("text", String::from_utf8_lossy(&data).into_owned())
                                } else {
                                    (
                                        "binary",
                                        base64::engine::general_purpose::STANDARD.encode(&data),
                                    )
                                };
                                let _ = app.emit(
                                    "api_stream://event",
                                    ApiStreamEventPayload {
                                        stream_id: sid_task.clone(),
                                        kind: "event".into(),
                                        event_name: Some(ev_name.into()),
                                        event_id: None,
                                        data: body_str,
                                        timestamp_ms: now_epoch_ms(),
                                    },
                                );
                            } else {
                                frag_opcode = opcode;
                                frag_buf.clear();
                                frag_buf.extend_from_slice(&data);
                            }
                        }
                        0x00 => {
                            if frag_buf.len() + data.len() <= 16 * 1024 * 1024 {
                                frag_buf.extend_from_slice(&data);
                            }
                            if fin && frag_opcode != 0 {
                                let (ev_name, body_str) = if frag_opcode == 0x01 {
                                    ("text", String::from_utf8_lossy(&frag_buf).into_owned())
                                } else {
                                    (
                                        "binary",
                                        base64::engine::general_purpose::STANDARD.encode(&frag_buf),
                                    )
                                };
                                frag_buf.clear();
                                frag_opcode = 0;
                                let _ = app.emit(
                                    "api_stream://event",
                                    ApiStreamEventPayload {
                                        stream_id: sid_task.clone(),
                                        kind: "event".into(),
                                        event_name: Some(ev_name.into()),
                                        event_id: None,
                                        data: body_str,
                                        timestamp_ms: now_epoch_ms(),
                                    },
                                );
                            }
                        }
                        0x09 => {
                            // Server Ping -> send masked Pong (0x0A)
                            let pong = encode_ws_client_frame(0x0A, &data[..data.len().min(125)], &mut mask_seed);
                            let _ = stream.write_all(&pong).await;
                            let _ = stream.flush().await;
                        }
                        0x08 => {
                            // Server Close -> reply Close and exit
                            let close_reply = encode_ws_client_frame(0x08, &[], &mut mask_seed);
                            let _ = stream.write_all(&close_reply).await;
                            let _ = stream.flush().await;
                            let reason = if data.len() > 2 {
                                String::from_utf8_lossy(&data[2..]).into_owned()
                            } else {
                                String::new()
                            };
                            let _ = app.emit(
                                "api_stream://event",
                                ApiStreamEventPayload {
                                    stream_id: sid_task.clone(),
                                    kind: "closed".into(),
                                    event_name: None,
                                    event_id: None,
                                    data: reason,
                                    timestamp_ms: now_epoch_ms(),
                                },
                            );
                            ws_streams_map()
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .remove(&sid_task);
                            return;
                        }
                        _ => {}
                    },
                    Ok(None) => break,
                    Err(err) => {
                        let _ = app.emit(
                            "api_stream://event",
                            ApiStreamEventPayload {
                                stream_id: sid_task.clone(),
                                kind: "error".into(),
                                event_name: None,
                                event_id: None,
                                data: err,
                                timestamp_ms: now_epoch_ms(),
                            },
                        );
                        ws_streams_map()
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&sid_task);
                        return;
                    }
                }
            }

            tokio::select! {
                out_cmd = rx.recv() => {
                    let Some(cmd) = out_cmd else { break; };
                    match cmd {
                        WsOutboundCmd::Text(txt) => {
                            let frame = encode_ws_client_frame(0x01, txt.as_bytes(), &mut mask_seed);
                            if stream.write_all(&frame).await.is_err() || stream.flush().await.is_err() {
                                break;
                            }
                        }
                        WsOutboundCmd::Binary(bytes) => {
                            let frame = encode_ws_client_frame(0x02, &bytes, &mut mask_seed);
                            if stream.write_all(&frame).await.is_err() || stream.flush().await.is_err() {
                                break;
                            }
                        }
                        WsOutboundCmd::Close => {
                            let frame = encode_ws_client_frame(0x08, &[], &mut mask_seed);
                            let _ = stream.write_all(&frame).await;
                            let _ = stream.flush().await;
                            break;
                        }
                    }
                }
                read_res = stream.read(&mut read_tmp) => {
                    match read_res {
                        Ok(0) => break,
                        Ok(n) => raw_in.extend_from_slice(&read_tmp[..n]),
                        Err(e) => {
                            let _ = app.emit(
                                "api_stream://event",
                                ApiStreamEventPayload {
                                    stream_id: sid_task.clone(),
                                    kind: "error".into(),
                                    event_name: None,
                                    event_id: None,
                                    data: e.to_string(),
                                    timestamp_ms: now_epoch_ms(),
                                },
                            );
                            break;
                        }
                    }
                }
            }
        }

        ws_streams_map()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&sid_task);
        let _ = app.emit(
            "api_stream://event",
            ApiStreamEventPayload {
                stream_id: sid_task,
                kind: "closed".into(),
                event_name: None,
                event_id: None,
                data: String::new(),
                timestamp_ms: now_epoch_ms(),
            },
        );
    });

    ws_streams_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            sid,
            ActiveWsStream {
                tx,
                abort: task.abort_handle(),
            },
        );
    Ok(())
}

pub fn send_api_ws_message(
    stream_id: &str,
    payload: String,
    encoding: Option<&str>,
) -> Result<(), String> {
    let tx = ws_streams_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(stream_id.trim())
        .map(|s| s.tx.clone())
        .ok_or_else(|| "WebSocket stream is not connected".to_string())?;

    let enc = encoding.unwrap_or("utf-8").trim().to_ascii_lowercase();
    let msg = match enc.as_str() {
        "base64" | "b64" => {
            let clean: String = payload.chars().filter(|c| !c.is_whitespace()).collect();
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(&clean)
                .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(&clean))
                .map_err(|e| format!("Invalid Base64 WebSocket payload: {e}"))?;
            WsOutboundCmd::Binary(bytes)
        }
        "hex" => {
            let clean: String = payload
                .trim()
                .strip_prefix("0x")
                .or_else(|| payload.trim().strip_prefix("0X"))
                .unwrap_or(payload.trim())
                .chars()
                .filter(|c| !c.is_whitespace() && !matches!(*c, ':' | '-'))
                .collect();
            let bytes =
                hex::decode(&clean).map_err(|e| format!("Invalid Hex WebSocket payload: {e}"))?;
            WsOutboundCmd::Binary(bytes)
        }
        _ => WsOutboundCmd::Text(payload),
    };

    tx.send(msg)
        .map_err(|_| "WebSocket stream has already closed".to_string())
}

pub fn stop_api_ws_stream(stream_id: &str) -> Result<(), String> {
    if let Some(active) = ws_streams_map()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(stream_id.trim())
    {
        let _ = active.tx.send(WsOutboundCmd::Close);
        let abort = active.abort;
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(200)).await;
            abort.abort();
        });
    }
    Ok(())
}

// ============================================================================
// 5. CROSS-PROTOCOL E2E SQL ASSERTION (`api_e2e_assert_sql`)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq)]
enum SqlCheckToken {
    Word(String),
    LParen,
    RParen,
    Semicolon,
    Other,
}

fn match_dollar_quote_tag(bytes: &[u8], start: usize) -> Option<usize> {
    if bytes.get(start) != Some(&b'$') {
        return None;
    }
    let mut j = start + 1;
    if j < bytes.len() && bytes[j] == b'$' {
        return Some(2);
    }
    if j < bytes.len() && (bytes[j].is_ascii_alphabetic() || bytes[j] == b'_') {
        j += 1;
        while j < bytes.len() && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_') {
            j += 1;
        }
        if j < bytes.len() && bytes[j] == b'$' {
            return Some(j + 1 - start);
        }
    }
    None
}

fn tokenize_sql_stripping_comments_and_literals(raw: &str) -> Result<Vec<SqlCheckToken>, String> {
    let b = raw.as_bytes();
    let mut i = 0usize;
    let mut tokens = Vec::new();

    while i < b.len() {
        let ch = b[i];
        if ch.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        // Line comment: `-- ...` or `# ...`
        if (ch == b'-' && b.get(i + 1) == Some(&b'-')) || ch == b'#' {
            i += 1;
            while i < b.len() && b[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        // Block comment: `/* ... */` (supports Postgres nested block comments)
        if ch == b'/' && b.get(i + 1) == Some(&b'*') {
            i += 2;
            let mut depth = 1usize;
            while i < b.len() && depth > 0 {
                if b[i] == b'/' && b.get(i + 1) == Some(&b'*') {
                    depth += 1;
                    i += 2;
                } else if b[i] == b'*' && b.get(i + 1) == Some(&b'/') {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
            if depth > 0 {
                return Err("Unterminated SQL block comment".into());
            }
            continue;
        }
        // Quoted strings / identifiers: `'...'`, `"..."`, `` `...` ``
        if matches!(ch, b'\'' | b'"' | b'`') {
            let q = ch;
            i += 1;
            let mut closed = false;
            while i < b.len() {
                if b[i] == b'\\' && q != b'"' {
                    i = (i + 2).min(b.len());
                    continue;
                }
                if b[i] == q {
                    if b.get(i + 1) == Some(&q) {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    closed = true;
                    break;
                }
                i += 1;
            }
            if !closed {
                return Err("Unterminated quoted string or identifier in assertion SQL".into());
            }
            tokens.push(SqlCheckToken::Other);
            continue;
        }
        // Bracket-quoted identifier: `[...]`
        if ch == b'[' {
            i += 1;
            while i < b.len() && b[i] != b']' {
                i += 1;
            }
            if i < b.len() {
                i += 1;
            }
            tokens.push(SqlCheckToken::Other);
            continue;
        }
        // Postgres dollar-quoted string: `$$...$$` or `$tag$...$tag$`
        if ch == b'$' {
            if let Some(tag_len) = match_dollar_quote_tag(b, i) {
                let tag = &b[i..i + tag_len];
                i += tag_len;
                let mut closed = false;
                while i + tag_len <= b.len() {
                    if &b[i..i + tag_len] == tag {
                        i += tag_len;
                        closed = true;
                        break;
                    }
                    i += 1;
                }
                if !closed {
                    return Err("Unterminated dollar-quoted string in assertion SQL".into());
                }
                tokens.push(SqlCheckToken::Other);
                continue;
            }
        }
        if ch == b'(' {
            tokens.push(SqlCheckToken::LParen);
            i += 1;
            continue;
        }
        if ch == b')' {
            tokens.push(SqlCheckToken::RParen);
            i += 1;
            continue;
        }
        if ch == b';' {
            tokens.push(SqlCheckToken::Semicolon);
            i += 1;
            continue;
        }
        if ch.is_ascii_alphabetic() || ch == b'_' {
            let start = i;
            i += 1;
            while i < b.len() && (b[i].is_ascii_alphanumeric() || matches!(b[i], b'_' | b'$')) {
                i += 1;
            }
            tokens.push(SqlCheckToken::Word(
                String::from_utf8_lossy(&b[start..i]).to_ascii_uppercase(),
            ));
            continue;
        }
        i += 1;
        tokens.push(SqlCheckToken::Other);
    }

    Ok(tokens)
}

fn validate_readonly_single_select(raw_sql: &str) -> Result<String, String> {
    let trimmed = raw_sql.trim().trim_end_matches(';').trim();
    if trimmed.is_empty() {
        return Err("Assertion SQL query cannot be empty".into());
    }

    let mut tokens = tokenize_sql_stripping_comments_and_literals(trimmed)?;
    while matches!(tokens.last(), Some(SqlCheckToken::Semicolon)) {
        tokens.pop();
    }
    if tokens.is_empty() {
        return Err("Assertion SQL query cannot be empty".into());
    }

    // Reject any internal semicolon (multi-statement guard)
    if tokens.contains(&SqlCheckToken::Semicolon) {
        return Err("E2E SQL assertion only permits a single read-only SELECT statement".into());
    }

    let first_word = match tokens.first() {
        Some(SqlCheckToken::Word(w)) => w.as_str(),
        _ => {
            return Err("E2E SQL assertion must be a read-only SELECT / WITH query".into());
        }
    };
    if !matches!(first_word, "SELECT" | "WITH" | "SHOW" | "PRAGMA" | "VALUES") {
        return Err("E2E SQL assertion must be a read-only SELECT / WITH query".into());
    }

    // Reject writable CTEs and mutating / locking / DDL keywords anywhere outside strings & comments
    for (idx, tok) in tokens.iter().enumerate() {
        let SqlCheckToken::Word(w) = tok else {
            continue;
        };
        match w.as_str() {
            "DELETE" | "UPDATE" | "INSERT" | "MERGE" | "DROP" | "ALTER" | "CREATE" | "GRANT"
            | "REVOKE" | "EXEC" | "EXECUTE" | "CALL" | "COPY" => {
                return Err(format!(
                    "E2E SQL assertion rejected mutating or locking keyword '{w}' (writable CTEs are forbidden)"
                ));
            }
            // Distinguish `REPLACE(str, a, b)` / `TRUNCATE(num, 2)` scalar calls from DML/DDL `REPLACE INTO ...` / `TRUNCATE TABLE ...`
            "REPLACE" | "TRUNCATE" => {
                let prev_is_lparen = idx > 0 && tokens[idx - 1] == SqlCheckToken::LParen;
                let next_is_lparen = tokens.get(idx + 1) == Some(&SqlCheckToken::LParen);
                if prev_is_lparen || !next_is_lparen {
                    return Err(format!(
                        "E2E SQL assertion rejected mutating keyword '{w}' (writable CTEs are forbidden)"
                    ));
                }
            }
            // Reject `SELECT ... INTO` table creation
            "INTO" => {
                return Err(
                    "E2E SQL assertion rejected 'INTO' clause in read-only query".into(),
                );
            }
            _ => {}
        }
    }

    Ok(trimmed.to_string())
}

pub async fn run_e2e_assert_sql(
    db: &DatabaseHost,
    profile: &ConnectionProfile,
    term_mgr: &Arc<TerminalManager>,
    k8s: &Arc<crate::k8s_host::K8sHost>,
    store: &crate::vault::WorkbenchStore,
    sql: String,
) -> Result<String, String> {
    let clean_sql = validate_readonly_single_select(&sql)?;
    let (sid, owns_session) = match db.find_session_by_profile(&profile.id).await {
        Some(existing) => (existing, false),
        None => {
            let summary = db
                .connect_with_k8s(profile, None, term_mgr, Some(k8s), Some(store))
                .await?;
            (summary.session_id, true)
        }
    };
    let res = db.execute_sql_ex(sid, clean_sql, Some(1), Some(0)).await;
    if owns_session {
        let _ = db.disconnect(sid).await;
    }
    let query_res = res?;
    let Some(first_row) = query_res.rows.first() else {
        return Ok(String::new());
    };
    let Some(first_cell) = first_row.first() else {
        return Ok(String::new());
    };
    if first_cell.kind == 2 {
        Ok("NULL".to_string())
    } else {
        Ok(first_cell.value.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_clean_readonly_select_and_with_queries() {
        assert!(validate_readonly_single_select("SELECT status FROM orders WHERE id = 42;").is_ok());
        assert!(validate_readonly_single_select(
            "/* comment */ -- line\nWITH recent AS (SELECT id, updated_at FROM orders WHERE note = 'WITH d AS (DELETE FROM orders)') SELECT id FROM recent"
        ).is_ok());
        assert!(validate_readonly_single_select(
            "SELECT REPLACE(phone, '-', ''), TRUNCATE(amount, 2) FROM orders WHERE name = 'O''Reilly'"
        ).is_ok());
    }

    #[test]
    fn rejects_writable_ctes_and_multi_statements() {
        for bad in [
            "WITH d AS (DELETE FROM orders WHERE id = 1 RETURNING id) SELECT * FROM d",
            "WITH u AS (UPDATE orders SET status = 'paid' RETURNING id) SELECT * FROM u",
            "WITH i AS (INSERT INTO audit_log(msg) VALUES ('x') RETURNING id) SELECT * FROM i",
            "WITH m AS (MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE) SELECT 1",
            "WITH r AS (REPLACE INTO orders VALUES (1, 'paid')) SELECT 1",
            "WITH t AS (TRUNCATE TABLE orders) SELECT 1",
            "WITH dr AS (DROP TABLE orders) SELECT 1",
            "WITH al AS (ALTER TABLE orders ADD COLUMN x INT) SELECT 1",
            "WITH cr AS (CREATE TABLE evil(x INT)) SELECT 1",
            "WITH a AS (SELECT 1), /* nested /* comment */ */ b AS (/* sneaky */ DELETE FROM orders) SELECT * FROM a",
            "SELECT * FROM orders; DELETE FROM orders",
            "SELECT * FROM orders FOR UPDATE",
        ] {
            assert!(
                validate_readonly_single_select(bad).is_err(),
                "Expected writable/unsafe SQL to be rejected: {bad}"
            );
        }
    }
}
