//! TCP bootstrap, jump routing, and transport lifetimes.

use super::{
    auth::authenticate,
    mosh::{read_bootstrap, Bootstrap},
    terminal::run_shell,
    trust::{handshake, host_key_algorithms, Handle},
    Wake,
};
use crate::{Core, EventKind, Failure, SessionId, Size, SshEndpoint};
use russh::client;
use std::{
    future::{poll_fn, Future},
    net::{IpAddr, Shutdown, TcpStream as StdStream},
    pin::Pin,
    sync::{Arc, Weak},
    task::Poll,
    time::Duration,
};
use tokio::{net::TcpStream, sync::watch, time::timeout};

pub(super) const NETWORK_LIMIT: Duration = Duration::from_secs(15);

pub(super) fn valid_route(route: &[SshEndpoint]) -> bool {
    (1..=4).contains(&route.len())
        && route.iter().enumerate().all(|(index, endpoint)| {
            let address = endpoint.host.parse::<IpAddr>().ok();
            endpoint.port != 0
                && valid_host(&endpoint.host)
                && !endpoint.user.is_empty()
                && endpoint.user.len() <= 255
                && !endpoint
                    .user
                    .chars()
                    .any(|c| c.is_whitespace() || c.is_control() || c == '@')
                && !route[..index].iter().any(|previous| {
                    previous.port == endpoint.port
                        && (previous.host == endpoint.host
                            || address.is_some() && previous.host.parse::<IpAddr>().ok() == address)
                })
        })
}

pub(super) fn valid_host(host: &str) -> bool {
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    host.len() <= 253
        && host.split('.').all(|label| {
            (1..=63).contains(&label.len())
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
}

#[derive(Debug)]
pub(super) enum SshError {
    Failure(Failure),
    Interrupted,
}

impl SshError {
    fn handshake_failure(self) -> Failure {
        match self {
            Self::Interrupted | Self::Failure(Failure::SshTransportLost) => Failure::SshConnect,
            Self::Failure(reason) => reason,
        }
    }
}

fn transient_socket_error(error: &std::io::Error) -> bool {
    use std::io::ErrorKind::*;
    matches!(
        error.kind(),
        ConnectionRefused
            | ConnectionReset
            | ConnectionAborted
            | BrokenPipe
            | UnexpectedEof
            | NetworkUnreachable
            | HostUnreachable
            | TimedOut
    )
}

impl From<russh::Error> for SshError {
    fn from(error: russh::Error) -> Self {
        match error {
            russh::Error::NoCommonAlgo { .. } => Self::Failure(Failure::SshAlgorithm),
            russh::Error::Disconnect | russh::Error::HUP | russh::Error::ConnectionTimeout => {
                Self::Interrupted
            }
            russh::Error::IO(ref error) if transient_socket_error(error) => Self::Interrupted,
            _ => Self::Failure(Failure::SshTransportLost),
        }
    }
}

// connect_stream can spawn a transport task before returning its Handle. Shutting down the
// route's only TCP socket also breaks every nested channel on cancellation or timeout.
struct SocketGuard(StdStream);
impl Drop for SocketGuard {
    fn drop(&mut self) {
        let _ = self.0.shutdown(Shutdown::Both);
    }
}

async fn connect_first(
    core: &Arc<Core>,
    session: SessionId,
    first: &SshEndpoint,
    changed: &watch::Sender<bool>,
    config: &Arc<client::Config>,
    wake: Option<Weak<Wake>>,
) -> Result<(SocketGuard, Handle), Failure> {
    async fn attempt(
        core: &Arc<Core>,
        session: SessionId,
        first: &SshEndpoint,
        changed: &watch::Sender<bool>,
        config: &Arc<client::Config>,
        wake: Option<Weak<Wake>>,
    ) -> Result<(SocketGuard, Handle), SshError> {
        let connect_error = SshError::Failure(Failure::SshConnect);
        let stream = timeout(
            NETWORK_LIMIT,
            TcpStream::connect((first.host.as_str(), first.port)),
        )
        .await
        .map_err(|_| SshError::Failure(Failure::SshConnect))?
        .map_err(|error| {
            if transient_socket_error(&error) {
                SshError::Interrupted
            } else {
                SshError::Failure(Failure::SshConnect)
            }
        })?;
        let stream = stream
            .into_std()
            .map_err(|_| SshError::Failure(Failure::SshConnect))?;
        let guard = SocketGuard(
            stream
                .try_clone()
                .map_err(|_| SshError::Failure(Failure::SshConnect))?,
        );
        let stream = TcpStream::from_std(stream).map_err(|_| connect_error)?;
        let handle = handshake(core, session, 0, changed, config, stream, wake).await?;
        Ok((guard, handle))
    }

    // Only retry a dropped first transport before any host prompt or credentials.
    // Limit retries to the startup window instead of restarting a slow handshake.
    let retry_until = tokio::time::Instant::now() + Duration::from_secs(3);
    for delay in [Duration::from_millis(350), Duration::from_millis(900)] {
        match attempt(core, session, first, changed, config, wake.clone()).await {
            Err(SshError::Interrupted) if tokio::time::Instant::now() + delay < retry_until => {
                tokio::time::sleep(delay).await;
            }
            result => return result.map_err(SshError::handshake_failure),
        }
    }
    attempt(core, session, first, changed, config, wake)
        .await
        .map_err(SshError::handshake_failure)
}

fn config() -> Arc<client::Config> {
    Arc::new(client::Config {
        preferred: russh::Preferred {
            key: host_key_algorithms().into(),
            ..Default::default()
        },
        window_size: 128 * 1024,
        channel_buffer_size: 8,
        keepalive_interval: Some(Duration::from_secs(30)),
        keepalive_max: 3,
        ..Default::default()
    })
}

pub(super) async fn connect_mosh(
    core: &Arc<Core>,
    session: SessionId,
    route: Vec<SshEndpoint>,
    changed: &watch::Sender<bool>,
) -> Result<(IpAddr, Bootstrap), Failure> {
    let routed_host = if route.len() > 1 {
        route.last().map(|endpoint| endpoint.host.clone())
    } else {
        None
    };
    let (socket, mut parents, handle) =
        connect_transport_route(core, session, route, changed, None).await?;
    alongside_parents(&mut parents, async {
        let peer = if let Some(host) = routed_host {
            // The first TCP peer is a jump, not the destination. Only the configured final
            // host determines the direct UDP destination, never bootstrap stdout or a jump.
            super::mosh::resolve_udp_peer(&host).await?
        } else {
            socket.0.peer_addr().map_err(|_| Failure::MoshBootstrap)?.ip()
        };
        let bootstrap = read_bootstrap(&handle).await?;
        // The dedicated route closes here, including on timeout, failure, and cancellation.
        // The remote server detaches; the UDP client does not need the SSH transports.
        Ok((peer, bootstrap))
    })
    .await
}

pub(super) async fn connect_route(
    core: &Arc<Core>,
    session: SessionId,
    wake: &Arc<Wake>,
    route: Vec<SshEndpoint>,
    initial: Size,
    changed: &watch::Sender<bool>,
    startup: Option<crate::bash_startup::BashStartup>,
) -> Result<EventKind, Failure> {
    let (_socket, mut parents, handle) =
        connect_transport_route(core, session, route, changed, Some(Arc::downgrade(wake))).await?;
    alongside_parents(&mut parents, run_shell(core, session, wake, handle, initial, startup)).await
}

async fn connect_transport_route(
    core: &Arc<Core>,
    session: SessionId,
    route: Vec<SshEndpoint>,
    changed: &watch::Sender<bool>,
    mut final_wake: Option<Weak<Wake>>,
) -> Result<(SocketGuard, Vec<Handle>, Handle), Failure> {
    let mut route = route.into_iter();
    let first = route.next().ok_or(Failure::Internal)?;
    let config = config();
    let jumps = route.len();
    let mut parents = Vec::with_capacity(jumps);
    let first_wake = if jumps == 0 { final_wake.take() } else { None };
    let (socket, first_handle) =
        connect_first(core, session, &first, changed, &config, first_wake).await?;
    let mut handle = authenticate(core, session, 0, first.user, first.auth, first_handle).await?;
    for (index, next) in route.enumerate() {
        let hop = (index + 1) as u8;
        let wake = if index + 1 == jumps { final_wake.take() } else { None };
        // The preceding SSH server connects the literal destination; never resolve it here.
        let channel = alongside_parents(
            &mut parents,
            net(
                handle.channel_open_direct_tcpip(next.host, next.port.into(), "127.0.0.1", 0),
                Failure::SshConnect,
            ),
        )
        .await?;
        parents.push(handle);
        handle = alongside_parents(&mut parents, async {
            let handle = handshake(core, session, hop, changed, &config, channel.into_stream(), wake)
                .await
                .map_err(SshError::handshake_failure)?;
            authenticate(core, session, hop, next.user, next.auth, handle).await
        })
        .await?;
    }
    Ok((socket, parents, handle))
}

// An earlier transport can disappear while a later hop is waiting for a prompt answer.
// Keep all parents alive and watch their transport tasks, independently of channel I/O.
async fn alongside_parents<T>(
    parents: &mut [Handle],
    operation: impl Future<Output = Result<T, Failure>>,
) -> Result<T, Failure> {
    let disconnected = poll_fn(|cx| {
        for parent in &mut *parents {
            if Pin::new(parent).poll(cx).is_ready() {
                return Poll::Ready(());
            }
        }
        Poll::Pending
    });
    tokio::select! {
        biased;
        _ = disconnected => Err(Failure::SshTransportLost),
        result = operation => result,
    }
}

pub(super) async fn net<T>(
    future: impl std::future::Future<Output = Result<T, russh::Error>>,
    fail: Failure,
) -> Result<T, Failure> {
    timeout(NETWORK_LIMIT, future)
        .await
        .map_err(|_| fail)?
        .map_err(|_| fail)
}
