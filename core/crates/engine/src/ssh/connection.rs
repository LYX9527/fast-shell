//! TCP bootstrap, jump routing, and transport lifetimes.

use super::{
    auth::{authenticate, encode_base64},
    mosh::{read_bootstrap, Bootstrap},
    terminal::run_shell,
    trust::{handshake, host_key_algorithms, Handle},
    Wake,
};
use crate::{Core, EventKind, Failure, SessionId, Size, SshEndpoint, SshProxyConfig};
use russh::client;
use std::{
    future::{poll_fn, Future},
    io::ErrorKind,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, TcpStream as StdStream},
    pin::Pin,
    sync::{Arc, Weak},
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf},
    net::TcpStream,
    sync::watch,
    time::{sleep, timeout, Instant, Sleep},
};

pub(super) const NETWORK_LIMIT: Duration = Duration::from_secs(15);
const TRANSIENT_ROUTE_GRACE: Duration = Duration::from_secs(8);

#[cfg(unix)]
fn enable_tcp_keepalive(stream: &StdStream) {
    use std::os::fd::AsRawFd;
    let fd = stream.as_raw_fd();
    let on: libc::c_int = 1;
    // SAFETY: fd is a valid TCP socket owned by stream; option pointers and lengths match c_int.
    unsafe {
        let _ = libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_KEEPALIVE,
            (&raw const on).cast(),
            std::mem::size_of_val(&on) as libc::socklen_t,
        );
        #[cfg(target_os = "macos")]
        {
            let idle: libc::c_int = 15;
            let intvl: libc::c_int = 5;
            let cnt: libc::c_int = 4;
            let _ = libc::setsockopt(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_KEEPALIVE,
                (&raw const idle).cast(),
                std::mem::size_of_val(&idle) as libc::socklen_t,
            );
            let _ = libc::setsockopt(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_KEEPINTVL,
                (&raw const intvl).cast(),
                std::mem::size_of_val(&intvl) as libc::socklen_t,
            );
            let _ = libc::setsockopt(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_KEEPCNT,
                (&raw const cnt).cast(),
                std::mem::size_of_val(&cnt) as libc::socklen_t,
            );
        }
    }
}

#[cfg(windows)]
fn enable_tcp_keepalive(stream: &StdStream) {
    use std::os::windows::io::{AsRawSocket, RawSocket};

    #[repr(C)]
    struct WinTcpKeepalive {
        onoff: u32,
        keepalivetime: u32,
        keepaliveinterval: u32,
    }

    const SOL_SOCKET: i32 = 0xffff;
    const SO_KEEPALIVE: i32 = 0x0008;
    const IPPROTO_TCP: i32 = 6;
    const TCP_KEEPCNT: i32 = 16;
    const SIO_KEEPALIVE_VALS: u32 = 0x9800_0004;

    #[link(name = "ws2_32")]
    extern "system" {
        fn setsockopt(
            s: RawSocket,
            level: i32,
            optname: i32,
            optval: *const u8,
            optlen: i32,
        ) -> i32;
        fn WSAIoctl(
            s: RawSocket,
            dw_io_control_code: u32,
            lpv_in_buffer: *const core::ffi::c_void,
            cb_in_buffer: u32,
            lpv_out_buffer: *mut core::ffi::c_void,
            cb_out_buffer: u32,
            lpcb_bytes_returned: *mut u32,
            lp_overlapped: *mut core::ffi::c_void,
            lp_completion_routine: *const core::ffi::c_void,
        ) -> i32;
    }

    let sock = stream.as_raw_socket();
    let on: i32 = 1;
    // Match 15s idle time and 5s probe interval (milliseconds in WinSock2 tcp_keepalive).
    let keepalive = WinTcpKeepalive {
        onoff: 1,
        keepalivetime: 15_000,
        keepaliveinterval: 5_000,
    };
    let cnt: i32 = 4;
    let mut bytes_returned: u32 = 0;

    // SAFETY: `sock` is a live WinSock2 TCP socket borrowed from `stream`; option and ioctl
    // buffers match the exact Win32 ABI layouts for SO_KEEPALIVE, SIO_KEEPALIVE_VALS, and TCP_KEEPCNT.
    unsafe {
        let _ = setsockopt(
            sock,
            SOL_SOCKET,
            SO_KEEPALIVE,
            (&raw const on).cast(),
            core::mem::size_of_val(&on) as i32,
        );
        let _ = WSAIoctl(
            sock,
            SIO_KEEPALIVE_VALS,
            (&raw const keepalive).cast(),
            core::mem::size_of_val(&keepalive) as u32,
            core::ptr::null_mut(),
            0,
            &raw mut bytes_returned,
            core::ptr::null_mut(),
            core::ptr::null(),
        );
        let _ = setsockopt(
            sock,
            IPPROTO_TCP,
            TCP_KEEPCNT,
            (&raw const cnt).cast(),
            core::mem::size_of_val(&cnt) as i32,
        );
    }
}

#[cfg(not(any(unix, windows)))]
fn enable_tcp_keepalive(_stream: &StdStream) {}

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
    RouteTransient,
}

impl SshError {
    fn handshake_failure(self) -> Failure {
        match self {
            Self::Interrupted
            | Self::RouteTransient
            | Self::Failure(Failure::SshTransportLost) => Failure::SshConnect,
            Self::Failure(reason) => reason,
        }
    }
}

fn transient_route_blip(error: &std::io::Error) -> bool {
    if matches!(
        error.kind(),
        ErrorKind::HostUnreachable | ErrorKind::NetworkUnreachable | ErrorKind::NetworkDown
    ) {
        return true;
    }
    #[cfg(unix)]
    if matches!(
        error.raw_os_error(),
        Some(libc::EHOSTUNREACH | libc::ENETUNREACH | libc::ENETDOWN)
    ) {
        return true;
    }
    false
}

fn transient_socket_error(error: &std::io::Error) -> bool {
    use std::io::ErrorKind::*;
    transient_route_blip(error)
        || matches!(
            error.kind(),
            ConnectionRefused
                | ConnectionReset
                | ConnectionAborted
                | BrokenPipe
                | UnexpectedEof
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
            russh::Error::IO(ref error) if transient_route_blip(error) => Self::RouteTransient,
            russh::Error::IO(ref error) if transient_socket_error(error) => Self::Interrupted,
            _ => Self::Failure(Failure::SshTransportLost),
        }
    }
}

#[derive(Default)]
struct TransientBackoff {
    deadline: Option<Instant>,
    delay_ms: u64,
    timer: Option<Pin<Box<Sleep>>>,
}

impl TransientBackoff {
    fn reset(&mut self) {
        self.deadline = None;
        self.delay_ms = 0;
        self.timer = None;
    }

    fn wait_ready(&mut self, cx: &mut Context<'_>) -> bool {
        if let Some(timer) = self.timer.as_mut() {
            if Future::poll(timer.as_mut(), cx).is_pending() {
                return false;
            }
            self.timer = None;
        }
        true
    }

    fn arm_or_fail(
        &mut self,
        cx: &mut Context<'_>,
        err: std::io::Error,
    ) -> Result<(), std::io::Error> {
        let now = Instant::now();
        let deadline = *self
            .deadline
            .get_or_insert_with(|| now + TRANSIENT_ROUTE_GRACE);
        if now >= deadline {
            self.reset();
            return Err(err);
        }
        loop {
            let next_ms = if self.delay_ms == 0 {
                40
            } else {
                (self.delay_ms * 2).min(350)
            };
            self.delay_ms = next_ms;
            let now = Instant::now();
            if now >= deadline {
                self.reset();
                return Err(err);
            }
            let wait = (deadline - now).min(Duration::from_millis(next_ms));
            let mut timer = Box::pin(sleep(wait));
            if Future::poll(timer.as_mut(), cx).is_pending() {
                self.timer = Some(timer);
                return Ok(());
            }
        }
    }
}

/// Shields an established SSH TCP transport from brief OS network-filter or NECP policy reloads
/// (such as macOS LocalNetwork / NetworkExtension UUID cache refreshes returning transient
/// `EHOSTUNREACH` / `ENETUNREACH` on `send` while the TCP socket remains `ESTABLISHED`).
struct ResilientTcpStream {
    inner: TcpStream,
    read_backoff: TransientBackoff,
    write_backoff: TransientBackoff,
}

impl ResilientTcpStream {
    fn new(inner: TcpStream) -> Self {
        Self {
            inner,
            read_backoff: TransientBackoff::default(),
            write_backoff: TransientBackoff::default(),
        }
    }

    fn non_transient_socket_error(&self) -> Option<std::io::Error> {
        match self.inner.take_error() {
            Ok(Some(err)) if !transient_route_blip(&err) => Some(err),
            _ => None,
        }
    }
}

impl AsyncRead for ResilientTcpStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let this = self.as_mut().get_mut();
        if !this.read_backoff.wait_ready(cx) {
            return Poll::Pending;
        }
        let before = buf.filled().len();
        match Pin::new(&mut this.inner).poll_read(cx, buf) {
            Poll::Ready(Ok(())) => {
                this.read_backoff.reset();
                Poll::Ready(Ok(()))
            }
            Poll::Pending => Poll::Pending,
            Poll::Ready(Err(err))
                if buf.filled().len() == before && transient_route_blip(&err) =>
            {
                if let Some(fatal) = this.non_transient_socket_error() {
                    this.read_backoff.reset();
                    return Poll::Ready(Err(fatal));
                }
                match this.read_backoff.arm_or_fail(cx, err) {
                    Ok(()) => Poll::Pending,
                    Err(expired) => Poll::Ready(Err(expired)),
                }
            }
            Poll::Ready(Err(err)) => {
                this.read_backoff.reset();
                Poll::Ready(Err(err))
            }
        }
    }
}

impl AsyncWrite for ResilientTcpStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let this = self.as_mut().get_mut();
        if !this.write_backoff.wait_ready(cx) {
            return Poll::Pending;
        }
        match Pin::new(&mut this.inner).poll_write(cx, buf) {
            Poll::Ready(Ok(n)) => {
                this.write_backoff.reset();
                Poll::Ready(Ok(n))
            }
            Poll::Pending => Poll::Pending,
            Poll::Ready(Err(err)) if transient_route_blip(&err) => {
                if let Some(fatal) = this.non_transient_socket_error() {
                    this.write_backoff.reset();
                    return Poll::Ready(Err(fatal));
                }
                match this.write_backoff.arm_or_fail(cx, err) {
                    Ok(()) => Poll::Pending,
                    Err(expired) => Poll::Ready(Err(expired)),
                }
            }
            Poll::Ready(Err(err)) => {
                this.write_backoff.reset();
                Poll::Ready(Err(err))
            }
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let this = self.as_mut().get_mut();
        if !this.write_backoff.wait_ready(cx) {
            return Poll::Pending;
        }
        match Pin::new(&mut this.inner).poll_flush(cx) {
            Poll::Ready(Ok(())) => {
                this.write_backoff.reset();
                Poll::Ready(Ok(()))
            }
            Poll::Pending => Poll::Pending,
            Poll::Ready(Err(err)) if transient_route_blip(&err) => {
                if let Some(fatal) = this.non_transient_socket_error() {
                    this.write_backoff.reset();
                    return Poll::Ready(Err(fatal));
                }
                match this.write_backoff.arm_or_fail(cx, err) {
                    Ok(()) => Poll::Pending,
                    Err(expired) => Poll::Ready(Err(expired)),
                }
            }
            Poll::Ready(Err(err)) => {
                this.write_backoff.reset();
                Poll::Ready(Err(err))
            }
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let this = self.as_mut().get_mut();
        this.write_backoff.reset();
        Pin::new(&mut this.inner).poll_shutdown(cx)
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

enum ProxyDialError {
    Transient(std::io::Error),
    Rejected,
}

async fn dial_first_tcp(
    first: &SshEndpoint,
    proxy: Option<&SshProxyConfig>,
) -> Result<TcpStream, SshError> {
    let connect_host = proxy.map_or(first.host.as_str(), SshProxyConfig::host);
    let connect_port = proxy.map_or(first.port, SshProxyConfig::port);
    let mut stream = timeout(NETWORK_LIMIT, TcpStream::connect((connect_host, connect_port)))
        .await
        .map_err(|_| SshError::Failure(Failure::SshConnect))?
        .map_err(|error| {
            if transient_route_blip(&error) {
                SshError::RouteTransient
            } else if transient_socket_error(&error) {
                SshError::Interrupted
            } else {
                SshError::Failure(Failure::SshConnect)
            }
        })?;
    let _ = stream.set_nodelay(true);
    if let Some(proxy_cfg) = proxy {
        timeout(NETWORK_LIMIT, tunnel_via_proxy(&mut stream, proxy_cfg, &first.host, first.port))
            .await
            .map_err(|_| SshError::Failure(Failure::SshConnect))?
            .map_err(|err| match err {
                ProxyDialError::Transient(io_err) if transient_route_blip(&io_err) => {
                    SshError::RouteTransient
                }
                ProxyDialError::Transient(io_err) if transient_socket_error(&io_err) => {
                    SshError::Interrupted
                }
                _ => SshError::Failure(Failure::SshConnect),
            })?;
    }
    Ok(stream)
}

async fn tunnel_via_proxy(
    stream: &mut TcpStream,
    proxy: &SshProxyConfig,
    target_host: &str,
    target_port: u16,
) -> Result<(), ProxyDialError> {
    match proxy {
        SshProxyConfig::Socks5 {
            username, password, ..
        } => tunnel_socks5(stream, username.as_deref(), password.as_deref(), target_host, target_port).await,
        SshProxyConfig::HttpConnect {
            username, password, ..
        } => tunnel_http_connect(stream, username.as_deref(), password.as_deref(), target_host, target_port).await,
    }
}

async fn tunnel_socks5(
    stream: &mut TcpStream,
    username: Option<&str>,
    password: Option<&str>,
    target_host: &str,
    target_port: u16,
) -> Result<(), ProxyDialError> {
    let has_creds = username.is_some() && password.is_some();
    if has_creds {
        stream
            .write_all(&[0x05, 0x02, 0x00, 0x02])
            .await
            .map_err(ProxyDialError::Transient)?;
    } else {
        stream
            .write_all(&[0x05, 0x01, 0x00])
            .await
            .map_err(ProxyDialError::Transient)?;
    }
    let mut choice = [0u8; 2];
    stream
        .read_exact(&mut choice)
        .await
        .map_err(ProxyDialError::Transient)?;
    if choice[0] != 0x05 {
        return Err(ProxyDialError::Rejected);
    }
    match choice[1] {
        0x00 => {}
        0x02 => {
            let (Some(user), Some(pass)) = (username, password) else {
                return Err(ProxyDialError::Rejected);
            };
            if user.is_empty() || user.len() > 255 || pass.len() > 255 {
                return Err(ProxyDialError::Rejected);
            }
            let mut auth_req = Vec::with_capacity(3 + user.len() + pass.len());
            auth_req.push(0x01);
            auth_req.push(user.len() as u8);
            auth_req.extend_from_slice(user.as_bytes());
            auth_req.push(pass.len() as u8);
            auth_req.extend_from_slice(pass.as_bytes());
            stream
                .write_all(&auth_req)
                .await
                .map_err(ProxyDialError::Transient)?;
            let mut auth_rep = [0u8; 2];
            stream
                .read_exact(&mut auth_rep)
                .await
                .map_err(ProxyDialError::Transient)?;
            if auth_rep != [0x01, 0x00] {
                return Err(ProxyDialError::Rejected);
            }
        }
        _ => return Err(ProxyDialError::Rejected),
    }

    let mut req = Vec::with_capacity(7 + target_host.len());
    req.extend_from_slice(&[0x05, 0x01, 0x00]);
    if let Ok(v4) = target_host.parse::<Ipv4Addr>() {
        req.push(0x01);
        req.extend_from_slice(&v4.octets());
    } else if let Ok(v6) = target_host.parse::<Ipv6Addr>() {
        req.push(0x04);
        req.extend_from_slice(&v6.octets());
    } else {
        if target_host.is_empty() || target_host.len() > 255 {
            return Err(ProxyDialError::Rejected);
        }
        req.push(0x03);
        req.push(target_host.len() as u8);
        req.extend_from_slice(target_host.as_bytes());
    }
    req.extend_from_slice(&target_port.to_be_bytes());
    stream
        .write_all(&req)
        .await
        .map_err(ProxyDialError::Transient)?;

    let mut rep = [0u8; 4];
    stream
        .read_exact(&mut rep)
        .await
        .map_err(ProxyDialError::Transient)?;
    if rep[0] != 0x05 || rep[1] != 0x00 {
        return Err(ProxyDialError::Rejected);
    }
    let drain_len = match rep[3] {
        0x01 => 4 + 2,
        0x04 => 16 + 2,
        0x03 => {
            let mut n = [0u8; 1];
            stream
                .read_exact(&mut n)
                .await
                .map_err(ProxyDialError::Transient)?;
            usize::from(n[0]) + 2
        }
        _ => return Err(ProxyDialError::Rejected),
    };
    let mut tail = vec![0u8; drain_len];
    stream
        .read_exact(&mut tail)
        .await
        .map_err(ProxyDialError::Transient)?;
    Ok(())
}

async fn tunnel_http_connect(
    stream: &mut TcpStream,
    username: Option<&str>,
    password: Option<&str>,
    target_host: &str,
    target_port: u16,
) -> Result<(), ProxyDialError> {
    let authority = if target_host.contains(':') {
        format!("[{target_host}]:{target_port}")
    } else {
        format!("{target_host}:{target_port}")
    };
    let mut req = format!(
        "CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\nProxy-Connection: keep-alive\r\n"
    );
    if let (Some(user), Some(pass)) = (username, password) {
        let token = encode_base64(format!("{user}:{pass}").as_bytes());
        req.push_str(&format!("Proxy-Authorization: Basic {token}\r\n"));
    }
    req.push_str("\r\n");
    stream
        .write_all(req.as_bytes())
        .await
        .map_err(ProxyDialError::Transient)?;
    stream.flush().await.map_err(ProxyDialError::Transient)?;

    // Read header byte-by-byte until CRLFCRLF so we never consume pipelined SSH banner bytes.
    let mut header = Vec::with_capacity(256);
    let mut byte = [0u8; 1];
    while !header.ends_with(b"\r\n\r\n") {
        if header.len() >= 8192 {
            return Err(ProxyDialError::Rejected);
        }
        stream
            .read_exact(&mut byte)
            .await
            .map_err(ProxyDialError::Transient)?;
        header.push(byte[0]);
    }
    let text = std::str::from_utf8(&header).map_err(|_| ProxyDialError::Rejected)?;
    let status_line = text.lines().next().ok_or(ProxyDialError::Rejected)?;
    let mut parts = status_line.split_whitespace();
    let http_ver = parts.next().ok_or(ProxyDialError::Rejected)?;
    let code = parts.next().ok_or(ProxyDialError::Rejected)?;
    if !matches!(http_ver, "HTTP/1.1" | "HTTP/1.0") || code != "200" {
        return Err(ProxyDialError::Rejected);
    }
    Ok(())
}

async fn connect_first(
    core: &Arc<Core>,
    session: SessionId,
    first: &SshEndpoint,
    proxy: Option<&SshProxyConfig>,
    changed: &watch::Sender<bool>,
    config: &Arc<client::Config>,
    wake: Option<Weak<Wake>>,
) -> Result<(SocketGuard, Handle), Failure> {
    async fn attempt(
        core: &Arc<Core>,
        session: SessionId,
        first: &SshEndpoint,
        proxy: Option<&SshProxyConfig>,
        changed: &watch::Sender<bool>,
        config: &Arc<client::Config>,
        wake: Option<Weak<Wake>>,
    ) -> Result<(SocketGuard, Handle), SshError> {
        let connect_error = SshError::Failure(Failure::SshConnect);
        let stream = dial_first_tcp(first, proxy).await?;
        let stream = stream
            .into_std()
            .map_err(|_| SshError::Failure(Failure::SshConnect))?;
        enable_tcp_keepalive(&stream);
        let guard = SocketGuard(
            stream
                .try_clone()
                .map_err(|_| SshError::Failure(Failure::SshConnect))?,
        );
        let stream = TcpStream::from_std(stream).map_err(|_| connect_error)?;
        let handle = handshake(
            core,
            session,
            0,
            &first.host,
            first.port,
            changed,
            config,
            ResilientTcpStream::new(stream),
            wake,
        )
        .await?;
        Ok((guard, handle))
    }

    // Only retry a dropped first transport before any host prompt or credentials.
    // Give transient route/NECP policy reloads (EHOSTUNREACH/ENETUNREACH) up to 5s to settle,
    // while keeping standard refused/reset retries bounded to the short 3s startup window.
    let started = Instant::now();
    let short_deadline = started + Duration::from_secs(3);
    let route_deadline = started + Duration::from_secs(5);
    for delay in [
        Duration::from_millis(250),
        Duration::from_millis(450),
        Duration::from_millis(750),
        Duration::from_millis(1000),
        Duration::from_millis(1250),
    ] {
        match attempt(core, session, first, proxy, changed, config, wake.clone()).await {
            Err(SshError::RouteTransient) if Instant::now() + delay < route_deadline => {
                sleep(delay).await;
            }
            Err(SshError::Interrupted) if Instant::now() + delay < short_deadline => {
                sleep(delay).await;
            }
            result => return result.map_err(SshError::handshake_failure),
        }
    }
    attempt(core, session, first, proxy, changed, config, wake)
        .await
        .map_err(SshError::handshake_failure)
}

fn config() -> Arc<client::Config> {
    let key_algs = host_key_algorithms();
    Arc::new(client::Config {
        preferred: russh::Preferred {
            host_key_certificates: key_algs.clone().into(),
            key: key_algs.into(),
            ..Default::default()
        },
        window_size: 128 * 1024,
        channel_buffer_size: 8,
        keepalive_interval: Some(Duration::from_secs(20)),
        keepalive_max: 4,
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
        connect_transport_route(core, session, route, None, changed, None).await?;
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
    proxy: Option<SshProxyConfig>,
    agent_forwarding: bool,
    initial: Size,
    changed: &watch::Sender<bool>,
) -> Result<EventKind, Failure> {
    let (_socket, mut parents, handle) =
        connect_transport_route(core, session, route, proxy.as_ref(), changed, Some(Arc::downgrade(wake))).await?;
    alongside_parents(&mut parents, run_shell(core, session, wake, handle, initial, agent_forwarding)).await
}

async fn connect_transport_route(
    core: &Arc<Core>,
    session: SessionId,
    route: Vec<SshEndpoint>,
    proxy: Option<&SshProxyConfig>,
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
        connect_first(core, session, &first, proxy, changed, &config, first_wake).await?;
    let mut handle = authenticate(core, session, 0, first.user, first.auth, first_handle).await?;
    for (index, next) in route.enumerate() {
        let hop = (index + 1) as u8;
        let wake = if index + 1 == jumps { final_wake.take() } else { None };
        // The preceding SSH server connects the literal destination; never resolve it here.
        let next_host = next.host.clone();
        let next_port = next.port;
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
            let handle = handshake(
                core,
                session,
                hop,
                &next_host,
                next_port,
                changed,
                &config,
                channel.into_stream(),
                wake,
            )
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
