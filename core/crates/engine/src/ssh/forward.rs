use super::{Handle, Wake, NETWORK_LIMIT, OUTPUT_LIMIT};
use crate::{writable_job, Engine, ForwardStatus, Problem, SessionId};
use russh::{client, Channel, ChannelMsg, ChannelOpenFailure, ChannelReadHalf, ChannelWriteHalf};
use std::{
    future::{poll_fn, Future},
    io,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr, TcpListener as StdListener},
    sync::{Arc, Mutex, MutexGuard, Weak},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{watch, Notify, OwnedSemaphorePermit, Semaphore},
    time::{sleep, sleep_until, timeout, Instant},
};

const MAX_RULES: usize = 32;
const MAX_RULE_CLIENTS: usize = 256;
const MAX_TOTAL_CLIENTS: usize = 512;
const IDLE_LIMIT: Duration = Duration::from_secs(3600);
const ACCEPT_RETRY: Duration = Duration::from_millis(250);
const OPEN_DENIED: i32 = 1;
const OPEN_TIMEOUT: i32 = 2;
const RELAY_ERROR: i32 = 3;
const LISTENER_ERROR: i32 = 4;
const LISTEN_DENIED: i32 = 5;

#[derive(Clone)]
enum LocalDestination {
    Fixed { host: String, port: u16 },
    Dynamic,
}

#[derive(Clone, Copy)]
struct RemoteBinding {
    ipv6: bool,
    requested: u16,
    target: u16,
}

impl RemoteBinding {
    fn address(self) -> &'static str {
        if self.ipv6 {
            "::1"
        } else {
            "127.0.0.1"
        }
    }
}

pub(crate) struct Budget(Arc<Semaphore>);

impl Default for Budget {
    fn default() -> Self {
        Self(Arc::new(Semaphore::new(MAX_TOTAL_CLIENTS)))
    }
}

#[derive(Default)]
pub(crate) struct Slots {
    registry: Mutex<Registry>,
    removed: Notify,
    pub(super) unsafe_remote_state: Notify,
}

#[derive(Default)]
struct Registry {
    active: Option<(Weak<Handle>, tokio::runtime::Handle)>,
    closed: bool,
    rules: std::collections::BTreeMap<i32, Arc<Rule>>,
}

pub(super) struct Ready<'a>(&'a Slots);

impl Drop for Ready<'_> {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl Slots {
    fn lock(&self) -> MutexGuard<'_, Registry> {
        self.registry.lock().unwrap_or_else(|err| err.into_inner())
    }

    pub(super) fn enable(&self, handle: &Arc<Handle>) -> Ready<'_> {
        let mut registry = self.lock();
        if !registry.closed {
            registry.active = Some((Arc::downgrade(handle), tokio::runtime::Handle::current()));
        }
        Ready(self)
    }

    pub(crate) fn close(&self) {
        let mut registry = self.lock();
        registry.closed = true;
        registry.active = None;
        for rule in registry.rules.values() {
            rule.stop();
        }
    }

    pub(super) async fn drained(&self) {
        // There is exactly one session task waiting for the registry to drain.
        while !self.lock().rules.is_empty() {
            self.removed.notified().await;
        }
    }
}

struct Rule {
    status: Mutex<ForwardStatus>,
    stop: watch::Sender<bool>,
    clients: Arc<Semaphore>,
    released: Notify,
    remote: Option<RemoteBinding>,
    budget: Arc<Semaphore>,
}

impl Rule {
    fn new(listening_port: u16, remote: Option<RemoteBinding>, budget: Arc<Semaphore>) -> Self {
        Self {
            status: Mutex::new(ForwardStatus {
                connections: 0,
                last_error: 0,
                stopping: false,
                listening_port,
            }),
            stop: watch::Sender::new(false),
            clients: Arc::new(Semaphore::new(MAX_RULE_CLIENTS)),
            released: Notify::new(),
            remote,
            budget,
        }
    }

    fn status(&self) -> MutexGuard<'_, ForwardStatus> {
        self.status.lock().unwrap_or_else(|err| err.into_inner())
    }

    fn stop(&self) {
        let mut status = self.status();
        if !status.stopping {
            status.stopping = true;
            self.stop.send_replace(true);
        }
    }

    fn error(&self, code: i32) {
        let mut status = self.status();
        if !status.stopping {
            status.last_error = code;
        }
    }

    fn client(self: &Arc<Self>) -> Option<ActiveClient> {
        let mut status = self.status();
        if status.stopping {
            return None;
        }
        status.connections += 1;
        Some(ActiveClient(self.clone()))
    }
}

struct ActiveClient(Arc<Rule>);

impl Drop for ActiveClient {
    fn drop(&mut self) {
        self.0.status().connections -= 1;
        self.0.released.notify_one();
    }
}

struct LocalClient {
    // Drop the socket before publishing its release.
    socket: TcpStream,
    _active: ActiveClient,
}

struct Registration {
    wake: Arc<Wake>,
    id: i32,
}

impl Drop for Registration {
    fn drop(&mut self) {
        if let Some(rule) = self.wake.forwards.lock().rules.remove(&self.id) {
            // Also cancel clients if the listener task unwinds unexpectedly.
            rule.stop();
        }
        self.wake.forwards.removed.notify_one();
    }
}

struct Listener {
    // Release the port before removing its status, even if the worker is dropped unpolled.
    socket: TcpListener,
    registration: Registration,
}

impl Engine {
    pub fn start_forward(
        &self,
        session: SessionId,
        id: i32,
        ipv6: bool,
        local_port: u16,
        host: String,
        remote_port: u16,
    ) -> Result<u16, Problem> {
        if remote_port == 0 || !valid_destination(&host) {
            return Err(Problem::Invalid);
        }
        self.start_local_forward(
            session,
            id,
            ipv6,
            local_port,
            LocalDestination::Fixed {
                host,
                port: remote_port,
            },
        )
    }

    pub fn start_dynamic_forward(
        &self,
        session: SessionId,
        id: i32,
        ipv6: bool,
        port: u16,
    ) -> Result<u16, Problem> {
        self.start_local_forward(session, id, ipv6, port, LocalDestination::Dynamic)
    }

    fn start_local_forward(
        &self,
        session: SessionId,
        id: i32,
        ipv6: bool,
        local_port: u16,
        destination: LocalDestination,
    ) -> Result<u16, Problem> {
        self.admit_forward(session, id, |registry, wake, runtime, ssh| {
            let addr = loopback(ipv6, local_port);
            let socket = StdListener::bind(addr).map_err(|err| match err.kind() {
                io::ErrorKind::AddrInUse => Problem::Busy,
                _ => Problem::System,
            })?;
            socket.set_nonblocking(true).map_err(|_| Problem::System)?;
            let port = socket.local_addr().map_err(|_| Problem::System)?.port();
            let socket = {
                let _runtime = runtime.enter();
                TcpListener::from_std(socket).map_err(|_| Problem::System)?
            };
            let rule = Arc::new(Rule::new(port, None, self.ssh_forward_budget.0.clone()));
            registry.rules.insert(id, rule.clone());
            let listener = Listener {
                socket,
                registration: Registration { wake, id },
            };
            runtime.spawn(serve(listener, rule, ssh, destination));
            Ok(port)
        })
    }

    pub fn start_remote_forward(
        &self,
        session: SessionId,
        id: i32,
        ipv6: bool,
        port: u16,
        target: u16,
    ) -> Result<(), Problem> {
        if target == 0 {
            return Err(Problem::Invalid);
        }
        self.admit_forward(session, id, |registry, wake, runtime, ssh| {
            if port != 0
                && registry.rules.values().any(|rule| {
                    rule.remote.is_some_and(|binding| {
                        binding.ipv6 == ipv6
                            && (binding.requested == port || rule.status().listening_port == port)
                    })
                })
            {
                return Err(Problem::Busy);
            }
            let binding = RemoteBinding {
                ipv6,
                requested: port,
                target,
            };
            let rule = Arc::new(Rule::new(
                0,
                Some(binding),
                self.ssh_forward_budget.0.clone(),
            ));
            registry.rules.insert(id, rule.clone());
            runtime.spawn(serve_remote(Registration { wake, id }, rule, ssh, binding));
            Ok(())
        })
    }

    fn admit_forward<T>(
        &self,
        session: SessionId,
        id: i32,
        admit: impl FnOnce(
            &mut Registry,
            Arc<Wake>,
            tokio::runtime::Handle,
            Arc<Handle>,
        ) -> Result<T, Problem>,
    ) -> Result<T, Problem> {
        if id <= 0 {
            return Err(Problem::Invalid);
        }
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else {
            return Err(Problem::Unavailable);
        };
        if !job.accepting_input {
            return Err(Problem::Closed);
        }
        let mut registry = wake.forwards.lock();
        let (ssh, runtime) = registry.active.as_ref().ok_or(Problem::Closed)?;
        let ssh = ssh.upgrade().ok_or(Problem::Closed)?;
        if ssh.is_closed() {
            return Err(Problem::Closed);
        }
        let runtime = runtime.clone();
        if registry.rules.contains_key(&id) {
            return Err(Problem::Invalid);
        }
        if registry.rules.len() >= MAX_RULES {
            return Err(Problem::Limit);
        }
        admit(&mut registry, wake.clone(), runtime, ssh)
    }

    pub fn stop_forward(&self, session: SessionId, id: i32) -> Result<(), Problem> {
        self.with_forward(session, id, Rule::stop)
    }

    pub fn forward_status(&self, session: SessionId, id: i32) -> Result<ForwardStatus, Problem> {
        self.with_forward(session, id, |rule| *rule.status())
    }

    fn with_forward<T>(
        &self,
        session: SessionId,
        id: i32,
        f: impl FnOnce(&Rule) -> T,
    ) -> Result<T, Problem> {
        if id <= 0 {
            return Err(Problem::Invalid);
        }
        let state = self.core.lock();
        let job = state.jobs.get(&session).ok_or(Problem::NotFound)?;
        let Some(wake) = job.wake.ssh_tools() else {
            return Err(Problem::Unavailable);
        };
        let registry = wake.forwards.lock();
        registry
            .rules
            .get(&id)
            .map(|rule| f(rule))
            .ok_or(Problem::NotFound)
    }
}

fn loopback(ipv6: bool, port: u16) -> SocketAddr {
    if ipv6 {
        SocketAddr::from((Ipv6Addr::LOCALHOST, port))
    } else {
        SocketAddr::from((Ipv4Addr::LOCALHOST, port))
    }
}

async fn serve_remote(
    registration: Registration,
    rule: Arc<Rule>,
    ssh: Arc<Handle>,
    binding: RemoteBinding,
) {
    let mut stop = rule.stop.subscribe();
    if *stop.borrow() {
        return;
    }
    let wake = &registration.wake.forwards;
    let reply = timeout(
        NETWORK_LIMIT,
        ssh.tcpip_forward(binding.address(), binding.requested.into()),
    )
    .await;
    let port = match reply {
        Ok(Ok(0)) if binding.requested != 0 => binding.requested,
        Ok(Ok(port)) if binding.requested == 0 && (1..=u16::MAX.into()).contains(&port) => {
            port as u16
        }
        Ok(Err(russh::Error::RequestDenied)) => {
            rule.error(LISTEN_DENIED);
            cancelled(&mut stop).await;
            return;
        }
        _ => {
            // A lost or invalid response may leave an untracked remote listener.
            wake.unsafe_remote_state.notify_one();
            return;
        }
    };
    {
        let registry = wake.lock();
        if registry.rules.values().any(|other| {
            !Arc::ptr_eq(other, &rule)
                && other.remote.is_some_and(|remote| {
                    remote.ipv6 == binding.ipv6 && other.status().listening_port == port
                })
        }) {
            // Ambiguous attribution would route a channel to the wrong local service.
            wake.unsafe_remote_state.notify_one();
            return;
        }
        rule.status().listening_port = port;
    }
    cancelled(&mut stop).await;
    let closed = wake.lock().closed;
    if !closed
        && !matches!(
            timeout(
                NETWORK_LIMIT,
                ssh.cancel_tcpip_forward(binding.address(), port.into())
            )
            .await,
            Ok(Ok(()))
        )
    {
        wake.unsafe_remote_state.notify_one();
    }
    while rule.status().connections != 0 {
        rule.released.notified().await;
    }
}

impl Slots {
    pub(super) async fn incoming_remote(
        &self,
        address: &str,
        port: u32,
        channel: Channel<client::Msg>,
        reply: client::ChannelOpenHandle,
    ) {
        let rule = {
            let registry = self.lock();
            registry
                .rules
                .values()
                .find(|rule| {
                    rule.remote
                        .is_some_and(|binding| binding.address() == address)
                        && {
                            let status = rule.status();
                            !status.stopping
                                && status.listening_port != 0
                                && u32::from(status.listening_port) == port
                        }
                })
                .cloned()
        };
        let Some(rule) = rule else {
            reply
                .reject(ChannelOpenFailure::AdministrativelyProhibited)
                .await;
            return;
        };
        let Some(permits) = client_permits(&rule) else {
            reply.reject(ChannelOpenFailure::ResourceShortage).await;
            return;
        };
        let Some(active) = rule.client() else {
            reply
                .reject(ChannelOpenFailure::AdministrativelyProhibited)
                .await;
            return;
        };
        // ChannelOpenHandle requires inline acceptance: russh waits for the reply before
        // returning to its transport loop. Connecting locally happens in the worker.
        reply.accept().await;
        let binding = rule.remote.expect("matched remote rule");
        tokio::spawn(async move {
            let (_active, _permits) = (active, permits);
            let mut stop = rule.stop.subscribe();
            let connection = tokio::select! {
                biased;
                _ = cancelled(&mut stop) => None,
                result = timeout(NETWORK_LIMIT, TcpStream::connect(loopback(binding.ipv6, binding.target))) => Some(result),
            };
            match connection {
                Some(Ok(Ok(socket))) => relay_client(socket, &rule, channel, &mut stop).await,
                Some(Ok(Err(_))) => {
                    rule.error(OPEN_DENIED);
                    close_channel(channel).await;
                }
                Some(Err(_)) => {
                    rule.error(OPEN_TIMEOUT);
                    close_channel(channel).await;
                }
                None => close_channel(channel).await,
            }
        });
    }
}

fn client_permits(rule: &Rule) -> Option<(OwnedSemaphorePermit, OwnedSemaphorePermit)> {
    Some((
        rule.clients.clone().try_acquire_owned().ok()?,
        rule.budget.clone().try_acquire_owned().ok()?,
    ))
}

fn valid_destination(host: &str) -> bool {
    if host.len() > 254 {
        return false;
    }
    if host.parse::<std::net::IpAddr>().is_ok() {
        return true;
    }
    // DNS names are case insensitive, but send the exact validated host to the server.
    let name = host.strip_suffix('.').unwrap_or(host);
    name.len() <= 253 && super::valid_host(&name.to_ascii_lowercase())
}

async fn cancelled(stop: &mut watch::Receiver<bool>) {
    let _ = stop.wait_for(|stopping| *stopping).await;
}

async fn serve(
    listener: Listener,
    rule: Arc<Rule>,
    ssh: Arc<Handle>,
    destination: LocalDestination,
) {
    // On unwind, locals are dropped in reverse declaration order.
    let registration = listener.registration;
    let socket = listener.socket;
    let mut stop = rule.stop.subscribe();
    loop {
        let accepted = tokio::select! {
            biased;
            _ = cancelled(&mut stop) => break,
            accepted = socket.accept() => accepted,
        };
        let (socket, peer) = match accepted {
            Ok(client) => client,
            Err(_) => {
                rule.error(LISTENER_ERROR);
                tokio::select! {
                    biased;
                    _ = cancelled(&mut stop) => break,
                    _ = sleep(ACCEPT_RETRY) => continue,
                }
            }
        };
        let Some(permits) = client_permits(&rule) else {
            continue;
        };
        let Some(active) = rule.client() else {
            break;
        };
        let local = LocalClient {
            socket,
            _active: active,
        };
        tokio::spawn(serve_client(
            local,
            peer,
            rule.clone(),
            ssh.clone(),
            destination.clone(),
            permits,
        ));
    }
    drop(socket);
    while rule.status().connections != 0 {
        rule.released.notified().await;
    }
    drop(registration);
}

async fn serve_client(
    mut local: LocalClient,
    peer: SocketAddr,
    rule: Arc<Rule>,
    ssh: Arc<Handle>,
    destination: LocalDestination,
    // Account for the SSH request even after the local socket is released.
    _permits: (OwnedSemaphorePermit, OwnedSemaphorePermit),
) {
    let mut stop = rule.stop.subscribe();
    let dynamic = matches!(destination, LocalDestination::Dynamic);
    let (host, port) = match destination {
        LocalDestination::Fixed { host, port } => (host, port),
        LocalDestination::Dynamic => tokio::select! {
            biased;
            _ = cancelled(&mut stop) => return,
            result = timeout(NETWORK_LIMIT, socks_connect(&mut local.socket)) => match result {
                Ok(Ok(target)) => target,
                _ => return,
            },
        },
    };
    let mut polled = false;
    let open =
        ssh.channel_open_direct_tcpip(host, port.into(), peer.ip().to_string(), peer.port().into());
    tokio::pin!(open);
    let result = tokio::select! {
        biased;
        _ = cancelled(&mut stop) => None,
        _ = sleep(NETWORK_LIMIT) => {
            rule.error(OPEN_TIMEOUT);
            if dynamic { let _ = socks_reply(&mut local.socket, 6).await; }
            None
        },
        result = poll_fn(|cx| {
            polled = true;
            open.as_mut().poll(cx)
        }) => Some(result),
    };
    let Some(result) = result else {
        drop(local);
        // Russh does not cancel a sent open when its future is dropped. Keep this
        // bounded request alive to close a late confirmation, or until transport loss.
        if polled {
            if let Ok(channel) = open.await {
                close_channel(channel).await;
            }
        }
        return;
    };
    let channel = match result {
        Ok(channel) => channel,
        Err(_) => {
            rule.error(OPEN_DENIED);
            if dynamic {
                let _ = socks_reply(&mut local.socket, 1).await;
            }
            return;
        }
    };
    if dynamic && socks_reply(&mut local.socket, 0).await.is_err() {
        close_channel(channel).await;
        return;
    }
    relay_client(local.socket, &rule, channel, &mut stop).await;
}

async fn socks_reply(socket: &mut TcpStream, status: u8) -> io::Result<()> {
    // SSH does not report the remote socket's bound address; use an unspecified BND.ADDR/PORT.
    socket.write_all(&[5, status, 0, 1, 0, 0, 0, 0, 0, 0]).await
}

async fn socks_connect(socket: &mut TcpStream) -> io::Result<(String, u16)> {
    let mut greeting = [0; 2];
    socket.read_exact(&mut greeting).await?;
    if greeting[0] != 5 || greeting[1] == 0 {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut methods = [0; 255];
    let offered = &mut methods[..usize::from(greeting[1])];
    socket.read_exact(offered).await?;
    if !offered.contains(&0) {
        socket.write_all(&[5, 255]).await?;
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    socket.write_all(&[5, 0]).await?;
    let mut request = [0; 4];
    socket.read_exact(&mut request).await?;
    if request[0] != 5 || request[2] != 0 {
        return Err(io::ErrorKind::InvalidData.into());
    }
    if request[1] != 1 {
        socks_reply(socket, 7).await?;
        return Err(io::ErrorKind::Unsupported.into());
    }
    let host = match request[3] {
        1 => {
            let mut ip = [0; 4];
            socket.read_exact(&mut ip).await?;
            Ipv4Addr::from(ip).to_string()
        }
        4 => {
            let mut ip = [0; 16];
            socket.read_exact(&mut ip).await?;
            Ipv6Addr::from(ip).to_string()
        }
        3 => {
            let mut name = [0; 255];
            let len = usize::from(socket.read_u8().await?);
            socket.read_exact(&mut name[..len]).await?;
            match std::str::from_utf8(&name[..len]) {
                Ok(name) if valid_destination(name) => name.to_owned(),
                _ => {
                    socks_reply(socket, 8).await?;
                    return Err(io::ErrorKind::InvalidData.into());
                }
            }
        }
        _ => {
            socks_reply(socket, 8).await?;
            return Err(io::ErrorKind::Unsupported.into());
        }
    };
    let port = socket.read_u16().await?;
    if port == 0 {
        socks_reply(socket, 1).await?;
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok((host, port))
}

async fn relay_client(
    mut socket: TcpStream,
    rule: &Rule,
    channel: Channel<client::Msg>,
    stop: &mut watch::Receiver<bool>,
) {
    let (mut read, write) = channel.split();
    let activity = Activity::new();
    let failed = tokio::select! {
        biased;
        _ = cancelled(stop) => false,
        _ = activity.idle(IDLE_LIMIT) => true,
        result = relay(&mut socket, &mut read, &write, &activity) => result.is_err(),
    };
    if failed {
        rule.error(RELAY_ERROR);
    }
    drop(socket);
    // Plain russh channel halves do not close on drop. Drop the receiver before
    // sending Close so a full incoming queue cannot block the transport's send loop.
    drop(read);
    let _ = write.close().await;
}

async fn close_channel(channel: Channel<client::Msg>) {
    let (read, write) = channel.split();
    drop(read);
    let _ = write.close().await;
}

struct Activity(Mutex<Instant>);

impl Activity {
    fn new() -> Self {
        Self(Mutex::new(Instant::now()))
    }

    fn progress(&self) {
        *self.0.lock().unwrap() = Instant::now();
    }

    async fn idle(&self, limit: Duration) {
        loop {
            let deadline = *self.0.lock().unwrap() + limit;
            if Instant::now() >= deadline {
                return;
            }
            sleep_until(deadline).await;
        }
    }
}

async fn write_progress(
    writer: &mut (impl AsyncWrite + Unpin),
    mut bytes: &[u8],
    activity: &Activity,
    stall_limit: Option<Duration>,
) -> io::Result<()> {
    while !bytes.is_empty() {
        let write = writer.write(bytes);
        let count = if let Some(limit) = stall_limit {
            timeout(limit, write)
                .await
                .map_err(|_| io::ErrorKind::TimedOut)??
        } else {
            write.await?
        };
        if count == 0 {
            return Err(io::ErrorKind::WriteZero.into());
        }
        bytes = &bytes[count..];
        activity.progress();
    }
    Ok(())
}

#[derive(PartialEq)]
enum RemoteEnd {
    Eof,
    Close,
}

async fn receive(
    read: &mut ChannelReadHalf,
    local: &mut (impl AsyncWrite + Unpin),
    activity: &Activity,
) -> io::Result<RemoteEnd> {
    let end = loop {
        match read.wait().await {
            Some(ChannelMsg::Data { data }) => {
                // Russh can block the shared transport on a full per-channel
                // queue. Bound a stalled local writer before it stalls the PTY.
                write_progress(local, &data, activity, Some(OUTPUT_LIMIT)).await?;
            }
            Some(ChannelMsg::Eof) => break RemoteEnd::Eof,
            Some(ChannelMsg::Close) => break RemoteEnd::Close,
            None => return Err(io::ErrorKind::BrokenPipe.into()),
            _ => {}
        }
    };
    local.shutdown().await?;
    Ok(end)
}

async fn relay(
    socket: &mut TcpStream,
    read: &mut ChannelReadHalf,
    write: &ChannelWriteHalf<client::Msg>,
    activity: &Activity,
) -> io::Result<()> {
    let (mut local_read, mut local_write) = socket.split();
    let upload = async {
        let mut remote = write.make_writer();
        let mut bytes = [0; crate::READ_CHUNK];
        loop {
            let count = local_read.read(&mut bytes).await?;
            if count == 0 {
                // ChannelTx::shutdown sends SSH EOF, not CLOSE. Leave the other
                // direction running until its own EOF (or a full channel Close).
                return remote.shutdown().await;
            }
            write_progress(&mut remote, &bytes[..count], activity, None).await?;
        }
    };
    tokio::pin!(upload);
    let finish_upload = {
        let download = receive(read, &mut local_write, activity);
        tokio::pin!(download);
        tokio::select! {
            result = &mut upload => {
                result?;
                download.await?;
                false
            },
            result = &mut download => result? == RemoteEnd::Eof,
        }
    };
    if finish_upload {
        // Continue reading channel control messages after EOF. CLOSE ends both
        // directions, including an upload currently waiting for SSH window credit.
        tokio::select! {
            result = &mut upload => result?,
            result = async {
                while let Some(message) = read.wait().await {
                    if matches!(message, ChannelMsg::Close) {
                        return Ok(());
                    }
                }
                Err(io::Error::from(io::ErrorKind::BrokenPipe))
            } => result?,
        }
    }
    Ok(())
}
