//! Direct and multi-hop SSH transport for the opt-in SSH build.
mod docker;
mod facts;
mod forward;
mod metrics;
mod sftp;
mod tools;

pub(super) use forward::Budget as ForwardBudget;

use std::{
    future::{poll_fn, Future},
    net::{IpAddr, Shutdown, TcpStream as StdStream},
    pin::Pin,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    task::Poll,
    time::{Duration, Instant},
};

use russh::{
    client,
    keys::{ssh_key, Algorithm, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate},
    Channel, ChannelMsg, Sig,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpStream,
    runtime::Builder,
    sync::{oneshot, watch, Notify},
    time::timeout,
};

use zeroize::Zeroizing;

use super::{
    insert_job, valid_key_input, writable_job, Core, Engine, EventKind, Failure, Problem,
    SessionId, Size, SshAuth, SshEndpoint, SshKeyError, SshPrompt, MAX_INPUT, MAX_WRITE, READ_CHUNK,
};

// This symbol is supplied by the audited local rekey patch, not stock russh.
const _: () = client::FASTSHELL_REVALIDATES_REKEY;
const NETWORK_LIMIT: Duration = Duration::from_secs(15);
const PROMPT_LIMIT: Duration = Duration::from_secs(120);
const OUTPUT_LIMIT: Duration = Duration::from_secs(8);

#[derive(Default)]
pub(super) struct Wake {
    pub(super) input: Notify,
    pub(super) output: Notify,
    pub(super) cancel: Notify,
    pub(super) tools: tools::Slots,
    pub(super) forwards: forward::Slots,
}

pub(super) enum Answer {
    Trust,
    Password(String),
    PrivateKey {
        key: Zeroizing<Vec<u8>>,
        passphrase: Zeroizing<Vec<u8>>,
    },
}

impl Answer {
    fn private_key(key: &[u8], passphrase: &[u8]) -> Self {
        Self::PrivateKey {
            key: Zeroizing::new(key.to_vec()),
            passphrase: Zeroizing::new(passphrase.to_vec()),
        }
    }

    fn prompt(&self) -> SshPrompt {
        match self {
            Self::Trust => SshPrompt::HostKey,
            Self::Password(_) => SshPrompt::Password,
            Self::PrivateKey { .. } => SshPrompt::PrivateKey,
        }
    }
}

#[derive(Clone, Copy)]
struct ChallengeKey {
    id: i32,
    hop: u8,
}

struct Pending {
    key: ChallengeKey,
    prompt: SshPrompt,
    expires: Instant,
    reply: oneshot::Sender<Answer>,
}

#[derive(Default)]
pub(super) struct ChallengeSlot {
    last_id: i32,
    pending: Option<Pending>,
}

impl ChallengeSlot {
    pub(super) fn clear(&mut self) {
        self.pending = None;
    }

    fn issue(
        &mut self,
        hop: u8,
        prompt: SshPrompt,
    ) -> Option<(ChallengeKey, oneshot::Receiver<Answer>)> {
        if self.pending.is_some() {
            return None;
        }
        let id = self.last_id.checked_add(1)?;
        let key = ChallengeKey { id, hop };
        let (reply, answer) = oneshot::channel();
        self.last_id = id;
        self.pending = Some(Pending {
            key,
            prompt,
            expires: Instant::now() + PROMPT_LIMIT,
            reply,
        });
        Some((key, answer))
    }

    fn reply(&mut self, id: i32, answer: Answer) -> Result<(), Problem> {
        let slot = self.pending.as_ref().ok_or(Problem::NotFound)?;
        // IDs are never reused within this session, so a reply ID selects the hop too.
        if slot.key.id != id || slot.prompt != answer.prompt() {
            return Err(Problem::NotFound);
        }
        let slot = self.pending.take().ok_or(Problem::NotFound)?;
        if Instant::now() >= slot.expires {
            return Err(Problem::Closed);
        }
        slot.reply.send(answer).map_err(|_| Problem::Closed)
    }
}

impl Engine {
    pub fn open_ssh(
        &self,
        host: String,
        port: u16,
        user: String,
        initial: Size,
    ) -> Result<SessionId, Problem> {
        self.open_ssh_route(
            vec![SshEndpoint { host, port, user, auth: SshAuth::Password }],
            initial,
        )
    }

    pub fn open_ssh_route(
        &self,
        route: Vec<SshEndpoint>,
        initial: Size,
    ) -> Result<SessionId, Problem> {
        if !initial.is_valid() || !valid_route(&route) {
            return Err(Problem::Invalid);
        }
        let mut runtime = self.ssh_runtime.lock().map_err(|_| Problem::System)?;
        if runtime.is_none() {
            *runtime = Some(
                Builder::new_multi_thread()
                    .worker_threads(2)
                    .max_blocking_threads(16)
                    .thread_name("fastshell-ssh")
                    .enable_all()
                    .build()
                    .map_err(|_| Problem::System)?,
            );
        }
        let runtime = runtime.as_ref().ok_or(Problem::System)?;
        let wake = Arc::new(Wake::default());
        let session = insert_job(&mut self.core.lock(), super::Wake::Ssh(wake.clone()), false)?;
        let core = self.core.clone();
        runtime.spawn(async move {
            let connection_core = core.clone();
            let connection_wake = wake.clone();
            let run = tokio::spawn(async move {
                let wake = connection_wake;
                let (changed, mut changes) = watch::channel(false);
                tokio::select! {
                    biased;
                    _ = wake.cancel.notified() => Ok(EventKind::Cancelled),
                    _ = changes.changed() => Err(Failure::SshHostChanged),
                    result = connect_route(&connection_core, session, &wake, route, initial, &changed) => {
                        // A transport can close concurrently with reporting a changed key.
                        if *changes.borrow() {
                            Err(Failure::SshHostChanged)
                        } else {
                            result
                        }
                    }
                }
            });
            let event = match run.await {
                Ok(Ok(event)) => event,
                Ok(Err(failure)) => EventKind::Failed(failure),
                Err(_) => EventKind::Failed(Failure::Internal),
            };
            wake.forwards.close();
            wake.forwards.drained().await;
            core.finish(session, event);
        });
        Ok(session)
    }

    pub fn approve_host(&self, session: SessionId, id: i32) -> Result<(), Problem> {
        self.reply_ssh(session, id, Answer::Trust)
    }

    pub fn ssh_password(
        &self,
        session: SessionId,
        id: i32,
        password: String,
    ) -> Result<(), Problem> {
        self.reply_ssh(session, id, Answer::Password(password))
    }

    pub fn ssh_private_key(
        &self,
        session: SessionId,
        id: i32,
        key: &[u8],
        passphrase: &[u8],
    ) -> Result<(), Problem> {
        if !valid_key_input(key, passphrase) {
            return Err(Problem::Invalid);
        }
        self.reply_ssh(session, id, Answer::private_key(key, passphrase))
    }

    fn reply_ssh(&self, session: SessionId, id: i32, answer: Answer) -> Result<(), Problem> {
        let mut state = self.core.lock();
        writable_job(&mut state, session)?
            .challenge
            .reply(id, answer)
    }
}

fn valid_route(route: &[SshEndpoint]) -> bool {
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

fn valid_host(host: &str) -> bool {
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

async fn ask(
    core: &Core,
    session: SessionId,
    hop: u8,
    prompt: SshPrompt,
    bytes: Vec<u8>,
) -> Result<Answer, Failure> {
    let answer = {
        let mut state = core.lock();
        let job = writable_job(&mut state, session).map_err(|_| Failure::SshTransportLost)?;
        let (ChallengeKey { id, hop }, answer) =
            job.challenge.issue(hop, prompt).ok_or(Failure::Internal)?;
        core.push(
            &mut state,
            session,
            EventKind::SshChallenge {
                id,
                hop,
                prompt,
                bytes,
            },
        );
        answer
    };
    timeout(PROMPT_LIMIT, answer)
        .await
        .map_err(|_| Failure::SshPromptExpired)?
        .map_err(|_| Failure::SshTransportLost)
}

#[derive(Debug)]
enum SshError {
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

struct HostVerifier {
    core: Arc<Core>,
    session: SessionId,
    hop: u8,
    pin: Option<PublicKey>,
    offered: Arc<Notify>,
    prompted: Arc<AtomicBool>,
    approved: Arc<AtomicBool>,
    changed: watch::Sender<bool>,
}

impl client::Handler for HostVerifier {
    type Error = SshError;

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
        if offered.certificate().is_some() || key.algorithm() != Algorithm::Ed25519 {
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

// connect_stream can spawn a transport task before returning its Handle. Shutting down the
// route's only TCP socket also breaks every nested channel on cancellation or timeout.
struct SocketGuard(StdStream);
impl Drop for SocketGuard {
    fn drop(&mut self) {
        let _ = self.0.shutdown(Shutdown::Both);
    }
}

type Handle = client::Handle<HostVerifier>;

async fn connect_first(
    core: &Arc<Core>,
    session: SessionId,
    first: &SshEndpoint,
    changed: &watch::Sender<bool>,
    config: &Arc<client::Config>,
) -> Result<(SocketGuard, Handle), Failure> {
    async fn attempt(
        core: &Arc<Core>,
        session: SessionId,
        first: &SshEndpoint,
        changed: &watch::Sender<bool>,
        config: &Arc<client::Config>,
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
        let handle = handshake(core, session, 0, changed, config, stream).await?;
        Ok((guard, handle))
    }

    // Only retry a dropped first transport before any host prompt or credentials.
    // Limit retries to the startup window instead of restarting a slow handshake.
    let retry_until = tokio::time::Instant::now() + Duration::from_secs(3);
    for delay in [Duration::from_millis(350), Duration::from_millis(900)] {
        match attempt(core, session, first, changed, config).await {
            Err(SshError::Interrupted) if tokio::time::Instant::now() + delay < retry_until => {
                tokio::time::sleep(delay).await;
            }
            result => return result.map_err(SshError::handshake_failure),
        }
    }
    attempt(core, session, first, changed, config)
        .await
        .map_err(SshError::handshake_failure)
}

async fn connect_route(
    core: &Arc<Core>,
    session: SessionId,
    wake: &Wake,
    route: Vec<SshEndpoint>,
    initial: Size,
    changed: &watch::Sender<bool>,
) -> Result<EventKind, Failure> {
    let mut route = route.into_iter();
    let first = route.next().ok_or(Failure::Internal)?;
    let config = Arc::new(client::Config {
        preferred: russh::Preferred {
            key: std::borrow::Cow::Borrowed(&[Algorithm::Ed25519]),
            ..Default::default()
        },
        window_size: 128 * 1024,
        channel_buffer_size: 8,
        keepalive_interval: Some(Duration::from_secs(30)),
        keepalive_max: 3,
        ..Default::default()
    });
    let mut parents = Vec::with_capacity(route.len());
    let (_socket, first_handle) = connect_first(core, session, &first, changed, &config).await?;
    let mut handle = authenticate(core, session, 0, first.user, first.auth, first_handle).await?;
    for (index, next) in route.enumerate() {
        let hop = (index + 1) as u8;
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
            let handle = handshake(core, session, hop, changed, &config, channel.into_stream())
                .await
                .map_err(SshError::handshake_failure)?;
            authenticate(core, session, hop, next.user, next.auth, handle).await
        })
        .await?;
    }
    alongside_parents(
        &mut parents,
        run_shell(core, session, wake, handle, initial),
    )
    .await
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

async fn handshake(
    core: &Arc<Core>,
    session: SessionId,
    hop: u8,
    changed: &watch::Sender<bool>,
    config: &Arc<client::Config>,
    stream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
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

// The OpenSSH default is 16; cap work encoded by the file before starting bcrypt.
const MAX_BCRYPT_ROUNDS: u32 = 128;

pub(super) fn decode_private_key(key: &[u8], passphrase: &[u8]) -> Result<PrivateKey, SshKeyError> {
    let key = key.trim_ascii();
    if !key.starts_with(b"-----BEGIN OPENSSH PRIVATE KEY-----") {
        return Err(if key.starts_with(b"-----BEGIN ") || key.starts_with(b"PuTTY-User-Key-File-") {
            SshKeyError::Unsupported
        } else {
            SshKeyError::Invalid
        });
    }
    let key = PrivateKey::from_openssh(key).map_err(|error| match error {
        ssh_key::Error::AlgorithmUnknown | ssh_key::Error::AlgorithmUnsupported { .. } => {
            SshKeyError::Unsupported
        }
        _ => SshKeyError::Invalid,
    })?;
    if !matches!(key.algorithm(), Algorithm::Ed25519 | Algorithm::Ecdsa { .. }) {
        return Err(SshKeyError::Unsupported);
    }
    let key = if key.is_encrypted() {
        if !matches!(key.kdf(), ssh_key::Kdf::Bcrypt { rounds, .. } if (1..=MAX_BCRYPT_ROUNDS).contains(rounds)) {
            return Err(SshKeyError::Unsupported);
        }
        if passphrase.is_empty() {
            return Err(SshKeyError::PassphraseRequired);
        }
        key.decrypt(passphrase).map_err(|_| SshKeyError::DecryptFailed)?
    } else {
        key
    };
    Ok(key)
}

async fn authenticate(
    core: &Core,
    session: SessionId,
    hop: u8,
    user: String,
    mode: SshAuth,
    mut handle: Handle,
) -> Result<Handle, Failure> {
    let prompt = match mode {
        SshAuth::Password => SshPrompt::Password,
        SshAuth::PrivateKey => SshPrompt::PrivateKey,
    };
    let answer = tokio::select! {
        biased;
        _ = &mut handle => return Err(Failure::SshTransportLost),
        answer = ask(core, session, hop, prompt, Vec::new()) => answer?,
    };
    let auth = match answer {
        Answer::Password(password) => net(
            handle.authenticate_password(user, password),
            Failure::SshAuthRejected,
        )
        .await?,
        Answer::PrivateKey { key, passphrase } => {
            // A slow local KDF must not occupy a transport worker or block other sessions.
            let decoded = tokio::select! {
                biased;
                _ = &mut handle => return Err(Failure::SshTransportLost),
                decoded = tokio::task::spawn_blocking(move || decode_private_key(&key, &passphrase)) => {
                    decoded.map_err(|_| Failure::Internal)?.map_err(Failure::SshKey)?
                }
            };
            // RSA is not supported; None does not select SHA-1 for the allowed key types.
            let key = PrivateKeyWithHashAlg::new(Arc::new(decoded), None);
            net(handle.authenticate_publickey(user, key), Failure::SshAuthRejected).await?
        }
        Answer::Trust => return Err(Failure::Internal),
    };
    if !auth.success() {
        return Err(Failure::SshAuthRejected);
    }
    Ok(handle)
}

async fn run_shell(
    core: &Core,
    session: SessionId,
    wake: &Wake,
    handle: Handle,
    initial: Size,
) -> Result<EventKind, Failure> {
    let mut channel = net(handle.channel_open_session(), Failure::SshShellRejected).await?;
    let size = writable_job(&mut core.lock(), session)
        .map_err(|_| Failure::SshTransportLost)?
        .pending_size
        .take()
        .unwrap_or(initial);
    net(
        channel.request_pty(
            true,
            "xterm-256color",
            size.cols.into(),
            size.rows.into(),
            size.pixel_width.into(),
            size.pixel_height.into(),
            &[],
        ),
        Failure::SshShellRejected,
    )
    .await?;
    let mut early_output = Vec::new();
    confirm_request(&mut channel, &mut early_output).await?;
    net(channel.request_shell(true), Failure::SshShellRejected).await?;
    confirm_request(&mut channel, &mut early_output).await?;
    let handle = Arc::new(handle);
    let _forwards = wake.forwards.enable(&handle);
    core.started(session);
    output(core, session, wake, &early_output).await?;
    let (mut read, write) = channel.split();
    tokio::select! {
        result = read_output(core, session, wake, &mut read) => result,
        result = write_input(core, session, wake, &write) => result,
        _ = tools::serve(core, session, wake, &handle) => Err(Failure::SshTransportLost),
    }
}

async fn net<T>(
    future: impl std::future::Future<Output = Result<T, russh::Error>>,
    fail: Failure,
) -> Result<T, Failure> {
    timeout(NETWORK_LIMIT, future)
        .await
        .map_err(|_| fail)?
        .map_err(|_| fail)
}

async fn confirm_request(
    channel: &mut Channel<client::Msg>,
    early_output: &mut Vec<u8>,
) -> Result<(), Failure> {
    const STARTUP_LIMIT: usize = 32 * 1024;
    timeout(NETWORK_LIMIT, async {
        loop {
            match channel.wait().await {
                Some(ChannelMsg::Success) => return Ok(()),
                // OpenSSH can open the data window before acknowledging the shell request.
                Some(ChannelMsg::WindowAdjusted { .. }) => {}
                Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                    if data.len() > STARTUP_LIMIT - early_output.len() {
                        return Err(Failure::SshShellRejected);
                    }
                    early_output.extend_from_slice(&data);
                }
                _ => return Err(Failure::SshShellRejected),
            }
        }
    })
    .await
    .map_err(|_| Failure::SshShellRejected)?
}

async fn output(
    core: &Core,
    session: SessionId,
    wake: &Wake,
    mut bytes: &[u8],
) -> Result<(), Failure> {
    while !bytes.is_empty() {
        let count = bytes
            .len()
            .min(READ_CHUNK)
            .min(credit(core, session, wake).await?);
        core.output(session, &bytes[..count]);
        bytes = &bytes[count..];
    }
    Ok(())
}

async fn read_output(
    core: &Core,
    session: SessionId,
    wake: &Wake,
    read: &mut russh::ChannelReadHalf,
) -> Result<EventKind, Failure> {
    let mut code = None;
    let mut signal = None;
    let mut eof = false;
    loop {
        credit(core, session, wake).await?;
        let message = if eof || code.is_some() || signal.is_some() {
            timeout(NETWORK_LIMIT, read.wait())
                .await
                .map_err(|_| Failure::DrainTimedOut)?
        } else {
            read.wait().await
        };
        match message {
            Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                output(core, session, wake, &data).await?;
            }
            Some(ChannelMsg::Eof) => eof = true,
            Some(ChannelMsg::ExitStatus { exit_status }) => code = i32::try_from(exit_status).ok(),
            Some(ChannelMsg::ExitSignal { signal_name, .. }) => {
                signal = Some(signal_number(signal_name))
            }
            Some(ChannelMsg::Close) => return Ok(EventKind::Exited { code, signal }),
            None => return Err(Failure::SshTransportLost),
            _ => {}
        }
    }
}

async fn credit(core: &Core, session: SessionId, wake: &Wake) -> Result<usize, Failure> {
    timeout(OUTPUT_LIMIT, async {
        loop {
            let available = writable_job(&mut core.lock(), session)
                .map_err(|_| Failure::SshTransportLost)?
                .output_credit();
            if available > 0 {
                return Ok(available);
            }
            wake.output.notified().await;
        }
    })
    .await
    .map_err(|_| Failure::OutputStalled)?
}

async fn write_input(
    core: &Core,
    session: SessionId,
    wake: &Wake,
    write: &russh::ChannelWriteHalf<client::Msg>,
) -> Result<EventKind, Failure> {
    loop {
        let (size, bytes) = {
            let mut state = core.lock();
            let job = writable_job(&mut state, session).map_err(|_| Failure::SshTransportLost)?;
            let size = job.pending_size.take();
            let count = job.input.len().min(READ_CHUNK);
            let bytes: Vec<u8> = job.input.drain(..count).collect();
            if job.needs_writable && MAX_INPUT - job.input.len() >= MAX_WRITE {
                job.needs_writable = false;
                if !job.writable_queued {
                    job.writable_queued = true;
                    core.push(&mut state, session, EventKind::InputReady);
                }
            }
            (size, bytes)
        };
        if size.is_none() && bytes.is_empty() {
            wake.input.notified().await;
            continue;
        }
        if let Some(size) = size {
            net(
                write.window_change(
                    size.cols.into(),
                    size.rows.into(),
                    size.pixel_width.into(),
                    size.pixel_height.into(),
                ),
                Failure::Resize,
            )
            .await?;
        }
        if !bytes.is_empty() {
            net(write.data_bytes(bytes), Failure::SshTransportLost).await?;
        }
    }
}

fn signal_number(signal: Sig) -> i32 {
    match signal {
        Sig::ABRT => libc::SIGABRT,
        Sig::ALRM => libc::SIGALRM,
        Sig::FPE => libc::SIGFPE,
        Sig::HUP => libc::SIGHUP,
        Sig::ILL => libc::SIGILL,
        Sig::INT => libc::SIGINT,
        Sig::KILL => libc::SIGKILL,
        Sig::PIPE => libc::SIGPIPE,
        Sig::QUIT => libc::SIGQUIT,
        Sig::SEGV => libc::SIGSEGV,
        Sig::TERM => libc::SIGTERM,
        Sig::USR1 => libc::SIGUSR1,
        Sig::Custom(name) if name == "USR2" => libc::SIGUSR2,
        _ => -1,
    }
}
