//! Pure-Rust HTTP/2 (`h2c` & TLS ALPN `h2`) + 5-Byte gRPC Wire Framing Engine (`grpc_h2.rs`).

use crate::grpc_hpack::{hpack_decode_block, hpack_encode_literal};
use crate::services_host::{parse_all_pem_cert_ders, AsyncReadWrite, NoVerifyTlsCert};
use flate2::read::GzDecoder;
use std::io::Read;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const H2_PREFACE: &[u8] = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub struct GrpcWireResponse {
    pub messages: Vec<Vec<u8>>,
    pub headers: Vec<(String, String)>,
    pub trailers: Vec<(String, String)>,
    pub grpc_status: i32,
    pub grpc_message: String,
}

pub fn encode_grpc_frame(protobuf_bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + protobuf_bytes.len());
    out.push(0);
    out.extend_from_slice(&(protobuf_bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(protobuf_bytes);
    out
}

pub fn drain_grpc_frames(buf: &mut Vec<u8>) -> Result<Vec<Vec<u8>>, String> {
    let mut msgs = Vec::new();
    while buf.len() >= 5 {
        let compressed = buf[0];
        let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
        if buf.len() < 5 + len {
            break;
        }
        let payload = buf[5..5 + len].to_vec();
        buf.drain(..5 + len);
        if compressed == 1 {
            let mut decomp = Vec::new();
            GzDecoder::new(&payload[..]).read_to_end(&mut decomp).map_err(|e| format!("gRPC gzip frame decompress failed: {e}"))?;
            msgs.push(decomp);
        } else {
            msgs.push(payload);
        }
    }
    Ok(msgs)
}

pub fn percent_decode_grpc_msg(s: &str) -> String {
    let (b, mut out, mut i) = (s.as_bytes(), Vec::with_capacity(s.len()), 0usize);
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(hex_b) = u8::from_str_radix(&String::from_utf8_lossy(&b[i + 1..i + 3]), 16) {
                out.push(hex_b);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub struct H2GrpcConn {
    stream: Box<dyn AsyncReadWrite>,
    dyn_table: Vec<(String, String)>,
    next_stream_id: u32,
    authority: String,
    scheme: &'static str,
}

impl H2GrpcConn {
    #[allow(deprecated)]
    pub async fn connect(
        dial_host: &str,
        dial_port: u16,
        orig_host: &str,
        orig_port: u16,
        use_tls: bool,
        skip_verify: bool,
        ca_pem: &str,
    ) -> Result<Self, String> {
        let tcp = tokio::time::timeout(Duration::from_secs(12), TcpStream::connect((dial_host, dial_port)))
            .await
            .map_err(|_| format!("gRPC connect to {orig_host}:{orig_port} timed out"))?
            .map_err(|e| format!("gRPC TCP connect failed: {e}"))?;
        let _ = tcp.set_nodelay(true);

        let mut stream: Box<dyn AsyncReadWrite> = if use_tls {
            use tokio_rustls::rustls::{pki_types::{CertificateDer, ServerName}, ClientConfig, RootCertStore};
            let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
            let builder = ClientConfig::builder_with_provider(Arc::clone(&provider)).with_safe_default_protocol_versions().map_err(|e| e.to_string())?;
            let mut cfg = if skip_verify {
                builder.dangerous().with_custom_certificate_verifier(Arc::new(NoVerifyTlsCert(provider.signature_verification_algorithms))).with_no_client_auth()
            } else {
                let mut roots = RootCertStore::empty();
                for c in rustls_native_certs::load_native_certs().certs {
                    let _ = roots.add(c);
                }
                for der in parse_all_pem_cert_ders(ca_pem)? {
                    roots.add(CertificateDer::from(der)).map_err(|e| e.to_string())?;
                }
                builder.with_root_certificates(roots).with_no_client_auth()
            };
            cfg.alpn_protocols = vec![b"h2".to_vec()];
            let sni = ServerName::try_from(orig_host.trim_matches(['[', ']']).to_string())
                .or_else(|_| ServerName::try_from("localhost".to_string()))
                .map_err(|_| "Invalid gRPC TLS server name".to_string())?;
            Box::new(tokio_rustls::TlsConnector::from(Arc::new(cfg)).connect(sni, tcp).await.map_err(|e| format!("gRPC TLS/ALPN h2 handshake failed: {e}"))?)
        } else {
            Box::new(tcp)
        };

        stream.write_all(H2_PREFACE).await.map_err(|e| e.to_string())?;
        stream.write_all(&[0, 0, 6, 4, 0, 0, 0, 0, 0, 0, 4, 0, 0x40, 0, 0]).await.map_err(|e| e.to_string())?;
        stream.write_all(&build_h2_frame(8, 0, 0, &16_711_680u32.to_be_bytes())).await.map_err(|e| e.to_string())?;
        stream.flush().await.map_err(|e| e.to_string())?;

        Ok(Self {
            stream,
            dyn_table: Vec::new(),
            next_stream_id: 1,
            authority: format!("{orig_host}:{orig_port}"),
            scheme: if use_tls { "https" } else { "http" },
        })
    }

    pub async fn call_unary_or_server_stream(&mut self, grpc_path: &str, metadata: &[(String, String)], req_protobuf: &[u8]) -> Result<GrpcWireResponse, String> {
        let sid = self.open_grpc_stream(grpc_path, metadata).await?;
        self.send_data(sid, &encode_grpc_frame(req_protobuf), true).await?;
        self.read_until_stream_end(sid).await
    }

    pub async fn open_grpc_stream(&mut self, grpc_path: &str, metadata: &[(String, String)]) -> Result<u32, String> {
        let sid = self.next_stream_id;
        self.next_stream_id += 2;
        let mut hblock = Vec::with_capacity(256);
        hpack_encode_literal(&mut hblock, ":method", "POST");
        hpack_encode_literal(&mut hblock, ":scheme", self.scheme);
        hpack_encode_literal(&mut hblock, ":path", grpc_path);
        hpack_encode_literal(&mut hblock, ":authority", &self.authority);
        hpack_encode_literal(&mut hblock, "content-type", "application/grpc");
        hpack_encode_literal(&mut hblock, "te", "trailers");
        hpack_encode_literal(&mut hblock, "user-agent", "fastshell-grpc/2.0");
        for (k, v) in metadata {
            let kl = k.trim().to_ascii_lowercase();
            if !kl.is_empty() && !kl.starts_with(':') {
                hpack_encode_literal(&mut hblock, &kl, v.trim());
            }
        }
        self.stream.write_all(&build_h2_frame(1, 0x04, sid, &hblock)).await.map_err(|e| e.to_string())?;
        self.stream.flush().await.map_err(|e| e.to_string())?;
        Ok(sid)
    }

    pub async fn send_data(&mut self, sid: u32, mut data: &[u8], end_stream: bool) -> Result<(), String> {
        if data.is_empty() {
            self.stream.write_all(&build_h2_frame(0, u8::from(end_stream), sid, &[])).await.map_err(|e| e.to_string())?;
            return self.stream.flush().await.map_err(|e| e.to_string());
        }
        while !data.is_empty() {
            let take = data.len().min(16_384);
            let flags = u8::from(take == data.len() && end_stream);
            self.stream.write_all(&build_h2_frame(0, flags, sid, &data[..take])).await.map_err(|e| e.to_string())?;
            data = &data[take..];
        }
        self.stream.flush().await.map_err(|e| e.to_string())
    }

    pub async fn read_next_grpc_message(&mut self, sid: u32, data_buf: &mut Vec<u8>) -> Result<Option<Vec<u8>>, String> {
        loop {
            let mut ready = drain_grpc_frames(data_buf)?;
            if !ready.is_empty() {
                let first = ready.remove(0);
                if !ready.is_empty() {
                    let mut rest = Vec::new();
                    for m in ready {
                        rest.extend_from_slice(&encode_grpc_frame(&m));
                    }
                    rest.extend_from_slice(data_buf);
                    *data_buf = rest;
                }
                return Ok(Some(first));
            }
            let Some((ftype, flags, fsid, payload)) = self.read_raw_frame().await? else { return Ok(None) };
            if fsid != sid { continue; }
            match ftype {
                0 => {
                    let slice = strip_h2_padding(flags, &payload)?;
                    if !slice.is_empty() {
                        let inc = (slice.len() as u32).to_be_bytes();
                        let _ = self.stream.write_all(&build_h2_frame(8, 0, 0, &inc)).await;
                        let _ = self.stream.write_all(&build_h2_frame(8, 0, sid, &inc)).await;
                        let _ = self.stream.flush().await;
                        data_buf.extend_from_slice(slice);
                    }
                    if (flags & 0x01) != 0 {
                        return Ok(drain_grpc_frames(data_buf)?.into_iter().next());
                    }
                }
                1 => {
                    let hblk = self.read_complete_header_block(flags, sid, &payload).await?;
                    let hdrs = hpack_decode_block(&hblk, &mut self.dyn_table)?;
                    if (flags & 0x01) != 0 {
                        let (st, msg) = extract_grpc_status(&hdrs);
                        return if st != 0 { Err(format!("gRPC status {st}: {msg}")) } else { Ok(None) };
                    }
                }
                3 => return Err("gRPC HTTP/2 stream reset (RST_STREAM)".into()),
                _ => {}
            }
        }
    }

    async fn read_until_stream_end(&mut self, sid: u32) -> Result<GrpcWireResponse, String> {
        let (mut data_buf, mut messages, mut headers, mut trailers, mut saw_init) = (Vec::new(), Vec::new(), Vec::new(), Vec::new(), false);
        loop {
            let Some((ftype, flags, fsid, payload)) =
                tokio::time::timeout(Duration::from_secs(30), self.read_raw_frame()).await.map_err(|_| "gRPC response timed out".to_string())??
            else {
                break;
            };
            if fsid != sid {
                if ftype == 7 { break; }
                continue;
            }
            match ftype {
                1 => {
                    let hblk = self.read_complete_header_block(flags, sid, &payload).await?;
                    let decoded = hpack_decode_block(&hblk, &mut self.dyn_table)?;
                    if !saw_init && (flags & 0x01) == 0 {
                        saw_init = true;
                        headers.extend(decoded);
                    } else {
                        trailers.extend(decoded);
                    }
                    if (flags & 0x01) != 0 { break; }
                }
                0 => {
                    let slice = strip_h2_padding(flags, &payload)?;
                    if !slice.is_empty() {
                        let inc = (slice.len() as u32).to_be_bytes();
                        let _ = self.stream.write_all(&build_h2_frame(8, 0, 0, &inc)).await;
                        let _ = self.stream.write_all(&build_h2_frame(8, 0, sid, &inc)).await;
                        let _ = self.stream.flush().await;
                        data_buf.extend_from_slice(slice);
                        messages.extend(drain_grpc_frames(&mut data_buf)?);
                    }
                    if (flags & 0x01) != 0 { break; }
                }
                3 => {
                    let code = if payload.len() >= 4 { u32::from_be_bytes([payload[0], payload[1], payload[2], payload[3]]) } else { 0 };
                    return Err(format!("gRPC server sent HTTP/2 RST_STREAM (error code {code})"));
                }
                _ => {}
            }
        }
        messages.extend(drain_grpc_frames(&mut data_buf)?);
        let (st, msg) = if trailers.iter().any(|(k, _)| k == "grpc-status") { extract_grpc_status(&trailers) } else { extract_grpc_status(&headers) };
        Ok(GrpcWireResponse { messages, headers, trailers, grpc_status: st, grpc_message: msg })
    }

    async fn read_complete_header_block(&mut self, flags: u8, sid: u32, payload: &[u8]) -> Result<Vec<u8>, String> {
        let mut slice = strip_h2_padding(flags, payload)?;
        if (flags & 0x20) != 0 {
            if slice.len() < 5 { return Err("Truncated HTTP/2 PRIORITY header".into()); }
            slice = &slice[5..];
        }
        let (mut out, mut cur_flags) = (slice.to_vec(), flags);
        while (cur_flags & 0x04) == 0 {
            let Some((ft, fl, fsid, pl)) = self.read_raw_frame().await? else { return Err("Unexpected EOF during HTTP/2 CONTINUATION".into()) };
            if ft != 9 || fsid != sid { return Err("Expected HTTP/2 CONTINUATION frame".into()); }
            out.extend_from_slice(&pl);
            cur_flags = fl;
        }
        Ok(out)
    }

    async fn read_raw_frame(&mut self) -> Result<Option<(u8, u8, u32, Vec<u8>)>, String> {
        let mut hdr = [0u8; 9];
        if self.stream.read_exact(&mut hdr).await.is_err() {
            return Ok(None);
        }
        let len = ((u32::from(hdr[0]) << 16) | (u32::from(hdr[1]) << 8) | u32::from(hdr[2])) as usize;
        let (ftype, flags, sid) = (hdr[3], hdr[4], u32::from_be_bytes([hdr[5] & 0x7f, hdr[6], hdr[7], hdr[8]]));
        let mut payload = vec![0u8; len.min(16 * 1024 * 1024)];
        if len > 0 {
            self.stream.read_exact(&mut payload).await.map_err(|e| e.to_string())?;
        }
        if ftype == 4 && (flags & 0x01) == 0 {
            let _ = self.stream.write_all(&build_h2_frame(4, 0x01, 0, &[])).await;
            let _ = self.stream.flush().await;
        } else if ftype == 6 && (flags & 0x01) == 0 && payload.len() == 8 {
            let _ = self.stream.write_all(&build_h2_frame(6, 0x01, 0, &payload)).await;
            let _ = self.stream.flush().await;
        }
        Ok(Some((ftype, flags, sid, payload)))
    }
}

fn build_h2_frame(ftype: u8, flags: u8, sid: u32, payload: &[u8]) -> Vec<u8> {
    let len = payload.len();
    let mut out = Vec::with_capacity(9 + len);
    out.extend_from_slice(&[((len >> 16) & 0xff) as u8, ((len >> 8) & 0xff) as u8, (len & 0xff) as u8, ftype, flags]);
    out.extend_from_slice(&(sid & 0x7fff_ffff).to_be_bytes());
    out.extend_from_slice(payload);
    out
}

fn strip_h2_padding(flags: u8, payload: &[u8]) -> Result<&[u8], String> {
    if (flags & 0x08) != 0 {
        let pad = *payload.first().ok_or("Empty padded H2 frame")? as usize;
        if 1 + pad > payload.len() { return Err("Invalid H2 pad length".into()); }
        Ok(&payload[1..payload.len() - pad])
    } else {
        Ok(payload)
    }
}

fn extract_grpc_status(hdrs: &[(String, String)]) -> (i32, String) {
    let (mut code, mut msg) = (0i32, String::new());
    for (k, v) in hdrs {
        if k == "grpc-status" {
            code = v.trim().parse::<i32>().unwrap_or(0);
        } else if k == "grpc-message" {
            msg = percent_decode_grpc_msg(v);
        } else if k == ":status" && v != "200" && code == 0 {
            msg = format!("HTTP {v}");
            code = 2;
        }
    }
    (code, msg)
}
