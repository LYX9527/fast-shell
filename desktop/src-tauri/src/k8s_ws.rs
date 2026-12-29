//! Kubernetes `v4.channel.k8s.io` WebSocket Streaming (`/exec` & `/portforward` + Auto-Bridge) (`k8s_ws.rs`).

use crate::k8s_host::{K8sHost, K8sPortForwardItem, K8sTunnelSpec};
use crate::k8s_kubeconfig::{resolve_k8s_profile, K8sResolvedEndpoint};
use crate::services_host::{parse_all_pem_cert_ders, AsyncReadWrite, NoVerifyTlsCert};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{ConnectionProfile, WorkbenchStore};
use base64::Engine as _;
use rand::Rng as _;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

pub(crate) struct ActiveK8sPortForward {
    pub info: K8sPortForwardItem,
    pub abort: tokio::task::AbortHandle,
}

fn parse_pem_private_key(pem: &str) -> Result<tokio_rustls::rustls::pki_types::PrivateKeyDer<'static>, String> {
    use tokio_rustls::rustls::pki_types::{PrivateKeyDer, PrivatePkcs1KeyDer, PrivatePkcs8KeyDer, PrivateSec1KeyDer};
    for (begin, end, kind) in [
        ("-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", 8u8),
        ("-----BEGIN RSA PRIVATE KEY-----", "-----END RSA PRIVATE KEY-----", 1u8),
        ("-----BEGIN EC PRIVATE KEY-----", "-----END EC PRIVATE KEY-----", 2u8),
    ] {
        if let Some(s) = pem.find(begin) {
            let after = &pem[s + begin.len()..];
            if let Some(e) = after.find(end) {
                let clean: String = after[..e].chars().filter(|c| !c.is_whitespace()).collect();
                let der = base64::engine::general_purpose::STANDARD.decode(clean).map_err(|_| "Invalid Base64 in client key PEM".to_string())?;
                return Ok(match kind {
                    8 => PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(der)),
                    1 => PrivateKeyDer::Pkcs1(PrivatePkcs1KeyDer::from(der)),
                    _ => PrivateKeyDer::Sec1(PrivateSec1KeyDer::from(der)),
                });
            }
        }
    }
    Err("Unsupported or missing PEM private key block".into())
}

#[allow(deprecated)]
async fn open_k8s_ws_channel(
    ep: &K8sResolvedEndpoint,
    term_mgr: &Arc<TerminalManager>,
    path_and_query: &str,
) -> Result<(Box<dyn AsyncReadWrite>, Option<EphemeralTunnel>), String> {
    let mut tun = None;
    let tcp = if !ep.ssh_tunnel_profile_id.is_empty() {
        let t = term_mgr.open_ephemeral_tunnel(&ep.ssh_tunnel_profile_id, &ep.orig_host, ep.orig_port).await?;
        let lp = t.local_port;
        tun = Some(t);
        TcpStream::connect(("127.0.0.1", lp)).await.map_err(|e| format!("K8s SSH tunnel connect failed: {e}"))?
    } else {
        TcpStream::connect((ep.orig_host.as_str(), ep.orig_port)).await.map_err(|e| format!("K8s TCP connect failed: {e}"))?
    };
    let _ = tcp.set_nodelay(true);

    let mut stream: Box<dyn AsyncReadWrite> = if ep.is_tls {
        use tokio_rustls::rustls::{pki_types::{CertificateDer, ServerName}, ClientConfig, RootCertStore};
        let provider = Arc::new(tokio_rustls::rustls::crypto::ring::default_provider());
        let builder = ClientConfig::builder_with_provider(Arc::clone(&provider)).with_safe_default_protocol_versions().map_err(|e| e.to_string())?;
        let has_mtls = !ep.client_cert_pem.trim().is_empty() && !ep.client_key_pem.trim().is_empty();
        let cfg = if ep.insecure_skip_verify {
            let verifier = Arc::new(NoVerifyTlsCert(provider.signature_verification_algorithms));
            if has_mtls {
                let certs: Vec<CertificateDer<'static>> = parse_all_pem_cert_ders(&ep.client_cert_pem)?.into_iter().map(CertificateDer::from).collect();
                builder.dangerous().with_custom_certificate_verifier(verifier).with_client_auth_cert(certs, parse_pem_private_key(&ep.client_key_pem)?).map_err(|e| e.to_string())?
            } else {
                builder.dangerous().with_custom_certificate_verifier(verifier).with_no_client_auth()
            }
        } else {
            let mut roots = RootCertStore::empty();
            for c in rustls_native_certs::load_native_certs().certs {
                let _ = roots.add(c);
            }
            for der in parse_all_pem_cert_ders(&ep.ca_pem)? {
                roots.add(CertificateDer::from(der)).map_err(|e| e.to_string())?;
            }
            let with_roots = builder.with_root_certificates(roots);
            if has_mtls {
                let certs: Vec<CertificateDer<'static>> = parse_all_pem_cert_ders(&ep.client_cert_pem)?.into_iter().map(CertificateDer::from).collect();
                with_roots.with_client_auth_cert(certs, parse_pem_private_key(&ep.client_key_pem)?).map_err(|e| e.to_string())?
            } else {
                with_roots.with_no_client_auth()
            }
        };
        let sni = ServerName::try_from(ep.orig_host.trim_matches(['[', ']']).to_string())
            .or_else(|_| ServerName::try_from("kubernetes.default.svc".to_string()))
            .map_err(|_| "Invalid K8s TLS server name".to_string())?;
        Box::new(tokio_rustls::TlsConnector::from(Arc::new(cfg)).connect(sni, tcp).await.map_err(|e| format!("K8s TLS handshake failed: {e}"))?)
    } else {
        Box::new(tcp)
    };

    let base_path = url::Url::parse(&ep.server_url).ok().map(|u| u.path().trim_end_matches('/').to_string()).unwrap_or_default();
    let mut nonce = [0u8; 16];
    rand::rng().fill_bytes(&mut nonce);
    let ws_key = base64::engine::general_purpose::STANDARD.encode(nonce);

    let mut req = format!(
        "GET {base_path}{path_and_query} HTTP/1.1\r\nHost: {}:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {ws_key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: v4.channel.k8s.io\r\n",
        ep.orig_host, ep.orig_port
    );
    if !ep.bearer_token.is_empty() {
        req.push_str(&format!("Authorization: Bearer {}\r\n", ep.bearer_token));
    } else if let Some((ref u, ref pw)) = ep.basic_auth {
        req.push_str(&format!("Authorization: Basic {}\r\n", base64::engine::general_purpose::STANDARD.encode(format!("{u}:{pw}"))));
    }
    req.push_str("\r\n");
    stream.write_all(req.as_bytes()).await.map_err(|e| e.to_string())?;
    stream.flush().await.map_err(|e| e.to_string())?;

    let (mut hdr, mut b) = (Vec::with_capacity(1024), [0u8; 1]);
    while !hdr.ends_with(b"\r\n\r\n") {
        if stream.read(&mut b).await.map_err(|e| e.to_string())? == 0 {
            return Err("K8s WebSocket upgrade closed unexpectedly".into());
        }
        hdr.push(b[0]);
        if hdr.len() > 32 * 1024 {
            return Err("K8s WebSocket upgrade header too large".into());
        }
    }
    let first_line = String::from_utf8_lossy(&hdr).lines().next().unwrap_or("").to_string();
    if !first_line.contains(" 101 ") {
        return Err(format!("K8s WebSocket upgrade rejected: {first_line}"));
    }
    Ok((stream, tun))
}

async fn read_ws_frame<R: tokio::io::AsyncRead + Unpin + ?Sized>(r: &mut R) -> Result<Option<(u8, Vec<u8>)>, String> {
    let mut h = [0u8; 2];
    if r.read_exact(&mut h).await.is_err() {
        return Ok(None);
    }
    let (opcode, masked, mut len) = (h[0] & 0x0f, (h[1] & 0x80) != 0, (h[1] & 0x7f) as usize);
    if len == 126 {
        let mut b = [0u8; 2];
        r.read_exact(&mut b).await.map_err(|e| e.to_string())?;
        len = u16::from_be_bytes(b) as usize;
    } else if len == 127 {
        let mut b = [0u8; 8];
        r.read_exact(&mut b).await.map_err(|e| e.to_string())?;
        len = u64::from_be_bytes(b) as usize;
    }
    let mut mask = [0u8; 4];
    if masked {
        r.read_exact(&mut mask).await.map_err(|e| e.to_string())?;
    }
    let mut payload = vec![0u8; len.min(16 * 1024 * 1024)];
    r.read_exact(&mut payload).await.map_err(|e| e.to_string())?;
    if masked {
        for (i, byte) in payload.iter_mut().enumerate() {
            *byte ^= mask[i & 3];
        }
    }
    Ok(Some((opcode, payload)))
}

async fn write_ws_masked_frame<W: tokio::io::AsyncWrite + Unpin + ?Sized>(w: &mut W, opcode: u8, payload: &[u8]) -> Result<(), String> {
    let mut mask = [0u8; 4];
    rand::rng().fill_bytes(&mut mask);
    let mut frame = Vec::with_capacity(14 + payload.len());
    frame.push(0x80 | (opcode & 0x0f));
    if payload.len() < 126 {
        frame.push(0x80 | (payload.len() as u8));
    } else if payload.len() <= 65535 {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        frame.push(0x80 | 127);
        frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (i, &b) in payload.iter().enumerate() {
        frame.push(b ^ mask[i & 3]);
    }
    w.write_all(&frame).await.map_err(|e| e.to_string())?;
    w.flush().await.map_err(|e| e.to_string())
}

impl K8sHost {
    #[allow(clippy::too_many_arguments)]
    pub async fn exec_command(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        namespace: &str,
        pod: &str,
        container: Option<String>,
        command: &str,
    ) -> Result<String, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns = if namespace.trim().is_empty() { &ep.default_namespace } else { namespace.trim() };
        let mut u = url::Url::parse(&format!("https://k8s.local/api/v1/namespaces/{ns}/pods/{}/exec", pod.trim())).map_err(|e| e.to_string())?;
        {
            let mut qp = u.query_pairs_mut();
            qp.append_pair("stdout", "true").append_pair("stderr", "true").append_pair("command", "sh").append_pair("command", "-c").append_pair("command", command);
            if let Some(c) = container.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) {
                qp.append_pair("container", &c);
            }
        }
        let (mut ws, _tun) = open_k8s_ws_channel(&ep, term_mgr, &format!("{}?{}", u.path(), u.query().unwrap_or(""))).await?;
        let (mut out_bytes, mut err_bytes) = (Vec::new(), Vec::new());
        while let Some((op, payload)) = read_ws_frame(&mut ws).await? {
            if op == 8 {
                break;
            } else if op == 9 {
                let _ = write_ws_masked_frame(&mut ws, 10, &payload).await;
            } else if (op == 1 || op == 2) && !payload.is_empty() {
                match payload[0] {
                    1 => out_bytes.extend_from_slice(&payload[1..]),
                    2 | 3 => err_bytes.extend_from_slice(&payload[1..]),
                    _ => {}
                }
            }
        }
        let _ = write_ws_masked_frame(&mut ws, 8, &[]).await;
        let (stdout_s, stderr_s) = (String::from_utf8_lossy(&out_bytes), String::from_utf8_lossy(&err_bytes));
        if stdout_s.is_empty() && !stderr_s.is_empty() {
            Ok(stderr_s.into_owned())
        } else if !stderr_s.is_empty() && !stderr_s.contains("\"status\":\"Success\"") {
            Ok(format!("{stdout_s}{stderr_s}"))
        } else {
            Ok(stdout_s.into_owned())
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn start_port_forward(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        namespace: &str,
        target_kind: &str,
        target_name: &str,
        remote_port: u16,
        local_port: Option<u16>,
    ) -> Result<K8sPortForwardItem, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns = if namespace.trim().is_empty() { ep.default_namespace.clone() } else { namespace.trim().to_string() };
        let is_svc = matches!(target_kind.trim().to_ascii_lowercase().as_str(), "service" | "svc");
        let (pod_name, pod_port) = if is_svc {
            self.resolve_service_to_ready_pod(&ep, term_mgr, &ns, target_name.trim(), remote_port).await?
        } else {
            (target_name.trim().to_string(), remote_port)
        };

        let listener = TcpListener::bind(("127.0.0.1", local_port.unwrap_or(0))).await.map_err(|e| format!("Failed to bind local port-forward listener: {e}"))?;
        let bound_port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let fwd_id = format!("k8sfwd-{}-{bound_port}", self.next_id.fetch_add(1, Ordering::Relaxed));
        let info = K8sPortForwardItem {
            forward_id: fwd_id.clone(),
            profile_id: profile_id.to_string(),
            namespace: ns.clone(),
            target_kind: if is_svc { "service".into() } else { "pod".into() },
            target_name: target_name.trim().to_string(),
            local_port: bound_port,
            remote_port,
            active: true,
        };

        let tm = Arc::clone(term_mgr);
        let task = tokio::spawn(async move {
            while let Ok((local_tcp, _)) = listener.accept().await {
                let (ep_c, tm_c, ns_c, pod_c) = (ep.clone(), Arc::clone(&tm), ns.clone(), pod_name.clone());
                tokio::spawn(async move {
                    let _ = bridge_single_k8s_pf_conn(local_tcp, &ep_c, &tm_c, &ns_c, &pod_c, pod_port).await;
                });
            }
        });
        self.forwards.lock().unwrap_or_else(|e| e.into_inner()).insert(fwd_id, ActiveK8sPortForward { info: info.clone(), abort: task.abort_handle() });
        Ok(info)
    }

    pub fn stop_port_forward(&self, forward_id: &str) -> Result<(), String> {
        if let Some(active) = self.forwards.lock().unwrap_or_else(|e| e.into_inner()).remove(forward_id.trim()) {
            active.abort.abort();
        }
        self.auto_bridges.lock().unwrap_or_else(|e| e.into_inner()).retain(|_, fid| fid != forward_id.trim());
        Ok(())
    }

    pub fn list_port_forwards(&self) -> Vec<K8sPortForwardItem> {
        self.forwards.lock().unwrap_or_else(|e| e.into_inner()).values().map(|f| {
            let mut item = f.info.clone();
            item.active = !f.abort.is_finished();
            item
        }).collect()
    }

    pub async fn resolve_k8s_tunnel_spec(&self, store: &WorkbenchStore, term_mgr: &Arc<TerminalManager>, spec: &K8sTunnelSpec) -> Result<(String, u16), String> {
        let key = format!("{}:{}:{}:{}:{}", spec.k8s_profile_id.trim(), spec.namespace.trim(), spec.target_kind.trim().to_ascii_lowercase(), spec.target_name.trim(), spec.remote_port);
        if let Some(fid) = self.auto_bridges.lock().unwrap_or_else(|e| e.into_inner()).get(&key).cloned() {
            if let Some(lp) = self.forwards.lock().unwrap_or_else(|e| e.into_inner()).get(&fid).filter(|f| !f.abort.is_finished()).map(|f| f.info.local_port) {
                return Ok(("127.0.0.1".into(), lp));
            }
        }
        let item = self.start_port_forward(store, term_mgr, &spec.k8s_profile_id, &spec.namespace, &spec.target_kind, &spec.target_name, spec.remote_port, Some(0)).await?;
        self.auto_bridges.lock().unwrap_or_else(|e| e.into_inner()).insert(key, item.forward_id);
        Ok(("127.0.0.1".into(), item.local_port))
    }

    pub async fn resolve_k8s_tunnel_for_profile(&self, store: &WorkbenchStore, term_mgr: &Arc<TerminalManager>, profile: &ConnectionProfile, default_port: u16) -> Result<Option<(String, u16)>, String> {
        if let Some(raw_spec) = profile
            .options
            .get("k8sTunnelSpec")
            .filter(|s| !s.trim().is_empty())
            .or_else(|| profile.options.get("k8sTunnelJson").filter(|s| !s.trim().is_empty()))
            .map(|s| s.trim())
        {
            return self.resolve_k8s_tunnel_spec(store, term_mgr, &parse_k8s_tunnel_spec_str(raw_spec, default_port)?).await.map(Some);
        }
        if profile.host.trim().starts_with("k8s://") {
            let p = if profile.port > 0 { profile.port } else { default_port };
            return self.resolve_k8s_tunnel_spec(store, term_mgr, &parse_k8s_tunnel_spec_str(profile.host.trim(), p)?).await.map(Some);
        }
        let Some(kpid) = profile.options.get("k8sTunnelProfileId").map(|s| s.trim()).filter(|s| !s.is_empty()) else {
            return Ok(None);
        };
        let spec = K8sTunnelSpec {
            k8s_profile_id: kpid.to_string(),
            namespace: profile.options.get("k8sNamespace").map(|s| s.trim()).filter(|s| !s.is_empty()).unwrap_or("default").to_string(),
            target_kind: profile.options.get("k8sTargetKind").map(|s| s.trim()).filter(|s| !s.is_empty()).unwrap_or("service").to_string(),
            target_name: profile.options.get("k8sTargetName").map(|s| s.trim()).filter(|s| !s.is_empty()).unwrap_or_else(|| profile.host.trim()).to_string(),
            remote_port: profile.options.get("k8sRemotePort").and_then(|s| s.trim().parse::<u16>().ok()).filter(|&p| p > 0).unwrap_or(if profile.port > 0 { profile.port } else { default_port }),
        };
        self.resolve_k8s_tunnel_spec(store, term_mgr, &spec).await.map(Some)
    }
}

pub(crate) fn parse_k8s_tunnel_spec_str(raw: &str, default_port: u16) -> Result<K8sTunnelSpec, String> {
    let t = raw.trim();
    if t.starts_with('{') {
        return serde_json::from_str::<K8sTunnelSpec>(t).map_err(|e| format!("Invalid k8sTunnelSpec JSON: {e}"));
    }
    let parts: Vec<&str> = t.strip_prefix("k8s://").ok_or("Invalid k8s:// tunnel URI")?.split('/').collect();
    if parts.len() < 4 {
        return Err("Expected k8s://<profileId>/<namespace>/<service|pod>/<name>:<port>".into());
    }
    let (tname, rport) = match parts[3].rsplit_once(':') {
        Some((n, p)) => (n, p.parse::<u16>().unwrap_or(default_port)),
        None => (parts[3], default_port),
    };
    Ok(K8sTunnelSpec { k8s_profile_id: parts[0].into(), namespace: parts[1].into(), target_kind: parts[2].into(), target_name: tname.into(), remote_port: rport })
}

async fn bridge_single_k8s_pf_conn(local_tcp: TcpStream, ep: &K8sResolvedEndpoint, term_mgr: &Arc<TerminalManager>, namespace: &str, pod: &str, pod_port: u16) -> Result<(), String> {
    let _ = local_tcp.set_nodelay(true);
    let (ws, _tun) = open_k8s_ws_channel(ep, term_mgr, &format!("/api/v1/namespaces/{namespace}/pods/{pod}/portforward?ports={pod_port}")).await?;
    let ((mut tcp_r, mut tcp_w), (mut ws_r, mut ws_w)) = (tokio::io::split(local_tcp), tokio::io::split(ws));
    let (mut ch0_hdr_skipped, mut ch1_hdr_skipped) = (false, false);

    let c2s = async {
        let mut buf = vec![0u8; 32 * 1024];
        loop {
            match tcp_r.read(&mut buf[1..]).await {
                Ok(0) | Err(_) => {
                    let _ = write_ws_masked_frame(&mut ws_w, 8, &[]).await;
                    break;
                }
                Ok(n) => {
                    if write_ws_masked_frame(&mut ws_w, 2, &buf[..n + 1]).await.is_err() {
                        break;
                    }
                }
            }
        }
    };
    let s2c = async {
        while let Ok(Some((op, payload))) = read_ws_frame(&mut ws_r).await {
            if op == 8 {
                break;
            }
            if op == 2 && !payload.is_empty() {
                match payload[0] {
                    0 => {
                        let data = if !ch0_hdr_skipped && payload.len() >= 3 {
                            ch0_hdr_skipped = true;
                            &payload[3..]
                        } else {
                            &payload[1..]
                        };
                        if !data.is_empty() && tcp_w.write_all(data).await.is_err() {
                            break;
                        }
                        let _ = tcp_w.flush().await;
                    }
                    1 => {
                        if !ch1_hdr_skipped && payload.len() >= 3 {
                            ch1_hdr_skipped = true;
                        } else if payload.len() > 1 {
                            break;
                        }
                    }
                    _ => {}
                }
            }
        }
        let _ = tcp_w.shutdown().await;
    };
    tokio::select! { _ = c2s => {} _ = s2c => {} }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_k8s_tunnel_json_and_uri() {
        let json_raw = r#"{"k8sProfileId":"k8s-1","namespace":"app-ns","targetKind":"service","targetName":"redis-master","remotePort":6379}"#;
        let spec = parse_k8s_tunnel_spec_str(json_raw, 6379).expect("valid JSON spec");
        assert_eq!(spec.k8s_profile_id, "k8s-1");
        assert_eq!(spec.namespace, "app-ns");
        assert_eq!(spec.target_kind, "service");
        assert_eq!(spec.target_name, "redis-master");
        assert_eq!(spec.remote_port, 6379);

        let uri_raw = "k8s://k8s-2/prod/pod/pg-0:5432";
        let spec2 = parse_k8s_tunnel_spec_str(uri_raw, 5432).expect("valid URI spec");
        assert_eq!(spec2.k8s_profile_id, "k8s-2");
        assert_eq!(spec2.namespace, "prod");
        assert_eq!(spec2.target_kind, "pod");
        assert_eq!(spec2.target_name, "pg-0");
        assert_eq!(spec2.remote_port, 5432);
    }
}
