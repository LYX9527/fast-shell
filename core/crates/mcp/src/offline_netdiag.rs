//! Pure-Rust Offline Network & X.509 TLS Certificate Chain Diagnostics (`offline_netdiag`).
//!
//! Runs completely standalone without OpenSSL subprocesses or a running FastShell GUI:
//! - DNS resolution (`A` / `AAAA`) with latency
//! - Concurrent 8-port TCP matrix (`[22, 80, 443, 3306, 5432, 6379, 8080, 27017]` + optional custom `--port`)
//! - Live TLS 1.2/1.3 handshake (`tokio-rustls`) with strict native Root CA verification + fallback
//!   certificate capture, and pure-Rust ASN.1 DER X.509 certificate chain inspection (Subject, Issuer,
//!   ValidFrom, ValidTo, DaysRemaining, SANs, Serial, SHA-256 fingerprint, self-signed detection).

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::AsyncReadExt;
use tokio::net::{lookup_host, TcpStream};

pub const DEFAULT_TCP_MATRIX_PORTS: [u16; 8] = [22, 80, 443, 3306, 5432, 6379, 8080, 27017];

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetDiagPortProbe {
    pub port: u16,
    pub service: String,
    pub reachable: bool,
    pub latency_ms: Option<f64>,
    pub banner_or_error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetDiagTlsCert {
    pub depth: usize,
    pub role: String,
    pub subject: String,
    pub issuer: String,
    pub valid_from: String,
    pub valid_to: String,
    pub days_remaining: i64,
    pub serial_hex: String,
    pub sha256_fingerprint: String,
    pub san_list: Vec<String>,
    pub is_self_signed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NetDiagReport {
    pub host: String,
    pub resolved_ips: Vec<String>,
    pub dns_latency_ms: f64,
    pub tcp_matrix: Vec<NetDiagPortProbe>,
    pub tls_inspected: bool,
    pub tls_port: Option<u16>,
    pub tls_protocol: Option<String>,
    pub tls_cipher: Option<String>,
    pub tls_verified: Option<bool>,
    pub tls_verify_note: Option<String>,
    pub cert_chain: Vec<NetDiagTlsCert>,
    pub elapsed_ms: u64,
}

pub async fn run_offline_netdiag(
    raw_host: &str,
    custom_port: Option<u16>,
    inspect_tls: bool,
    sni_override: Option<&str>,
) -> Result<NetDiagReport, String> {
    let clean = raw_host
        .trim()
        .trim_start_matches("https://")
        .trim_start_matches("http://")
        .split('/')
        .next()
        .unwrap_or("")
        .trim();
    if clean.is_empty() {
        return Err("Target host cannot be empty".into());
    }
    let (host, inline_port) = if !clean.starts_with('[') && clean.matches(':').count() == 1 {
        match clean.rsplit_once(':') {
            Some((h, p)) => (h.to_string(), p.parse::<u16>().ok()),
            None => (clean.to_string(), None),
        }
    } else {
        (clean.trim_matches(['[', ']']).to_string(), None)
    };
    let explicit_port = custom_port.filter(|&p| p > 0).or(inline_port);
    let started = Instant::now();

    // 1. DNS Resolution
    let dns_t0 = Instant::now();
    let probe_port = explicit_port.unwrap_or(443);
    let mut resolved_ips = Vec::new();
    if let Ok(addrs) = tokio::time::timeout(
        Duration::from_millis(2500),
        lookup_host((host.as_str(), probe_port)),
    )
    .await
    .map_err(|_| ())
    .and_then(|r| r.map_err(|_| ()))
    {
        for addr in addrs {
            let ip_str = addr.ip().to_string();
            if !resolved_ips.contains(&ip_str) {
                resolved_ips.push(ip_str);
            }
        }
    }
    let dns_latency_ms = round2(dns_t0.elapsed().as_secs_f64() * 1000.0);

    // 2. Concurrent TCP Port Matrix (always 8 standard ports, or custom port + standard ports up to 8-9)
    let mut ports: Vec<u16> = if let Some(p) = explicit_port {
        let mut list = vec![p];
        for &std_p in &DEFAULT_TCP_MATRIX_PORTS {
            if std_p != p && list.len() < 8 {
                list.push(std_p);
            }
        }
        list
    } else {
        DEFAULT_TCP_MATRIX_PORTS.to_vec()
    };
    ports.sort_unstable();
    ports.dedup();

    let mut handles = Vec::with_capacity(ports.len());
    for port in ports {
        let h = host.clone();
        handles.push(tokio::spawn(async move { probe_tcp_port(&h, port).await }));
    }
    let mut tcp_matrix = Vec::with_capacity(handles.len());
    for jh in handles {
        if let Ok(row) = jh.await {
            tcp_matrix.push(row);
        }
    }

    // 3. Optional X.509 TLS Handshake & Certificate Chain Inspection
    let should_tls = inspect_tls || explicit_port == Some(443);
    let tls_target_port = explicit_port.unwrap_or(443);
    let (tls_protocol, tls_cipher, tls_verified, tls_verify_note, cert_chain) = if should_tls {
        let sni = sni_override
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&host);
        match inspect_live_tls(&host, tls_target_port, sni).await {
            Ok(info) => (
                Some(info.protocol),
                Some(info.cipher),
                Some(info.verified),
                Some(info.verify_note),
                info.certs,
            ),
            Err(err) => (None, None, Some(false), Some(err), Vec::new()),
        }
    } else {
        (None, None, None, None, Vec::new())
    };

    Ok(NetDiagReport {
        host,
        resolved_ips,
        dns_latency_ms,
        tcp_matrix,
        tls_inspected: should_tls,
        tls_port: should_tls.then_some(tls_target_port),
        tls_protocol,
        tls_cipher,
        tls_verified,
        tls_verify_note,
        cert_chain,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

fn port_service_label(port: u16) -> &'static str {
    match port {
        22 => "ssh",
        80 => "http",
        443 => "https",
        3306 => "mysql",
        5432 => "postgres",
        6379 => "redis",
        8080 => "http-alt",
        8443 => "https-alt",
        9092 => "kafka",
        27017 => "mongodb",
        _ => "tcp",
    }
}

async fn probe_tcp_port(host: &str, port: u16) -> NetDiagPortProbe {
    let t0 = Instant::now();
    let svc = port_service_label(port).to_string();
    match tokio::time::timeout(Duration::from_millis(1600), TcpStream::connect((host, port))).await
    {
        Ok(Ok(mut stream)) => {
            let ms = round2(t0.elapsed().as_secs_f64() * 1000.0);
            let mut buf = [0u8; 96];
            let banner = match tokio::time::timeout(Duration::from_millis(120), stream.read(&mut buf)).await {
                Ok(Ok(n)) if n > 0 => String::from_utf8_lossy(&buf[..n])
                    .lines()
                    .next()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned),
                _ => None,
            };
            NetDiagPortProbe {
                port,
                service: svc,
                reachable: true,
                latency_ms: Some(ms),
                banner_or_error: banner,
            }
        }
        Ok(Err(e)) => NetDiagPortProbe {
            port,
            service: svc,
            reachable: false,
            latency_ms: None,
            banner_or_error: Some(e.to_string()),
        },
        Err(_) => NetDiagPortProbe {
            port,
            service: svc,
            reachable: false,
            latency_ms: None,
            banner_or_error: Some("timeout".into()),
        },
    }
}

fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

struct LiveTlsInfo {
    protocol: String,
    cipher: String,
    verified: bool,
    verify_note: String,
    certs: Vec<NetDiagTlsCert>,
}

#[derive(Debug)]
struct CapturingCertVerifier {
    algs: tokio_rustls::rustls::crypto::WebPkiSupportedAlgorithms,
    captured: Arc<Mutex<Vec<Vec<u8>>>>,
}

impl tokio_rustls::rustls::client::danger::ServerCertVerifier for CapturingCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        intermediates: &[tokio_rustls::rustls::pki_types::CertificateDer<'_>],
        _server_name: &tokio_rustls::rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: tokio_rustls::rustls::pki_types::UnixTime,
    ) -> Result<
        tokio_rustls::rustls::client::danger::ServerCertVerified,
        tokio_rustls::rustls::Error,
    > {
        let mut chain = Vec::with_capacity(1 + intermediates.len());
        chain.push(end_entity.as_ref().to_vec());
        for ic in intermediates {
            chain.push(ic.as_ref().to_vec());
        }
        *self.captured.lock().unwrap_or_else(|e| e.into_inner()) = chain;
        Ok(tokio_rustls::rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        msg: &[u8],
        cert: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        dss: &tokio_rustls::rustls::DigitallySignedStruct,
    ) -> Result<
        tokio_rustls::rustls::client::danger::HandshakeSignatureValid,
        tokio_rustls::rustls::Error,
    > {
        tokio_rustls::rustls::crypto::verify_tls12_signature(msg, cert, dss, &self.algs)
    }

    fn verify_tls13_signature(
        &self,
        msg: &[u8],
        cert: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        dss: &tokio_rustls::rustls::DigitallySignedStruct,
    ) -> Result<
        tokio_rustls::rustls::client::danger::HandshakeSignatureValid,
        tokio_rustls::rustls::Error,
    > {
        tokio_rustls::rustls::crypto::verify_tls13_signature(msg, cert, dss, &self.algs)
    }

    fn supported_verify_schemes(&self) -> Vec<tokio_rustls::rustls::SignatureScheme> {
        self.algs.supported_schemes()
    }
}

#[allow(deprecated)]
async fn inspect_live_tls(host: &str, port: u16, sni: &str) -> Result<LiveTlsInfo, String> {
    use tokio_rustls::rustls::{ClientConfig, RootCertStore};
    use tokio_rustls::TlsConnector;

    let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
    let server_name = tokio_rustls::rustls::pki_types::ServerName::try_from(sni.to_string())
        .map_err(|_| format!("Invalid TLS SNI / host '{sni}'"))?;

    // First capture full DER chain and negotiated protocol/cipher
    let captured = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
    let verifier = Arc::new(CapturingCertVerifier {
        algs: provider.signature_verification_algorithms,
        captured: Arc::clone(&captured),
    });
    let capture_cfg = ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_safe_default_protocol_versions()
        .map_err(|e| e.to_string())?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();

    let tcp = tokio::time::timeout(Duration::from_millis(3000), TcpStream::connect((host, port)))
        .await
        .map_err(|_| format!("TLS TCP connect to {host}:{port} timed out"))?
        .map_err(|e| format!("TLS TCP connect to {host}:{port} failed: {e}"))?;

    let tls_stream = tokio::time::timeout(
        Duration::from_millis(3500),
        TlsConnector::from(Arc::new(capture_cfg)).connect(server_name.clone(), tcp),
    )
    .await
    .map_err(|_| "TLS handshake timed out".to_string())?
    .map_err(|e| format!("TLS handshake failed: {e}"))?;

    let (_, conn) = tls_stream.get_ref();
    let protocol = conn
        .protocol_version()
        .map(|v| format!("{v:?}"))
        .unwrap_or_else(|| "TLS".into());
    let cipher = conn
        .negotiated_cipher_suite()
        .map(|c| format!("{:?}", c.suite()))
        .unwrap_or_else(|| "unknown".into());

    let ders = captured.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let certs = parse_der_cert_chain(&ders);

    // Second, verify captured chain against system root CA store without opening a second network socket!
    let mut roots = RootCertStore::empty();
    let native = rustls_native_certs::load_native_certs();
    for cert in native.certs {
        let _ = roots.add(cert);
    }
    let (verified, verify_note) = if ders.is_empty() {
        (false, "Peer presented no X.509 certificate".to_string())
    } else if let Ok(strict_verifier) =
        tokio_rustls::rustls::client::WebPkiServerVerifier::builder_with_provider(
            Arc::new(roots),
            provider,
        )
        .build()
    {
        use tokio_rustls::rustls::client::danger::ServerCertVerifier as _;
        let ee = tokio_rustls::rustls::pki_types::CertificateDer::from(ders[0].as_slice());
        let inter: Vec<tokio_rustls::rustls::pki_types::CertificateDer<'_>> = ders[1..]
            .iter()
            .map(|d| tokio_rustls::rustls::pki_types::CertificateDer::from(d.as_slice()))
            .collect();
        let now = tokio_rustls::rustls::pki_types::UnixTime::now();
        match strict_verifier.verify_server_cert(&ee, &inter, &server_name, &[], now) {
            Ok(_) => (true, "Trusted by system Root CA store".to_string()),
            Err(e) => (false, format!("Untrusted certificate chain: {e}")),
        }
    } else {
        (false, "Unable to initialize system Root CA verifier".to_string())
    };

    Ok(LiveTlsInfo {
        protocol,
        cipher,
        verified,
        verify_note,
        certs,
    })
}

// ============================================================================
// Pure-Rust ASN.1 DER X.509 Certificate Inspector
// ============================================================================

pub fn parse_der_cert_chain(ders: &[Vec<u8>]) -> Vec<NetDiagTlsCert> {
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let total = ders.len();
    ders.iter()
        .enumerate()
        .filter_map(|(depth, der)| parse_single_der_cert(der, depth, total, now_secs))
        .collect()
}

fn parse_single_der_cert(
    der: &[u8],
    depth: usize,
    total: usize,
    now_secs: i64,
) -> Option<NetDiagTlsCert> {
    let (_, cert_seq, _) = read_der_tlv(der).filter(|(t, _, _)| *t == 0x30)?;
    let (_, tbs, _) = read_der_tlv(cert_seq).filter(|(t, _, _)| *t == 0x30)?;

    let mut cur = tbs;
    let (first_tag, _, rest_after_ver) = read_der_tlv(cur)?;
    if first_tag == 0xa0 {
        cur = rest_after_ver;
    }
    let (serial_tag, serial_bytes, cur) = read_der_tlv(cur)?;
    if serial_tag != 0x02 {
        return None;
    }
    let serial_hex = hex::encode_upper(serial_bytes);
    let (_, _sig_alg, cur) = read_der_tlv(cur)?;
    let (_, issuer_seq, cur) = read_der_tlv(cur)?;
    let issuer = parse_x509_name(issuer_seq);
    let (_, validity_seq, cur) = read_der_tlv(cur)?;
    let (nb_tag, nb_val, val_rest) = read_der_tlv(validity_seq)?;
    let (na_tag, na_val, _) = read_der_tlv(val_rest)?;
    let (valid_from, _) = parse_asn1_time(nb_tag, nb_val);
    let (valid_to, not_after_epoch) = parse_asn1_time(na_tag, na_val);
    let days_remaining = (not_after_epoch - now_secs).div_euclid(86_400);

    let (_, subject_seq, cur) = read_der_tlv(cur)?;
    let subject = parse_x509_name(subject_seq);
    let (_, _spki, mut ext_rem) = read_der_tlv(cur)?;

    let mut san_list = Vec::new();
    while let Some((tag, val, next)) = read_der_tlv(ext_rem) {
        ext_rem = next;
        if tag == 0xa3 {
            if let Some((0x30, mut exts, _)) = read_der_tlv(val) {
                while let Some((0x30, ext_item, next_e)) = read_der_tlv(exts) {
                    exts = next_e;
                    if let Some((0x06, oid_b, mut er)) = read_der_tlv(ext_item) {
                        if decode_oid(oid_b) == "2.5.29.17" {
                            while let Some((etag, eval, enext)) = read_der_tlv(er) {
                                er = enext;
                                if etag == 0x04 {
                                    san_list = parse_san_extension(eval);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let sha256_fingerprint = hex::encode_upper(Sha256::digest(der));
    let is_self_signed = !subject.is_empty() && subject == issuer;
    let role = if depth == 0 {
        "leaf".to_string()
    } else if depth + 1 == total && is_self_signed {
        "root".to_string()
    } else {
        "intermediate".to_string()
    };

    Some(NetDiagTlsCert {
        depth,
        role,
        subject,
        issuer,
        valid_from,
        valid_to,
        days_remaining,
        serial_hex,
        sha256_fingerprint,
        san_list,
        is_self_signed,
    })
}

fn read_der_tlv(buf: &[u8]) -> Option<(u8, &[u8], &[u8])> {
    let tag = *buf.first()?;
    let b1 = *buf.get(1)?;
    let (len, hdr_len) = if (b1 & 0x80) == 0 {
        (b1 as usize, 2usize)
    } else {
        let nbytes = (b1 & 0x7f) as usize;
        if nbytes == 0 || nbytes > 4 || buf.len() < 2 + nbytes {
            return None;
        }
        let mut l = 0usize;
        for i in 0..nbytes {
            l = (l << 8) | (buf[2 + i] as usize);
        }
        (l, 2 + nbytes)
    };
    let val = buf.get(hdr_len..hdr_len + len)?;
    let rest = &buf[hdr_len + len..];
    Some((tag, val, rest))
}

fn decode_oid(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    let first = bytes[0];
    let mut parts = vec![
        (first / 40).min(2).to_string(),
        (if first >= 80 { first - 80 } else { first % 40 }).to_string(),
    ];
    let mut acc = 0u64;
    for &b in &bytes[1..] {
        acc = (acc << 7) | u64::from(b & 0x7f);
        if (b & 0x80) == 0 {
            parts.push(acc.to_string());
            acc = 0;
        }
    }
    parts.join(".")
}

fn parse_x509_name(seq: &[u8]) -> String {
    let mut attrs = Vec::new();
    let mut rem = seq;
    while let Some((0x31, rdn_set, next_rem)) = read_der_tlv(rem) {
        rem = next_rem;
        let mut srem = rdn_set;
        while let Some((0x30, atv, next_s)) = read_der_tlv(srem) {
            srem = next_s;
            if let Some((0x06, oid_b, val_rem)) = read_der_tlv(atv) {
                if let Some((vtag, vbytes, _)) = read_der_tlv(val_rem) {
                    let label = match decode_oid(oid_b).as_str() {
                        "2.5.4.3" => "CN",
                        "2.5.4.10" => "O",
                        "2.5.4.11" => "OU",
                        "2.5.4.6" => "C",
                        _ => continue,
                    };
                    let val = if vtag == 0x1e {
                        let units: Vec<u16> = vbytes
                            .chunks_exact(2)
                            .map(|c| u16::from_be_bytes([c[0], c[1]]))
                            .collect();
                        String::from_utf16_lossy(&units)
                    } else {
                        String::from_utf8_lossy(vbytes).into_owned()
                    };
                    attrs.push(format!("{label}={val}"));
                }
            }
        }
    }
    attrs.join(", ")
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let yr = y - i64::from(m <= 2);
    let era = if yr >= 0 { yr } else { yr - 399 } / 400;
    let yoe = yr - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn parse_asn1_time(tag: u8, val: &[u8]) -> (String, i64) {
    let s = String::from_utf8_lossy(val);
    let digits: String = s.chars().take_while(|c| c.is_ascii_digit()).collect();
    let (year, rest) = if tag == 0x17 && digits.len() >= 10 {
        let yy: i64 = digits[..2].parse().unwrap_or(0);
        (if yy >= 50 { 1900 + yy } else { 2000 + yy }, &digits[2..])
    } else if digits.len() >= 12 {
        (digits[..4].parse().unwrap_or(1970), &digits[4..])
    } else {
        return (s.into_owned(), 0);
    };
    let mon: i64 = rest.get(0..2).and_then(|x| x.parse().ok()).unwrap_or(1);
    let day: i64 = rest.get(2..4).and_then(|x| x.parse().ok()).unwrap_or(1);
    let hr: i64 = rest.get(4..6).and_then(|x| x.parse().ok()).unwrap_or(0);
    let min: i64 = rest.get(6..8).and_then(|x| x.parse().ok()).unwrap_or(0);
    let sec: i64 = rest.get(8..10).and_then(|x| x.parse().ok()).unwrap_or(0);
    let iso = format!("{year:04}-{mon:02}-{day:02}T{hr:02}:{min:02}:{sec:02}Z");
    let epoch = days_from_civil(year, mon, day) * 86_400 + hr * 3600 + min * 60 + sec;
    (iso, epoch)
}

fn parse_san_extension(octets: &[u8]) -> Vec<String> {
    let Some((0x30, mut names, _)) = read_der_tlv(octets) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    while let Some((tag, val, rest)) = read_der_tlv(names) {
        names = rest;
        match tag {
            0x82 | 0x86 => out.push(String::from_utf8_lossy(val).into_owned()),
            0x87 => {
                if val.len() == 4 {
                    out.push(Ipv4Addr::new(val[0], val[1], val[2], val[3]).to_string());
                } else if val.len() == 16 {
                    let mut arr = [0u8; 16];
                    arr.copy_from_slice(val);
                    out.push(Ipv6Addr::from(arr).to_string());
                }
            }
            _ => {}
        }
    }
    out
}
