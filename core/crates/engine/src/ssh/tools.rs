use super::{agent_exec, docker, facts, metrics, sftp, Core, Engine, EventKind, Problem, SessionId, Wake};
use crate::{writable_job, SshTool, MIN_BATCH};
use russh::{client, Channel, ChannelMsg};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt;
use std::{future::Future, sync::{atomic::{AtomicBool, AtomicU64, Ordering}, Arc, Mutex, MutexGuard}, time::Duration};
use tokio::{io::{AsyncRead, AsyncWrite}, sync::{Notify, Semaphore, SemaphorePermit}, time::{sleep_until, timeout_at, Instant}};

const PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const PAGE_TIMEOUT: Duration = Duration::from_secs(15);
const CURSOR_IDLE_TIMEOUT: Duration = Duration::from_secs(45);
const CURSOR_MISSING: i32 = 6;
pub(super) const REFUSED: i32 = 8;
pub(super) const UNAVAILABLE: i32 = 1;
pub(super) const TIMED_OUT: i32 = 2;
pub(super) const REJECTED: i32 = 3;
pub(super) const MALFORMED: i32 = 5;
const CANCELLED: i32 = 9;

#[derive(Clone, Copy)]
enum Lane { Metrics, Files, Facts, Docker, DownloadA, DownloadB, AgentExec }

const DOWNLOAD_LANES: [Lane; 2] = [Lane::DownloadA, Lane::DownloadB];
const LANE_COUNT: usize = Lane::AgentExec as usize + 1;
const TRANSFER_LIMIT: usize = 3;
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(600);
const DOCKER_TIMEOUT: Duration = Duration::from_secs(25);

impl Lane {
    fn cooldown(self) -> Option<Duration> {
        match self {
            Self::Metrics => Some(Duration::from_secs(5)),
            Self::Facts => Some(Duration::from_secs(60)),
            Self::Files | Self::Docker | Self::DownloadA | Self::DownloadB | Self::AgentExec => None,
        }
    }
}

struct Slot {
    id: i32,
    transfer: bool,
    destination: Option<FileIdentity>,
    pending: Option<SshTool>,
    cancel: Arc<Notify>,
}

#[derive(Default)]
struct LaneWork {
    slot: Option<Slot>,
    last_submit: Option<Instant>,
    retained_page: Option<(i32, Arc<Notify>)>,
}

type FileIdentity = (u64, u64); // (device, inode), independent of descriptor or name

#[derive(Default)]
pub(crate) struct Slots {
    work: Mutex<[LaneWork; LANE_COUNT]>,
    ready: [Notify; LANE_COUNT],
    downloads: DownloadChannels,
}

struct DownloadChannels {
    permits: Semaphore,
    serial: AtomicBool,
}

impl Default for DownloadChannels {
    fn default() -> Self {
        Self { permits: Semaphore::new(DOWNLOAD_LANES.len()), serial: AtomicBool::new(false) }
    }
}

fn is_transfer(operation: i32) -> bool { matches!(operation, 4 | 5 | 7 | 10 | 11) }

impl Slots {
    fn lock(&self) -> MutexGuard<'_, [LaneWork; LANE_COUNT]> {
        self.work.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(crate) fn release(&self, id: i32) {
        for lane in self.lock().iter_mut() {
            if lane.slot.as_ref().is_some_and(|slot| slot.id == id) {
                lane.slot = None;
                break;
            }
        }
    }

    fn transfer_count(&self) -> usize {
        self.lock().iter().filter_map(|lane| lane.slot.as_ref()).filter(|slot| slot.transfer).count()
    }

    fn has_docker(&self) -> bool { self.lock()[Lane::Docker as usize].slot.is_some() }

    fn submit(&self, request: SshTool, destination: Option<FileIdentity>) -> Result<(), Problem> {
        let mut work = self.lock();
        if work.iter().filter_map(|lane| lane.slot.as_ref()).any(|slot| slot.id == request.id) {
            return Err(Problem::Invalid);
        }
        let occupied = |lane: Lane| work[lane as usize].slot.is_some();
        let lane = match request.operation {
            0 => Lane::Metrics,
            8 => Lane::Facts,
            agent_exec::OPERATION => Lane::AgentExec,
            4 => {
                // Keep all other Files work serialized with downloads, and never
                // permit two positional writers to the same local file in a session.
                if occupied(Lane::Files) || DOWNLOAD_LANES.iter().any(|&lane| {
                    destination.is_some() && work[lane as usize].slot.as_ref().is_some_and(|slot| slot.destination == destination)
                }) { return Err(Problem::Busy); }
                DOWNLOAD_LANES.into_iter().find(|&lane| !occupied(lane)).ok_or(Problem::Busy)?
            }
            operation if docker::is_operation(operation) => Lane::Docker,
            _ if DOWNLOAD_LANES.into_iter().any(occupied) => return Err(Problem::Busy),
            _ => Lane::Files,
        };
        let target = &mut work[lane as usize];
        if target.slot.is_some() || lane.cooldown().is_some_and(|cooldown| {
            target.last_submit.is_some_and(|last| last.elapsed() < cooldown)
        }) {
            return Err(Problem::Busy);
        }
        target.slot = Some(Slot {
            id: request.id, transfer: is_transfer(request.operation), destination, pending: Some(request),
            cancel: Arc::new(Notify::new()),
        });
        target.last_submit = Some(Instant::now());
        self.ready[lane as usize].notify_one();
        Ok(())
    }

    fn cancel(&self, id: i32) -> Result<(), Problem> {
        let work = self.lock();
        if let Some(slot) = work.iter().filter_map(|lane| lane.slot.as_ref()).find(|slot| slot.id == id) {
            slot.cancel.notify_one();
        } else if let Some((_, cancel)) = work[Lane::Files as usize].retained_page.as_ref().filter(|(owner, _)| *owner == id) {
            cancel.notify_one();
        } else {
            return Err(Problem::NotFound);
        }
        Ok(())
    }

    fn set_retained_page(&self, page: Option<(i32, Arc<Notify>)>) {
        self.lock()[Lane::Files as usize].retained_page = page;
    }

    async fn next(&self, lane: Lane) -> (SshTool, Arc<Notify>) {
        let index = lane as usize;
        loop {
            if let Some(slot) = &mut self.lock()[index].slot {
                if let Some(task) = slot.pending.take() { return (task, slot.cancel.clone()); }
            }
            self.ready[index].notified().await;
        }
    }
}

impl Engine {
    pub fn ssh_tool(&self, session: SessionId, mut tool: SshTool) -> Result<(), Problem> {
        let docker_tool = docker::is_operation(tool.operation);
        if tool.id <= 0 {
            return Err(Problem::Invalid);
        }
        if tool.operation == agent_exec::OPERATION {
            if agent_exec::time_limit(&tool.other).is_none() || tool.file.is_some() {
                return Err(Problem::Invalid);
            }
            // The slot only sees the command derived here from validated literal argv.
            tool.path = agent_exec::command(&tool.path).ok_or(Problem::Invalid)?;
        } else if !(0..=docker::STOP).contains(&tool.operation)
            || matches!(tool.operation, 4 | 5 | 10 | 11) != tool.file.is_some()
            || tool.path.len() > 4096 || tool.other.len() > 4096
            || tool.path.chars().chain(tool.other.chars()).any(char::is_control)
            || (docker_tool && docker::command(&tool).is_none())
            || (!docker_tool && matches!(tool.operation, 0 | 8) && !tool.path.is_empty())
            || (!docker_tool && !matches!(tool.operation, 4 | 5 | 9)
                && matches!(tool.operation, 3 | 7 | 11) == tool.other.is_empty())
            || (tool.operation == 9 && !tool.path.is_empty() && !tool.other.is_empty())
            || (matches!(tool.operation, 2..=7 | 10 | 11) && tool.path.is_empty()) {
            return Err(Problem::Invalid);
        }
        let destination = if tool.operation == 4 {
            file_destination_identity(tool.file.as_ref())?
        } else { None };
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else { return Err(Problem::Unavailable); };
        if !job.accepting_input { return Err(Problem::Closed); }
        let wake = wake.clone();
        if docker_tool && state.jobs.values().filter(|job| {
            !job.retired && !job.closing && job.wake.ssh_tools().is_some_and(|wake| wake.tools.has_docker())
        }).count() >= 3 { return Err(Problem::Limit); }
        // Count retained slots, not sessions. The core lock serializes admission
        // against result dequeue and removal of finished SSH sessions.
        if is_transfer(tool.operation) && state.jobs.values().filter_map(|job| job.wake.ssh_tools())
            .map(|wake| wake.tools.transfer_count()).sum::<usize>() >= TRANSFER_LIMIT {
            return Err(Problem::Limit);
        }
        wake.tools.submit(tool, destination)
    }

    pub fn cancel_ssh_tool(&self, session: SessionId, id: i32) -> Result<(), Problem> {
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else { return Err(Problem::Unavailable); };
        wake.tools.cancel(id)
    }
}

pub(super) async fn serve<H: client::Handler>(core: &Core, session: SessionId, wake: &Wake, handle: &client::Handle<H>) {
    tokio::join!(
        run(core, session, &wake.tools, handle, Lane::Metrics),
        run(core, session, &wake.tools, handle, Lane::Files),
        run(core, session, &wake.tools, handle, Lane::Facts),
        run(core, session, &wake.tools, handle, Lane::Docker),
        run(core, session, &wake.tools, handle, Lane::DownloadA),
        run(core, session, &wake.tools, handle, Lane::DownloadB),
        run(core, session, &wake.tools, handle, Lane::AgentExec),
    );
}

async fn run<H: client::Handler>(core: &Core, session: SessionId, slots: &Slots, handle: &client::Handle<H>, lane: Lane) {
    let mut cursor = None;
    loop {
        let (job, cancel) = with_idle_cursor(slots.next(lane), &mut cursor, slots).await;
        let id = job.id;
        let result = match lane {
            Lane::Metrics => run_command(handle, &cancel, metrics::COMMAND, metrics::MAX_OUTPUT, PROBE_TIMEOUT, |bytes| metrics::parse(&bytes)).await,
            Lane::Facts => run_command(handle, &cancel, facts::COMMAND, facts::MAX_OUTPUT, PROBE_TIMEOUT, |bytes| facts::parse(&bytes)).await,
            Lane::Docker => match docker::command(&job) {
                Some(command) => {
                    let duration = match job.operation {
                        docker::PROBE => PROBE_TIMEOUT,
                        docker::START | docker::STOP => DOCKER_TIMEOUT,
                        _ => PAGE_TIMEOUT,
                    };
                    run_command(handle, &cancel, &command, MIN_BATCH, duration, Ok).await
                }
                None => Err(REFUSED),
            },
            Lane::AgentExec => match agent_exec::time_limit(&job.other) {
                Some(limit) => run_on_channel(handle, &cancel, &job.path, limit, agent_exec::collect).await,
                None => Err(MALFORMED),
            },
            Lane::Files if job.operation == 9 => {
                run_page(open_sftp(handle), job, &cancel, &mut cursor, slots).await
            }
            Lane::Files => {
                let deadline = Instant::now() + if is_transfer(job.operation) { TRANSFER_TIMEOUT } else { PAGE_TIMEOUT };
                if job.operation == 1 {
                    close_retained(&mut cursor, slots, deadline).await;
                }
                with_idle_cursor(run_files(handle, job, &cancel, deadline, |copied, total| {
                    push_progress(core, session, id, copied, total);
                }), &mut cursor, slots).await
            }
            Lane::DownloadA | Lane::DownloadB => {
                run_download(handle, &slots.downloads, job, &cancel, |copied, total| {
                    push_progress(core, session, id, copied, total);
                }).await
            }
        };
        // Cap each result at the smallest legal batch size. Keep its slot until dequeued.
        let (status, bytes) = match result {
            Ok(bytes) if bytes.len() <= MIN_BATCH => (0, bytes),
            Ok(_) => (5, Vec::new()),
            Err(status) => (status, Vec::new()),
        };
        let mut state = core.lock();
        if writable_job(&mut state, session).is_err() { break; }
        core.push(&mut state, session, EventKind::SshToolResult { id, status, bytes });
    }
}

struct CloseChannelOnDrop(Option<Channel<client::Msg>>);

impl Drop for CloseChannelOnDrop {
    fn drop(&mut self) {
        if let Some(channel) = self.0.take() {
            // In russh 0.65.4 a dropped stream queues a best-effort channel
            // close; a bare Channel does not. Do not wait on transport cleanup.
            drop(channel.into_stream());
        }
    }
}

async fn run_command<H: client::Handler>(
    handle: &client::Handle<H>, cancel: &Notify, command: &str, max: usize, duration: Duration,
    parse: impl FnOnce(Vec<u8>) -> Result<Vec<u8>, i32>,
) -> Result<Vec<u8>, i32> {
    run_on_channel(handle, cancel, command, duration, async |channel, deadline| {
        parse(collect_probe(channel, max, deadline).await?)
    }).await
}

async fn run_on_channel<H: client::Handler>(
    handle: &client::Handle<H>, cancel: &Notify, command: &str, duration: Duration,
    collect: impl AsyncFnOnce(&mut Channel<client::Msg>, Instant) -> Result<Vec<u8>, i32>,
) -> Result<Vec<u8>, i32> {
    let deadline = Instant::now() + duration;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        _ = sleep_until(deadline) => return Err(TIMED_OUT),
        result = async {
            let channel = handle.channel_open_session().await.map_err(|_| UNAVAILABLE)?;
            let mut guard = CloseChannelOnDrop(Some(channel));
            let channel = guard.0.as_mut().unwrap();
            if Instant::now() >= deadline { return Err(TIMED_OUT); }
            channel.exec(true, command).await.map_err(|_| UNAVAILABLE)?;
            channel.eof().await.map_err(|_| UNAVAILABLE)?;
            collect(channel, deadline).await
        } => result,
    };
    // Never surface a result that became ready while the deadline passed.
    if Instant::now() >= deadline { Err(TIMED_OUT) } else { result }
}

async fn collect_probe(
    channel: &mut Channel<client::Msg>, max: usize, deadline: Instant,
) -> Result<Vec<u8>, i32> {
    let mut stdout = Vec::new();
    let mut remaining = max;
    let (mut accepted, mut eof, mut exit) = (false, false, None);
    loop {
        if Instant::now() >= deadline { return Err(TIMED_OUT); }
        match channel.wait().await {
            Some(ChannelMsg::Success) => accepted = true,
            Some(ChannelMsg::Failure | ChannelMsg::OpenFailure(_)) => return Err(REJECTED),
            Some(ChannelMsg::Data { .. } | ChannelMsg::ExtendedData { .. }) if eof => return Err(MALFORMED),
            Some(ChannelMsg::Data { data }) => {
                remaining = remaining.checked_sub(data.len()).ok_or(MALFORMED)?;
                stdout.extend_from_slice(&data);
            }
            Some(ChannelMsg::ExtendedData { data, .. }) => {
                // Count stderr against the same budget without retaining it.
                remaining = remaining.checked_sub(data.len()).ok_or(MALFORMED)?;
            }
            // EOF only ends data, not exit status or the close handshake.
            Some(ChannelMsg::Eof) => eof = true,
            Some(ChannelMsg::ExitStatus { .. } | ChannelMsg::ExitSignal { .. }) if exit.is_some() => {
                return Err(MALFORMED);
            }
            Some(ChannelMsg::ExitStatus { exit_status }) => {
                exit = Some(match exit_status {
                    0 => Ok(()),
                    126 => Err(REJECTED),
                    _ => Err(UNAVAILABLE),
                });
            }
            Some(ChannelMsg::ExitSignal { .. }) => exit = Some(Err(UNAVAILABLE)),
            // Let russh consume the peer's close on the normal path.
            Some(ChannelMsg::Close) if accepted => {
                exit.unwrap_or(Err(UNAVAILABLE))?;
                return Ok(stdout);
            }
            Some(ChannelMsg::Close) | None => return Err(UNAVAILABLE),
            _ => {}
        }
    }
}

fn push_progress(core: &Core, session: SessionId, id: i32, copied: u64, total: Option<u64>) {
    let mut state = core.lock();
    if writable_job(&mut state, session).is_err() { return; }
    let mut bytes = [0; 16];
    bytes[..8].copy_from_slice(&copied.to_be_bytes());
    bytes[8..].copy_from_slice(&total.unwrap_or(0).to_be_bytes());
    let progress = EventKind::SshToolProgress { id, total_known: total.is_some(), bytes };
    // A stalled consumer gets only the latest sample, never a queue per chunk.
    if let Some(queued) = state.events.iter_mut().rev().find(|event| {
        event.session == session && matches!(event.kind, EventKind::SshToolProgress { id: queued, .. } if queued == id)
    }) {
        queued.kind = progress;
    } else {
        core.push(&mut state, session, progress);
    }
}

struct RetainedCursor<S> {
    directory: sftp::Directory<S>,
    token: String,
    expires: Instant,
    cancel: Arc<Notify>,
}

fn take_retained<S>(cursor: &mut Option<RetainedCursor<S>>, slots: &Slots) -> Option<RetainedCursor<S>> {
    let retained = cursor.take()?;
    slots.set_retained_page(None);
    Some(retained)
}

async fn close_retained<S: AsyncRead + AsyncWrite + Unpin>(
    cursor: &mut Option<RetainedCursor<S>>, slots: &Slots, deadline: Instant,
) {
    if let Some(retained) = take_retained(cursor, slots) {
        retained.directory.close(deadline).await;
    }
}

async fn with_idle_cursor<T, S: AsyncRead + AsyncWrite + Unpin>(
    task: impl Future<Output = T>, cursor: &mut Option<RetainedCursor<S>>, slots: &Slots,
) -> T {
    let Some(retained) = cursor.as_ref() else { return task.await };
    tokio::pin!(task);
    tokio::select! {
        biased;
        _ = retained.cancel.notified() => {},
        _ = sleep_until(retained.expires) => {},
        result = &mut task => return result,
    }
    // A separate Files operation may take minutes. Retire the idle cursor
    // without restarting or delaying that operation's deadline.
    tokio::join!(task, close_retained(cursor, slots, Instant::now() + PAGE_TIMEOUT)).0
}

fn next_cursor_token() -> Result<String, i32> {
    // No token reuse even if a tool ID is reused or a different session starts.
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
        .map(|n| n.to_string()).map_err(|_| REFUSED)
}

async fn run_page<S: AsyncRead + AsyncWrite + Unpin>(
    open: impl Future<Output = Result<S, i32>>, job: SshTool, cancel: &Arc<Notify>,
    cursor: &mut Option<RetainedCursor<S>>, slots: &Slots,
) -> Result<Vec<u8>, i32> {
    let deadline = Instant::now() + PAGE_TIMEOUT;
    if !job.other.is_empty() && !cursor.as_ref().is_some_and(|retained| retained.token == job.other) {
        return tokio::select! {
            biased;
            _ = cancel.notified() => Err(CANCELLED),
            result = std::future::ready(Err(CURSOR_MISSING)) => result,
        };
    }
    let mut directory = if job.other.is_empty() {
        close_retained(cursor, slots, deadline).await;
        None
    } else {
        let retained = take_retained(cursor, slots).unwrap();
        // cancel() for the previous page may have raced with taking the cursor.
        let expired = Instant::now() >= retained.expires || tokio::select! {
            biased;
            _ = retained.cancel.notified() => true,
            _ = std::future::ready(()) => false,
        };
        if expired {
            retained.directory.close(deadline).await;
            return Err(CURSOR_MISSING);
        }
        Some(retained.directory)
    };
    let token = next_cursor_token()?;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(deadline, async {
            if directory.is_none() {
                directory = Some(sftp::Directory::open(open.await?, &job.path).await?);
            }
            directory.as_mut().unwrap().page(&token).await
        }) => result.map_err(|_| TIMED_OUT)?,
    };
    if Instant::now() >= deadline {
        return Err(TIMED_OUT);
    }
    match result {
        Ok((bytes, false)) => {
            *cursor = Some(RetainedCursor {
                directory: directory.unwrap(), token, expires: Instant::now() + CURSOR_IDLE_TIMEOUT,
                cancel: cancel.clone(),
            });
            slots.set_retained_page(Some((job.id, cancel.clone())));
            Ok(bytes)
        }
        result => {
            if let Some(directory) = directory {
                tokio::select! {
                    biased;
                    _ = cancel.notified() => return Err(CANCELLED),
                    _ = directory.close(deadline) => {},
                }
            }
            result.map(|(bytes, _)| bytes)
        }
    }
}

type SftpStream = russh::ChannelStream<client::Msg>;

enum OpenSftpError { Refused, Unavailable }

async fn request_sftp<H: client::Handler>(handle: &client::Handle<H>) -> Result<SftpStream, OpenSftpError> {
    let channel = handle.channel_open_session().await.map_err(|error| match error {
        russh::Error::ChannelOpenFailure(_) => OpenSftpError::Refused,
        _ => OpenSftpError::Unavailable,
    })?;
    let mut guard = CloseChannelOnDrop(Some(channel));
    let channel = guard.0.as_mut().unwrap();
    channel.request_subsystem(true, "sftp").await.map_err(|_| OpenSftpError::Unavailable)?;
    loop {
        match channel.wait().await {
            Some(ChannelMsg::Success) => return Ok(guard.0.take().unwrap().into_stream()),
            Some(ChannelMsg::WindowAdjusted { .. }) => {},
            Some(ChannelMsg::Failure) => return Err(OpenSftpError::Refused),
            _ => return Err(OpenSftpError::Unavailable),
        }
    }
}

async fn open_sftp<H: client::Handler>(handle: &client::Handle<H>) -> Result<SftpStream, i32> {
    request_sftp(handle).await.map_err(|_| UNAVAILABLE)
}

impl DownloadChannels {
    async fn open<S, F: Future<Output = Result<S, OpenSftpError>>>(&self, request: impl Fn() -> F)
        -> Result<(S, SemaphorePermit<'_>), i32>
    {
        if !self.serial.load(Ordering::Relaxed) {
            let permit = self.permits.acquire().await.expect("download permits never close");
            if !self.serial.load(Ordering::Relaxed) {
                let overlapping = self.permits.available_permits() == 0;
                match request().await {
                    Ok(stream) => return Ok((stream, permit)),
                    Err(OpenSftpError::Refused) if overlapping || self.permits.available_permits() == 0 => {
                        // A server may allow only one data channel. Retry once after both
                        // permits are free; no SFTP request or local write has happened.
                        self.serial.store(true, Ordering::Relaxed);
                    }
                    Err(_) => return Err(UNAVAILABLE),
                }
            }
        }
        let permit = self.permits.acquire_many(DOWNLOAD_LANES.len() as u32).await.expect("download permits never close");
        request().await.map(|stream| (stream, permit)).map_err(|_| UNAVAILABLE)
    }
}

#[cfg(unix)]
fn file_destination_identity(file: Option<&std::fs::File>) -> Result<Option<FileIdentity>, Problem> {
    let metadata = file
        .and_then(|f| f.metadata().ok())
        .filter(|m| m.is_file())
        .ok_or(Problem::Invalid)?;
    Ok(Some((metadata.dev(), metadata.ino())))
}

#[cfg(windows)]
fn file_destination_identity(file: Option<&std::fs::File>) -> Result<Option<FileIdentity>, Problem> {
    use std::os::windows::io::AsRawHandle;

    #[repr(C)]
    #[derive(Default)]
    struct FILETIME {
        low: u32,
        high: u32,
    }
    #[repr(C)]
    #[derive(Default)]
    struct BY_HANDLE_FILE_INFORMATION {
        file_attributes: u32,
        creation_time: FILETIME,
        last_access_time: FILETIME,
        last_write_time: FILETIME,
        volume_serial_number: u32,
        file_size_high: u32,
        file_size_low: u32,
        number_of_links: u32,
        file_index_high: u32,
        file_index_low: u32,
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetFileInformationByHandle(
            h_file: *mut core::ffi::c_void,
            lp_file_information: *mut BY_HANDLE_FILE_INFORMATION,
        ) -> i32;
    }

    let f = file.ok_or(Problem::Invalid)?;
    if !f.metadata().is_ok_and(|m| m.is_file()) {
        return Err(Problem::Invalid);
    }
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: f owns a valid Windows file handle for the duration of the call.
    let ok = unsafe { GetFileInformationByHandle(f.as_raw_handle(), &mut info) };
    if ok == 0 {
        return Err(Problem::System);
    }
    let file_index = (u64::from(info.file_index_high) << 32) | u64::from(info.file_index_low);
    Ok(Some((u64::from(info.volume_serial_number), file_index)))
}

async fn run_download<H: client::Handler>(
    handle: &client::Handle<H>, channels: &DownloadChannels, job: SshTool, cancel: &Notify,
    report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let deadline = Instant::now() + TRANSFER_TIMEOUT;
    let (stream, _permit) = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(deadline, channels.open(|| request_sftp(handle))) => result.map_err(|_| TIMED_OUT)??,
    };
    run_sftp(stream, job, cancel, deadline, report).await
}

async fn run_files<H: client::Handler>(
    handle: &client::Handle<H>, job: SshTool, cancel: &Notify, deadline: Instant,
    report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let stream = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(deadline, open_sftp(handle)) => result.map_err(|_| TIMED_OUT)??,
    };
    run_sftp(stream, job, cancel, deadline, report).await
}

pub(super) async fn run_sftp<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S, job: SshTool, cancel: &Notify, deadline: Instant,
    mut report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let mut published = false;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => Err(9),
        result = timeout_at(deadline, sftp::run(
            stream, job.operation, job.path, job.other, job.file, &mut report, &mut published,
        )) => result.unwrap_or(Err(2)),
    };
    // If the server acknowledged the atomic publish, cancellation/timeout of
    // temporary-name cleanup cannot turn that committed upload into a failure.
    if published { Ok(Vec::new()) } else { result }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn agent_exec_has_its_own_cancelable_slot() {
        let slots = Slots::default();
        let tool = |id, operation| SshTool {
            id, operation, path: String::new(), other: String::new(), file: None,
        };
        slots.submit(tool(1, 4), None).unwrap();
        slots.submit(tool(2, agent_exec::OPERATION), None).unwrap();
        assert_eq!(slots.submit(tool(3, agent_exec::OPERATION), None), Err(Problem::Busy));
        slots.cancel(2).unwrap();
        let (request, cancel) = slots.next(Lane::AgentExec).await;
        assert_eq!(request.id, 2);
        let pending_cancel = tokio::select! {
            biased;
            _ = cancel.notified() => true,
            _ = std::future::ready(()) => false,
        };
        assert!(pending_cancel);
        slots.release(2);
        slots.submit(tool(3, agent_exec::OPERATION), None).unwrap();
        assert_eq!(slots.transfer_count(), 1);
    }
}
