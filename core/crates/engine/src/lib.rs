#![deny(unsafe_op_in_unsafe_fn)]
#[cfg(not(any(target_os = "linux", target_os = "macos")))]
compile_error!("The local PTY adapter is implemented for macOS and Linux.");

mod bash_startup;
mod pty;
#[cfg(feature = "ssh")]
mod ssh;
mod worker;

pub use pty::ExternalTerminal;

use std::collections::{BTreeMap, VecDeque};
use std::io::{self, Write};
use std::os::unix::net::UnixStream;
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::Duration;

pub const MAX_SESSIONS: usize = 16;
pub const MAX_WRITE: usize = 128 * 1024;
pub const MAX_PRIVATE_KEY: usize = 64 * 1024;
pub const MAX_KEY_PASSPHRASE: usize = 4096;
pub const MAX_SSH_AUTH_PAYLOAD: usize = 8192;
pub const MAX_SSH_AGENT_PATH: usize = 4096;
pub const MIN_BATCH: usize = 8 * 1024;
pub const MAX_BATCH: usize = 64 * 1024;
const READ_CHUNK: usize = MIN_BATCH;
const MAX_BATCH_EVENTS: usize = 32;
const MAX_INPUT: usize = 256 * 1024;
const MAX_OUTPUT: usize = 512 * 1024;
const MAX_OUTPUT_EVENTS: usize = MAX_OUTPUT / READ_CHUNK;

pub type SessionId = u64;

fn valid_key_input(key: &[u8], passphrase: &[u8]) -> bool {
    (1..=MAX_PRIVATE_KEY).contains(&key.len()) && passphrase.len() <= MAX_KEY_PASSPHRASE
}

#[derive(Clone, Copy)]
pub enum SshAuth {
    Password,
    PrivateKey,
    KeyboardInteractive,
    Agent,
}

pub struct SshEndpoint {
    pub host: String,
    pub port: u16,
    pub user: String,
    pub auth: SshAuth,
}

pub struct SshTool {
    pub id: i32,
    pub operation: i32,
    pub path: String,
    pub other: String,
    pub file: Option<std::fs::File>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ForwardStatus {
    /// Clients currently opening or relaying through the SSH channel.
    pub connections: u32,
    /// 0 none, 1 target unavailable, 2 open timeout, 3 relay I/O or idle,
    /// 4 listener failure, 5 remote listen request refused.
    pub last_error: i32,
    pub stopping: bool,
    pub listening_port: u16,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Size {
    pub rows: u16,
    pub cols: u16,
    pub pixel_width: u16,
    pub pixel_height: u16,
}

impl Size {
    fn is_valid(self) -> bool {
        (1..=512).contains(&self.rows) && (1..=512).contains(&self.cols)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Problem {
    Invalid,
    Closed,
    NotFound,
    Limit,
    WouldBlock,
    Busy,
    System,
    Unavailable,
    SshKey(SshKeyError),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SshKeyError {
    Invalid,
    Unsupported,
    PassphraseRequired,
    DecryptFailed,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Failure {
    Start,
    Read,
    Write,
    Resize,
    OutputStalled,
    DrainTimedOut,
    Internal,
    SshConnect,
    SshHostRejected,
    SshPromptExpired,
    SshAuthRejected,
    SshShellRejected,
    SshTransportLost,
    SshHostChanged,
    SshAlgorithm,
    SshKey(SshKeyError),
    SshAgentUnavailable,
    MoshBootstrap,
    MoshClient,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SshPrompt {
    HostKey,
    Password,
    PrivateKey,
    KeyboardInteractive,
    Agent,
}

#[derive(Debug, Eq, PartialEq)]
pub enum EventKind {
    Started,
    Output(Vec<u8>),
    SshChallenge {
        id: i32,
        hop: u8,
        prompt: SshPrompt,
        bytes: Vec<u8>,
    },
    SshToolResult {
        id: i32,
        status: i32,
        bytes: Vec<u8>,
    },
    SshToolProgress {
        id: i32,
        total_known: bool,
        bytes: [u8; 16],
    },
    InputReady,
    Exited {
        code: Option<i32>,
        signal: Option<i32>,
    },
    Cancelled,
    Failed(Failure),
}

impl EventKind {
    fn output_len(&self) -> usize {
        match self {
            Self::Output(bytes) => bytes.len(),
            _ => 0,
        }
    }

    fn payload_len(&self) -> usize {
        match self {
            Self::SshChallenge { bytes, .. } | Self::SshToolResult { bytes, .. } => bytes.len(),
            Self::SshToolProgress { bytes, .. } => bytes.len(),
            _ => self.output_len(),
        }
    }

    fn is_final(&self) -> bool {
        matches!(
            self,
            Self::Exited { .. } | Self::Cancelled | Self::Failed(_)
        )
    }
}

#[derive(Debug, Eq, PartialEq)]
pub struct Event {
    pub session: SessionId,
    pub kind: EventKind,
}

enum Wake {
    Local(UnixStream),
    #[cfg(feature = "ssh")]
    Ssh(Arc<ssh::Wake>),
}

struct Job {
    wake: Wake,
    #[cfg(feature = "ssh")]
    challenge: ssh::ChallengeSlot,
    input: VecDeque<u8>,
    pending_size: Option<Size>,
    output_bytes: usize,
    output_events: usize,
    needs_writable: bool,
    writable_queued: bool,
    accepting_input: bool,
    closing: bool,
    retired: bool,
}

impl Job {
    fn notify(&self) {
        if self.retired {
            return;
        }
        match &self.wake {
            Wake::Local(socket) => {
                // A full socket already contains a wakeup; actual work is in shared state.
                let _ = (&*socket).write(&[1]);
            }
            #[cfg(feature = "ssh")]
            Wake::Ssh(wake) => {
                wake.input.notify_one();
                wake.output.notify_one();
            }
        }
    }

    fn cancel(&mut self) {
        self.notify();
        #[cfg(feature = "ssh")]
        if let Wake::Ssh(wake) = &self.wake {
            wake.forwards.close();
            wake.cancel.notify_one();
            self.challenge.clear();
        }
    }

    fn output_credit(&self) -> usize {
        if self.output_events < MAX_OUTPUT_EVENTS {
            MAX_OUTPUT - self.output_bytes
        } else {
            0
        }
    }
}

#[derive(Default)]
struct Shared {
    next_id: SessionId,
    jobs: BTreeMap<SessionId, Job>,
    events: VecDeque<Event>,
    batch_in_flight: bool,
    shutdown: bool,
}

#[derive(Default)]
struct Core {
    state: Mutex<Shared>,
    available: Condvar,
}

impl Core {
    fn lock(&self) -> MutexGuard<'_, Shared> {
        self.state.lock().unwrap_or_else(|error| error.into_inner())
    }

    fn stop(&self) {
        let mut state = self.lock();
        if state.shutdown {
            return;
        }
        state.shutdown = true;
        state.events.clear();
        for job in state.jobs.values_mut() {
            job.cancel();
        }
        self.available.notify_all();
    }

    fn push(&self, state: &mut Shared, session: SessionId, kind: EventKind) {
        state.events.push_back(Event { session, kind });
        self.available.notify_all();
    }

    fn started(&self, session: SessionId) {
        self.started_with_input(session, true);
    }

    fn started_with_input(&self, session: SessionId, accepts_input: bool) {
        let mut state = self.lock();
        if let Ok(job) = writable_job(&mut state, session) {
            job.accepting_input = accepts_input;
            self.push(&mut state, session, EventKind::Started);
        }
    }

    fn output(&self, session: SessionId, bytes: &[u8]) {
        let mut state = self.lock();
        if state.shutdown {
            return;
        }
        let job = state.jobs.get_mut(&session).expect("worker owns slot");
        if job.closing {
            return;
        }
        debug_assert!(!bytes.is_empty() && bytes.len() <= job.output_credit());
        job.output_bytes += bytes.len();
        job.output_events += 1;
        self.push(&mut state, session, EventKind::Output(bytes.to_vec()));
    }

    fn finish(&self, session: SessionId, kind: EventKind) {
        let mut state = self.lock();
        if state.shutdown {
            return;
        }
        let job = state.jobs.get_mut(&session).expect("worker owns slot");
        let kind = if job.closing {
            EventKind::Cancelled
        } else {
            kind
        };
        job.retired = true;
        job.input.clear();
        #[cfg(feature = "ssh")]
        job.challenge.clear();
        self.push(&mut state, session, kind);
    }
}

pub struct Batch {
    core: Arc<Core>,
    events: Vec<Event>,
}

impl Batch {
    pub fn events(&self) -> &[Event] {
        &self.events
    }
}

impl Drop for Batch {
    fn drop(&mut self) {
        let mut state = self.core.lock();
        // Credit includes leased output until Swift has fed it to the terminal.
        let running = !state.shutdown;
        for event in &self.events {
            if event.kind.is_final() {
                state.jobs.remove(&event.session);
            } else if let EventKind::Output(bytes) = &event.kind {
                if let Some(job) = state.jobs.get_mut(&event.session) {
                    job.output_bytes -= bytes.len();
                    job.output_events -= 1;
                    if running {
                        job.notify();
                    }
                }
            }
        }
        state.batch_in_flight = false;
        self.core.available.notify_all();
    }
}

#[derive(Default)]
pub struct Engine {
    core: Arc<Core>,
    workers: Mutex<Vec<JoinHandle<()>>>,
    #[cfg(feature = "ssh")]
    ssh_runtime: Mutex<Option<tokio::runtime::Runtime>>,
    #[cfg(feature = "ssh")]
    ssh_forward_budget: ssh::ForwardBudget,
}

impl Engine {
    pub fn open_local(&self, size: Size) -> Result<SessionId, Problem> {
        self.open_with(size, pty::login_shell)
    }

    /// Only starts the fixed interactive Bash integration. The caller supplies a
    /// session nonce, never a command or a path.
    pub fn open_local_integrated_bash(&self, size: Size, token: String) -> Result<SessionId, Problem> {
        let startup = bash_startup::BashStartup::new(token).ok_or(Problem::Invalid)?;
        self.open_with(size, move || pty::integrated_bash(startup))
    }

    pub fn open_ssh_route_integrated_bash(
        &self, route: Vec<SshEndpoint>, size: Size, token: String,
    ) -> Result<SessionId, Problem> {
        let startup = bash_startup::BashStartup::new(token).ok_or(Problem::Invalid)?;
        #[cfg(feature = "ssh")]
        { self.open_ssh_shell(route, size, Some(startup)) }
        #[cfg(not(feature = "ssh"))]
        { let _ = (route, size, startup); Err(Problem::Unavailable) }
    }

    pub fn open_local_with_shell(&self, size: Size, shell: String) -> Result<SessionId, Problem> {
        if !pty::allowed_shell(&shell) {
            return Err(Problem::Invalid);
        }
        self.open_with(size, move || pty::login_shell_with(Some(shell.into())))
    }

    pub fn open_external(
        &self,
        size: Size,
        executable: String,
        terminal: ExternalTerminal,
    ) -> Result<SessionId, Problem> {
        if !terminal.validate(&executable) {
            return Err(Problem::Invalid);
        }
        self.open_with(size, move || terminal.command(executable))
    }

    #[cfg(not(feature = "ssh"))]
    pub fn open_ssh(
        &self,
        _host: String,
        _port: u16,
        _user: String,
        _size: Size,
    ) -> Result<SessionId, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn open_mosh(
        &self,
        _endpoint: SshEndpoint,
        _client: String,
        _size: Size,
    ) -> Result<SessionId, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn open_mosh_route(
        &self,
        _route: Vec<SshEndpoint>,
        _client: String,
        _size: Size,
    ) -> Result<SessionId, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn open_ssh_route(&self, _route: Vec<SshEndpoint>, _size: Size) -> Result<SessionId, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn open_docker(&self, _parent: SessionId, _initial: Size, _interactive: bool,
                       _container: &str, _socket: &str) -> Result<SessionId, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn ssh_tool(&self, _session: SessionId, _tool: SshTool) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn cancel_ssh_tool(&self, _session: SessionId, _id: i32) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn start_forward(
        &self,
        _session: SessionId,
        _id: i32,
        _ipv6: bool,
        _local_port: u16,
        _host: String,
        _remote_port: u16,
    ) -> Result<u16, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn start_dynamic_forward(&self, _session: SessionId, _id: i32, _ipv6: bool, _port: u16) -> Result<u16, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn start_remote_forward(&self, _session: SessionId, _id: i32, _ipv6: bool, _port: u16, _target: u16) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn stop_forward(&self, _session: SessionId, _id: i32) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn forward_status(&self, _session: SessionId, _id: i32) -> Result<ForwardStatus, Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn approve_host(&self, _session: SessionId, _challenge: i32) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn ssh_password(
        &self,
        _session: SessionId,
        _challenge: i32,
        _password: String,
    ) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn ssh_private_key(
        &self,
        _session: SessionId,
        _challenge: i32,
        _key: &[u8],
        _passphrase: &[u8],
    ) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn ssh_keyboard_response(
        &self,
        _session: SessionId,
        _challenge: i32,
        _responses: &[u8],
    ) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    #[cfg(not(feature = "ssh"))]
    pub fn ssh_agent(
        &self,
        _session: SessionId,
        _challenge: i32,
        _path: String,
    ) -> Result<(), Problem> {
        Err(Problem::Unavailable)
    }

    pub fn validate_ssh_private_key(key: &[u8], passphrase: &[u8]) -> Result<(), Problem> {
        if !valid_key_input(key, passphrase) {
            return Err(Problem::Invalid);
        }
        #[cfg(feature = "ssh")]
        return ssh::decode_private_key(key, passphrase)
            .map(|_| ())
            .map_err(Problem::SshKey);
        #[cfg(not(feature = "ssh"))]
        Err(Problem::Unavailable)
    }

    fn open_with(
        &self,
        size: Size,
        command: impl FnOnce() -> io::Result<Command> + Send + 'static,
    ) -> Result<SessionId, Problem> {
        if !size.is_valid() {
            return Err(Problem::Invalid);
        }
        let (sender, receiver) = pty_wake_pair().map_err(|_| Problem::System)?;
        let mut state = self.core.lock();
        let session = insert_job(&mut state, Wake::Local(sender), true)?;
        let core = Arc::clone(&self.core);
        let worker = thread::Builder::new()
            .name(format!("fastshell-pty-{session}"))
            .spawn(move || worker::run(core, session, size, receiver, command));
        match worker {
            Ok(worker) => {
                let mut workers = self
                    .workers
                    .lock()
                    .unwrap_or_else(|error| error.into_inner());
                workers.retain(|thread| !thread.is_finished());
                workers.push(worker);
                Ok(session)
            }
            Err(_) => {
                state.jobs.remove(&session);
                Err(Problem::System)
            }
        }
    }

    pub fn write(&self, session: SessionId, bytes: &[u8]) -> Result<(), Problem> {
        if bytes.len() > MAX_WRITE {
            return Err(Problem::Invalid);
        }
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        if !job.accepting_input {
            return Err(Problem::Closed);
        }
        if MAX_INPUT - job.input.len() < bytes.len() {
            job.needs_writable = true;
            return Err(Problem::WouldBlock);
        }
        job.input.extend(bytes);
        job.notify();
        Ok(())
    }

    pub fn resize(&self, session: SessionId, size: Size) -> Result<(), Problem> {
        if !size.is_valid() {
            return Err(Problem::Invalid);
        }
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        job.pending_size = Some(size);
        job.notify();
        Ok(())
    }

    pub fn close(&self, session: SessionId) -> Result<(), Problem> {
        let mut state = self.core.lock();
        if state.shutdown {
            return Err(Problem::Closed);
        }
        let job = state.jobs.get_mut(&session).ok_or(Problem::NotFound)?;
        if job.closing || job.retired {
            return Ok(());
        }
        job.closing = true;
        job.input.clear();
        job.cancel();
        let mut discarded = (0, 0);
        state.events.retain(|event| {
            if event.session != session {
                return true;
            }
            if let EventKind::Output(bytes) = &event.kind {
                discarded.0 += bytes.len();
                discarded.1 += 1;
            }
            false
        });
        let job = state
            .jobs
            .get_mut(&session)
            .expect("slot held during close");
        job.output_bytes -= discarded.0;
        job.output_events -= discarded.1;
        Ok(())
    }

    pub fn wait_batch(
        &self,
        max_bytes: usize,
        timeout: Duration,
    ) -> Result<Option<Batch>, Problem> {
        if !(MIN_BATCH..=MAX_BATCH).contains(&max_bytes) {
            return Err(Problem::Invalid);
        }
        let (mut state, _) = self
            .core
            .available
            .wait_timeout_while(self.core.lock(), timeout, |s| {
                !s.shutdown && !s.batch_in_flight && s.events.is_empty()
            })
            .unwrap_or_else(|error| error.into_inner());
        if state.shutdown {
            return Err(Problem::Closed);
        }
        if state.batch_in_flight {
            return Err(Problem::Busy);
        }
        if state.events.is_empty() {
            return Ok(None);
        }
        let mut events = Vec::new();
        let mut bytes_left = max_bytes;
        while events.len() < MAX_BATCH_EVENTS {
            let Some(event) = state.events.front() else {
                break;
            };
            let size = event.kind.payload_len();
            if size > bytes_left {
                break;
            }
            bytes_left -= size;
            let event = state.events.pop_front().expect("same queue");
            if event.kind == EventKind::InputReady {
                state
                    .jobs
                    .get_mut(&event.session)
                    .expect("input event owns slot")
                    .writable_queued = false;
            }
            #[cfg(feature = "ssh")]
            if let EventKind::SshToolResult { id, .. } = &event.kind {
                if let Some(Job { wake: Wake::Ssh(wake), .. }) = state.jobs.get(&event.session) {
                    wake.tools.release(*id);
                }
            }
            events.push(event);
        }
        state.batch_in_flight = true;
        self.core.available.notify_all();
        Ok(Some(Batch {
            core: Arc::clone(&self.core),
            events,
        }))
    }

    pub fn shutdown(&self) {
        self.core.stop();
    }
}

fn pty_wake_pair() -> io::Result<(UnixStream, UnixStream)> {
    let (sender, receiver) = UnixStream::pair()?;
    sender.set_nonblocking(true)?;
    receiver.set_nonblocking(true)?;
    Ok((sender, receiver))
}

fn insert_job(state: &mut Shared, wake: Wake, accepting_input: bool) -> Result<SessionId, Problem> {
    if state.shutdown {
        return Err(Problem::Closed);
    }
    if state.jobs.len() >= MAX_SESSIONS {
        return Err(Problem::Limit);
    }
    let session = state.next_id.checked_add(1).ok_or(Problem::Limit)?;
    state.next_id = session;
    state.jobs.insert(
        session,
        Job {
            wake,
            #[cfg(feature = "ssh")]
            challenge: ssh::ChallengeSlot::default(),
            input: VecDeque::new(),
            pending_size: None,
            output_bytes: 0,
            output_events: 0,
            needs_writable: false,
            writable_queued: false,
            accepting_input,
            closing: false,
            retired: false,
        },
    );
    Ok(session)
}

fn writable_job(state: &mut Shared, session: SessionId) -> Result<&mut Job, Problem> {
    if state.shutdown {
        return Err(Problem::Closed);
    }
    let job = state.jobs.get_mut(&session).ok_or(Problem::NotFound)?;
    if job.closing || job.retired {
        return Err(Problem::Closed);
    }
    Ok(job)
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.shutdown();
        let workers = self
            .workers
            .get_mut()
            .unwrap_or_else(|error| error.into_inner());
        for worker in workers.drain(..) {
            let _ = worker.join();
        }
    }
}
