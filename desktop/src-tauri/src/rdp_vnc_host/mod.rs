//! Remote Desktop Host:
//! - Pure-Rust RFB / VNC 3.8 client with VeNCrypt TLS (`Security Type 19`, `X509VNC (261)` / `X509None (260)` / `X509Plain (262)`),
//!   RFB DES challenge-response auth, and `Raw (0)` + `CopyRect (1)` + `DesktopSize (-223)` 32-bpp streaming.
//! - Dynamic IronRDP bridge (`fastshell_rdp.dll` on Windows / `libfastshell_rdp.dylib` on macOS) with full bidirectional
//!   `CLIPRDR` clipboard (`fs_rdp_clipboard_focus` / `take` / `send_text` / `send_files`), tunneled TLS hostname verification,
//!   and native system RDP quick-launch.


mod rdp_session;
mod vnc_rfb_codec;
mod vnc_session;

pub use rdp_session::FsRdpInput;

use crate::services_host::wrap_tls_stream;
use rdp_session::RdpActiveSession;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::AtomicU64;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use vnc_session::VncActiveSession;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteDesktopEvent {
    pub session_id: u64,
    /// "phase" | "connected" | "rect" | "certChallenge" | "stats" | "clipboard" | "disconnected" | "error"
    pub kind: String,
    pub width: u16,
    pub height: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rect: Option<DesktopRectPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fingerprint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stats: Option<RdpTrafficStats>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RdpTrafficStats {
    pub received_bytes: u64,
    pub sent_bytes: u64,
    pub published_frames: u64,
    pub width: u16,
    pub height: u16,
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

pub struct RemoteDesktopHost {
    vnc_sessions: Mutex<HashMap<u64, VncActiveSession>>,
    rdp_sessions: Mutex<HashMap<u64, RdpActiveSession>>,
    next_id: AtomicU64,
}

impl RemoteDesktopHost {
    pub fn new() -> Self {
        Self {
            vnc_sessions: Mutex::new(HashMap::new()),
            rdp_sessions: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
        }
    }
}

// ============================================================================
// Tunneled RDP Pre-Flight TLS Hostname Verifier (X.224 -> rustls WebPKI)
// ============================================================================

async fn verify_tunneled_rdp_cert(
    dial_host: &str,
    dial_port: u16,
    orig_host: &str,
    ca_pem: &str,
) -> Result<String, String> {
    use sha2::{Digest, Sha256};

    let mut tcp = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        TcpStream::connect((dial_host, dial_port)),
    )
    .await
    .map_err(|_| "Tunneled RDP TLS pre-flight timed out".to_string())?
    .map_err(|e| format!("Tunneled RDP TCP connection failed: {e}"))?;
    let _ = tcp.set_nodelay(true);

    // X.224 Connection Request PDU with RDP Negotiation Request (PROTOCOL_SSL | PROTOCOL_HYBRID | PROTOCOL_HYBRID_EX = 0x0B)
    let x224_req: [u8; 19] = [
        0x03, 0x00, 0x00, 0x13, // TPKT v3, len = 19
        0x0e, // X.224 len = 14
        0xe0, 0x00, 0x00, 0x00, 0x00, 0x00, // CR TPDU
        0x01, 0x00, 0x08, 0x00, // RDP_NEG_REQ (type=1, flags=0, len=8)
        0x0b, 0x00, 0x00, 0x00, // requestedProtocols = SSL (1) | HYBRID (2) | HYBRID_EX (8)
    ];
    tcp.write_all(&x224_req)
        .await
        .map_err(|e| format!("RDP X.224 write failed: {e}"))?;
    tcp.flush().await.map_err(|e| e.to_string())?;

    let mut tpkt_hdr = [0u8; 4];
    tcp.read_exact(&mut tpkt_hdr)
        .await
        .map_err(|e| format!("RDP X.224 confirm read failed: {e}"))?;
    if tpkt_hdr[0] != 3 {
        return Err("Invalid RDP TPKT response header".into());
    }
    let pdu_len = u16::from_be_bytes([tpkt_hdr[2], tpkt_hdr[3]]) as usize;
    if !(11..=256).contains(&pdu_len) {
        return Err("Invalid RDP X.224 confirm length".into());
    }
    let mut x224_body = vec![0u8; pdu_len - 4];
    tcp.read_exact(&mut x224_body)
        .await
        .map_err(|e| format!("RDP X.224 body read failed: {e}"))?;

    // Perform strict WebPKI TLS verification against `orig_host`!
    let mut tls_stream = wrap_tls_stream(tcp, orig_host, ca_pem, false)
        .await
        .map_err(|e| format!("RDP certificate verification failed for '{orig_host}': {e}"))?;

    let leaf = tls_stream
        .get_ref()
        .1
        .peer_certificates()
        .and_then(|chain| chain.first())
        .ok_or_else(|| "RDP server did not present a TLS certificate".to_string())?;
    let digest = Sha256::digest(leaf.as_ref());
    let mut fp = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut fp, "{b:02x}");
    }
    let _ = tls_stream.shutdown().await;
    Ok(fp)
}

/// Computes the bounding box `(x, y, w, h, cropped_rgba)` of pixels changed since `prev_fb`.
/// Returns `None` when the frame is byte-for-byte identical to the previous frame.
fn compute_rdp_dirty_rect(
    cur: &[u8],
    width: u16,
    height: u16,
    prev_fb: &mut Vec<u8>,
    prev_w: &mut u16,
    prev_h: &mut u16,
) -> Option<(u16, u16, u16, u16, Vec<u8>)> {
    let w = width as usize;
    let h = height as usize;
    let expected_len = w.checked_mul(h)?.checked_mul(4)?;
    if cur.len() < expected_len || w == 0 || h == 0 {
        return None;
    }
    let cur = &cur[..expected_len];

    if *prev_w != width || *prev_h != height || prev_fb.len() != expected_len {
        *prev_w = width;
        *prev_h = height;
        prev_fb.clear();
        prev_fb.extend_from_slice(cur);
        return Some((0, 0, width, height, cur.to_vec()));
    }

    let stride = w * 4;
    let mut min_y = h;
    let mut max_y = 0usize;
    let mut min_x = w;
    let mut max_x = 0usize;

    for row in 0..h {
        let row_start = row * stride;
        let row_end = row_start + stride;
        let cur_row = &cur[row_start..row_end];
        let prev_row = &prev_fb[row_start..row_end];
        if cur_row == prev_row {
            continue;
        }
        if row < min_y {
            min_y = row;
        }
        max_y = row;

        // Locate leftmost changed pixel in this row
        let mut left = 0usize;
        while left < min_x && left < w {
            let off = left * 4;
            if cur_row[off..off + 4] != prev_row[off..off + 4] {
                min_x = left;
                break;
            }
            left += 1;
        }
        // Locate rightmost changed pixel in this row
        let mut right = w - 1;
        while right > max_x {
            let off = right * 4;
            if cur_row[off..off + 4] != prev_row[off..off + 4] {
                max_x = right;
                break;
            }
            if right == 0 {
                break;
            }
            right -= 1;
        }
        if min_x > max_x {
            // Ensure single changed pixel inside [min_x..=max_x] updates bounds
            for px in 0..w {
                let off = px * 4;
                if cur_row[off..off + 4] != prev_row[off..off + 4] {
                    min_x = min_x.min(px);
                    max_x = max_x.max(px);
                }
            }
        }
    }

    if min_y > max_y || min_x > max_x {
        return None;
    }

    // Update shadow buffer on dirty rows
    let dirty_bytes_start = min_y * stride;
    let dirty_bytes_end = (max_y + 1) * stride;
    prev_fb[dirty_bytes_start..dirty_bytes_end]
        .copy_from_slice(&cur[dirty_bytes_start..dirty_bytes_end]);

    let dirty_w = max_x - min_x + 1;
    let dirty_h = max_y - min_y + 1;
    if dirty_w == w && dirty_h == h {
        return Some((0, 0, width, height, cur.to_vec()));
    }

    let mut cropped = Vec::with_capacity(dirty_w * dirty_h * 4);
    for row in min_y..=max_y {
        let start = row * stride + min_x * 4;
        let end = start + dirty_w * 4;
        cropped.extend_from_slice(&cur[start..end]);
    }
    Some((
        min_x as u16,
        min_y as u16,
        dirty_w as u16,
        dirty_h as u16,
        cropped,
    ))
}

/// Standard RFB VNC Authentication DES encryptor (with bit-reversed password bytes per RFB 3.8 spec).
fn vnc_des_encrypt_challenge(password: &str, challenge: &[u8; 16]) -> [u8; 16] {
    let mut key = [0u8; 8];
    for (i, &b) in password.as_bytes().iter().take(8).enumerate() {
        key[i] = b.reverse_bits();
    }
    let mut out = [0u8; 16];
    let b0 = des_encrypt_block(key, u64::from_be_bytes(challenge[0..8].try_into().unwrap()));
    let b1 = des_encrypt_block(
        key,
        u64::from_be_bytes(challenge[8..16].try_into().unwrap()),
    );
    out[0..8].copy_from_slice(&b0.to_be_bytes());
    out[8..16].copy_from_slice(&b1.to_be_bytes());
    out
}

fn des_encrypt_block(key_bytes: [u8; 8], block: u64) -> u64 {
    const IP: [u8; 64] = [
        58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4, 62, 54, 46, 38, 30, 22, 14,
        6, 64, 56, 48, 40, 32, 24, 16, 8, 57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11,
        3, 61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
    ];
    const FP: [u8; 64] = [
        40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31, 38, 6, 46, 14, 54, 22, 62,
        30, 37, 5, 45, 13, 53, 21, 61, 29, 36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19,
        59, 27, 34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
    ];
    const PC1: [u8; 56] = [
        57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35, 27, 19, 11, 3,
        60, 52, 44, 36, 63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45,
        37, 29, 21, 13, 5, 28, 20, 12, 4,
    ];
    const PC2: [u8; 48] = [
        14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10, 23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2, 41,
        52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48, 44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
    ];
    const SHIFTS: [u8; 16] = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1];
    const E: [u8; 48] = [
        32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9, 8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17, 16, 17,
        18, 19, 20, 21, 20, 21, 22, 23, 24, 25, 24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
    ];
    const P: [u8; 32] = [
        16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10, 2, 8, 24, 14, 32, 27, 3, 9,
        19, 13, 30, 6, 22, 11, 4, 25,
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
