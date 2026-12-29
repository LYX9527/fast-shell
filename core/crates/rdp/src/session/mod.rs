mod active;
mod handshake;

use crate::{Input, Options, Phase, Shared, Traffic};
use ironrdp::{
    input::{Database, MouseButton, MousePosition, Operation, Scancode},
    pdu::input::fast_path::{FastPathInputEvent, KeyboardFlags},
};
use ironrdp_tokio::TokioFramed;
use std::{
    collections::BTreeSet,
    io,
    pin::Pin,
    sync::{atomic::Ordering, Arc},
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpStream,
    sync::watch,
};
use tokio_rustls::client::TlsStream;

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
            result = handshake::connect(options, shared) => result,
        };
        match start {
            Ok((connection, framed)) => active::active(connection, framed, shared, &mut cancel).await,
            Err(phase) => phase,
        }
    });
    // A canceled system DNS lookup may still be inside getaddrinfo. The RDP socket is already
    // dropped; never hold the session/termination waiting for that OS resolver thread.
    runtime.shutdown_background();
    phase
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
    use super::handshake::{build_connector_config, is_supported_enhanced_security};
    use ironrdp::{
        connector::{ClientConnector, ClientConnectorState, Sequence},
        core::{encode_vec, WriteBuf},
        pdu::{
            nego::{ConnectionConfirm, ResponseFlags, SecurityProtocol},
            x224::X224,
        },
    };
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
