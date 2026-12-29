use crate::{
    clipboard, Input, Options, Phase, Shared, Traffic, Trust, DEFAULT_DESKTOP_HEIGHT,
    DEFAULT_DESKTOP_WIDTH, MAX_HEIGHT, MAX_WIDTH,
};
use ironrdp::{
    connector::{
        self,
        connection_activation::{ConnectionActivationSequence, ConnectionActivationState},
        ClientConnector, ClientConnectorState, ConnectorErrorKind, Credentials, Sequence,
    },
    core::{decode, WriteBuf},
    displaycontrol::{
        client::DisplayControlClient,
        pdu::{
            DeviceScaleFactor, DisplayControlMonitorLayout, DisplayControlPdu, MonitorLayoutEntry,
            MonitorOrientation,
        },
    },
    dvc::{encode_dvc_messages, DrdynvcClient},
    graphics::image_processing::PixelFormat,
    input::{Database, MouseButton, MousePosition, Operation, Scancode},
    pdu::{
        gcc::KeyboardType,
        input::fast_path::{FastPathInputEvent, KeyboardFlags},
        mcs::McsMessage,
        nego::{NegoRequestData, SecurityProtocol},
        rdp::{
            autodetect::{AutoDetectRequest, AutoDetectResponse},
            capability_sets::MajorPlatformType,
            client_info::{PerformanceFlags, TimezoneInfo},
            headers::{ShareControlPdu, ShareDataPdu},
            multitransport::MultitransportResponsePdu,
        },
        x224::X224,
        Action,
    },
    session::{fast_path::ProcessorBuilder, image::DecodedImage, ActiveStage, ActiveStageOutput},
    svc::{ChannelFlags, SvcProcessorMessages},
};
use ironrdp_tokio::{FramedWrite, TokioFramed};
use std::{
    collections::BTreeSet,
    fmt::Write as _,
    io::{self, BufReader},
    pin::Pin,
    sync::{atomic::Ordering, Arc},
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, AsyncWriteExt as _, ReadBuf},
    net::TcpStream,
    sync::watch,
    time::{self, MissedTickBehavior},
};
use tokio_rustls::{
    client::TlsStream,
    rustls::{
        self,
        pki_types::{pem::PemObject, CertificateDer, ServerName},
    },
    TlsConnector,
};
use x509_cert::{der::Decode as _, ext::pkix::BasicConstraints, Certificate};

const START_TIMEOUT: Duration = Duration::from_secs(20);
const CERTIFICATE_TIMEOUT: Duration = Duration::from_secs(120);
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const CLOSE_TIMEOUT: Duration = Duration::from_millis(150);
const RESIZE_DEBOUNCE: Duration = Duration::from_millis(250);
// Coalesce bursts of bitmap updates, but let a 60 Hz display receive a new frame each refresh.
const FRAME_INTERVAL: Duration = Duration::from_nanos(1_000_000_000 / 60);

type Framed = TokioFramed<TlsStream<MeteredSocket>>;

struct MeteredSocket {
    stream: TcpStream,
    traffic: Arc<Traffic>,
}

impl AsyncRead for MeteredSocket {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buffer.filled().len();
        let result = Pin::new(&mut self.stream).poll_read(cx, buffer);
        self.traffic
            .received
            .fetch_add((buffer.filled().len() - before) as u64, Ordering::Relaxed);
        result
    }
}

impl AsyncWrite for MeteredSocket {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.stream).poll_write(cx, bytes);
        if let Poll::Ready(Ok(count)) = result {
            self.traffic.sent.fetch_add(count as u64, Ordering::Relaxed);
        }
        result
    }

    fn is_write_vectored(&self) -> bool {
        self.stream.is_write_vectored()
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        let result = Pin::new(&mut self.stream).poll_write_vectored(cx, bytes);
        if let Poll::Ready(Ok(count)) = result {
            self.traffic.sent.fetch_add(count as u64, Ordering::Relaxed);
        }
        result
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

pub(super) fn run(options: Options, shared: &Shared, mut cancel: watch::Receiver<bool>) -> Phase {
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return Phase::Network;
    };
    let phase = runtime.block_on(async {
        let start = tokio::select! {
            biased;
            _ = cancel.wait_for(|cancel| *cancel) => return Phase::Disconnected,
            result = connect(options, shared) => result,
        };
        match start {
            Ok((connection, framed)) => active(connection, framed, shared, &mut cancel).await,
            Err(phase) => phase,
        }
    });
    // A canceled system DNS lookup may still be inside getaddrinfo. The RDP socket is already
    // dropped; never hold the session/termination waiting for that OS resolver thread.
    runtime.shutdown_background();
    phase
}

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
        Trust::Fingerprint { .. } => {
            builder
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(FingerprintVerifier(
                    provider.signature_verification_algorithms,
                )))
        }
    }
    .with_no_client_auth();
    // CredSSP requires a full handshake with the authenticating server certificate.
    config.resumption = rustls::client::Resumption::disabled();
    Ok(config)
}

fn is_supported_enhanced_security(protocol: SecurityProtocol) -> bool {
    protocol == SecurityProtocol::SSL
        || protocol == SecurityProtocol::HYBRID
        || protocol == SecurityProtocol::HYBRID_EX
}

fn build_connector_config(enable_credssp: bool) -> connector::Config {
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
    let server_name =
        ServerName::try_from(options.tls_server_name().to_owned()).map_err(|_| Phase::Certificate)?;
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

async fn connect(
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

async fn active(
    result: connector::ConnectionResult,
    mut wire: Framed,
    shared: &Shared,
    cancel: &mut watch::Receiver<bool>,
) -> Phase {
    let (mut width, mut height) = (result.desktop_size.width, result.desktop_size.height);
    if width == 0 || width > MAX_WIDTH || height == 0 || height > MAX_HEIGHT {
        return Phase::Protocol;
    }
    let channels = (result.io_channel_id, result.user_channel_id);
    let activation_template = result.connection_activation.reset_clone();
    let clipboard_id = result
        .static_channels
        .get_channel_id_by_type::<clipboard::Channel>();
    let drdynvc_id = result
        .static_channels
        .get_channel_id_by_type::<DrdynvcClient>();
    let mut clipboard_limit = Some(clipboard::ChunkLimit::default());
    let mut clipboard_clock = time::interval(Duration::from_secs(1));
    clipboard_clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut image = DecodedImage::new(PixelFormat::RgbA32, width, height);
    let mut stage = ActiveStage::new(result);
    let mut input = InputState::default();
    let mut pending_resize: Option<(u16, u16, u16)> = None;
    let mut last_resize_at: Option<time::Instant> = None;
    let mut last_applied_layout: Option<(u16, u16, u16)> = Some((width, height, 100));
    let mut clock = time::interval(FRAME_INTERVAL);
    clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut dirty = false;
    shared.activate(width, height);
    loop {
        if *cancel.borrow() {
            // Closing the TCP connection is sufficient even if the server is unresponsive.
            let _ = time::timeout(CLOSE_TIMEOUT, async {
                let released = input.events(Input::ReleaseAll, width, height);
                write_input(&mut stage, &mut image, &mut wire, channels, &released).await?;
                let outputs = stage.graceful_shutdown().map_err(|_| Phase::Protocol)?;
                write_outputs(&mut wire, channels, outputs, &mut dirty).await?;
                wire.get_inner_mut()
                    .0
                    .shutdown()
                    .await
                    .map_err(|_| Phase::Disconnected)
            })
            .await;
            return Phase::Disconnected;
        }
        // read_pdu is cancel safe; cancelling a partial write is only allowed when dropping the session.
        let mut direct_demand_active: Option<Vec<u8>> = None;
        let outputs = tokio::select! {
            _ = cancel.changed() => continue,
            packet = wire.read_pdu() => {
                let Ok((action, data)) = packet else { return Phase::Disconnected; };
                if action == Action::X224 {
                    match classify_active_x224(&data, channels.0, clipboard_id, drdynvc_id) {
                        ActiveX224Disposition::Disconnect => return Phase::Disconnected,
                        ActiveX224Disposition::Ignore => continue,
                        ActiveX224Disposition::DirectDemandActive => {
                            direct_demand_active = Some(data.to_vec());
                            Ok(Vec::new())
                        }
                        ActiveX224Disposition::Drdynvc => {
                            let Ok(mut out) = stage.process(&mut image, action, &data) else {
                                continue;
                            };
                            if let Some(resize_frame) = take_ready_resize_frame(
                                &mut stage,
                                &mut pending_resize,
                                &mut last_resize_at,
                                &mut last_applied_layout,
                            ) {
                                out.push(ActiveStageOutput::ResponseFrame(resize_frame));
                            }
                            Ok(out)
                        }
                        ActiveX224Disposition::Clipboard(user_data) => {
                            if !clipboard_limit
                                .as_mut()
                                .is_some_and(|state| state.accept(user_data))
                            {
                                // Ignore a malformed/oversized clipboard without taking down the desktop.
                                if clipboard_limit.take().is_some() {
                                    if let Some(channel) =
                                        stage.get_svc_processor_mut::<clipboard::Channel>()
                                    {
                                        channel.disable();
                                    }
                                }
                                continue;
                            }
                            let mut out = match stage.process(&mut image, action, &data) {
                                Ok(out) => out,
                                Err(_) => {
                                    if let Some(channel) =
                                        stage.get_svc_processor_mut::<clipboard::Channel>()
                                    {
                                        channel.disable();
                                    }
                                    continue;
                                }
                            };
                            if let Ok(clip_out) = clipboard_outputs(&mut stage) {
                                out.extend(clip_out);
                            }
                            Ok(out)
                        }
                        ActiveX224Disposition::ProcessIo => stage.process(&mut image, action, &data),
                    }
                } else {
                    stage.process(&mut image, action, &data)
                }
            }
            _ = shared.wake_clipboard.notified(), if clipboard_id.is_some() => clipboard_outputs(&mut stage),
            _ = clipboard_clock.tick(), if clipboard_id.is_some() => clipboard_outputs(&mut stage),
            _ = time::sleep_until(
                last_resize_at.map_or_else(time::Instant::now, |t| t + RESIZE_DEBOUNCE)
            ), if pending_resize.is_some() && display_control_ready(&mut stage) => {
                match take_ready_resize_frame(
                    &mut stage,
                    &mut pending_resize,
                    &mut last_resize_at,
                    &mut last_applied_layout,
                ) {
                    Some(frame) => Ok(vec![ActiveStageOutput::ResponseFrame(frame)]),
                    None => continue,
                }
            }
            event = next_input(shared) => {
                if let Input::Resize {
                    width: req_w,
                    height: req_h,
                    scale: req_scale,
                } = event
                {
                    pending_resize = Some((req_w, req_h, req_scale));
                    if let Some(frame) = take_ready_resize_frame(
                        &mut stage,
                        &mut pending_resize,
                        &mut last_resize_at,
                        &mut last_applied_layout,
                    ) {
                        Ok(vec![ActiveStageOutput::ResponseFrame(frame)])
                    } else {
                        continue;
                    }
                } else {
                    let events = input.events(event, width, height);
                    let write = write_input(&mut stage, &mut image, &mut wire, channels, &events);
                    let result = tokio::select! {
                        biased;
                        _ = cancel.changed() => return Phase::Disconnected,
                        result = time::timeout(WRITE_TIMEOUT, write) => result,
                    };
                    match result {
                        Ok(Ok(())) => continue,
                        Ok(Err(phase)) => return phase,
                        Err(_) => return Phase::Timeout,
                    }
                }
            }
            _ = clock.tick(), if dirty => {
                shared.publish(width, height, image.data());
                dirty = false;
                continue;
            }
        };
        let Ok(outputs) = outputs else {
            return Phase::Protocol;
        };
        let mut activation = if let Some(raw_demand) = direct_demand_active {
            (Box::new(activation_template.reset_clone()), Some(raw_demand))
        } else {
            let result = tokio::select! {
                biased;
                _ = cancel.changed() => return Phase::Disconnected,
                result = time::timeout(WRITE_TIMEOUT, write_outputs(&mut wire, channels, outputs, &mut dirty)) => result,
            };
            match result {
                Ok(Ok(None)) => continue,
                Ok(Ok(Some(act))) => (act, None),
                Ok(Err(phase)) => return phase,
                Err(_) => return Phase::Timeout,
            }
        };
        // Complete the MS-RDPBCGR §1.3.1.3 Deactivation-Reactivation Sequence (used by bastion hosts
        // when splicing a downstream Windows target 1–2s after initial splash, and by Windows RDS
        // when applying session resolution / policy). Safely handle interleaved SVC/data PDUs and
        // resize the framebuffer whenever the reactivated desktop dimensions change.
        let reactivated = tokio::select! {
            biased;
            _ = cancel.changed() => return Phase::Disconnected,
            result = time::timeout(
                START_TIMEOUT,
                reactivate(
                    &mut wire,
                    &mut activation.0,
                    activation.1.as_deref(),
                    channels,
                    clipboard_id,
                    drdynvc_id,
                    &mut clipboard_limit,
                    &mut stage,
                    &mut image,
                ),
            ) => result,
        };
        let final_state = match reactivated {
            Ok(Ok(state)) => state,
            Ok(Err(phase)) => return phase,
            Err(_) => return Phase::Timeout,
        };
        let ConnectionActivationState::Finalized {
            io_channel_id,
            user_channel_id,
            desktop_size,
            share_id,
            enable_server_pointer,
            pointer_software_rendering,
        } = final_state
        else {
            return Phase::Protocol;
        };
        if (io_channel_id, user_channel_id) != channels
            || desktop_size.width == 0
            || desktop_size.width > MAX_WIDTH
            || desktop_size.height == 0
            || desktop_size.height > MAX_HEIGHT
        {
            return Phase::Protocol;
        }
        input = InputState::default();
        if (desktop_size.width, desktop_size.height) != (width, height) {
            width = desktop_size.width;
            height = desktop_size.height;
            image = DecodedImage::new(PixelFormat::RgbA32, width, height);
            shared.activate(width, height);
            dirty = true;
        }
        let current_scale = last_applied_layout.map_or(100, |(_, _, s)| s);
        last_applied_layout = Some((width, height, current_scale));
        stage.set_share_id(share_id);
        stage.set_enable_server_pointer(enable_server_pointer);
        stage.set_fastpath_processor(
            ProcessorBuilder {
                io_channel_id,
                user_channel_id,
                share_id,
                enable_server_pointer,
                pointer_software_rendering,
                bulk_decompressor: None,
            }
            .build(),
        );
    }
}

enum ActiveX224Disposition<'a> {
    Disconnect,
    Ignore,
    DirectDemandActive,
    Clipboard(&'a [u8]),
    Drdynvc,
    ProcessIo,
}

fn is_benign_unhandled_share_data(pdu: &ShareDataPdu) -> bool {
    matches!(
        pdu,
        ShareDataPdu::Synchronize(_)
            | ShareDataPdu::Control(_)
            | ShareDataPdu::FontList(_)
            | ShareDataPdu::FontMap(_)
            | ShareDataPdu::MonitorLayout(_)
            | ShareDataPdu::FrameAcknowledge(_)
            | ShareDataPdu::PlaySound(_)
            | ShareDataPdu::BitmapCachePersistentList(_)
            | ShareDataPdu::BitmapCacheErrorPdu(_)
            | ShareDataPdu::SetKeyboardImeStatus(_)
            | ShareDataPdu::OffscreenCacheErrorPdu(_)
            | ShareDataPdu::DrawNineGridErrorPdu(_)
            | ShareDataPdu::DrawGdiPusErrorPdu(_)
            | ShareDataPdu::ArcStatusPdu(_)
            | ShareDataPdu::StatusInfoPdu(_)
    )
}

fn classify_active_x224<'a>(
    frame: &'a [u8],
    io_channel_id: u16,
    clipboard_id: Option<u16>,
    drdynvc_id: Option<u16>,
) -> ActiveX224Disposition<'a> {
    let Ok(mcs) = decode::<X224<McsMessage<'a>>>(frame) else {
        return ActiveX224Disposition::ProcessIo;
    };
    match mcs.0 {
        McsMessage::DisconnectProviderUltimatum(_) => ActiveX224Disposition::Disconnect,
        McsMessage::SendDataIndication(ind) => {
            if Some(ind.channel_id) == clipboard_id {
                let user_data = match ind.user_data {
                    std::borrow::Cow::Borrowed(slice) => slice,
                    std::borrow::Cow::Owned(_) => &[],
                };
                return ActiveX224Disposition::Clipboard(user_data);
            }
            if Some(ind.channel_id) == drdynvc_id {
                return ActiveX224Disposition::Drdynvc;
            }
            if ind.channel_id != io_channel_id {
                // Ignore packets on unjoined / auxiliary MCS channels injected by bastion proxies.
                return ActiveX224Disposition::Ignore;
            }
            let Ok(ctx) = connector::legacy::decode_send_data_indication(frame) else {
                return ActiveX224Disposition::ProcessIo;
            };
            match connector::legacy::decode_io_channel(ctx) {
                Ok(connector::legacy::IoChannelPdu::Data(data_ctx)) => {
                    if is_benign_unhandled_share_data(&data_ctx.pdu) {
                        ActiveX224Disposition::Ignore
                    } else {
                        ActiveX224Disposition::ProcessIo
                    }
                }
                Ok(_) => ActiveX224Disposition::ProcessIo,
                Err(_) => {
                    if let Ok(sc) = connector::legacy::decode_share_control(ctx) {
                        if matches!(sc.pdu, ShareControlPdu::ServerDemandActive(_)) {
                            return ActiveX224Disposition::DirectDemandActive;
                        }
                    }
                    ActiveX224Disposition::Ignore
                }
            }
        }
        _ => ActiveX224Disposition::Ignore,
    }
}

fn clipboard_outputs(
    stage: &mut ActiveStage,
) -> ironrdp::session::SessionResult<Vec<ActiveStageOutput>> {
    let Some(channel) = stage.get_svc_processor_mut::<clipboard::Channel>() else {
        return Ok(Vec::new());
    };
    let messages = channel.tick();
    if messages.is_empty() {
        return Ok(Vec::new());
    }
    stage
        .process_svc_processor_messages::<clipboard::Channel>(messages.into())
        .map(|bytes| vec![ActiveStageOutput::ResponseFrame(bytes)])
}

async fn decline_multitransport(
    wire: &mut Framed,
    channels: (u16, u16),
    request_id: u32,
) -> Result<(), Phase> {
    let abort = MultitransportResponsePdu::abort(request_id);
    let mut buf = WriteBuf::new();
    if connector::encode_send_data_request(channels.1, channels.0, &abort, &mut buf).is_ok()
        && !buf.filled().is_empty()
    {
        wire.write_all(buf.filled())
            .await
            .map_err(|_| Phase::Disconnected)?;
    }
    Ok(())
}

fn display_control_ready(stage: &mut ActiveStage) -> bool {
    stage
        .get_dvc::<DisplayControlClient>()
        .is_some_and(|dvc| {
            dvc.is_open()
                && dvc
                    .channel_processor_downcast_ref::<DisplayControlClient>()
                    .is_some_and(DisplayControlClient::ready)
        })
}

fn take_ready_resize_frame(
    stage: &mut ActiveStage,
    pending_resize: &mut Option<(u16, u16, u16)>,
    last_resize_at: &mut Option<time::Instant>,
    last_applied_layout: &mut Option<(u16, u16, u16)>,
) -> Option<Vec<u8>> {
    let (req_w, req_h, req_scale) = (*pending_resize)?;
    if !display_control_ready(stage) {
        return None;
    }
    if last_resize_at.is_some_and(|t| t.elapsed() < RESIZE_DEBOUNCE) {
        return None;
    }
    *pending_resize = None;
    if *last_applied_layout == Some((req_w, req_h, req_scale)) {
        return None;
    }

    let channel_id = stage.get_dvc::<DisplayControlClient>()?.channel_id()?;
    let (adj_w, adj_h) = MonitorLayoutEntry::adjust_display_size(u32::from(req_w), u32::from(req_h));
    let adj_h = adj_h & !1;
    let phys_w = (adj_w * 2540 / (96 * u32::from(req_scale))).clamp(10, 10_000);
    let phys_h = (adj_h * 2540 / (96 * u32::from(req_scale))).clamp(10, 10_000);
    let orientation = if adj_w >= adj_h {
        MonitorOrientation::Landscape
    } else {
        MonitorOrientation::Portrait
    };
    let device_scale = if req_scale >= 180 {
        DeviceScaleFactor::Scale180Percent
    } else if req_scale >= 140 {
        DeviceScaleFactor::Scale140Percent
    } else {
        DeviceScaleFactor::Scale100Percent
    };
    let entry = MonitorLayoutEntry::new_primary(adj_w, adj_h)
        .ok()?
        .with_orientation(orientation)
        .with_desktop_scale_factor(u32::from(req_scale))
        .ok()?
        .with_device_scale_factor(device_scale)
        .with_physical_dimensions(phys_w, phys_h)
        .ok()?;
    let pdu: DisplayControlPdu = DisplayControlMonitorLayout::new(&[entry]).ok()?.into();
    let svc_messages = encode_dvc_messages(channel_id, vec![Box::new(pdu)], ChannelFlags::empty()).ok()?;
    let frame = stage
        .process_svc_processor_messages(SvcProcessorMessages::<DrdynvcClient>::new(svc_messages))
        .ok()?;

    *last_resize_at = Some(time::Instant::now());
    *last_applied_layout = Some((req_w, req_h, req_scale));
    Some(frame)
}

#[allow(clippy::too_many_arguments)]
async fn reactivate(
    wire: &mut Framed,
    activation: &mut ConnectionActivationSequence,
    initial_demand_active: Option<&[u8]>,
    channels: (u16, u16),
    clipboard_id: Option<u16>,
    drdynvc_id: Option<u16>,
    clipboard_limit: &mut Option<clipboard::ChunkLimit>,
    stage: &mut ActiveStage,
    image: &mut DecodedImage,
) -> Result<ConnectionActivationState, Phase> {
    let mut buf = WriteBuf::new();
    let mut pending_first = initial_demand_active;

    loop {
        if let state @ ConnectionActivationState::Finalized { .. } =
            activation.connection_activation_state()
        {
            return Ok(state);
        }

        if activation.next_pdu_hint().is_none() {
            buf.clear();
            let written = activation
                .step_no_input(&mut buf)
                .map_err(|_| Phase::Protocol)?;
            if written.size().is_some() && !buf.filled().is_empty() {
                wire.write_all(buf.filled())
                    .await
                    .map_err(|_| Phase::Disconnected)?;
            }
            continue;
        }

        let frame_vec = if let Some(first) = pending_first.take() {
            first.to_vec()
        } else {
            let (action, bytes) = wire.read_pdu().await.map_err(|_| Phase::Disconnected)?;
            if action != Action::X224 {
                // Ignore pre-deactivation FastPath updates still draining from the socket.
                continue;
            }
            bytes.to_vec()
        };

        let Ok(mcs) = decode::<X224<McsMessage<'_>>>(&frame_vec) else {
            continue;
        };
        let ind = match mcs.0 {
            McsMessage::DisconnectProviderUltimatum(_) => return Err(Phase::Disconnected),
            McsMessage::SendDataIndication(ind) => ind,
            _ => continue,
        };

        if Some(ind.channel_id) == clipboard_id {
            if clipboard_limit
                .as_mut()
                .is_some_and(|state| state.accept(ind.user_data.as_ref()))
            {
                let _ = stage.process(image, Action::X224, &frame_vec);
                if let Ok(clip_out) = clipboard_outputs(stage) {
                    let mut dummy_dirty = false;
                    let _ = write_outputs(wire, channels, clip_out, &mut dummy_dirty).await;
                }
            }
            continue;
        }
        if Some(ind.channel_id) == drdynvc_id {
            if let Ok(dvc_out) = stage.process(image, Action::X224, &frame_vec) {
                let mut dummy_dirty = false;
                let _ = write_outputs(wire, channels, dvc_out, &mut dummy_dirty).await;
            }
            continue;
        }
        if ind.channel_id != channels.0 {
            continue;
        }

        let Ok(send_ctx) = connector::legacy::decode_send_data_indication(&frame_vec) else {
            continue;
        };
        if let Ok(connector::legacy::IoChannelPdu::MultitransportRequest(req)) =
            connector::legacy::decode_io_channel(send_ctx)
        {
            decline_multitransport(wire, channels, req.request_id).await?;
            continue;
        }

        let Ok(sc) = connector::legacy::decode_share_control(send_ctx) else {
            continue;
        };

        match activation.connection_activation_state() {
            ConnectionActivationState::CapabilitiesExchange { .. } => match sc.pdu {
                ShareControlPdu::ServerDeactivateAll(_) | ShareControlPdu::Data(_) => continue,
                ShareControlPdu::ServerDemandActive(_) => {
                    buf.clear();
                    let written = activation
                        .step(&frame_vec, &mut buf)
                        .map_err(|_| Phase::Protocol)?;
                    if written.size().is_some() && !buf.filled().is_empty() {
                        wire.write_all(buf.filled())
                            .await
                            .map_err(|_| Phase::Disconnected)?;
                    }
                }
                ShareControlPdu::ClientConfirmActive(_) => continue,
            },
            ConnectionActivationState::ConnectionFinalization { share_id, .. } => match sc.pdu {
                ShareControlPdu::ServerDeactivateAll(_) => {
                    *activation = activation.reset_clone();
                    continue;
                }
                ShareControlPdu::ServerDemandActive(_) => {
                    *activation = activation.reset_clone();
                    buf.clear();
                    let written = activation
                        .step(&frame_vec, &mut buf)
                        .map_err(|_| Phase::Protocol)?;
                    if written.size().is_some() && !buf.filled().is_empty() {
                        wire.write_all(buf.filled())
                            .await
                            .map_err(|_| Phase::Disconnected)?;
                    }
                }
                ShareControlPdu::Data(data_hdr) => match data_hdr.share_data_pdu {
                    ShareDataPdu::Synchronize(_)
                    | ShareDataPdu::Control(_)
                    | ShareDataPdu::ServerSetErrorInfo(_)
                    | ShareDataPdu::FontMap(_) => {
                        buf.clear();
                        let written = activation
                            .step(&frame_vec, &mut buf)
                            .map_err(|_| Phase::Protocol)?;
                        if written.size().is_some() && !buf.filled().is_empty() {
                            wire.write_all(buf.filled())
                                .await
                                .map_err(|_| Phase::Disconnected)?;
                        }
                    }
                    ShareDataPdu::AutoDetectReq(AutoDetectRequest::RttRequest {
                        sequence_number,
                        ..
                    }) => {
                        let rsp = AutoDetectResponse::RttResponse { sequence_number };
                        buf.clear();
                        if connector::legacy::encode_share_data(
                            channels.1,
                            channels.0,
                            share_id,
                            ShareDataPdu::AutoDetectRsp(rsp),
                            &mut buf,
                        )
                        .is_ok()
                            && !buf.filled().is_empty()
                        {
                            wire.write_all(buf.filled())
                                .await
                                .map_err(|_| Phase::Disconnected)?;
                        }
                    }
                    _ => continue,
                },
                ShareControlPdu::ClientConfirmActive(_) => continue,
            },
            ConnectionActivationState::Finalized { .. }
            | ConnectionActivationState::Consumed => break,
        }
    }

    match activation.connection_activation_state() {
        state @ ConnectionActivationState::Finalized { .. } => Ok(state),
        _ => Err(Phase::Protocol),
    }
}

async fn next_input(shared: &Shared) -> Input {
    loop {
        if let Some(input) = shared.input() {
            return input;
        }
        shared.wake_input.notified().await;
    }
}

async fn write_outputs(
    wire: &mut Framed,
    channels: (u16, u16),
    outputs: Vec<ActiveStageOutput>,
    dirty: &mut bool,
) -> Result<Option<Box<ConnectionActivationSequence>>, Phase> {
    let mut pending_activation = None;
    for output in outputs {
        match output {
            ActiveStageOutput::ResponseFrame(bytes) if !bytes.is_empty() => wire
                .write_all(&bytes)
                .await
                .map_err(|_| Phase::Disconnected)?,
            ActiveStageOutput::GraphicsUpdate(_) => *dirty = true,
            ActiveStageOutput::Terminate(_) => return Err(Phase::Disconnected),
            ActiveStageOutput::DeactivateAll(activation) => {
                pending_activation = Some(activation);
            }
            ActiveStageOutput::MultitransportRequest(req) => {
                decline_multitransport(wire, channels, req.request_id).await?;
            }
            _ => {}
        }
    }
    Ok(pending_activation)
}

async fn write_input(
    stage: &mut ActiveStage,
    image: &mut DecodedImage,
    wire: &mut Framed,
    channels: (u16, u16),
    events: &[FastPathInputEvent],
) -> Result<(), Phase> {
    for events in events.chunks(120) {
        let outputs = stage
            .process_fastpath_input(image, events)
            .map_err(|_| Phase::Protocol)?;
        write_outputs(wire, channels, outputs, &mut false).await?;
    }
    Ok(())
}

#[derive(Default)]
struct InputState {
    physical: Database,
    unicode: BTreeSet<u16>,
}

impl InputState {
    fn events(&mut self, input: Input, width: u16, height: u16) -> Vec<FastPathInputEvent> {
        let position = |x: u16, y: u16| MousePosition {
            x: x.min(width - 1),
            y: y.min(height - 1),
        };
        let button = |button| match button {
            1 => MouseButton::Left,
            2 => MouseButton::Right,
            _ => MouseButton::Middle,
        };
        use Operation::*;
        match input {
            Input::Move(x, y) => self.physical.apply([MouseMove(position(x, y))]).into_vec(),
            Input::Button(x, y, id, down) => self
                .physical
                .apply([
                    MouseMove(position(x, y)),
                    if down {
                        MouseButtonPressed(button(id))
                    } else {
                        MouseButtonReleased(button(id))
                    },
                ])
                .into_vec(),
            Input::Wheel(x, y, delta, horizontal) => self
                .physical
                .apply([
                    MouseMove(position(x, y)),
                    WheelRotations(ironrdp::input::WheelRotations {
                        is_vertical: !horizontal,
                        rotation_units: delta,
                    }),
                ])
                .into_vec(),
            Input::Scan(code, down) => self
                .physical
                .apply([if down {
                    KeyPressed(Scancode::from_u16(code))
                } else {
                    KeyReleased(Scancode::from_u16(code))
                }])
                .into_vec(),
            Input::Unicode(code, down) => {
                if if down {
                    self.unicode.insert(code)
                } else {
                    self.unicode.remove(&code)
                } {
                    let flags = if down {
                        KeyboardFlags::empty()
                    } else {
                        KeyboardFlags::RELEASE
                    };
                    vec![FastPathInputEvent::UnicodeKeyboardEvent(flags, code)]
                } else {
                    Vec::new()
                }
            }
            Input::ReleaseAll => {
                let mut release = self.physical.release_all().into_vec();
                release.extend(std::mem::take(&mut self.unicode).into_iter().map(|code| {
                    FastPathInputEvent::UnicodeKeyboardEvent(KeyboardFlags::RELEASE, code)
                }));
                release
            }
            Input::Shortcut(id) => {
                let keys: &[u16] = match id {
                    1 => &[0x1d, 0x38, 0xe053], // Ctrl+Alt+Delete
                    2 => &[0xe05b],             // Windows key
                    3 => &[0xe05b, 0x13],       // Win+R
                    4 => &[0x38, 0x0f],         // Alt+Tab
                    5 => &[0x1d, 0x2f], // Ctrl+V (after clipboard advertisement is acknowledged)
                    _ => &[0x1d, 0x2e], // Ctrl+C
                };
                let keys: Vec<_> = keys
                    .iter()
                    .copied()
                    .map(Scancode::from_u16)
                    .filter(|&key| !self.physical.is_key_pressed(key))
                    .collect();
                self.physical
                    .apply(
                        keys.iter()
                            .copied()
                            .map(KeyPressed)
                            .chain(keys.iter().rev().copied().map(KeyReleased)),
                    )
                    .into_vec()
            }
            Input::Resize { .. } => Vec::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::core::encode_vec;
    use ironrdp::pdu::nego::{ConnectionConfirm, ResponseFlags};
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};

    #[test]
    fn pure_tls_and_credssp_security_protocols_are_accepted_while_rc4_is_rejected() {
        assert!(is_supported_enhanced_security(SecurityProtocol::SSL));
        assert!(is_supported_enhanced_security(SecurityProtocol::HYBRID));
        assert!(is_supported_enhanced_security(SecurityProtocol::HYBRID_EX));
        assert!(!is_supported_enhanced_security(SecurityProtocol::empty()));
    }

    #[test]
    fn connector_negotiates_pure_tls_fallback_for_non_nla_and_xrdp_servers() {
        let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 50000);
        let cfg = build_connector_config(true);
        assert!(cfg.enable_tls && cfg.enable_credssp);

        let mut connector = ClientConnector::new(cfg, addr);
        let mut out = WriteBuf::new();
        connector.step(&[], &mut out).unwrap();
        assert!(!out.filled().is_empty());

        // Simulate an `xrdp` / non-NLA Windows server confirming `SecurityProtocol::SSL`
        let confirm = X224(ConnectionConfirm::Response {
            flags: ResponseFlags::empty(),
            protocol: SecurityProtocol::SSL,
        });
        let confirm_bytes = encode_vec(&confirm).unwrap();
        out.clear();
        connector.step(&confirm_bytes, &mut out).unwrap();

        assert!(matches!(
            connector.state,
            ClientConnectorState::EnhancedSecurityUpgrade {
                selected_protocol
            } if is_supported_enhanced_security(selected_protocol)
                && selected_protocol == SecurityProtocol::SSL
        ));

        // After TLS upgrade completes, Pure TLS skips CredSSP (`!should_perform_credssp()`)
        // and enters MCS BasicSettingsExchange directly!
        connector.mark_security_upgrade_as_done();
        assert!(!connector.should_perform_credssp());
        assert!(matches!(
            connector.state,
            ClientConnectorState::BasicSettingsExchangeSendInitial {
                selected_protocol: SecurityProtocol::SSL
            }
        ));
    }
}
