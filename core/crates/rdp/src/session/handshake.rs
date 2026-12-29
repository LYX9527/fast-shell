use super::{Framed, MeteredSocket, CERTIFICATE_TIMEOUT, START_TIMEOUT};
use crate::{
    clipboard, Options, Phase, Shared, Trust, DEFAULT_DESKTOP_HEIGHT, DEFAULT_DESKTOP_WIDTH,
};
use ironrdp::{
    connector::{
        self, connection_activation::ConnectionActivationSequence, ClientConnector,
        ClientConnectorState, ConnectorErrorKind, Credentials,
    },
    displaycontrol::client::DisplayControlClient,
    dvc::DrdynvcClient,
    pdu::{
        gcc::KeyboardType,
        nego::{NegoRequestData, SecurityProtocol},
        rdp::{
            capability_sets::MajorPlatformType,
            client_info::{PerformanceFlags, TimezoneInfo},
        },
    },
};
use ironrdp_tokio::TokioFramed;
use std::{fmt::Write as _, io::BufReader, sync::Arc};
use tokio::{net::TcpStream, time};
use tokio_rustls::{
    client::TlsStream,
    rustls::{
        self,
        pki_types::{pem::PemObject, CertificateDer, ServerName},
    },
    TlsConnector,
};
use x509_cert::{der::Decode as _, ext::pkix::BasicConstraints, Certificate};

// This verifier permits a TLS handshake to obtain the peer certificate, not NLA.
// It still verifies the handshake signature (proof that the peer has the private key).
// `connect` checks the pin or waits for explicit approval before sending application data.
#[derive(Debug)]
struct FingerprintVerifier(rustls::crypto::WebPkiSupportedAlgorithms);

impl rustls::client::danger::ServerCertVerifier for FingerprintVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Certificate::from_der(end_entity).map_err(|_| {
            rustls::Error::InvalidCertificate(rustls::CertificateError::BadEncoding)
        })?;
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, signature, &self.0)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, signature, &self.0)
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.0.supported_schemes()
    }
}

fn fingerprint(leaf: &CertificateDer<'_>) -> String {
    let mut hex = String::with_capacity(crate::FINGERPRINT_LENGTH);
    for byte in ring::digest::digest(&ring::digest::SHA256, leaf).as_ref() {
        write!(hex, "{byte:02x}").expect("formatting into a string cannot fail");
    }
    hex
}

fn strict_roots(pem: &str) -> Result<rustls::RootCertStore, Phase> {
    let mut roots = rustls::RootCertStore::empty();
    roots.add_parsable_certificates(rustls_native_certs::load_native_certs().certs);
    if !pem.is_empty() {
        let mut count = 0;
        for certificate in CertificateDer::pem_reader_iter(BufReader::new(pem.as_bytes())) {
            count += 1;
            if count > 16 {
                return Err(Phase::Certificate);
            }
            let certificate = certificate.map_err(|_| Phase::Certificate)?;
            let parsed = Certificate::from_der(&certificate).map_err(|_| Phase::Certificate)?;
            if !matches!(parsed.tbs_certificate.get::<BasicConstraints>(), Ok(Some((_, constraints))) if constraints.ca)
            {
                return Err(Phase::Certificate);
            }
            roots.add(certificate).map_err(|_| Phase::Certificate)?;
        }
        if count == 0 {
            return Err(Phase::Certificate);
        }
    }
    if roots.is_empty() {
        return Err(Phase::Certificate);
    }
    Ok(roots)
}

fn trust_configuration(trust: &Trust) -> Result<rustls::ClientConfig, Phase> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let builder = rustls::ClientConfig::builder_with_provider(Arc::clone(&provider))
        .with_safe_default_protocol_versions()
        .map_err(|_| Phase::Certificate)?;
    let mut config = match trust {
        Trust::Strict { ca_pem } => builder.with_root_certificates(strict_roots(ca_pem)?),
        Trust::Fingerprint { .. } => builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(FingerprintVerifier(
                provider.signature_verification_algorithms,
            ))),
    }
    .with_no_client_auth();
    // CredSSP requires a full handshake with the authenticating server certificate.
    config.resumption = rustls::client::Resumption::disabled();
    Ok(config)
}

pub(super) fn is_supported_enhanced_security(protocol: SecurityProtocol) -> bool {
    protocol == SecurityProtocol::SSL
        || protocol == SecurityProtocol::HYBRID
        || protocol == SecurityProtocol::HYBRID_EX
}

pub(super) fn build_connector_config(enable_credssp: bool) -> connector::Config {
    connector::Config {
        // Advertise Pure TLS (`PROTOCOL_SSL`) alongside CredSSP (`PROTOCOL_HYBRID[_EX]`)
        // so non-NLA Windows hosts and standard Linux `xrdp` negotiate TLS seamlessly,
        // while NLA-capable Windows hosts still select CredSSP.
        enable_tls: true,
        enable_credssp,
        credentials: Credentials::UsernamePassword {
            username: String::new(),
            password: String::new(),
        },
        domain: None,
        desktop_size: connector::DesktopSize {
            width: DEFAULT_DESKTOP_WIDTH,
            height: DEFAULT_DESKTOP_HEIGHT,
        },
        keyboard_type: KeyboardType::IbmEnhanced,
        keyboard_subtype: 0,
        keyboard_layout: 0x00000409, // US Set-1 physical keys; macOS IME commits Unicode separately.
        keyboard_functional_keys_count: 12,
        ime_file_name: String::new(),
        dig_product_id: String::new(),
        bitmap: None,
        client_build: 2600,
        client_name: "FastShell".to_owned(),
        client_dir: "C:\\Windows\\System32\\mstscax.dll".to_owned(),
        platform: MajorPlatformType::MACINTOSH,
        enable_server_pointer: false,
        // Upstream otherwise uses the actual username in the cleartext X.224 cookie.
        request_data: Some(NegoRequestData::cookie("FastShell".to_owned())),
        autologon: false,
        enable_audio_playback: false,
        compression_type: None,
        pointer_software_rendering: false,
        multitransport_flags: None,
        performance_flags: PerformanceFlags::default(),
        desktop_scale_factor: 0,
        hardware_id: None,
        license_cache: None,
        timezone_info: TimezoneInfo::default(),
        alternate_shell: String::new(),
        work_dir: String::new(),
    }
}

async fn negotiate_once(
    options: &Options,
    shared: &Shared,
    enable_credssp: bool,
) -> Result<
    (
        ClientConnector,
        ironrdp_tokio::ShouldUpgrade,
        TlsStream<MeteredSocket>,
    ),
    Phase,
> {
    let stream = TcpStream::connect((options.host.as_str(), options.port))
        .await
        .map_err(|_| Phase::Network)?;
    stream.set_nodelay(true).map_err(|_| Phase::Network)?;
    let address = stream.local_addr().map_err(|_| Phase::Network)?;
    shared.phase(Phase::Negotiating);
    let mut wire = TokioFramed::new(MeteredSocket {
        stream,
        traffic: Arc::clone(&shared.traffic),
    });
    let config = build_connector_config(enable_credssp);
    let drdynvc = DrdynvcClient::new()
        .with_dynamic_channel(DisplayControlClient::new(|_| Ok(Vec::new())));
    let mut connector = ClientConnector::new(config, address)
        .with_static_channel(clipboard::Channel::new(Arc::clone(&shared.clipboard)))
        .with_static_channel(drdynvc);
    let upgrade = ironrdp_tokio::connect_begin(&mut wire, &mut connector)
        .await
        .map_err(|_| Phase::Protocol)?;
    if !matches!(
        connector.state,
        ClientConnectorState::EnhancedSecurityUpgrade { selected_protocol }
            if is_supported_enhanced_security(selected_protocol)
    ) {
        return Err(Phase::Protocol);
    }
    let (stream, leftover) = wire.into_inner();
    if !leftover.is_empty() {
        return Err(Phase::Protocol);
    }

    shared.phase(Phase::Verifying);
    // Strict mode verifies the original profile host (or explicit tunnel SNI override),
    // never a name supplied by the peer.
    let server_name = ServerName::try_from(options.tls_server_name().to_owned())
        .map_err(|_| Phase::Certificate)?;
    let tls = TlsConnector::from(Arc::new(trust_configuration(&options.trust)?));
    let stream = tls.connect(server_name, stream).await.map_err(|error| {
        if error.kind() == std::io::ErrorKind::InvalidData {
            Phase::Certificate
        } else {
            Phase::Network
        }
    })?;
    Ok((connector, upgrade, stream))
}

async fn negotiate(
    options: &Options,
    shared: &Shared,
) -> Result<
    (
        ClientConnector,
        ironrdp_tokio::ShouldUpgrade,
        TlsStream<MeteredSocket>,
    ),
    Phase,
> {
    match negotiate_once(options, shared, true).await {
        Ok(ok) => Ok(ok),
        // Retry with Pure TLS (`PROTOCOL_SSL` only) if the server rejected the combined
        // `SSL | HYBRID | HYBRID_EX` X.224 negotiation flags (e.g. legacy `xrdp` builds).
        Err(Phase::Protocol) => negotiate_once(options, shared, false).await,
        Err(other) => Err(other),
    }
}

async fn connect_with_mode(
    options: &Options,
    shared: &Shared,
    enable_credssp: bool,
) -> Result<(connector::ConnectionResult, Framed), (Phase, bool)> {
    let negotiated = if enable_credssp {
        negotiate(options, shared).await
    } else {
        negotiate_once(options, shared, false).await
    };
    let (mut connector, upgrade, stream) = negotiated.map_err(|phase| (phase, false))?;
    let leaf = stream
        .get_ref()
        .1
        .peer_certificates()
        .and_then(|chain| chain.first())
        .ok_or((Phase::Certificate, false))?;
    let public_key = Certificate::from_der(leaf)
        .map_err(|_| (Phase::Certificate, false))?
        .tbs_certificate
        .subject_public_key_info
        .subject_public_key
        .as_bytes()
        .ok_or((Phase::Certificate, false))?
        .to_vec();

    if let Trust::Fingerprint { pinned } = &options.trust {
        let presented = fingerprint(leaf);
        if pinned.as_ref() != Some(&presented) {
            time::timeout(CERTIFICATE_TIMEOUT, shared.await_certificate(presented))
                .await
                .map_err(|_| (Phase::Timeout, false))?;
        }
    }

    // Install credentials only after verifying the peer on this very socket.
    let credssp_server_name = options.tls_server_name().to_owned();
    let activation_config = connector.config.clone();
    let has_credentials = !options.user.is_empty() && !options.password.is_empty();
    connector.config.credentials = Credentials::UsernamePassword {
        username: options.user.clone(),
        password: options.password.clone(),
    };
    connector.config.domain = options.domain.clone();
    let upgraded = ironrdp_tokio::mark_as_upgraded(upgrade, &mut connector);
    if !connector.should_perform_credssp() {
        // Pure TLS (Winlogon / standard Linux `xrdp`): send `INFO_AUTOLOGON` in `ClientInfoPdu`
        // over the verified TLS channel when non-empty credentials were supplied.
        connector.config.autologon = has_credentials;
    }
    shared.phase(Phase::Authenticating);
    let mut framed = TokioFramed::new(stream);
    let mut kdc = NoKdc::default();
    let mut result = time::timeout(
        START_TIMEOUT,
        ironrdp_tokio::connect_finalize(
            upgraded,
            connector,
            &mut framed,
            &mut kdc,
            credssp_server_name.into(),
            public_key,
            None,
        ),
    )
    .await
    .map_err(|_| (Phase::Timeout, false))?
    .map_err(|error| {
        let phase = match error.kind() {
            ConnectorErrorKind::Credssp(_) | ConnectorErrorKind::AccessDenied => {
                Phase::Authentication
            }
            _ => Phase::Protocol,
        };
        (phase, kdc.requested)
    })?;
    // Upstream retains the connector config in the reactivation sequence. The active
    // desktop and its subsequent capability exchanges never require the password.
    result.connection_activation = ConnectionActivationSequence::new(
        activation_config,
        result.io_channel_id,
        result.user_channel_id,
    );
    Ok((result, framed))
}

pub(super) async fn connect(
    options: Options,
    shared: &Shared,
) -> Result<(connector::ConnectionResult, Framed), Phase> {
    let first = time::timeout(START_TIMEOUT, connect_with_mode(&options, shared, true))
        .await
        .map_err(|_| Phase::Timeout)?;
    match first {
        Ok(connected) => Ok(connected),
        // If CredSSP failed specifically because the server demanded an external Kerberos KDC
        // exchange (not bad NTLM credentials), attempt a graceful Pure TLS fallback if allowed.
        Err((_, true)) => time::timeout(START_TIMEOUT, connect_with_mode(&options, shared, false))
            .await
            .map_err(|_| Phase::Timeout)?
            .map_err(|(phase, _)| phase),
        Err((phase, false)) => Err(phase),
    }
}

// Password/NLA with NTLM, no external KDC discovery or arbitrary side requests.
#[derive(Default)]
struct NoKdc {
    requested: bool,
}
impl ironrdp_tokio::NetworkClient for NoKdc {
    async fn send(
        &mut self,
        _: &connector::sspi::generator::NetworkRequest,
    ) -> connector::ConnectorResult<Vec<u8>> {
        self.requested = true;
        Err(connector::general_err!(
            "external CredSSP requests are not enabled"
        ))
    }
}
