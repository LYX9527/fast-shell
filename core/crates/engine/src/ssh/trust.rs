//! Host-key approval and pin enforcement for the initial exchange and rekeys.

use super::{
    challenge::{ask, Answer, PROMPT_LIMIT},
    connection::{SshError, NETWORK_LIMIT},
    Wake,
};
use crate::{Core, Failure, SessionId, SshPrompt};
use russh::{
    client,
    keys::{
        key::ALL_KEY_TYPES,
        ssh_key::{
            certificate::CertType,
            known_hosts::{HostPatterns, KnownHosts, Marker},
            Certificate,
        },
        Algorithm, EcdsaCurve, HashAlg, PublicKey, PublicKeyOrCertificate,
    },
    Channel, ChannelOpenFailure,
};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Weak,
};
use std::time::{SystemTime, UNIX_EPOCH};
#[cfg(unix)]
use std::sync::Mutex;
#[cfg(unix)]
use std::path::PathBuf;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{watch, Notify},
    time::timeout,
};
#[cfg(unix)]
use tokio::sync::Semaphore;

#[cfg(unix)]
const MAX_AGENT_FORWARD_CHANNELS: usize = 16;

#[cfg(unix)]
struct ActiveAgentForward {
    socket: PathBuf,
    uid: u32,
    stop: watch::Sender<bool>,
    permits: Arc<Semaphore>,
}

#[cfg(unix)]
#[derive(Default)]
pub(super) struct AgentForwardSlot(Mutex<Option<ActiveAgentForward>>);

#[cfg(unix)]
pub(super) struct AgentForwardGuard<'a>(&'a AgentForwardSlot);

#[cfg(unix)]
impl Drop for AgentForwardGuard<'_> {
    fn drop(&mut self) {
        if let Some(active) = self.0 .0.lock().unwrap_or_else(|e| e.into_inner()).take() {
            active.stop.send_replace(true);
        }
    }
}

#[cfg(unix)]
impl AgentForwardSlot {
    pub(super) fn enable(&self, socket: PathBuf, uid: u32) -> AgentForwardGuard<'_> {
        let (stop, _) = watch::channel(false);
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(ActiveAgentForward {
            socket,
            uid,
            stop,
            permits: Arc::new(Semaphore::new(MAX_AGENT_FORWARD_CHANNELS)),
        });
        AgentForwardGuard(self)
    }

    async fn incoming(&self, channel: Channel<client::Msg>, reply: client::ChannelOpenHandle) {
        let decision = {
            let guard = self.0.lock().unwrap_or_else(|e| e.into_inner());
            match guard.as_ref() {
                None => Err(ChannelOpenFailure::AdministrativelyProhibited),
                Some(active) => match active.permits.clone().try_acquire_owned() {
                    Ok(permit) => Ok((
                        active.socket.clone(),
                        active.uid,
                        active.stop.subscribe(),
                        permit,
                    )),
                    Err(_) => Err(ChannelOpenFailure::ResourceShortage),
                },
            }
        };
        let (socket_path, uid, mut stop, _permit) = match decision {
            Ok(ok) => ok,
            Err(failure) => {
                reply.reject(failure).await;
                return;
            }
        };
        reply.accept().await;
        tokio::spawn(async move {
            let Ok(Ok(mut agent_sock)) =
                timeout(NETWORK_LIMIT, tokio::net::UnixStream::connect(&socket_path)).await
            else {
                drop(channel.into_stream());
                return;
            };
            if !agent_sock.peer_cred().is_ok_and(|peer| peer.uid() == uid) {
                drop(channel.into_stream());
                return;
            }
            let mut ssh_stream = channel.into_stream();
            tokio::select! {
                biased;
                _ = stop.wait_for(|s| *s) => {}
                _ = tokio::io::copy_bidirectional(&mut agent_sock, &mut ssh_stream) => {}
            }
        });
    }
}

// This symbol is supplied by the audited local rekey patch, not stock russh.
const _: () = client::FASTSHELL_REVALIDATES_REKEY;

pub(super) type Handle = client::Handle<HostVerifier>;

pub(super) fn host_key_algorithms() -> Vec<Algorithm> {
    // ssh-rsa is the wire encoding of an RSA public key, not an allowed signature.
    [
        Algorithm::Ed25519,
        Algorithm::Ecdsa {
            curve: EcdsaCurve::NistP256,
        },
        Algorithm::Ecdsa {
            curve: EcdsaCurve::NistP384,
        },
        Algorithm::Ecdsa {
            curve: EcdsaCurve::NistP521,
        },
        Algorithm::Rsa {
            hash: Some(HashAlg::Sha512),
        },
        Algorithm::Rsa {
            hash: Some(HashAlg::Sha256),
        },
    ]
    .into_iter()
    .filter(|alg| ALL_KEY_TYPES.contains(alg))
    .collect()
}

enum HostPin {
    Plain(PublicKey),
    Ca(PublicKey),
}

fn allowed_host_algorithm(alg: &Algorithm) -> bool {
    matches!(
        alg,
        Algorithm::Ed25519 | Algorithm::Ecdsa { .. } | Algorithm::Rsa { .. }
    )
}

fn allowed_cert_signature_algorithm(alg: &Algorithm) -> bool {
    matches!(
        alg,
        Algorithm::Ed25519
            | Algorithm::Ecdsa { .. }
            | Algorithm::Rsa {
                hash: Some(HashAlg::Sha256 | HashAlg::Sha512)
            }
    )
}

fn current_unix_timestamp() -> Result<u64, Failure> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .map_err(|_| Failure::SshHostRejected)
}

fn normalize_host_for_match(raw: &str) -> String {
    let trimmed = raw.trim();
    let unbracketed = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(trimmed);
    unbracketed
        .trim_end_matches('.')
        .to_ascii_lowercase()
}

pub(super) fn wildcard_match(pattern: &[u8], text: &[u8]) -> bool {
    let (mut p_idx, mut t_idx) = (0usize, 0usize);
    let (mut star_idx, mut match_idx) = (None::<usize>, 0usize);
    while t_idx < text.len() {
        if p_idx < pattern.len() && (pattern[p_idx] == b'?' || pattern[p_idx] == text[t_idx]) {
            p_idx += 1;
            t_idx += 1;
        } else if p_idx < pattern.len() && pattern[p_idx] == b'*' {
            star_idx = Some(p_idx);
            match_idx = t_idx;
            p_idx += 1;
        } else if let Some(star) = star_idx {
            p_idx = star + 1;
            match_idx += 1;
            t_idx = match_idx;
        } else {
            return false;
        }
    }
    while p_idx < pattern.len() && pattern[p_idx] == b'*' {
        p_idx += 1;
    }
    p_idx == pattern.len()
}

pub(super) fn host_matches_principal(target_host: &str, principal: &str) -> bool {
    if principal.is_empty() || principal.chars().any(char::is_control) {
        return false;
    }
    let norm_host = normalize_host_for_match(target_host);
    let norm_prin = normalize_host_for_match(principal);
    if norm_host.is_empty() || norm_prin.is_empty() {
        return false;
    }
    wildcard_match(norm_prin.as_bytes(), norm_host.as_bytes())
}

pub(super) fn known_hosts_pattern_matches(patterns: &HostPatterns, host: &str, port: u16) -> bool {
    let HostPatterns::Patterns(items) = patterns else {
        return false;
    };
    let norm_host = normalize_host_for_match(host);
    if norm_host.is_empty() {
        return false;
    }
    let mut matched = false;
    for raw in items {
        let (negated, token) = match raw.strip_prefix('!') {
            Some(rest) => (true, rest),
            None => (false, raw.as_str()),
        };
        let token_matches = if let Some(rest) = token.strip_prefix('[') {
            if let Some((pat_host, pat_port)) = rest.rsplit_once("]:") {
                pat_port.parse::<u16>().ok() == Some(port)
                    && wildcard_match(
                        normalize_host_for_match(pat_host).as_bytes(),
                        norm_host.as_bytes(),
                    )
            } else {
                false
            }
        } else {
            (port == 22 || port == 0)
                && wildcard_match(
                    normalize_host_for_match(token).as_bytes(),
                    norm_host.as_bytes(),
                )
        };
        if token_matches {
            if negated {
                return false;
            }
            matched = true;
        }
    }
    matched
}

fn is_revoked_in_known_hosts_text(
    contents: &str,
    host: &str,
    port: u16,
    leaf: &russh::keys::ssh_key::public::KeyData,
    ca: Option<&russh::keys::ssh_key::public::KeyData>,
) -> bool {
    for entry in KnownHosts::new(contents).flatten() {
        if entry.marker() != Some(&Marker::Revoked) {
            continue;
        }
        let matches_scope = match entry.host_patterns() {
            HostPatterns::Patterns(pats) if pats.iter().any(|p| p == "*") => true,
            other => known_hosts_pattern_matches(other, host, port),
        };
        if !matches_scope {
            continue;
        }
        let revoked_data = entry.public_key().key_data();
        if revoked_data == leaf || ca.is_some_and(|ca_data| revoked_data == ca_data) {
            return true;
        }
    }
    false
}

fn check_local_known_hosts_revocation(
    host: &str,
    port: u16,
    leaf: &russh::keys::ssh_key::public::KeyData,
    ca: Option<&russh::keys::ssh_key::public::KeyData>,
) -> Result<(), Failure> {
    let mut paths = Vec::with_capacity(2);
    if let Some(home) = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")) {
        paths.push(std::path::PathBuf::from(home).join(".ssh").join("known_hosts"));
    }
    #[cfg(unix)]
    paths.push(std::path::PathBuf::from("/etc/ssh/ssh_known_hosts"));

    for path in paths {
        if let Ok(meta) = std::fs::metadata(&path) {
            if meta.is_file() && meta.len() <= 2 * 1024 * 1024 {
                if let Ok(contents) = std::fs::read_to_string(&path) {
                    if is_revoked_in_known_hosts_text(&contents, host, port, leaf, ca) {
                        return Err(Failure::SshHostRejected);
                    }
                }
            }
        }
    }
    Ok(())
}

/// Validates an OpenSSH host certificate (`*-cert-v01@openssh.com`):
/// 1. Must be a `CertType::Host` certificate (never a user certificate).
/// 2. Underlying host key, CA signing key, and CA signature algorithms must be strong (no SHA-1 `ssh-rsa`).
/// 3. Cryptographic signature by `signature_key` over the TBS certificate must verify.
/// 4. Current Unix time must fall within `[valid_after, valid_before)`.
/// 5. Critical options must be empty (OpenSSH defines no host-cert critical options).
/// 6. If `valid_principals` is non-empty, `target_host` must match at least one principal pattern.
/// 7. Neither the leaf key nor the CA key may be marked `@revoked` in local `known_hosts`.
///
/// Returns the signing CA `PublicKey` as the trust anchor for `@cert-authority` / TOFU / Rekey verification.
pub(super) fn validate_host_certificate(
    cert: &Certificate,
    target_host: &str,
    target_port: u16,
    now_unix: u64,
) -> Result<PublicKey, Failure> {
    if cert.cert_type() != CertType::Host {
        return Err(Failure::SshAlgorithm);
    }
    if !allowed_host_algorithm(&cert.algorithm())
        || !allowed_host_algorithm(&cert.signature_key().algorithm())
        || !allowed_cert_signature_algorithm(&cert.signature().algorithm())
    {
        return Err(Failure::SshAlgorithm);
    }
    cert.verify_signature()
        .map_err(|_| Failure::SshHostRejected)?;
    if !(cert.valid_after() <= now_unix && now_unix < cert.valid_before()) {
        return Err(Failure::SshHostRejected);
    }
    if !cert.critical_options().is_empty() {
        return Err(Failure::SshHostRejected);
    }
    if !cert.valid_principals().is_empty()
        && !target_host.is_empty()
        && !cert
            .valid_principals()
            .iter()
            .any(|p| host_matches_principal(target_host, p))
    {
        return Err(Failure::SshHostRejected);
    }
    check_local_known_hosts_revocation(
        target_host,
        target_port,
        cert.public_key(),
        Some(cert.signature_key()),
    )?;
    Ok(PublicKey::new(cert.signature_key().clone(), ""))
}

pub(super) struct HostVerifier {
    core: Arc<Core>,
    session: SessionId,
    hop: u8,
    host: String,
    port: u16,
    pin: Option<HostPin>,
    offered: Arc<Notify>,
    prompted: Arc<AtomicBool>,
    approved: Arc<AtomicBool>,
    changed: watch::Sender<bool>,
    wake: Option<Weak<Wake>>,
}

impl client::Handler for HostVerifier {
    type Error = SshError;

    // russh accepts incoming agent channels by default. Only accept when the user
    // explicitly enabled agent forwarding on this final-hop interactive shell.
    async fn server_channel_open_agent_forward(
        &mut self,
        channel: Channel<client::Msg>,
        reply: client::ChannelOpenHandle,
        _: &mut client::Session,
    ) -> Result<(), Self::Error> {
        #[cfg(unix)]
        if let Some(wake) = self.wake.as_ref().and_then(Weak::upgrade) {
            wake.agent_forward.incoming(channel, reply).await;
            return Ok(());
        }
        #[cfg(not(unix))]
        let _ = channel;
        reply
            .reject(ChannelOpenFailure::AdministrativelyProhibited)
            .await;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: Channel<client::Msg>,
        address: &str,
        port: u32,
        _: &str,
        _: u32,
        reply: client::ChannelOpenHandle,
        _: &mut client::Session,
    ) -> Result<(), Self::Error> {
        if let Some(wake) = self.wake.as_ref().and_then(Weak::upgrade) {
            wake.forwards
                .incoming_remote(address, port, channel, reply)
                .await;
        } else {
            reply
                .reject(ChannelOpenFailure::AdministrativelyProhibited)
                .await;
        }
        Ok(())
    }

    async fn server_channel_open_forwarded_streamlocal(
        &mut self,
        _: Channel<client::Msg>,
        _: &str,
        reply: client::ChannelOpenHandle,
        _: &mut client::Session,
    ) -> Result<(), Self::Error> {
        reply
            .reject(ChannelOpenFailure::AdministrativelyProhibited)
            .await;
        Ok(())
    }

    async fn check_server_key(
        &mut self,
        offered: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let key = offered.public_key();
        if let Some(pin) = &self.pin {
            let matches_pin = match (pin, offered.certificate()) {
                (HostPin::Plain(expected), None) => key.key_data() == expected.key_data(),
                (HostPin::Ca(expected_ca), Some(cert)) => {
                    let now = current_unix_timestamp().map_err(SshError::Failure)?;
                    validate_host_certificate(cert, &self.host, self.port, now)
                        .is_ok_and(|ca| ca.key_data() == expected_ca.key_data())
                }
                _ => false,
            };
            if matches_pin {
                return Ok(true);
            }
            self.changed.send_replace(true);
            return Err(SshError::Failure(Failure::SshHostChanged));
        }

        let (trust_key, next_pin) = if let Some(cert) = offered.certificate() {
            let now = current_unix_timestamp().map_err(SshError::Failure)?;
            let ca_key = validate_host_certificate(cert, &self.host, self.port, now)
                .map_err(SshError::Failure)?;
            (ca_key.clone(), HostPin::Ca(ca_key))
        } else {
            if !allowed_host_algorithm(&key.algorithm()) {
                return Err(SshError::Failure(Failure::SshAlgorithm));
            }
            check_local_known_hosts_revocation(&self.host, self.port, key.key_data(), None)
                .map_err(SshError::Failure)?;
            (key.clone(), HostPin::Plain(key))
        };

        let wire = trust_key
            .to_openssh()
            .map_err(|_| SshError::Failure(Failure::SshAlgorithm))?;
        let fingerprint = trust_key.fingerprint(HashAlg::Sha256);
        let payload = format!("{fingerprint}\n{wire}").into_bytes();
        if payload.len() > 1024 {
            return Err(SshError::Failure(Failure::SshAlgorithm));
        }
        self.prompted.store(true, Ordering::Release);
        self.offered.notify_one();
        match ask(
            &self.core,
            self.session,
            self.hop,
            SshPrompt::HostKey,
            payload,
        )
        .await
        .map_err(SshError::Failure)?
        {
            Answer::Trust => {
                self.pin = Some(next_pin);
                self.approved.store(true, Ordering::Release);
                Ok(true)
            }
            _ => Err(SshError::Failure(Failure::SshHostRejected)),
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn handshake(
    core: &Arc<Core>,
    session: SessionId,
    hop: u8,
    host: &str,
    port: u16,
    changed: &watch::Sender<bool>,
    config: &Arc<client::Config>,
    stream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
    wake: Option<Weak<Wake>>,
) -> Result<Handle, SshError> {
    let offered = Arc::new(Notify::new());
    let prompted = Arc::new(AtomicBool::new(false));
    let approved = Arc::new(AtomicBool::new(false));
    let handler = HostVerifier {
        core: core.clone(),
        session,
        hop,
        host: host.to_owned(),
        port,
        pin: None,
        offered: offered.clone(),
        prompted: prompted.clone(),
        approved: approved.clone(),
        changed: changed.clone(),
        wake,
    };
    let exchange = client::connect_stream(config.clone(), stream, handler);
    tokio::pin!(exchange);
    let handle = tokio::select! {
        biased;
        _ = offered.notified() => timeout(PROMPT_LIMIT + NETWORK_LIMIT, &mut exchange).await
            .map_err(|_| SshError::Failure(Failure::SshConnect))?,
        result = &mut exchange => result,
        _ = tokio::time::sleep(NETWORK_LIMIT) => return Err(SshError::Failure(Failure::SshConnect)),
    }
    .map_err(|error| match error {
        SshError::Interrupted | SshError::RouteTransient
            if prompted.load(Ordering::Acquire) =>
        {
            SshError::Failure(Failure::SshConnect)
        }
        other => other,
    })?;
    if !approved.load(Ordering::Acquire) {
        return Err(SshError::Failure(Failure::SshHostRejected));
    }
    Ok(handle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::ssh_key::{certificate, private::Ed25519Keypair, PrivateKey};

    #[test]
    fn host_certificate_validation_enforces_type_window_signature_and_principals() {
        let ca_key = PrivateKey::from(Ed25519Keypair::from_seed(&[0x11; 32]));
        let host_key = PrivateKey::from(Ed25519Keypair::from_seed(&[0x22; 32]));
        let wrong_ca = PrivateKey::from(Ed25519Keypair::from_seed(&[0x33; 32]));

        let build_cert = |cert_type: CertType, principals: &[&str], valid_after: u64, valid_before: u64, critical: bool| {
            let mut builder = certificate::Builder::new(
                &[0x5A; 16][..],
                host_key.public_key().key_data().clone(),
                valid_after,
                valid_before,
            )
            .unwrap();
            builder.serial(42).unwrap();
            builder.key_id("prod-web-01").unwrap();
            builder.cert_type(cert_type).unwrap();
            for p in principals {
                builder.valid_principal(*p).unwrap();
            }
            if critical {
                builder.critical_option("force-command", "/bin/true").unwrap();
            }
            builder.sign(&ca_key).unwrap()
        };

        // 1. Valid host certificate with wildcard principal
        let valid_cert = build_cert(CertType::Host, &["*.prod.example.com", "10.0.0.5"], 1_000, 2_000, false);
        let trusted_ca = validate_host_certificate(&valid_cert, "web1.prod.example.com", 22, 1_500).unwrap();
        assert_eq!(trusted_ca.key_data(), ca_key.public_key().key_data());
        assert_ne!(trusted_ca.key_data(), wrong_ca.public_key().key_data());
        assert!(validate_host_certificate(&valid_cert, "10.0.0.5", 22, 1_500).is_ok());

        // 2. Hostname outside valid_principals -> rejected
        assert_eq!(
            validate_host_certificate(&valid_cert, "db1.staging.example.com", 22, 1_500),
            Err(Failure::SshHostRejected)
        );

        // 3. Expired or not-yet-valid certificate -> rejected
        assert_eq!(
            validate_host_certificate(&valid_cert, "web1.prod.example.com", 22, 999),
            Err(Failure::SshHostRejected)
        );
        assert_eq!(
            validate_host_certificate(&valid_cert, "web1.prod.example.com", 22, 2_000),
            Err(Failure::SshHostRejected)
        );

        // 4. User certificate presented by server -> rejected as SshAlgorithm
        let user_cert = build_cert(CertType::User, &["web1.prod.example.com"], 1_000, 2_000, false);
        assert_eq!(
            validate_host_certificate(&user_cert, "web1.prod.example.com", 22, 1_500),
            Err(Failure::SshAlgorithm)
        );

        // 5. Unrecognized critical option on host certificate -> rejected
        let crit_cert = build_cert(CertType::Host, &["web1.prod.example.com"], 1_000, 2_000, true);
        assert_eq!(
            validate_host_certificate(&crit_cert, "web1.prod.example.com", 22, 1_500),
            Err(Failure::SshHostRejected)
        );

        // 6. @revoked entry in known_hosts blocks CA
        let ca_openssh = ca_key.public_key().to_openssh().unwrap();
        let kh_text = format!("@revoked *.prod.example.com {ca_openssh}\n");
        assert!(is_revoked_in_known_hosts_text(
            &kh_text,
            "web1.prod.example.com",
            22,
            valid_cert.public_key(),
            Some(valid_cert.signature_key()),
        ));
    }
}
