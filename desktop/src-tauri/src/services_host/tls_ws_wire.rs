//! TLS Stream Wrapper, RFC 6455 Binary WebSocket Adapter for MQTT, and RESP2/3 Wire Codec.

use super::{RedisKeySummary, RespValue};
use base64::Engine as _;
use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader, ReadBuf};
use tokio::net::TcpStream;

pub(crate) trait AsyncReadWrite: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> AsyncReadWrite for T {}


// ============================================================================
// TLS, WebSocket (RFC 6455), RESP, and MQTT Wire Helpers
// ============================================================================

#[derive(Debug)]
pub(crate) struct NoVerifyTlsCert(pub(crate) tokio_rustls::rustls::crypto::WebPkiSupportedAlgorithms);

impl tokio_rustls::rustls::client::danger::ServerCertVerifier for NoVerifyTlsCert {
    fn verify_server_cert(
        &self,
        _end_entity: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        _intermediates: &[tokio_rustls::rustls::pki_types::CertificateDer<'_>],
        _server_name: &tokio_rustls::rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: tokio_rustls::rustls::pki_types::UnixTime,
    ) -> Result<
        tokio_rustls::rustls::client::danger::ServerCertVerified,
        tokio_rustls::rustls::Error,
    > {
        Ok(tokio_rustls::rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        dss: &tokio_rustls::rustls::DigitallySignedStruct,
    ) -> Result<
        tokio_rustls::rustls::client::danger::HandshakeSignatureValid,
        tokio_rustls::rustls::Error,
    > {
        tokio_rustls::rustls::crypto::verify_tls12_signature(message, cert, dss, &self.0)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        dss: &tokio_rustls::rustls::DigitallySignedStruct,
    ) -> Result<
        tokio_rustls::rustls::client::danger::HandshakeSignatureValid,
        tokio_rustls::rustls::Error,
    > {
        tokio_rustls::rustls::crypto::verify_tls13_signature(message, cert, dss, &self.0)
    }

    fn supported_verify_schemes(&self) -> Vec<tokio_rustls::rustls::SignatureScheme> {
        self.0.supported_schemes()
    }
}

pub(crate) fn parse_all_pem_cert_ders(ca_pem: &str) -> Result<Vec<Vec<u8>>, String> {
    let mut rest = ca_pem.trim();
    if rest.is_empty() {
        return Ok(Vec::new());
    }
    let start_tag = "-----BEGIN CERTIFICATE-----";
    let end_tag = "-----END CERTIFICATE-----";
    let mut ders = Vec::new();
    while let Some(start) = rest.find(start_tag) {
        let after_start = &rest[start + start_tag.len()..];
        let end = after_start
            .find(end_tag)
            .ok_or_else(|| "Custom CA PEM block is missing -----END CERTIFICATE-----".to_string())?;
        let b64_clean: String = after_start[..end]
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect();
        let der = base64::engine::general_purpose::STANDARD
            .decode(b64_clean)
            .map_err(|_| "Invalid Base64 in custom CA PEM certificate".to_string())?;
        ders.push(der);
        rest = &after_start[end + end_tag.len()..];
    }
    if ders.is_empty() {
        return Err("Custom CA must contain at least one -----BEGIN CERTIFICATE----- block".into());
    }
    Ok(ders)
}

#[allow(deprecated)]
pub(crate) async fn wrap_tls_stream(
    tcp: TcpStream,
    server_name_str: &str,
    ca_pem: &str,
    skip_verify: bool,
) -> Result<tokio_rustls::client::TlsStream<TcpStream>, String> {
    use tokio_rustls::rustls::{
        pki_types::{CertificateDer, ServerName},
        ClientConfig, RootCertStore,
    };

    let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
    let builder = ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("TLS protocol config error: {e}"))?;

    let config = if skip_verify {
        builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(NoVerifyTlsCert(
                provider.signature_verification_algorithms,
            )))
            .with_no_client_auth()
    } else {
        let mut roots = RootCertStore::empty();
        for cert in rustls_native_certs::load_native_certs().certs {
            let _ = roots.add(cert);
        }
        for der in parse_all_pem_cert_ders(ca_pem)? {
            roots
                .add(CertificateDer::from(der))
                .map_err(|e| format!("Invalid CA certificate: {e}"))?;
        }
        builder.with_root_certificates(roots).with_no_client_auth()
    };

    let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
    let clean_host = server_name_str.trim().trim_matches(['[', ']']);
    let sni = ServerName::try_from(clean_host.to_string())
        .or_else(|_| ServerName::try_from("localhost".to_string()))
        .map_err(|_| format!("Invalid TLS server name: {server_name_str}"))?;
    connector
        .connect(sni, tcp)
        .await
        .map_err(|e| format!("TLS handshake failed: {e}"))
}

// ----------------------------------------------------------------------------
// RFC 6455 Binary WebSocket Stream Adapter for MQTT (`ws://` & `wss://`)
// ----------------------------------------------------------------------------

pub(super) struct MqttWebSocketStream {
    inner: Box<dyn AsyncReadWrite>,
    raw_in: Vec<u8>,
    decoded_in: Vec<u8>,
    decoded_pos: usize,
    write_buf: Vec<u8>,
    write_pos: usize,
    mask_seed: u64,
    closed: bool,
}

pub(super) async fn upgrade_mqtt_websocket(
    mut stream: Box<dyn AsyncReadWrite>,
    host: &str,
    port: u16,
    path: &str,
) -> Result<MqttWebSocketStream, String> {
    use sha1::{Digest, Sha1};

    let seed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0x9e37_79b9_7f4a_7c15)
        ^ (std::process::id() as u64);
    let mut nonce = [0u8; 16];
    let mut st = seed;
    for b in &mut nonce {
        st ^= st << 13;
        st ^= st >> 7;
        st ^= st << 17;
        *b = (st & 0xFF) as u8;
    }
    let sec_key = base64::engine::general_purpose::STANDARD.encode(nonce);
    let mut sha = Sha1::new();
    sha.update(sec_key.as_bytes());
    sha.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    let expected_accept = base64::engine::general_purpose::STANDARD.encode(sha.finalize());

    let req = format!(
        "GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {sec_key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: mqtt\r\n\r\n"
    );
    stream
        .write_all(req.as_bytes())
        .await
        .map_err(|e| format!("MQTT WebSocket upgrade write failed: {e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("MQTT WebSocket upgrade flush failed: {e}"))?;

    let mut hdr_buf = Vec::with_capacity(1024);
    let mut chunk = [0u8; 1024];
    let header_end = loop {
        if hdr_buf.len() > 16384 {
            return Err("MQTT WebSocket upgrade headers exceeded 16 KiB".into());
        }
        let n = tokio::time::timeout(std::time::Duration::from_secs(10), stream.read(&mut chunk))
            .await
            .map_err(|_| "MQTT WebSocket upgrade timed out".to_string())?
            .map_err(|e| format!("MQTT WebSocket upgrade read failed: {e}"))?;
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
        return Err(format!("MQTT WebSocket upgrade rejected: {status_line}"));
    }
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("sec-websocket-accept")
                && v.trim() != expected_accept
            {
                return Err("MQTT WebSocket Sec-WebSocket-Accept mismatch".into());
            }
        }
    }

    let leftover = hdr_buf[header_end..].to_vec();
    Ok(MqttWebSocketStream {
        inner: stream,
        raw_in: leftover,
        decoded_in: Vec::new(),
        decoded_pos: 0,
        write_buf: Vec::new(),
        write_pos: 0,
        mask_seed: st ^ 0x517c_c1b7_2722_0a95,
        closed: false,
    })
}

impl MqttWebSocketStream {
    fn next_mask(&mut self) -> [u8; 4] {
        let mut s = self.mask_seed;
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        self.mask_seed = s;
        (s as u32).to_be_bytes()
    }

    fn encode_binary_frame(&mut self, payload: &[u8]) {
        let mask = self.next_mask();
        self.write_buf.push(0x82); // FIN=1, Opcode=2 (Binary)
        let len = payload.len();
        if len < 126 {
            self.write_buf.push(0x80 | (len as u8));
        } else if len <= 65535 {
            self.write_buf.push(0x80 | 126);
            self.write_buf.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            self.write_buf.push(0x80 | 127);
            self.write_buf.extend_from_slice(&(len as u64).to_be_bytes());
        }
        self.write_buf.extend_from_slice(&mask);
        for (i, &b) in payload.iter().enumerate() {
            self.write_buf.push(b ^ mask[i & 3]);
        }
    }

    fn try_decode_frames(&mut self) -> io::Result<()> {
        loop {
            if self.raw_in.len() < 2 {
                return Ok(());
            }
            let b0 = self.raw_in[0];
            let b1 = self.raw_in[1];
            let opcode = b0 & 0x0F;
            let masked = (b1 & 0x80) != 0;
            let mut hdr_len = 2usize;
            let len_code = (b1 & 0x7F) as usize;
            let payload_len = if len_code < 126 {
                len_code
            } else if len_code == 126 {
                if self.raw_in.len() < 4 {
                    return Ok(());
                }
                hdr_len = 4;
                u16::from_be_bytes([self.raw_in[2], self.raw_in[3]]) as usize
            } else {
                if self.raw_in.len() < 10 {
                    return Ok(());
                }
                hdr_len = 10;
                let l = u64::from_be_bytes(self.raw_in[2..10].try_into().unwrap());
                if l > 16 * 1024 * 1024 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "Oversized WebSocket frame",
                    ));
                }
                l as usize
            };
            let mask_offset = hdr_len;
            if masked {
                hdr_len += 4;
            }
            let total_frame = hdr_len + payload_len;
            if self.raw_in.len() < total_frame {
                return Ok(());
            }

            let mask_key = if masked {
                [
                    self.raw_in[mask_offset],
                    self.raw_in[mask_offset + 1],
                    self.raw_in[mask_offset + 2],
                    self.raw_in[mask_offset + 3],
                ]
            } else {
                [0; 4]
            };

            match opcode {
                0x00 | 0x01 | 0x02 => {
                    for i in 0..payload_len {
                        let b = self.raw_in[hdr_len + i];
                        self.decoded_in
                            .push(if masked { b ^ mask_key[i & 3] } else { b });
                    }
                }
                0x08 => {
                    // Close frame
                    self.closed = true;
                }
                0x09 => {
                    // Ping frame -> queue masked Pong (0x8A)
                    let mut ping_data = self.raw_in[hdr_len..total_frame].to_vec();
                    if masked {
                        for (i, b) in ping_data.iter_mut().enumerate() {
                            *b ^= mask_key[i & 3];
                        }
                    }
                    if ping_data.len() < 126 {
                        let pong_mask = self.next_mask();
                        self.write_buf.push(0x8A);
                        self.write_buf.push(0x80 | (ping_data.len() as u8));
                        self.write_buf.extend_from_slice(&pong_mask);
                        for (i, &b) in ping_data.iter().enumerate() {
                            self.write_buf.push(b ^ pong_mask[i & 3]);
                        }
                    }
                }
                _ => {}
            }
            self.raw_in.drain(..total_frame);
            if self.closed {
                return Ok(());
            }
        }
    }

    fn flush_pending_writes(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        while self.write_pos < self.write_buf.len() {
            match Pin::new(&mut self.inner).poll_write(cx, &self.write_buf[self.write_pos..]) {
                Poll::Ready(Ok(0)) => {
                    return Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "WebSocket stream closed on write",
                    )))
                }
                Poll::Ready(Ok(n)) => {
                    self.write_pos += n;
                }
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Pending => return Poll::Pending,
            }
        }
        self.write_buf.clear();
        self.write_pos = 0;
        Poll::Ready(Ok(()))
    }
}

impl AsyncRead for MqttWebSocketStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let _ = self.flush_pending_writes(cx);
        loop {
            if let Err(e) = self.try_decode_frames() {
                return Poll::Ready(Err(e));
            }
            if self.decoded_pos < self.decoded_in.len() {
                let avail = &self.decoded_in[self.decoded_pos..];
                let take = avail.len().min(buf.remaining());
                buf.put_slice(&avail[..take]);
                self.decoded_pos += take;
                if self.decoded_pos == self.decoded_in.len() {
                    self.decoded_in.clear();
                    self.decoded_pos = 0;
                }
                return Poll::Ready(Ok(()));
            }
            if self.closed {
                return Poll::Ready(Ok(()));
            }

            let mut tmp = [0u8; 4096];
            let mut rbuf = ReadBuf::new(&mut tmp);
            match Pin::new(&mut self.inner).poll_read(cx, &mut rbuf) {
                Poll::Ready(Ok(())) => {
                    let filled = rbuf.filled();
                    if filled.is_empty() {
                        return Poll::Ready(Ok(()));
                    }
                    self.raw_in.extend_from_slice(filled);
                }
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Pending => return Poll::Pending,
            }
        }
    }
}

impl AsyncWrite for MqttWebSocketStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        if data.is_empty() {
            return Poll::Ready(Ok(0));
        }
        if self.write_buf.len() > 256 * 1024 {
            if let Poll::Pending = self.flush_pending_writes(cx) {
                return Poll::Pending;
            }
        }
        self.encode_binary_frame(data);
        let _ = self.flush_pending_writes(cx);
        Poll::Ready(Ok(data.len()))
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        match self.flush_pending_writes(cx) {
            Poll::Ready(Ok(())) => Pin::new(&mut self.inner).poll_flush(cx),
            other => other,
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let _ = self.flush_pending_writes(cx);
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

// ----------------------------------------------------------------------------
// RESP Wire Encoding / Decoding
// ----------------------------------------------------------------------------

pub(super) fn encode_resp_bytes_into(out: &mut Vec<u8>, args: &[&[u8]]) {
    out.extend_from_slice(format!("*{}\r\n", args.len()).as_bytes());
    for a in args {
        out.extend_from_slice(format!("${}\r\n", a.len()).as_bytes());
        out.extend_from_slice(a);
        out.extend_from_slice(b"\r\n");
    }
}

pub(super) async fn scan_and_pipeline_on_stream<S: AsyncReadWrite + ?Sized>(
    stream: &mut BufReader<Box<S>>,
    cur: &str,
    pat: &str,
    cnt: &str,
) -> Result<(String, Vec<RedisKeySummary>), String> {
    let reply = send_resp_cmd(stream, &["SCAN", cur, "MATCH", pat, "COUNT", cnt]).await?;
    let RespValue::Array(Some(parts)) = reply else {
        return Err("Unexpected Redis SCAN response".into());
    };
    if parts.len() < 2 {
        return Err("Malformed Redis SCAN response".into());
    }
    let next_cursor = parts[0].as_str().unwrap_or_else(|| "0".into());
    let mut raw_keys: Vec<Vec<u8>> = Vec::new();
    if let RespValue::Array(Some(items)) = &parts[1] {
        for item in items {
            match item {
                RespValue::Bulk(Some(b)) => raw_keys.push(b.clone()),
                RespValue::Simple(s) => raw_keys.push(s.as_bytes().to_vec()),
                _ => {}
            }
        }
    }
    if raw_keys.is_empty() {
        return Ok((next_cursor, Vec::new()));
    }

    let mut pipeline_buf = Vec::with_capacity(raw_keys.len() * 64);
    for kb in &raw_keys {
        encode_resp_bytes_into(&mut pipeline_buf, &[b"TYPE", kb.as_slice()]);
        encode_resp_bytes_into(&mut pipeline_buf, &[b"PTTL", kb.as_slice()]);
    }
    stream
        .get_mut()
        .write_all(&pipeline_buf)
        .await
        .map_err(|e| format!("Redis pipeline write error: {e}"))?;
    stream
        .get_mut()
        .flush()
        .await
        .map_err(|e| format!("Redis pipeline flush error: {e}"))?;

    let mut keys = Vec::with_capacity(raw_keys.len());
    for kb in raw_keys {
        let kt = read_resp_value(stream)
            .await?
            .as_str()
            .unwrap_or_else(|| "string".into());
        let pttl_val = read_resp_value(stream).await?;
        let ttl = match pttl_val {
            RespValue::Int(ms) if ms >= 0 => ((ms + 999) / 1000).max(0),
            RespValue::Int(neg) => neg,
            _ => -1,
        };
        keys.push(RedisKeySummary {
            key: String::from_utf8_lossy(&kb).into_owned(),
            key_type: kt,
            ttl,
        });
    }
    Ok((next_cursor, keys))
}

pub(super) async fn send_resp_bytes<S: AsyncReadWrite + ?Sized>(
    stream: &mut BufReader<Box<S>>,
    args: &[&[u8]],
) -> Result<RespValue, String> {
    let mut out = Vec::with_capacity(64);
    encode_resp_bytes_into(&mut out, args);
    stream
        .get_mut()
        .write_all(&out)
        .await
        .map_err(|e| format!("Redis write error: {e}"))?;
    stream
        .get_mut()
        .flush()
        .await
        .map_err(|e| format!("Redis flush error: {e}"))?;
    read_resp_value(stream).await
}

pub(super) async fn send_resp_cmd<S: AsyncReadWrite + ?Sized>(
    stream: &mut BufReader<Box<S>>,
    args: &[&str],
) -> Result<RespValue, String> {
    let byte_slices: Vec<&[u8]> = args.iter().map(|s| s.as_bytes()).collect();
    send_resp_bytes(stream, &byte_slices).await
}

pub(super) fn read_resp_value<'a, S: AsyncReadWrite + ?Sized>(
    stream: &'a mut BufReader<Box<S>>,
) -> Pin<Box<dyn std::future::Future<Output = Result<RespValue, String>> + Send + 'a>> {
    Box::pin(async move {
        let mut line = String::new();
        let n = stream
            .read_line(&mut line)
            .await
            .map_err(|e| format!("Redis read error: {e}"))?;
        if n == 0 {
            return Err("Redis server closed connection".into());
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.is_empty() {
            return Ok(RespValue::Simple(String::new()));
        }
        let prefix = trimmed.as_bytes()[0];
        let body = &trimmed[1..];
        match prefix {
            b'+' => Ok(RespValue::Simple(body.to_string())),
            b'-' => Ok(RespValue::Error(body.to_string())),
            b':' => Ok(RespValue::Int(body.parse::<i64>().unwrap_or(0))),
            b'_' => Ok(RespValue::Bulk(None)),
            b'$' => {
                let len = body.parse::<isize>().unwrap_or(-1);
                if len < 0 {
                    return Ok(RespValue::Bulk(None));
                }
                let mut buf = vec![0u8; (len as usize) + 2];
                stream
                    .read_exact(&mut buf)
                    .await
                    .map_err(|e| format!("Redis bulk read error: {e}"))?;
                buf.truncate(len as usize);
                Ok(RespValue::Bulk(Some(buf)))
            }
            b'*' | b'~' => {
                let count = body.parse::<isize>().unwrap_or(-1);
                if count < 0 {
                    return Ok(RespValue::Array(None));
                }
                let mut items = Vec::with_capacity(count as usize);
                for _ in 0..(count as usize) {
                    items.push(read_resp_value(stream).await?);
                }
                Ok(RespValue::Array(Some(items)))
            }
            b'%' => {
                let count = body.parse::<isize>().unwrap_or(0).max(0) as usize;
                let mut items = Vec::with_capacity(count * 2);
                for _ in 0..(count * 2) {
                    items.push(read_resp_value(stream).await?);
                }
                Ok(RespValue::Array(Some(items)))
            }
            _ => Ok(RespValue::Simple(trimmed.to_string())),
        }
    })
}

pub(super) fn split_cli_tokens(input: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == '\\' {
                if let Some(next) = chars.next() {
                    cur.push(next);
                }
            } else if c == q {
                quote = None;
            } else {
                cur.push(c);
            }
        } else if c == '"' || c == '\'' {
            quote = Some(c);
        } else if c.is_whitespace() {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(c);
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}
