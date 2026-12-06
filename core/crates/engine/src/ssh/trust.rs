//! Host-key approval and pin enforcement for the initial exchange and rekeys.

use super::{
    challenge::{ask, Answer, PROMPT_LIMIT},
    connection::{SshError, NETWORK_LIMIT},
    Wake,
};
use crate::{Core, Failure, SessionId, SshPrompt};
use russh::{
    client,
    keys::{key::ALL_KEY_TYPES, Algorithm, EcdsaCurve, HashAlg, PublicKey, PublicKeyOrCertificate},
    Channel, ChannelOpenFailure,
};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Weak,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{watch, Notify},
    time::timeout,
};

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

pub(super) struct HostVerifier {
    core: Arc<Core>,
    session: SessionId,
    hop: u8,
    pin: Option<PublicKey>,
    offered: Arc<Notify>,
    prompted: Arc<AtomicBool>,
    approved: Arc<AtomicBool>,
    changed: watch::Sender<bool>,
    wake: Option<Weak<Wake>>,
}

impl client::Handler for HostVerifier {
    type Error = SshError;

    // russh accepts incoming agent channels by default. Local signing never
    // authorizes the server to open one, including after authentication.
    async fn server_channel_open_agent_forward(
        &mut self,
        _: Channel<client::Msg>,
        reply: client::ChannelOpenHandle,
        _: &mut client::Session,
    ) -> Result<(), Self::Error> {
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
            if offered.certificate().is_none() && key.key_data() == pin.key_data() {
                return Ok(true);
            }
            self.changed.send_replace(true);
            return Err(SshError::Failure(Failure::SshHostChanged));
        }
        if offered.certificate().is_some()
            || !matches!(
                key.algorithm(),
                Algorithm::Ed25519 | Algorithm::Ecdsa { .. } | Algorithm::Rsa { .. }
            )
        {
            return Err(SshError::Failure(Failure::SshAlgorithm));
        }
        let wire = key
            .to_openssh()
            .map_err(|_| SshError::Failure(Failure::SshAlgorithm))?;
        let fingerprint = key.fingerprint(HashAlg::Sha256);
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
                self.pin = Some(key);
                self.approved.store(true, Ordering::Release);
                Ok(true)
            }
            _ => Err(SshError::Failure(Failure::SshHostRejected)),
        }
    }
}

pub(super) async fn handshake(
    core: &Arc<Core>,
    session: SessionId,
    hop: u8,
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
        SshError::Interrupted if prompted.load(Ordering::Acquire) => {
            SshError::Failure(Failure::SshConnect)
        }
        other => other,
    })?;
    if !approved.load(Ordering::Acquire) {
        return Err(SshError::Failure(Failure::SshHostRejected));
    }
    Ok(handle)
}
