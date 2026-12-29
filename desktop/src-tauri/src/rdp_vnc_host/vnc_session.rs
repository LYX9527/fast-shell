//! Pure-Rust RFB / VNC 3.8 Session Lifecycle & Input Multiplexer (`RemoteDesktopHost`).

use super::vnc_rfb_codec::{negotiate_vencrypt_tls, read_rfb_reason, read_vnc_server_msg};
use super::{vnc_des_encrypt_challenge, DesktopRectPayload, RemoteDesktopEvent, RemoteDesktopHost};
use crate::services_host::AsyncReadWrite;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tauri::{AppHandle, Emitter};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::mpsc;

enum VncInputCmd {
    Pointer { mask: u8, x: u16, y: u16 },
    Key { down: bool, keysym: u32 },
    CutText(String),
    Close,
}

pub(super) struct VncActiveSession {
    tx: mpsc::Sender<VncInputCmd>,
    _tunnel: Option<EphemeralTunnel>,
}

impl RemoteDesktopHost {
    pub async fn vnc_connect(
        &self,
        profile: &ConnectionProfile,
        term_mgr: &Arc<TerminalManager>,
        app: AppHandle,
    ) -> Result<u64, String> {
        let orig_host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let port = if profile.port == 0 { 5900 } else { profile.port };
        let password = SecretVault::get(&format!("profile:{}:password", profile.id))
            .ok()
            .flatten()
            .unwrap_or_default();
        let has_ssh_tunnel = !profile.ssh_tunnel_profile_id.trim().is_empty();
        let explicit_tls_mode = matches!(profile.tls_mode.as_str(), "verify" | "encryptOnly");
        let requires_tls = match profile.options.get("vncRequiresTLS").map(|s| s.trim()) {
            Some("true" | "1") => true,
            Some("false" | "0") => false,
            _ => {
                if has_ssh_tunnel && !explicit_tls_mode {
                    false
                } else {
                    profile.tls_mode != "plain"
                }
            }
        };
        let skip_verify = profile.tls_mode == "encryptOnly";

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &orig_host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (orig_host.clone(), port)
        };

        let mut tcp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| "VNC connection timed out".to_string())?
        .map_err(|e| format!("VNC connection failed: {e}"))?;
        let _ = tcp.set_nodelay(true);

        // 1. RFB ProtocolVersion handshake (12 bytes: "RFB 003.008\n")
        let mut server_ver = [0u8; 12];
        tcp.read_exact(&mut server_ver)
            .await
            .map_err(|e| format!("VNC handshake failed: {e}"))?;
        if !server_ver.starts_with(b"RFB ") {
            return Err("Remote endpoint is not an RFB/VNC server".into());
        }
        let minor_33 = &server_ver[8..11] == b"003";
        let minor_37 = &server_ver[8..11] == b"007";
        if minor_33 {
            if requires_tls {
                return Err(
                    "VNC TLS Required: 服务端仅支持旧版 RFB 3.3 明文协议，不支持 VeNCrypt TLS 加密，已拒绝降级连接。"
                        .into(),
                );
            }
            tcp.write_all(b"RFB 003.003\n")
                .await
                .map_err(|e| e.to_string())?;
        } else if minor_37 {
            tcp.write_all(b"RFB 003.007\n")
                .await
                .map_err(|e| e.to_string())?;
        } else {
            tcp.write_all(b"RFB 003.008\n")
                .await
                .map_err(|e| e.to_string())?;
        }

        // 2. Security & VeNCrypt TLS Handshake
        let mut stream: Box<dyn AsyncReadWrite> = if minor_33 {
            let mut st = [0u8; 4];
            tcp.read_exact(&mut st).await.map_err(|e| e.to_string())?;
            let sec_type = u32::from_be_bytes(st);
            if sec_type == 0 {
                return Err(read_rfb_reason(&mut tcp).await);
            }
            if sec_type == 2 {
                let mut challenge = [0u8; 16];
                tcp.read_exact(&mut challenge)
                    .await
                    .map_err(|e| e.to_string())?;
                let response = vnc_des_encrypt_challenge(&password, &challenge);
                tcp.write_all(&response).await.map_err(|e| e.to_string())?;
                let mut sec_res = [0u8; 4];
                tcp.read_exact(&mut sec_res)
                    .await
                    .map_err(|e| e.to_string())?;
                if u32::from_be_bytes(sec_res) != 0 {
                    return Err("VNC authentication rejected".into());
                }
            } else if sec_type != 1 {
                return Err(format!("Unsupported RFB 3.3 security type: {sec_type}"));
            }
            Box::new(tcp)
        } else {
            let mut count_buf = [0u8; 1];
            tcp.read_exact(&mut count_buf)
                .await
                .map_err(|e| e.to_string())?;
            if count_buf[0] == 0 {
                return Err(read_rfb_reason(&mut tcp).await);
            }
            let mut types = vec![0u8; count_buf[0] as usize];
            tcp.read_exact(&mut types)
                .await
                .map_err(|e| e.to_string())?;

            if requires_tls {
                if !types.contains(&19) {
                    return Err(format!(
                        "VNC TLS Required: 服务端未启用 VeNCrypt TLS (Security Type 19，服务端仅提供 {:?})，已拒绝明文回退！",
                        types
                    ));
                }
                Box::new(
                    negotiate_vencrypt_tls(
                        tcp,
                        &orig_host,
                        profile.user.trim(),
                        &password,
                        &profile.ca_pem,
                        skip_verify,
                        !minor_37,
                    )
                    .await?,
                )
            } else if !types.contains(&1) && !types.contains(&2) && types.contains(&19) {
                Box::new(
                    negotiate_vencrypt_tls(
                        tcp,
                        &orig_host,
                        profile.user.trim(),
                        &password,
                        &profile.ca_pem,
                        skip_verify,
                        !minor_37,
                    )
                    .await?,
                )
            } else {
                let chosen = if types.contains(&2) && !password.is_empty() {
                    2
                } else if types.contains(&1) {
                    1
                } else if types.contains(&2) {
                    2
                } else {
                    return Err(format!("Unsupported VNC security types: {types:?}"));
                };
                tcp.write_all(&[chosen]).await.map_err(|e| e.to_string())?;
                if chosen == 2 {
                    let mut challenge = [0u8; 16];
                    tcp.read_exact(&mut challenge)
                        .await
                        .map_err(|e| e.to_string())?;
                    let response = vnc_des_encrypt_challenge(&password, &challenge);
                    tcp.write_all(&response).await.map_err(|e| e.to_string())?;
                }
                if !minor_37 || chosen == 2 {
                    let mut sec_res = [0u8; 4];
                    tcp.read_exact(&mut sec_res)
                        .await
                        .map_err(|e| e.to_string())?;
                    if u32::from_be_bytes(sec_res) != 0 {
                        if !minor_37 {
                            let reason = read_rfb_reason(&mut tcp).await;
                            return Err(format!("VNC authentication rejected: {reason}"));
                        }
                        return Err("VNC authentication rejected".into());
                    }
                }
                Box::new(tcp)
            }
        };

        // 3. ClientInit (shared = 1) -> ServerInit
        stream.write_all(&[1]).await.map_err(|e| e.to_string())?;
        stream.flush().await.map_err(|e| e.to_string())?;
        let mut init_hdr = [0u8; 24];
        stream
            .read_exact(&mut init_hdr)
            .await
            .map_err(|e| e.to_string())?;
        let mut fb_width = u16::from_be_bytes([init_hdr[0], init_hdr[1]]);
        let mut fb_height = u16::from_be_bytes([init_hdr[2], init_hdr[3]]);
        if fb_width == 0 || fb_width > 8192 || fb_height == 0 || fb_height > 8192 {
            return Err(format!(
                "Invalid VNC framebuffer dimensions: {fb_width}x{fb_height}"
            ));
        }
        let name_len =
            u32::from_be_bytes([init_hdr[20], init_hdr[21], init_hdr[22], init_hdr[23]]) as usize;
        if name_len > 0 && name_len <= 65536 {
            let mut name_buf = vec![0u8; name_len];
            stream
                .read_exact(&mut name_buf)
                .await
                .map_err(|e| e.to_string())?;
        }

        // Request 32-bpp true-color little-endian RGBX pixel format
        let set_pixel_format: [u8; 20] = [
            0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0,
        ];
        stream
            .write_all(&set_pixel_format)
            .await
            .map_err(|e| e.to_string())?;

        // SetEncodings: ZRLE (16), CopyRect (1), Raw (0), DesktopSize (-223)
        let mut set_encodings = Vec::with_capacity(4 + 16);
        set_encodings.extend_from_slice(&[2, 0, 0, 4]);
        set_encodings.extend_from_slice(&16i32.to_be_bytes());
        set_encodings.extend_from_slice(&1i32.to_be_bytes());
        set_encodings.extend_from_slice(&0i32.to_be_bytes());
        set_encodings.extend_from_slice(&(-223i32).to_be_bytes());
        stream
            .write_all(&set_encodings)
            .await
            .map_err(|e| e.to_string())?;

        // Initial full FramebufferUpdateRequest (incremental = 0)
        let mut req_pkt = [3, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        req_pkt[6..8].copy_from_slice(&fb_width.to_be_bytes());
        req_pkt[8..10].copy_from_slice(&fb_height.to_be_bytes());
        stream
            .write_all(&req_pkt)
            .await
            .map_err(|e| e.to_string())?;
        stream.flush().await.map_err(|e| e.to_string())?;

        let session_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let _ = app.emit(
            "remote_desktop://event",
            RemoteDesktopEvent {
                session_id,
                kind: "connected".into(),
                width: fb_width,
                height: fb_height,
                rect: None,
                message: None,
                fingerprint: None,
                stats: None,
            },
        );

        let (tx, mut rx) = mpsc::channel::<VncInputCmd>(128);
        tokio::spawn(async move {
            let b64 = base64::engine::general_purpose::STANDARD;
            let mut shadow_fb = vec![255u8; (fb_width as usize) * (fb_height as usize) * 4];
            let mut zrle_zlib = flate2::Decompress::new(true);
            let mut poll_tick = tokio::time::interval(std::time::Duration::from_millis(45));
            loop {
                tokio::select! {
                    _ = poll_tick.tick() => {
                        let mut inc = [3, 1, 0, 0, 0, 0, 0, 0, 0, 0];
                        inc[6..8].copy_from_slice(&fb_width.to_be_bytes());
                        inc[8..10].copy_from_slice(&fb_height.to_be_bytes());
                        if stream.write_all(&inc).await.is_err() || stream.flush().await.is_err() {
                            break;
                        }
                    }
                    cmd = rx.recv() => {
                        let Some(cmd) = cmd else { break; };
                        match cmd {
                            VncInputCmd::Pointer { mask, x, y } => {
                                let mut p = [5, mask, 0, 0, 0, 0];
                                p[2..4].copy_from_slice(&x.to_be_bytes());
                                p[4..6].copy_from_slice(&y.to_be_bytes());
                                if stream.write_all(&p).await.is_err() || stream.flush().await.is_err() {
                                    break;
                                }
                            }
                            VncInputCmd::Key { down, keysym } => {
                                let mut k = [4, u8::from(down), 0, 0, 0, 0, 0, 0];
                                k[4..8].copy_from_slice(&keysym.to_be_bytes());
                                if stream.write_all(&k).await.is_err() || stream.flush().await.is_err() {
                                    break;
                                }
                            }
                            VncInputCmd::CutText(text) => {
                                let normalized = text.replace("\r\n", "\n");
                                let bytes = normalized.as_bytes();
                                if bytes.len() <= 2 * 1024 * 1024 {
                                    let mut pkt = Vec::with_capacity(8 + bytes.len());
                                    pkt.extend_from_slice(&[6, 0, 0, 0]);
                                    pkt.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
                                    pkt.extend_from_slice(bytes);
                                    if stream.write_all(&pkt).await.is_err() || stream.flush().await.is_err() {
                                        break;
                                    }
                                }
                            }
                            VncInputCmd::Close => break,
                        }
                    }
                    msg_res = read_vnc_server_msg(&mut stream, &mut fb_width, &mut fb_height, &mut shadow_fb, &mut zrle_zlib) => {
                        match msg_res {
                            Ok(outcome) => {
                                if outcome.resized {
                                    let _ = app.emit(
                                        "remote_desktop://event",
                                        RemoteDesktopEvent {
                                            session_id,
                                            kind: "connected".into(),
                                            width: fb_width,
                                            height: fb_height,
                                            rect: None,
                                            message: None,
                                            fingerprint: None,
                                            stats: None,
                                        },
                                    );
                                    let mut full_req = [3, 0, 0, 0, 0, 0, 0, 0, 0, 0];
                                    full_req[6..8].copy_from_slice(&fb_width.to_be_bytes());
                                    full_req[8..10].copy_from_slice(&fb_height.to_be_bytes());
                                    let _ = stream.write_all(&full_req).await;
                                    let _ = stream.flush().await;
                                }
                                if let Some(clip_txt) = outcome.cut_text {
                                    let _ = app.emit(
                                        "remote_desktop://event",
                                        RemoteDesktopEvent {
                                            session_id,
                                            kind: "clipboard".into(),
                                            width: fb_width,
                                            height: fb_height,
                                            rect: None,
                                            message: Some(clip_txt),
                                            fingerprint: None,
                                            stats: None,
                                        },
                                    );
                                }
                                for (x, y, w, h, rgba) in outcome.rects {
                                    let _ = app.emit(
                                        "remote_desktop://event",
                                        RemoteDesktopEvent {
                                            session_id,
                                            kind: "rect".into(),
                                            width: fb_width,
                                            height: fb_height,
                                            rect: Some(DesktopRectPayload {
                                                x,
                                                y,
                                                w,
                                                h,
                                                rgba_base64: b64.encode(&rgba),
                                            }),
                                            message: None,
                                            fingerprint: None,
                                            stats: None,
                                        },
                                    );
                                }
                            }
                            Err(_) => break,
                        }
                    }
                }
            }
            let _ = app.emit(
                "remote_desktop://event",
                RemoteDesktopEvent {
                    session_id,
                    kind: "disconnected".into(),
                    width: fb_width,
                    height: fb_height,
                    rect: None,
                    message: None,
                    fingerprint: None,
                    stats: None,
                },
            );
        });

        self.vnc_sessions.lock().await.insert(
            session_id,
            VncActiveSession {
                tx,
                _tunnel: tunnel,
            },
        );
        Ok(session_id)
    }

    pub async fn vnc_pointer(
        &self,
        session_id: u64,
        mask: u8,
        x: u16,
        y: u16,
    ) -> Result<(), String> {
        let tx = self
            .vnc_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("VNC session not connected")?;
        tx.send(VncInputCmd::Pointer { mask, x, y })
            .await
            .map_err(|_| "VNC session closed".into())
    }

    pub async fn vnc_key(&self, session_id: u64, down: bool, keysym: u32) -> Result<(), String> {
        let tx = self
            .vnc_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("VNC session not connected")?;
        tx.send(VncInputCmd::Key { down, keysym })
            .await
            .map_err(|_| "VNC session closed".into())
    }

    pub async fn vnc_clipboard_send(&self, session_id: u64, text: String) -> Result<(), String> {
        let tx = self
            .vnc_sessions
            .lock()
            .await
            .get(&session_id)
            .map(|s| s.tx.clone())
            .ok_or("VNC session not connected")?;
        tx.send(VncInputCmd::CutText(text))
            .await
            .map_err(|_| "VNC session closed".into())
    }

    pub async fn vnc_disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(s) = self.vnc_sessions.lock().await.remove(&session_id) {
            let _ = s.tx.send(VncInputCmd::Close).await;
        }
        Ok(())
    }
}
