use crate::{clipboard, Input, Options, Phase, Shared, Traffic, Trust, MAX_HEIGHT, MAX_WIDTH};
use ironrdp::{
    connector::{
        self,
        connection_activation::{ConnectionActivationSequence, ConnectionActivationState},
        ClientConnector, ClientConnectorState, ConnectorErrorKind, Credentials,
    },
    core::WriteBuf,
    graphics::image_processing::PixelFormat,
    input::{Database, MouseButton, MousePosition, Operation, Scancode},
    pdu::{
        gcc::KeyboardType,
        input::fast_path::{FastPathInputEvent, KeyboardFlags},
        nego::{NegoRequestData, SecurityProtocol},
        rdp::{
            capability_sets::MajorPlatformType,
            client_info::{PerformanceFlags, TimezoneInfo},
        },
    },
    session::{fast_path::ProcessorBuilder, image::DecodedImage, ActiveStage, ActiveStageOutput},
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
    let config = connector::Config {
        // This disables the TLS-only (Winlogon) downgrade, not TLS within NLA.
        enable_tls: false,
        enable_credssp: true,
        credentials: Credentials::UsernamePassword {
            username: String::new(),
            password: String::new(),
        },
        domain: None,
        desktop_size: connector::DesktopSize {
            width: MAX_WIDTH,
            height: MAX_HEIGHT,
        },
        keyboard_type: KeyboardType::IbmEnhanced,
        keyboard_subtype: 0,
        keyboard_layout: 0x00000409, // US Set-1 physical keys; macOS IME commits Unicode separately.
        keyboard_functional_keys_count: 12,
        ime_file_name: String::new(),
        dig_product_id: String::new(),
        bitmap: None,
        client_build: 0,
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
    };
    let mut connector = ClientConnector::new(config, address)
        .with_static_channel(clipboard::Channel::new(Arc::clone(&shared.clipboard)));
    let upgrade = ironrdp_tokio::connect_begin(&mut wire, &mut connector)
        .await
        .map_err(|_| Phase::Protocol)?;
    if !matches!(connector.state, ClientConnectorState::EnhancedSecurityUpgrade { selected_protocol }
        if selected_protocol == SecurityProtocol::HYBRID || selected_protocol == SecurityProtocol::HYBRID_EX)
    {
        return Err(Phase::Protocol);
    }
    let (stream, leftover) = wire.into_inner();
    if !leftover.is_empty() {
        return Err(Phase::Protocol);
    }

    shared.phase(Phase::Verifying);
    // Strict mode verifies the original profile host, not a name supplied by the peer.
    let server_name = ServerName::try_from(options.host.clone()).map_err(|_| Phase::Certificate)?;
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

async fn connect(
    options: Options,
    shared: &Shared,
) -> Result<(connector::ConnectionResult, Framed), Phase> {
    let (mut connector, upgrade, stream) =
        time::timeout(START_TIMEOUT, negotiate(&options, shared))
            .await
            .map_err(|_| Phase::Timeout)??;
    let leaf = stream
        .get_ref()
        .1
        .peer_certificates()
        .and_then(|chain| chain.first())
        .ok_or(Phase::Certificate)?;
    let public_key = Certificate::from_der(leaf)
        .map_err(|_| Phase::Certificate)?
        .tbs_certificate
        .subject_public_key_info
        .subject_public_key
        .as_bytes()
        .ok_or(Phase::Certificate)?
        .to_vec();

    if let Trust::Fingerprint { pinned } = &options.trust {
        let presented = fingerprint(leaf);
        if pinned.as_ref() != Some(&presented) {
            time::timeout(CERTIFICATE_TIMEOUT, shared.await_certificate(presented))
                .await
                .map_err(|_| Phase::Timeout)?;
        }
    }

    // Install credentials only after verifying the peer on this very socket.
    let activation_config = connector.config.clone();
    connector.config.credentials = Credentials::UsernamePassword {
        username: options.user,
        password: options.password,
    };
    connector.config.domain = options.domain;
    shared.phase(Phase::Authenticating);
    let upgraded = ironrdp_tokio::mark_as_upgraded(upgrade, &mut connector);
    if !connector.should_perform_credssp() {
        return Err(Phase::Protocol);
    }
    let mut framed = TokioFramed::new(stream);
    let mut result = time::timeout(
        START_TIMEOUT,
        ironrdp_tokio::connect_finalize(
            upgraded,
            connector,
            &mut framed,
            &mut NoKdc,
            options.host.into(),
            public_key,
            None,
        ),
    )
    .await
    .map_err(|_| Phase::Timeout)?
    .map_err(|error| match error.kind() {
        ConnectorErrorKind::Credssp(_) | ConnectorErrorKind::AccessDenied => Phase::Authentication,
        _ => Phase::Protocol,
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

// Password/NLA with NTLM, no external KDC discovery or arbitrary side requests.
struct NoKdc;
impl ironrdp_tokio::NetworkClient for NoKdc {
    async fn send(
        &mut self,
        _: &connector::sspi::generator::NetworkRequest,
    ) -> connector::ConnectorResult<Vec<u8>> {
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
    let (width, height) = (result.desktop_size.width, result.desktop_size.height);
    if width == 0 || width > MAX_WIDTH || height == 0 || height > MAX_HEIGHT {
        return Phase::Protocol;
    }
    let channels = (result.io_channel_id, result.user_channel_id);
    let clipboard_id = result
        .static_channels
        .get_channel_id_by_type::<clipboard::Channel>();
    let mut clipboard_limit = Some(clipboard::ChunkLimit::default());
    let mut clipboard_clock = time::interval(Duration::from_secs(1));
    clipboard_clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut image = DecodedImage::new(PixelFormat::RgbA32, width, height);
    let mut stage = ActiveStage::new(result);
    let mut input = InputState::default();
    let mut clock = time::interval(FRAME_INTERVAL);
    clock.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut dirty = false;
    shared.activate(width, height);
    loop {
        if *cancel.borrow() {
            // Closing the TCP connection is sufficient even if the server is unresponsive.
            let _ = time::timeout(CLOSE_TIMEOUT, async {
                let released = input.events(Input::ReleaseAll, width, height);
                write_input(&mut stage, &mut image, &mut wire, &released).await?;
                let outputs = stage.graceful_shutdown().map_err(|_| Phase::Protocol)?;
                write_outputs(&mut wire, outputs, &mut dirty).await?;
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
        let outputs = tokio::select! {
            _ = cancel.changed() => continue,
            packet = wire.read_pdu() => {
                let Ok((action, data)) = packet else { return Phase::Disconnected; };
                if let Some(id) = clipboard_id.filter(|_| action == ironrdp::pdu::Action::X224) {
                    if let Ok(frame) = connector::legacy::decode_send_data_indication(&data) {
                        if frame.channel_id == id && !clipboard_limit.as_mut().is_some_and(|state| state.accept(frame.user_data)) {
                            // Ignore a malformed/oversized clipboard without taking down the desktop.
                            if clipboard_limit.take().is_some() {
                                if let Some(channel) = stage.get_svc_processor_mut::<clipboard::Channel>() { channel.disable(); }
                            }
                            continue;
                        }
                    }
                }
                stage.process(&mut image, action, &data)
            }
            _ = shared.wake_clipboard.notified(), if clipboard_id.is_some() => clipboard_outputs(&mut stage),
            _ = clipboard_clock.tick(), if clipboard_id.is_some() => clipboard_outputs(&mut stage),
            event = next_input(shared) => {
                let events = input.events(event, width, height);
                let write = write_input(&mut stage, &mut image, &mut wire, &events);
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
            _ = clock.tick(), if dirty => {
                shared.publish(width, height, image.data());
                dirty = false;
                continue;
            }
        };
        let Ok(outputs) = outputs else {
            return Phase::Protocol;
        };
        let result = tokio::select! {
            biased;
            _ = cancel.changed() => return Phase::Disconnected,
            result = time::timeout(WRITE_TIMEOUT, write_outputs(&mut wire, outputs, &mut dirty)) => result,
        };
        let mut activation = match result {
            Ok(Ok(None)) => continue,
            Ok(Ok(Some(activation))) => activation,
            Ok(Err(phase)) => return phase,
            Err(_) => return Phase::Timeout,
        };
        // RDP can deactivate/reactivate a desktop without changing its resolution.
        // Keep the last frame visible, pause input until the exchange has completed,
        // and reject an actual mode change (no dynamic display channel in this client).
        let reactivated = tokio::select! {
            biased;
            _ = cancel.changed() => return Phase::Disconnected,
            result = time::timeout(WRITE_TIMEOUT, reactivate(&mut wire, &mut activation)) => result,
        };
        let Ok(Ok(ConnectionActivationState::Finalized {
            io_channel_id,
            user_channel_id,
            desktop_size,
            share_id,
            enable_server_pointer,
            pointer_software_rendering,
        })) = reactivated
        else {
            return Phase::Disconnected;
        };
        if (io_channel_id, user_channel_id) != channels
            || (desktop_size.width, desktop_size.height) != (width, height)
        {
            return Phase::Disconnected;
        }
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

async fn reactivate(
    wire: &mut Framed,
    activation: &mut ConnectionActivationSequence,
) -> Result<ConnectionActivationState, Phase> {
    let mut buf = WriteBuf::new();
    loop {
        if let state @ ConnectionActivationState::Finalized { .. } =
            activation.connection_activation_state()
        {
            return Ok(state);
        }
        ironrdp_tokio::single_sequence_step(wire, activation, &mut buf)
            .await
            .map_err(|_| Phase::Protocol)?;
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
    outputs: Vec<ActiveStageOutput>,
    dirty: &mut bool,
) -> Result<Option<Box<ConnectionActivationSequence>>, Phase> {
    for output in outputs {
        match output {
            ActiveStageOutput::ResponseFrame(bytes) if !bytes.is_empty() => wire
                .write_all(&bytes)
                .await
                .map_err(|_| Phase::Disconnected)?,
            ActiveStageOutput::GraphicsUpdate(_) => *dirty = true,
            ActiveStageOutput::Terminate(_) => return Err(Phase::Disconnected),
            ActiveStageOutput::DeactivateAll(activation) => return Ok(Some(activation)),
            _ => {}
        }
    }
    Ok(None)
}

async fn write_input(
    stage: &mut ActiveStage,
    image: &mut DecodedImage,
    wire: &mut Framed,
    events: &[FastPathInputEvent],
) -> Result<(), Phase> {
    for events in events.chunks(120) {
        let outputs = stage
            .process_fastpath_input(image, events)
            .map_err(|_| Phase::Protocol)?;
        write_outputs(wire, outputs, &mut false).await?;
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
        }
    }
}
