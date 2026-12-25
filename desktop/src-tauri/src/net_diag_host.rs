//! Dual-Vantage (`"local"` & `"ssh"` `op = 28`) Network & TLS X.509 Diagnostics Host (`net_diag_host.rs`).

use crate::proc_util::configure_background_tokio_command;
use crate::terminal_ssh::TerminalManager;
use crate::x509_inspect::{inspect_der_cert_chain, inspect_pem_cert_chain, TlsCertificateHop};
use serde::Serialize;
use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::AsyncReadExt;
use tokio::net::{lookup_host, TcpStream};
use tokio::process::Command;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TcpPortProbeRow {
    pub host: String,
    pub port: u16,
    pub reachable: bool,
    pub latency_ms: Option<f64>,
    pub banner_or_error: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DnsRecordRow {
    pub record_type: String,
    pub value: String,
    pub ttl: Option<u32>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MtrHopRow {
    pub hop: u32,
    pub host: String,
    pub loss_pct: f64,
    pub avg_ms: f64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkDiagnosticResult {
    pub vantage: String,
    pub mode: String,
    pub host: String,
    pub port: Option<u16>,
    pub elapsed_ms: u64,
    pub summary: String,
    pub raw_output: Option<String>,
    pub tcp_rows: Option<Vec<TcpPortProbeRow>>,
    pub dns_records: Option<Vec<DnsRecordRow>>,
    pub mtr_hops: Option<Vec<MtrHopRow>>,
    pub tls_protocol: Option<String>,
    pub tls_cipher: Option<String>,
    pub tls_verified: Option<bool>,
    pub cert_chain: Option<Vec<TlsCertificateHop>>,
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
    ) -> Result<tokio_rustls::rustls::client::danger::ServerCertVerified, tokio_rustls::rustls::Error> {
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
    ) -> Result<tokio_rustls::rustls::client::danger::HandshakeSignatureValid, tokio_rustls::rustls::Error> {
        tokio_rustls::rustls::crypto::verify_tls12_signature(msg, cert, dss, &self.algs)
    }
    fn verify_tls13_signature(
        &self,
        msg: &[u8],
        cert: &tokio_rustls::rustls::pki_types::CertificateDer<'_>,
        dss: &tokio_rustls::rustls::DigitallySignedStruct,
    ) -> Result<tokio_rustls::rustls::client::danger::HandshakeSignatureValid, tokio_rustls::rustls::Error> {
        tokio_rustls::rustls::crypto::verify_tls13_signature(msg, cert, dss, &self.algs)
    }
    fn supported_verify_schemes(&self) -> Vec<tokio_rustls::rustls::SignatureScheme> {
        self.algs.supported_schemes()
    }
}

pub async fn run_network_diagnostic(
    term_mgr: &Arc<TerminalManager>,
    vantage: String,
    ssh_session_id: Option<u64>,
    mode: String,
    host: String,
    port: Option<u16>,
    sni: Option<String>,
) -> Result<NetworkDiagnosticResult, String> {
    let clean_host = host
        .trim()
        .trim_start_matches("https://")
        .trim_start_matches("http://")
        .split('/')
        .next()
        .unwrap_or("")
        .trim();
    if clean_host.is_empty() {
        return Err("Diagnostic target host is required".into());
    }
    let (host_only, inline_port) = if !clean_host.starts_with('[') && clean_host.matches(':').count() == 1 {
        match clean_host.rsplit_once(':') {
            Some((h, p)) => (h, p.parse::<u16>().ok()),
            None => (clean_host, None),
        }
    } else {
        (clean_host.trim_matches(['[', ']']), None)
    };
    let eff_port = port.filter(|&p| p > 0).or(inline_port);
    let started = Instant::now();
    let v = vantage.trim().to_ascii_lowercase();
    let m = mode.trim();

    if v == "ssh" {
        let sid = ssh_session_id.ok_or("Active SSH session ID is required for SSH vantage diagnostics")?;
        return run_ssh_vantage_diag(term_mgr, sid, m, host_only, eff_port, sni.as_deref(), started).await;
    }
    run_local_vantage_diag(m, host_only, eff_port, sni.as_deref(), started).await
}

async fn probe_local_tcp_one(host: &str, port: u16) -> TcpPortProbeRow {
    let t0 = Instant::now();
    match tokio::time::timeout(Duration::from_millis(3200), TcpStream::connect((host, port))).await {
        Ok(Ok(mut stream)) => {
            let ms = (t0.elapsed().as_secs_f64() * 1000.0 * 100.0).round() / 100.0;
            let mut buf = [0u8; 96];
            let banner = match tokio::time::timeout(Duration::from_millis(180), stream.read(&mut buf)).await {
                Ok(Ok(n)) if n > 0 => String::from_utf8_lossy(&buf[..n]).lines().next().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned),
                _ => None,
            };
            TcpPortProbeRow { host: host.to_string(), port, reachable: true, latency_ms: Some(ms), banner_or_error: banner }
        }
        Ok(Err(e)) => TcpPortProbeRow { host: host.to_string(), port, reachable: false, latency_ms: None, banner_or_error: Some(e.to_string()) },
        Err(_) => TcpPortProbeRow { host: host.to_string(), port, reachable: false, latency_ms: None, banner_or_error: Some("Connection timed out".into()) },
    }
}

fn empty_diag_res(vantage: &str, mode: &str, host: &str, port: Option<u16>, elapsed_ms: u64, summary: String) -> NetworkDiagnosticResult {
    NetworkDiagnosticResult {
        vantage: vantage.into(), mode: mode.into(), host: host.into(), port, elapsed_ms, summary,
        raw_output: None, tcp_rows: None, dns_records: None, mtr_hops: None,
        tls_protocol: None, tls_cipher: None, tls_verified: None, cert_chain: None,
    }
}

#[allow(deprecated)]
async fn run_local_vantage_diag(
    mode: &str,
    host: &str,
    port: Option<u16>,
    sni: Option<&str>,
    started: Instant,
) -> Result<NetworkDiagnosticResult, String> {
    match mode {
        "tcpMatrix" | "tcp" => {
            let ports: Vec<u16> = match port {
                Some(p) => vec![p],
                None => vec![22, 80, 443, 3306, 5432, 6379, 8080, 9092],
            };
            let mut futs = Vec::with_capacity(ports.len());
            for p in ports {
                futs.push(probe_local_tcp_one(host, p));
            }
            let rows = futures_util::future::join_all(futs).await;
            let open_cnt = rows.iter().filter(|r| r.reachable).count();
            let mut r = empty_diag_res("local", "tcpMatrix", host, port, started.elapsed().as_millis() as u64, format!("{open_cnt}/{} TCP port(s) reachable on {host}", rows.len()));
            r.tcp_rows = Some(rows);
            Ok(r)
        }
        "dns" => {
            let mut records = Vec::new();
            let mut seen = HashSet::new();
            if let Ok(addrs) = lookup_host((host, 443)).await {
                for sa in addrs {
                    let ip = sa.ip().to_string();
                    if seen.insert(ip.clone()) {
                        records.push(DnsRecordRow {
                            record_type: if sa.is_ipv4() { "A".into() } else { "AAAA".into() },
                            value: ip,
                            ttl: None,
                        });
                    }
                }
            }
            let mut cmd = Command::new("nslookup");
            cmd.arg(host);
            configure_background_tokio_command(&mut cmd);
            let raw_out = if let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(5), cmd.output()).await {
                let s = String::from_utf8_lossy(&out.stdout).into_owned();
                for line in s.lines() {
                    if let Some((_, cname)) = line.split_once("canonical name =") {
                        let v = cname.trim().trim_end_matches('.').to_string();
                        if !v.is_empty() && seen.insert(format!("CNAME:{v}")) {
                            records.push(DnsRecordRow {
                                record_type: "CNAME".into(),
                                value: v,
                                ttl: None,
                            });
                        }
                    }
                }
                Some(s)
            } else {
                None
            };
            let mut r = empty_diag_res("local", "dns", host, None, started.elapsed().as_millis() as u64, format!("Resolved {} DNS record(s) for {host}", records.len()));
            r.raw_output = raw_out;
            r.dns_records = Some(records);
            Ok(r)
        }
        "mtr" | "trace" => {
            let mut cmd = if cfg!(windows) {
                let mut c = Command::new("tracert");
                c.args(["-d", "-h", "16", "-w", "700", host]);
                c
            } else {
                let mut c = Command::new("traceroute");
                c.args(["-n", "-q", "1", "-w", "1", "-m", "16", host]);
                c
            };
            configure_background_tokio_command(&mut cmd);
            let out = tokio::time::timeout(Duration::from_secs(18), cmd.output())
                .await
                .map_err(|_| "Traceroute timed out".to_string())?
                .map_err(|e| format!("Failed to run traceroute: {e}"))?;
            let raw = String::from_utf8_lossy(&out.stdout).into_owned();
            let hops = parse_traceroute_hops(&raw);
            let mut r = empty_diag_res("local", "mtr", host, None, started.elapsed().as_millis() as u64, format!("Traced {} network hop(s) toward {host}", hops.len()));
            r.raw_output = Some(raw);
            r.mtr_hops = Some(hops);
            Ok(r)
        }
        "tls" => {
            let pt = port.unwrap_or(443);
            let sni_host = sni.map(str::trim).filter(|s| !s.is_empty()).unwrap_or(host);
            let captured = Arc::new(Mutex::new(Vec::new()));
            let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
            let cfg = tokio_rustls::rustls::ClientConfig::builder_with_provider(Arc::clone(&provider))
                .with_safe_default_protocol_versions()
                .map_err(|e| e.to_string())?
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(CapturingCertVerifier {
                    algs: provider.signature_verification_algorithms,
                    captured: Arc::clone(&captured),
                }))
                .with_no_client_auth();
            let tcp = tokio::time::timeout(Duration::from_secs(8), TcpStream::connect((host, pt)))
                .await
                .map_err(|_| format!("TLS TCP connect to {host}:{pt} timed out"))?
                .map_err(|e| format!("TLS TCP connect failed: {e}"))?;
            let sni_name = tokio_rustls::rustls::pki_types::ServerName::try_from(sni_host.to_string())
                .or_else(|_| tokio_rustls::rustls::pki_types::ServerName::try_from("localhost".to_string()))
                .map_err(|_| "Invalid SNI hostname".to_string())?;
            let tls_stream = tokio_rustls::TlsConnector::from(Arc::new(cfg))
                .connect(sni_name.clone(), tcp)
                .await
                .map_err(|e| format!("TLS handshake failed: {e}"))?;
            let (_, conn_info) = tls_stream.get_ref();
            let proto = conn_info
                .protocol_version()
                .map(|v| format!("{v:?}"))
                .unwrap_or_else(|| "TLS".into());
            let cipher = conn_info
                .negotiated_cipher_suite()
                .map(|c| format!("{:?}", c.suite()))
                .unwrap_or_default();

            // Verify against system root store on a fast check so `tlsVerified` is 100% accurate
            let verified = verify_against_native_roots(host, pt, sni_host).await;
            let ders = captured.lock().unwrap_or_else(|e| e.into_inner()).clone();
            let chain = inspect_der_cert_chain(&ders);
            let leaf_days = chain.first().map(|c| c.days_remaining).unwrap_or(0);
            Ok(NetworkDiagnosticResult {
                vantage: "local".into(),
                mode: "tls".into(),
                host: host.to_string(),
                port: Some(pt),
                elapsed_ms: started.elapsed().as_millis() as u64,
                summary: format!(
                    "{proto} ({cipher}) — {} cert(s), leaf expires in {leaf_days} day(s)",
                    chain.len()
                ),
                raw_output: None,
                tcp_rows: None,
                dns_records: None,
                mtr_hops: None,
                tls_protocol: Some(proto),
                tls_cipher: Some(cipher),
                tls_verified: Some(verified),
                cert_chain: Some(chain),
            })
        }
        other => Err(format!("Unsupported network diagnostic mode '{other}'")),
    }
}

async fn verify_against_native_roots(host: &str, port: u16, sni: &str) -> bool {
    let Ok(Ok(tcp)) = tokio::time::timeout(Duration::from_secs(4), TcpStream::connect((host, port))).await else {
        return false;
    };
    crate::services_host::wrap_tls_stream(tcp, sni, "", false).await.is_ok()
}

async fn run_ssh_vantage_diag(
    term_mgr: &Arc<TerminalManager>,
    sid: u64,
    mode: &str,
    host: &str,
    port: Option<u16>,
    sni: Option<&str>,
    started: Instant,
) -> Result<NetworkDiagnosticResult, String> {
    match mode {
        "tcpMatrix" | "tcp" => {
            let ports: Vec<u16> = match port {
                Some(p) => vec![p],
                None => vec![22, 80, 443, 3306, 5432, 6379, 8080, 9092],
            };
            let mut rows = Vec::with_capacity(ports.len());
            for p in ports {
                let sel = if host.contains(':') {
                    format!("tcp:[{host}]:{p}")
                } else {
                    format!("tcp:{host}:{p}")
                };
                let raw = term_mgr.remote_net_diag(sid, sel).await?;
                let line = raw.strip_prefix("fastshell-net-tcp-v1\n").unwrap_or(&raw).lines().next().unwrap_or("");
                let cols: Vec<&str> = line.splitn(3, '\t').collect();
                let ok = cols.first() == Some(&"ok");
                let ms = cols.get(1).and_then(|s| s.parse::<f64>().ok());
                let detail = cols.get(2).map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
                rows.push(TcpPortProbeRow {
                    host: host.to_string(),
                    port: p,
                    reachable: ok,
                    latency_ms: if ok { ms } else { None },
                    banner_or_error: detail,
                });
            }
            let open_cnt = rows.iter().filter(|r| r.reachable).count();
            Ok(NetworkDiagnosticResult {
                vantage: "ssh".into(),
                mode: "tcpMatrix".into(),
                host: host.to_string(),
                port,
                elapsed_ms: started.elapsed().as_millis() as u64,
                summary: format!("SSH Bastion Vantage: {open_cnt}/{} TCP port(s) reachable on {host}", rows.len()),
                raw_output: None,
                tcp_rows: Some(rows),
                dns_records: None,
                mtr_hops: None,
                tls_protocol: None,
                tls_cipher: None,
                tls_verified: None,
                cert_chain: None,
            })
        }
        "dns" => {
            let raw = term_mgr.remote_net_diag(sid, format!("dns:{host}")).await?;
            let body = raw.strip_prefix("fastshell-net-dns-v1\n").unwrap_or(&raw);
            let mut records = Vec::new();
            let mut seen = HashSet::new();
            for tok in body.split_whitespace() {
                let clean = tok.trim_matches([',', ';', '(', ')']);
                if let Ok(ip) = clean.parse::<std::net::IpAddr>() {
                    let s = ip.to_string();
                    if seen.insert(s.clone()) {
                        records.push(DnsRecordRow {
                            record_type: if ip.is_ipv4() { "A".into() } else { "AAAA".into() },
                            value: s,
                            ttl: None,
                        });
                    }
                }
            }
            Ok(NetworkDiagnosticResult {
                vantage: "ssh".into(),
                mode: "dns".into(),
                host: host.to_string(),
                port: None,
                elapsed_ms: started.elapsed().as_millis() as u64,
                summary: format!("SSH Bastion Vantage: {} DNS record(s) for {host}", records.len()),
                raw_output: Some(body.to_string()),
                tcp_rows: None,
                dns_records: Some(records),
                mtr_hops: None,
                tls_protocol: None,
                tls_cipher: None,
                tls_verified: None,
                cert_chain: None,
            })
        }
        "mtr" | "trace" => {
            let raw = term_mgr.remote_net_diag(sid, format!("trace:{host}")).await?;
            let body = raw.strip_prefix("fastshell-net-trace-v1\n").unwrap_or(&raw);
            let hops = parse_traceroute_hops(body);
            Ok(NetworkDiagnosticResult {
                vantage: "ssh".into(),
                mode: "mtr".into(),
                host: host.to_string(),
                port: None,
                elapsed_ms: started.elapsed().as_millis() as u64,
                summary: format!("SSH Bastion Vantage: {} network hop(s) toward {host}", hops.len()),
                raw_output: Some(body.to_string()),
                tcp_rows: None,
                dns_records: None,
                mtr_hops: Some(hops),
                tls_protocol: None,
                tls_cipher: None,
                tls_verified: None,
                cert_chain: None,
            })
        }
        "tls" => {
            let pt = port.unwrap_or(443);
            let sni_s = sni.map(str::trim).filter(|s| !s.is_empty()).unwrap_or(host);
            let sel = format!("tls:{host}:{pt}:{sni_s}");
            let raw = term_mgr.remote_net_diag(sid, sel).await?;
            let body = raw.strip_prefix("fastshell-net-tls-v1\n").unwrap_or(&raw);
            let chain = inspect_pem_cert_chain(body);
            let proto = body
                .lines()
                .find_map(|l| l.trim().strip_prefix("Protocol").and_then(|r| r.split_once(':')).map(|(_, v)| v.trim().to_string()))
                .or_else(|| body.lines().find_map(|l| l.contains("TLSv1.").then(|| l.trim().to_string())));
            let cipher = body
                .lines()
                .find_map(|l| l.trim().strip_prefix("Cipher").and_then(|r| r.split_once(':')).map(|(_, v)| v.trim().to_string()));
            let verified = body.contains("Verify return code: 0 (ok)");
            let leaf_days = chain.first().map(|c| c.days_remaining).unwrap_or(0);
            Ok(NetworkDiagnosticResult {
                vantage: "ssh".into(),
                mode: "tls".into(),
                host: host.to_string(),
                port: Some(pt),
                elapsed_ms: started.elapsed().as_millis() as u64,
                summary: format!(
                    "SSH Bastion TLS — {} cert(s), leaf expires in {leaf_days} day(s)",
                    chain.len()
                ),
                raw_output: Some(body.to_string()),
                tcp_rows: None,
                dns_records: None,
                mtr_hops: None,
                tls_protocol: proto,
                tls_cipher: cipher,
                tls_verified: Some(verified),
                cert_chain: Some(chain),
            })
        }
        other => Err(format!("Unsupported SSH diagnostic mode '{other}'")),
    }
}

fn parse_traceroute_hops(raw: &str) -> Vec<MtrHopRow> {
    let mut hops = Vec::new();
    for line in raw.lines() {
        let toks: Vec<&str> = line.split_whitespace().collect();
        let Some(hop_num) = toks.first().and_then(|t| t.trim_end_matches('.').parse::<u32>().ok()) else {
            continue;
        };
        if toks.get(1) == Some(&"*") {
            hops.push(MtrHopRow {
                hop: hop_num,
                host: "*".into(),
                loss_pct: 100.0,
                avg_ms: 0.0,
            });
            continue;
        }
        let mut host_ip = String::new();
        let mut ms_val = 0.0f64;
        let mut loss = 0.0f64;
        for (idx, &t) in toks.iter().enumerate().skip(1) {
            if t.ends_with('%') {
                if let Ok(pct) = t.trim_end_matches('%').parse::<f64>() {
                    loss = pct;
                }
            } else if (t.eq_ignore_ascii_case("ms") || t.ends_with("ms")) && ms_val == 0.0 {
                let num_s = if t.eq_ignore_ascii_case("ms") {
                    toks.get(idx - 1).copied().unwrap_or("")
                } else {
                    t.trim_end_matches("ms")
                };
                if let Ok(v) = num_s.trim_start_matches('<').parse::<f64>() {
                    ms_val = v;
                }
            } else if host_ip.is_empty() && (t.contains('.') || t.contains(':')) && !t.ends_with("ms") {
                host_ip = t.trim_matches(['(', ')', '[', ']']).to_string();
            }
        }
        if !host_ip.is_empty() {
            hops.push(MtrHopRow {
                hop: hop_num,
                host: host_ip,
                loss_pct: loss,
                avg_ms: ms_val,
            });
        }
    }
    hops
}
