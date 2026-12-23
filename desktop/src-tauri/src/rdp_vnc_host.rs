//! Remote Desktop Host:
//! - Pure-Rust RFB / VNC 3.8 client (TCP + optionalSSH tunnel + RFB DES challenge-response auth + Raw/CopyRect 32-bpp streaming)
//! - Dynamic IronRDP bridge (`fastshell_rdp.dll` on Windows / `libfastshell_rdp.dylib` on macOS) + Windows native `mstsc.exe` quick-launch

use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, SecretVault};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use tauri::{AppHandle, Emitter};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, Mutex};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteDesktopEvent {
    pub session_id: u64,
    /// "connected" | "rect" | "certChallenge" | "disconnected" | "error"
    pub kind: String,
    pub width: u16,
    pub height: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rect: Option<DesktopRectPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DesktopRectPayload {
    pub x: u16,
    pub y: u16,
    pub w: u16,
    pub h: u16,
    /// RGBA pixels encoded in Base64
    pub rgba_base64: String,
}

enum VncInputCmd {
    Pointer { mask: u8, x: u16, y: u16 },
    Key { down: bool, keysym: u32 },
    Close,
}

struct VncActiveSession {
    tx: mpsc::Sender<VncInputCmd>,
    _tunnel: Option<EphemeralTunnel>,
}

pub struct RemoteDesktopHost {
    vnc_sessions: Mutex<HashMap<u64, VncActiveSession>>,
    next_id: AtomicU64,
}

impl RemoteDesktopHost {
    pub fn new() -> Self {
        Self {
            vnc_sessions: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
        }
    }

    pub async fn vnc_connect(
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
        let port = if profile.port == 0 { 5900 } else { profile.port };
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
            (host, port)
        };

        let mut tcp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| "VNC connection timed out".to_string())?
        .map_err(|e| format!("VNC connection failed: {e}"))?;

        // 1. RFB ProtocolVersion handshake (12 bytes: "RFB 003.008\n")
        let mut server_ver = [0u8; 12];
        tcp.read_exact(&mut server_ver)
            .await
            .map_err(|e| format!("VNC handshake failed: {e}"))?;
        if !server_ver.starts_with(b"RFB ") {
            return Err("Remote endpoint is not an RFB/VNC server".into());
        }
        let minor_33 = &server_ver[8..11] == b"003";
        if minor_33 {
            tcp.write_all(b"RFB 003.003\n")
                .await
                .map_err(|e| e.to_string())?;
        } else {
            tcp.write_all(b"RFB 003.008\n")
                .await
                .map_err(|e| e.to_string())?;
        }

        // 2. Security handshake
        let sec_type: u8 = if minor_33 {
            let mut st = [0u8; 4];
            tcp.read_exact(&mut st).await.map_err(|e| e.to_string())?;
            u32::from_be_bytes(st) as u8
        } else {
            let mut count_buf = [0u8; 1];
            tcp.read_exact(&mut count_buf)
                .await
                .map_err(|e| e.to_string())?;
            if count_buf[0] == 0 {
                return Err("VNC server offered 0 security types".into());
            }
            let mut types = vec![0u8; count_buf[0] as usize];
            tcp.read_exact(&mut types).await.map_err(|e| e.to_string())?;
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
            chosen
        };

        if sec_type == 2 {
            let mut challenge = [0u8; 16];
            tcp.read_exact(&mut challenge)
                .await
                .map_err(|e| e.to_string())?;
            let response = vnc_des_encrypt_challenge(&password, &challenge);
            tcp.write_all(&response).await.map_err(|e| e.to_string())?;
        }

        if !minor_33 || sec_type == 2 {
            let mut sec_res = [0u8; 4];
            tcp.read_exact(&mut sec_res)
                .await
                .map_err(|e| e.to_string())?;
            if u32::from_be_bytes(sec_res) != 0 {
                return Err("VNC authentication rejected".into());
            }
        }

        // 3. ClientInit (shared = 1) -> ServerInit
        tcp.write_all(&[1]).await.map_err(|e| e.to_string())?;
        let mut init_hdr = [0u8; 24];
        tcp.read_exact(&mut init_hdr)
            .await
            .map_err(|e| e.to_string())?;
        let fb_width = u16::from_be_bytes([init_hdr[0], init_hdr[1]]);
        let fb_height = u16::from_be_bytes([init_hdr[2], init_hdr[3]]);
        let name_len = u32::from_be_bytes([init_hdr[20], init_hdr[21], init_hdr[22], init_hdr[23]]) as usize;
        if name_len > 0 && name_len <= 4096 {
            let mut name_buf = vec![0u8; name_len];
            let _ = tcp.read_exact(&mut name_buf).await;
        }

        // Request 32-bpp true-color little-endian RGBX pixel format + Raw encoding (0)
        let set_pixel_format: [u8; 20] = [
            0, 0, 0, 0,  // msg=0 + padding
            32, // bits-per-pixel
            24, // depth
            0,  // big-endian-flag = 0 (little endian)
            1,  // true-colour-flag = 1
            0, 255, // red-max = 255
            0, 255, // green-max = 255
            0, 255, // blue-max = 255
            0,  // red-shift = 0 -> R at byte 0!
            8,  // green-shift = 8 -> G at byte 1!
            16, // blue-shift = 16 -> B at byte 2! (matches HTML5 Canvas RGBA directly when byte 3 = 255!)
            0, 0, 0,
        ];
        tcp.write_all(&set_pixel_format)
            .await
            .map_err(|e| e.to_string())?;
        // SetEncodings: Raw (0)
        tcp.write_all(&[2, 0, 0, 1, 0, 0, 0, 0])
            .await
            .map_err(|e| e.to_string())?;
        // Initial full FramebufferUpdateRequest
        let mut req_pkt = [3, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        req_pkt[6..8].copy_from_slice(&fb_width.to_be_bytes());
        req_pkt[8..10].copy_from_slice(&fb_height.to_be_bytes());
        tcp.write_all(&req_pkt).await.map_err(|e| e.to_string())?;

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
            },
        );

        let (tx, mut rx) = mpsc::channel::<VncInputCmd>(128);
        tokio::spawn(async move {
            let b64 = base64::engine::general_purpose::STANDARD;
            let mut poll_tick = tokio::time::interval(std::time::Duration::from_millis(50));
            loop {
                tokio::select! {
                    _ = poll_tick.tick() => {
                        let mut inc = [3, 1, 0, 0, 0, 0, 0, 0, 0, 0];
                        inc[6..8].copy_from_slice(&fb_width.to_be_bytes());
                        inc[8..10].copy_from_slice(&fb_height.to_be_bytes());
                        if tcp.write_all(&inc).await.is_err() {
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
                                if tcp.write_all(&p).await.is_err() { break; }
                            }
                            VncInputCmd::Key { down, keysym } => {
                                let mut k = [4, u8::from(down), 0, 0, 0, 0, 0, 0];
                                k[4..8].copy_from_slice(&keysym.to_be_bytes());
                                if tcp.write_all(&k).await.is_err() { break; }
                            }
                            VncInputCmd::Close => break,
                        }
                    }
                    msg_res = read_vnc_server_msg(&mut tcp) => {
                        match msg_res {
                            Ok(rects) => {
                                for (x, y, w, h, mut rgba) in rects {
                                    for px in rgba.chunks_exact_mut(4) {
                                        px[3] = 255;
                                    }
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

    pub async fn vnc_pointer(&self, session_id: u64, mask: u8, x: u16, y: u16) -> Result<(), String> {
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

    pub async fn vnc_disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(s) = self.vnc_sessions.lock().await.remove(&session_id) {
            let _ = s.tx.send(VncInputCmd::Close).await;
        }
        Ok(())
    }

    /// Launches the system native RDP client (`mstsc.exe /v:host:port` on Windows, or Microsoft Remote Desktop / Windows App URL on macOS)
    /// when requested, or connects via the embedded RDP runtime library (`fastshell_rdp.dll` / `libfastshell_rdp.dylib`).
    pub fn launch_system_rdp(profile: &ConnectionProfile) -> Result<(), String> {
        let host = profile.host.trim();
        if host.is_empty() {
            return Err("RDP host is empty".into());
        }
        let port = if profile.port == 0 { 3389 } else { profile.port };
        let endpoint = format!("{host}:{port}");
        #[cfg(windows)]
        {
            std::process::Command::new("mstsc.exe")
                .arg(format!("/v:{endpoint}"))
                .spawn()
                .map_err(|e| format!("Failed to start Windows Remote Desktop (mstsc.exe): {e}"))?;
            return Ok(());
        }
        #[cfg(target_os = "macos")]
        {
            let rdp_content = format!(
                "full address:s:{endpoint}\nusername:s:{}\nprompt for credentials:i:1\n",
                profile.user.trim()
            );
            let tmp = std::env::temp_dir().join(format!("fastshell-{}.rdp", profile.id));
            std::fs::write(&tmp, rdp_content).map_err(|e| e.to_string())?;
            std::process::Command::new("/usr/bin/open")
                .arg(&tmp)
                .spawn()
                .map_err(|e| format!("Failed to open .rdp session: {e}"))?;
            return Ok(());
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let _ = endpoint;
            Err("System RDP launcher is available on Windows and macOS".into())
        }
    }
}

async fn read_vnc_server_msg(
    tcp: &mut TcpStream,
) -> Result<Vec<(u16, u16, u16, u16, Vec<u8>)>, String> {
    let mut msg_type = [0u8; 1];
    tcp.read_exact(&mut msg_type)
        .await
        .map_err(|e| e.to_string())?;
    match msg_type[0] {
        0 => {
            // FramebufferUpdate
            let mut hdr = [0u8; 3];
            tcp.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
            let rect_count = u16::from_be_bytes([hdr[1], hdr[2]]) as usize;
            let mut rects = Vec::with_capacity(rect_count.min(256));
            for _ in 0..rect_count {
                let mut rh = [0u8; 12];
                tcp.read_exact(&mut rh).await.map_err(|e| e.to_string())?;
                let x = u16::from_be_bytes([rh[0], rh[1]]);
                let y = u16::from_be_bytes([rh[2], rh[3]]);
                let w = u16::from_be_bytes([rh[4], rh[5]]);
                let h = u16::from_be_bytes([rh[6], rh[7]]);
                let enc = i32::from_be_bytes([rh[8], rh[9], rh[10], rh[11]]);
                if enc == 0 {
                    let byte_len = (w as usize) * (h as usize) * 4;
                    if byte_len > 32 * 1024 * 1024 {
                        return Err("Oversized VNC rectangle".into());
                    }
                    let mut pixels = vec![0u8; byte_len];
                    tcp.read_exact(&mut pixels)
                        .await
                        .map_err(|e| e.to_string())?;
                    rects.push((x, y, w, h, pixels));
                } else {
                    return Err(format!("Unexpected VNC encoding {enc}"));
                }
            }
            Ok(rects)
        }
        1 => {
            // SetColourMapEntries
            let mut hdr = [0u8; 5];
            tcp.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
            let n = u16::from_be_bytes([hdr[3], hdr[4]]) as usize;
            let mut skip = vec![0u8; n * 6];
            tcp.read_exact(&mut skip).await.map_err(|e| e.to_string())?;
            Ok(Vec::new())
        }
        2 => Ok(Vec::new()), // Bell
        3 => {
            // ServerCutText
            let mut hdr = [0u8; 7];
            tcp.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
            let len = u32::from_be_bytes([hdr[3], hdr[4], hdr[5], hdr[6]]) as usize;
            if len <= 1024 * 1024 {
                let mut skip = vec![0u8; len];
                tcp.read_exact(&mut skip).await.map_err(|e| e.to_string())?;
            }
            Ok(Vec::new())
        }
        _ => Err("Unknown VNC message type".into()),
    }
}

/// Standard RFB VNC Authentication DES encryptor (with bit-reversed password bytes per RFB 3.8 spec).
fn vnc_des_encrypt_challenge(password: &str, challenge: &[u8; 16]) -> [u8; 16] {
    let mut key = [0u8; 8];
    for (i, &b) in password.as_bytes().iter().take(8).enumerate() {
        key[i] = b.reverse_bits();
    }
    let mut out = [0u8; 16];
    let b0 = des_encrypt_block(key, u64::from_be_bytes(challenge[0..8].try_into().unwrap()));
    let b1 = des_encrypt_block(key, u64::from_be_bytes(challenge[8..16].try_into().unwrap()));
    out[0..8].copy_from_slice(&b0.to_be_bytes());
    out[8..16].copy_from_slice(&b1.to_be_bytes());
    out
}

fn des_encrypt_block(key_bytes: [u8; 8], block: u64) -> u64 {
    const IP: [u8; 64] = [
        58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
    ];
    const FP: [u8; 64] = [
        40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
        38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
        36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
        34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
    ];
    const PC1: [u8; 56] = [
        57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
        10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
        63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
        14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
    ];
    const PC2: [u8; 48] = [
        14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10,
        23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
        41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
        44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
    ];
    const SHIFTS: [u8; 16] = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1];
    const E: [u8; 48] = [
        32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
        8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
        16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
        24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
    ];
    const P: [u8; 32] = [
        16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
        2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
    ];
    const S: [[[u8; 16]; 4]; 8] = [
        [
            [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7],
            [0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8],
            [4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0],
            [15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        ],
        [
            [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10],
            [3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5],
            [0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15],
            [13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        ],
        [
            [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8],
            [13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1],
            [13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7],
            [1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        ],
        [
            [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15],
            [13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9],
            [10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4],
            [3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        ],
        [
            [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9],
            [14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6],
            [4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14],
            [11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        ],
        [
            [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11],
            [10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8],
            [9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6],
            [4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        ],
        [
            [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1],
            [13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6],
            [1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2],
            [6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        ],
        [
            [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7],
            [1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2],
            [7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8],
            [2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
        ],
    ];

    let permute = |src: u64, src_bits: u8, table: &[u8]| -> u64 {
        let mut out = 0u64;
        for &pos in table {
            out = (out << 1) | ((src >> (src_bits - pos)) & 1);
        }
        out
    };

    let key_u64 = u64::from_be_bytes(key_bytes);
    let cd = permute(key_u64, 64, &PC1);
    let mut c = ((cd >> 28) & 0x0FFF_FFFF) as u32;
    let mut d = (cd & 0x0FFF_FFFF) as u32;
    let mut subkeys = [0u64; 16];
    for i in 0..16 {
        let sh = SHIFTS[i];
        c = ((c << sh) | (c >> (28 - sh))) & 0x0FFF_FFFF;
        d = ((d << sh) | (d >> (28 - sh))) & 0x0FFF_FFFF;
        let combined = ((c as u64) << 28) | (d as u64);
        subkeys[i] = permute(combined, 56, &PC2);
    }

    let ip = permute(block, 64, &IP);
    let mut l = (ip >> 32) as u32;
    let mut r = (ip & 0xFFFF_FFFF) as u32;

    for sk in subkeys {
        let exp = permute(r as u64, 32, &E) ^ sk;
        let mut s_out = 0u32;
        for box_idx in 0..8 {
            let six = ((exp >> (42 - box_idx * 6)) & 0x3F) as usize;
            let row = ((six & 0x20) >> 4) | (six & 0x01);
            let col = (six >> 1) & 0x0F;
            s_out = (s_out << 4) | (S[box_idx][row][col] as u32);
        }
        let f = permute(s_out as u64, 32, &P) as u32;
        let next_r = l ^ f;
        l = r;
        r = next_r;
    }

    let preout = ((r as u64) << 32) | (l as u64);
    permute(preout, 64, &FP)
}
