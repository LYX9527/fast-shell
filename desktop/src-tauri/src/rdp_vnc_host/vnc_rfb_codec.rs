//! VeNCrypt (`Security Type 19`) TLS Handshake & RFB Framebuffer Decoders (`Raw`, `CopyRect`, `ZRLE`).

use super::vnc_des_encrypt_challenge;
use crate::services_host::{wrap_tls_stream, AsyncReadWrite};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const VENCRYPT_TLS_NONE: u32 = 257;
const VENCRYPT_TLS_VNC: u32 = 258;
const VENCRYPT_TLS_PLAIN: u32 = 259;
const VENCRYPT_X509_NONE: u32 = 260;
const VENCRYPT_X509_VNC: u32 = 261;
const VENCRYPT_X509_PLAIN: u32 = 262;

pub(super) async fn read_rfb_reason<S: AsyncReadExt + Unpin>(stream: &mut S) -> String {
    let mut len_buf = [0u8; 4];
    if stream.read_exact(&mut len_buf).await.is_err() {
        return "VNC server closed connection".into();
    }
    let len = (u32::from_be_bytes(len_buf) as usize).min(4096);
    let mut msg = vec![0u8; len];
    if stream.read_exact(&mut msg).await.is_err() {
        return "VNC handshake rejected".into();
    }
    String::from_utf8_lossy(&msg).trim().to_string()
}

pub(super) async fn negotiate_vencrypt_tls(
    mut tcp: TcpStream,
    orig_host: &str,
    username: &str,
    password: &str,
    ca_pem: &str,
    skip_verify: bool,
    read_security_result_on_none: bool,
) -> Result<tokio_rustls::client::TlsStream<TcpStream>, String> {
    // Select Security Type 19 (VeNCrypt)
    tcp.write_all(&[19]).await.map_err(|e| e.to_string())?;
    tcp.flush().await.map_err(|e| e.to_string())?;

    // Server sends 2-byte VeNCrypt version (e.g. 0, 2)
    let mut srv_ver = [0u8; 2];
    tcp.read_exact(&mut srv_ver)
        .await
        .map_err(|e| format!("VeNCrypt version read failed: {e}"))?;
    if (srv_ver[0], srv_ver[1]) < (0, 2) {
        return Err(format!(
            "Unsupported VeNCrypt server version {}.{}",
            srv_ver[0], srv_ver[1]
        ));
    }

    // Client requests VeNCrypt 0.2
    tcp.write_all(&[0, 2]).await.map_err(|e| e.to_string())?;
    tcp.flush().await.map_err(|e| e.to_string())?;

    let mut ver_ack = [0u8; 1];
    tcp.read_exact(&mut ver_ack)
        .await
        .map_err(|e| e.to_string())?;
    if ver_ack[0] != 0 {
        return Err("VNC server rejected VeNCrypt 0.2 negotiation".into());
    }

    let mut sub_count_buf = [0u8; 1];
    tcp.read_exact(&mut sub_count_buf)
        .await
        .map_err(|e| e.to_string())?;
    let sub_count = sub_count_buf[0] as usize;
    if sub_count == 0 {
        return Err("VeNCrypt server offered 0 authentication subtypes".into());
    }
    let mut raw_subs = vec![0u8; sub_count * 4];
    tcp.read_exact(&mut raw_subs)
        .await
        .map_err(|e| e.to_string())?;
    let subtypes: Vec<u32> = raw_subs
        .chunks_exact(4)
        .map(|c| u32::from_be_bytes([c[0], c[1], c[2], c[3]]))
        .collect();

    let preferred: &[u32] = if !password.is_empty() {
        if skip_verify {
            &[
                VENCRYPT_X509_VNC,
                VENCRYPT_X509_PLAIN,
                VENCRYPT_TLS_VNC,
                VENCRYPT_TLS_PLAIN,
                VENCRYPT_X509_NONE,
                VENCRYPT_TLS_NONE,
            ]
        } else {
            &[VENCRYPT_X509_VNC, VENCRYPT_X509_PLAIN, VENCRYPT_X509_NONE]
        }
    } else if skip_verify {
        &[
            VENCRYPT_X509_NONE,
            VENCRYPT_TLS_NONE,
            VENCRYPT_X509_VNC,
            VENCRYPT_TLS_VNC,
            VENCRYPT_X509_PLAIN,
        ]
    } else {
        &[VENCRYPT_X509_NONE, VENCRYPT_X509_VNC, VENCRYPT_X509_PLAIN]
    };

    let chosen_sub = preferred
        .iter()
        .copied()
        .find(|cand| subtypes.contains(cand))
        .ok_or_else(|| {
            format!(
                "VeNCrypt TLS 握手失败：服务端提供的子类型 {:?} 不包含受支持的 X.509 TLS 认证模式 (260/261/262)。",
                subtypes
            )
        })?;

    tcp.write_all(&chosen_sub.to_be_bytes())
        .await
        .map_err(|e| e.to_string())?;
    tcp.flush().await.map_err(|e| e.to_string())?;

    let mut sub_ack = [0u8; 1];
    tcp.read_exact(&mut sub_ack)
        .await
        .map_err(|e| e.to_string())?;
    if sub_ack[0] != 1 {
        return Err(format!(
            "VeNCrypt server rejected subtype {chosen_sub} (ack={})",
            sub_ack[0]
        ));
    }

    // Upgrade TCP socket to TLS 1.2/1.3 using rustls!
    let effective_skip = skip_verify
        || matches!(
            chosen_sub,
            VENCRYPT_TLS_NONE | VENCRYPT_TLS_VNC | VENCRYPT_TLS_PLAIN
        );
    let mut tls = wrap_tls_stream(tcp, orig_host, ca_pem, effective_skip).await?;

    // Perform inner VeNCrypt sub-authentication over the encrypted TLS stream
    match chosen_sub {
        VENCRYPT_X509_VNC | VENCRYPT_TLS_VNC => {
            let mut challenge = [0u8; 16];
            tls.read_exact(&mut challenge)
                .await
                .map_err(|e| format!("VeNCrypt DES challenge read failed: {e}"))?;
            let response = vnc_des_encrypt_challenge(password, &challenge);
            tls.write_all(&response).await.map_err(|e| e.to_string())?;
            tls.flush().await.map_err(|e| e.to_string())?;
        }
        VENCRYPT_X509_PLAIN | VENCRYPT_TLS_PLAIN => {
            let u = username.as_bytes();
            let p = password.as_bytes();
            let mut plain_pkt = Vec::with_capacity(8 + u.len() + p.len());
            plain_pkt.extend_from_slice(&(u.len() as u32).to_be_bytes());
            plain_pkt.extend_from_slice(&(p.len() as u32).to_be_bytes());
            plain_pkt.extend_from_slice(u);
            plain_pkt.extend_from_slice(p);
            tls.write_all(&plain_pkt).await.map_err(|e| e.to_string())?;
            tls.flush().await.map_err(|e| e.to_string())?;
        }
        VENCRYPT_X509_NONE | VENCRYPT_TLS_NONE => {}
        _ => unreachable!(),
    }

    if read_security_result_on_none
        || !matches!(chosen_sub, VENCRYPT_X509_NONE | VENCRYPT_TLS_NONE)
    {
        let mut sec_res = [0u8; 4];
        tls.read_exact(&mut sec_res)
            .await
            .map_err(|e| format!("VeNCrypt SecurityResult read failed: {e}"))?;
        if u32::from_be_bytes(sec_res) != 0 {
            let reason = read_rfb_reason(&mut tls).await;
            return Err(format!("VeNCrypt authentication rejected: {reason}"));
        }
    }

    Ok(tls)
}

#[derive(Default)]
pub(super) struct VncFrameMsgOutcome {
    pub rects: Vec<(u16, u16, u16, u16, Vec<u8>)>,
    pub resized: bool,
    pub cut_text: Option<String>,
}

#[allow(clippy::too_many_arguments)]
fn blit_into_shadow_fb(
    shadow_fb: &mut [u8],
    fb_w: u16,
    fb_h: u16,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    pixels: &[u8],
) {
    let fw = fb_w as usize;
    let fh = fb_h as usize;
    let rx = x as usize;
    let ry = y as usize;
    let rw = w as usize;
    let rh = h as usize;
    if rx >= fw || ry >= fh || rw == 0 || rh == 0 {
        return;
    }
    let copy_w = rw.min(fw - rx);
    let copy_h = rh.min(fh - ry);
    for row in 0..copy_h {
        let src_start = row * rw * 4;
        let src_end = src_start + copy_w * 4;
        let dst_start = ((ry + row) * fw + rx) * 4;
        let dst_end = dst_start + copy_w * 4;
        if src_end <= pixels.len() && dst_end <= shadow_fb.len() {
            shadow_fb[dst_start..dst_end].copy_from_slice(&pixels[src_start..src_end]);
        }
    }
}

fn extract_copyrect_from_shadow_fb(
    shadow_fb: &[u8],
    fb_w: u16,
    fb_h: u16,
    src_x: u16,
    src_y: u16,
    w: u16,
    h: u16,
) -> Vec<u8> {
    let fw = fb_w as usize;
    let fh = fb_h as usize;
    let rw = w as usize;
    let rh = h as usize;
    let sx = src_x as usize;
    let sy = src_y as usize;
    let mut out = vec![255u8; rw * rh * 4];
    if sx >= fw || sy >= fh || rw == 0 || rh == 0 {
        return out;
    }
    let copy_w = rw.min(fw - sx);
    let copy_h = rh.min(fh - sy);
    for row in 0..copy_h {
        let src_start = ((sy + row) * fw + sx) * 4;
        let src_end = src_start + copy_w * 4;
        let dst_start = row * rw * 4;
        let dst_end = dst_start + copy_w * 4;
        if src_end <= shadow_fb.len() && dst_end <= out.len() {
            out[dst_start..dst_end].copy_from_slice(&shadow_fb[src_start..src_end]);
        }
    }
    out
}

fn decompress_zrle_chunk(
    zlib: &mut flate2::Decompress,
    compressed: &[u8],
    max_uncompressed: usize,
) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(compressed.len().saturating_mul(4).min(max_uncompressed));
    let mut in_pos = 0usize;
    let mut chunk = [0u8; 32 * 1024];

    loop {
        let before_in = zlib.total_in();
        let before_out = zlib.total_out();
        let status = zlib
            .decompress(
                &compressed[in_pos..],
                &mut chunk,
                flate2::FlushDecompress::Sync,
            )
            .map_err(|e| format!("VNC ZRLE zlib decompression error: {e}"))?;
        let consumed = (zlib.total_in() - before_in) as usize;
        let produced = (zlib.total_out() - before_out) as usize;
        in_pos += consumed;
        if produced > 0 {
            if out.len() + produced > max_uncompressed {
                return Err("Oversized decompressed VNC ZRLE payload".into());
            }
            out.extend_from_slice(&chunk[..produced]);
        }
        if matches!(status, flate2::Status::StreamEnd)
            || (in_pos >= compressed.len() && produced < chunk.len())
            || (consumed == 0 && produced == 0)
        {
            break;
        }
    }
    Ok(out)
}

/// Decodes an RFC 6143 Section 7.7.6 ZRLE rectangle (64x64 tiles, 3-byte little-endian `[R, G, B]` CPIXEL)
/// into a `w * h * 4` RGBA buffer.
fn decode_zrle_rect(raw: &[u8], w: u16, h: u16) -> Result<Vec<u8>, String> {
    let rect_w = w as usize;
    let rect_h = h as usize;
    if rect_w == 0 || rect_h == 0 {
        return Ok(Vec::new());
    }
    let mut rect_rgba = vec![255u8; rect_w * rect_h * 4];
    let mut pos = 0usize;

    let read_u8 = |buf: &[u8], p: &mut usize| -> Result<u8, String> {
        if *p >= buf.len() {
            return Err("Truncated VNC ZRLE tile stream".into());
        }
        let b = buf[*p];
        *p += 1;
        Ok(b)
    };
    let read_cpixel = |buf: &[u8], p: &mut usize| -> Result<[u8; 4], String> {
        if *p + 3 > buf.len() {
            return Err("Truncated VNC ZRLE CPIXEL".into());
        }
        let px = [buf[*p], buf[*p + 1], buf[*p + 2], 255];
        *p += 3;
        Ok(px)
    };
    let write_tile_px =
        |dst: &mut [u8], tx: usize, ty: usize, idx: usize, tw: usize, px: [u8; 4]| {
            let lx = idx % tw;
            let ly = idx / tw;
            let off = ((ty + ly) * rect_w + (tx + lx)) * 4;
            if off + 4 <= dst.len() {
                dst[off..off + 4].copy_from_slice(&px);
            }
        };

    let mut ty = 0usize;
    while ty < rect_h {
        let th = (rect_h - ty).min(64);
        let mut tx = 0usize;
        while tx < rect_w {
            let tw = (rect_w - tx).min(64);
            let tile_pixels = tw * th;
            let subenc = read_u8(raw, &mut pos)?;

            match subenc {
                0 => {
                    for idx in 0..tile_pixels {
                        let px = read_cpixel(raw, &mut pos)?;
                        write_tile_px(&mut rect_rgba, tx, ty, idx, tw, px);
                    }
                }
                1 => {
                    let px = read_cpixel(raw, &mut pos)?;
                    for idx in 0..tile_pixels {
                        write_tile_px(&mut rect_rgba, tx, ty, idx, tw, px);
                    }
                }
                2..=16 => {
                    let pal_size = subenc as usize;
                    let mut palette = [[0u8; 4]; 16];
                    for slot in palette.iter_mut().take(pal_size) {
                        *slot = read_cpixel(raw, &mut pos)?;
                    }
                    let bpp: usize = if pal_size == 2 {
                        1
                    } else if pal_size <= 4 {
                        2
                    } else {
                        4
                    };
                    let mask: u8 = (1u8 << bpp) - 1;
                    for ly in 0..th {
                        let mut byte = 0u8;
                        let mut bits_left = 0usize;
                        for lx in 0..tw {
                            if bits_left == 0 {
                                byte = read_u8(raw, &mut pos)?;
                                bits_left = 8;
                            }
                            bits_left -= bpp;
                            let pal_idx = ((byte >> bits_left) & mask) as usize;
                            let px = if pal_idx < pal_size {
                                palette[pal_idx]
                            } else {
                                [0, 0, 0, 255]
                            };
                            let off = ((ty + ly) * rect_w + (tx + lx)) * 4;
                            if off + 4 <= rect_rgba.len() {
                                rect_rgba[off..off + 4].copy_from_slice(&px);
                            }
                        }
                    }
                }
                128 => {
                    let mut emitted = 0usize;
                    while emitted < tile_pixels {
                        let px = read_cpixel(raw, &mut pos)?;
                        let mut run_len = 1usize;
                        loop {
                            let b = read_u8(raw, &mut pos)?;
                            run_len += b as usize;
                            if b != 255 {
                                break;
                            }
                        }
                        let end = (emitted + run_len).min(tile_pixels);
                        for idx in emitted..end {
                            write_tile_px(&mut rect_rgba, tx, ty, idx, tw, px);
                        }
                        emitted = end;
                    }
                }
                130..=255 => {
                    let pal_size = (subenc - 128) as usize;
                    let mut palette = Vec::with_capacity(pal_size);
                    for _ in 0..pal_size {
                        palette.push(read_cpixel(raw, &mut pos)?);
                    }
                    let mut emitted = 0usize;
                    while emitted < tile_pixels {
                        let idx_byte = read_u8(raw, &mut pos)?;
                        let pal_idx = (idx_byte & 0x7F) as usize;
                        let px = palette.get(pal_idx).copied().unwrap_or([0, 0, 0, 255]);
                        let mut run_len = 1usize;
                        if (idx_byte & 0x80) != 0 {
                            loop {
                                let b = read_u8(raw, &mut pos)?;
                                run_len += b as usize;
                                if b != 255 {
                                    break;
                                }
                            }
                        }
                        let end = (emitted + run_len).min(tile_pixels);
                        for idx in emitted..end {
                            write_tile_px(&mut rect_rgba, tx, ty, idx, tw, px);
                        }
                        emitted = end;
                    }
                }
                other => {
                    return Err(format!("Unsupported VNC ZRLE subencoding {other}"));
                }
            }
            tx += 64;
        }
        ty += 64;
    }

    Ok(rect_rgba)
}

pub(super) async fn read_vnc_server_msg<S: AsyncReadWrite + ?Sized>(
    stream: &mut Box<S>,
    fb_width: &mut u16,
    fb_height: &mut u16,
    shadow_fb: &mut Vec<u8>,
    zrle_zlib: &mut flate2::Decompress,
) -> Result<VncFrameMsgOutcome, String> {
    let mut msg_type = [0u8; 1];
    stream
        .read_exact(&mut msg_type)
        .await
        .map_err(|e| e.to_string())?;
    let mut outcome = VncFrameMsgOutcome::default();
    match msg_type[0] {
        0 => {
            let mut hdr = [0u8; 3];
            stream.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
            let rect_count = u16::from_be_bytes([hdr[1], hdr[2]]) as usize;
            outcome.rects.reserve(rect_count.min(256));
            for _ in 0..rect_count {
                let mut rh = [0u8; 12];
                stream.read_exact(&mut rh).await.map_err(|e| e.to_string())?;
                let x = u16::from_be_bytes([rh[0], rh[1]]);
                let y = u16::from_be_bytes([rh[2], rh[3]]);
                let w = u16::from_be_bytes([rh[4], rh[5]]);
                let h = u16::from_be_bytes([rh[6], rh[7]]);
                let enc = i32::from_be_bytes([rh[8], rh[9], rh[10], rh[11]]);
                match enc {
                    0 => {
                        let byte_len = (w as usize) * (h as usize) * 4;
                        if byte_len > 32 * 1024 * 1024 {
                            return Err("Oversized VNC rectangle".into());
                        }
                        let mut pixels = vec![0u8; byte_len];
                        if byte_len > 0 {
                            stream
                                .read_exact(&mut pixels)
                                .await
                                .map_err(|e| e.to_string())?;
                            for px in pixels.chunks_exact_mut(4) {
                                px[3] = 255;
                            }
                            blit_into_shadow_fb(
                                shadow_fb, *fb_width, *fb_height, x, y, w, h, &pixels,
                            );
                            outcome.rects.push((x, y, w, h, pixels));
                        }
                    }
                    1 => {
                        let mut src_buf = [0u8; 4];
                        stream
                            .read_exact(&mut src_buf)
                            .await
                            .map_err(|e| e.to_string())?;
                        let src_x = u16::from_be_bytes([src_buf[0], src_buf[1]]);
                        let src_y = u16::from_be_bytes([src_buf[2], src_buf[3]]);
                        if (w as usize) * (h as usize) * 4 > 32 * 1024 * 1024 {
                            return Err("Oversized VNC CopyRect".into());
                        }
                        let copied = extract_copyrect_from_shadow_fb(
                            shadow_fb, *fb_width, *fb_height, src_x, src_y, w, h,
                        );
                        blit_into_shadow_fb(shadow_fb, *fb_width, *fb_height, x, y, w, h, &copied);
                        if !copied.is_empty() {
                            outcome.rects.push((x, y, w, h, copied));
                        }
                    }
                    16 => {
                        let mut len_buf = [0u8; 4];
                        stream
                            .read_exact(&mut len_buf)
                            .await
                            .map_err(|e| e.to_string())?;
                        let comp_len = u32::from_be_bytes(len_buf) as usize;
                        if comp_len > 32 * 1024 * 1024
                            || (w as usize) * (h as usize) * 4 > 32 * 1024 * 1024
                        {
                            return Err("Oversized VNC ZRLE rectangle".into());
                        }
                        let mut comp_buf = vec![0u8; comp_len];
                        if comp_len > 0 {
                            stream
                                .read_exact(&mut comp_buf)
                                .await
                                .map_err(|e| e.to_string())?;
                            let max_raw = ((w as usize) * (h as usize) * 4).max(65536) + 65536;
                            let decomp = decompress_zrle_chunk(zrle_zlib, &comp_buf, max_raw)?;
                            let pixels = decode_zrle_rect(&decomp, w, h)?;
                            if !pixels.is_empty() {
                                blit_into_shadow_fb(
                                    shadow_fb, *fb_width, *fb_height, x, y, w, h, &pixels,
                                );
                                outcome.rects.push((x, y, w, h, pixels));
                            }
                        }
                    }
                    -223 => {
                        if (1..=8192).contains(&w) && (1..=8192).contains(&h) {
                            *fb_width = w;
                            *fb_height = h;
                            shadow_fb.clear();
                            shadow_fb.resize((w as usize) * (h as usize) * 4, 255);
                            outcome.resized = true;
                        }
                    }
                    _ => {
                        return Err(format!("Unexpected VNC encoding {enc}"));
                    }
                }
            }
            Ok(outcome)
        }
        1 => {
            let mut hdr = [0u8; 5];
            stream.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
            let n = u16::from_be_bytes([hdr[3], hdr[4]]) as usize;
            let mut skip = vec![0u8; n * 6];
            stream.read_exact(&mut skip).await.map_err(|e| e.to_string())?;
            Ok(outcome)
        }
        2 => Ok(outcome),
        3 => {
            let mut hdr = [0u8; 7];
            stream.read_exact(&mut hdr).await.map_err(|e| e.to_string())?;
            let len = u32::from_be_bytes([hdr[3], hdr[4], hdr[5], hdr[6]]) as usize;
            if len <= 4 * 1024 * 1024 {
                let mut text_bytes = vec![0u8; len];
                stream
                    .read_exact(&mut text_bytes)
                    .await
                    .map_err(|e| e.to_string())?;
                outcome.cut_text = Some(String::from_utf8_lossy(&text_bytes).into_owned());
            } else {
                return Err("Oversized VNC ServerCutText".into());
            }
            Ok(outcome)
        }
        _ => Err("Unknown VNC message type".into()),
    }
}
