use super::{
    agent_exec, docker, facts, metrics, ops, sftp, Core, Engine, EventKind, Problem, SessionId,
    Wake,
};
use crate::{writable_job, SshTool, MIN_BATCH};
use russh::{client, Channel, ChannelMsg};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt;
use std::{
    future::Future,
    pin::Pin,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex, MutexGuard,
    },
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    sync::{Notify, Semaphore, SemaphorePermit},
    time::{sleep_until, timeout_at, Instant},
};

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
enum Lane {
    Metrics,
    Files,
    Facts,
    Docker,
    DownloadA,
    DownloadB,
    DownloadC,
    DownloadD,
    UploadA,
    UploadB,
    UploadC,
    UploadD,
    AgentExec,
    Ops,
    CwdProbe,
    FileSlice,
}

const DOWNLOAD_LANES: [Lane; 4] = [
    Lane::DownloadA,
    Lane::DownloadB,
    Lane::DownloadC,
    Lane::DownloadD,
];
const UPLOAD_LANES: [Lane; 4] = [
    Lane::UploadA,
    Lane::UploadB,
    Lane::UploadC,
    Lane::UploadD,
];
const LANE_COUNT: usize = Lane::FileSlice as usize + 1;
const TRANSFER_LIMIT: usize = 16;
const TRANSFER_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
const TRANSFER_MAX_TIMEOUT: Duration = Duration::from_secs(12 * 60 * 60);
const DOCKER_TIMEOUT: Duration = Duration::from_secs(25);

impl Lane {
    fn cooldown(self) -> Option<Duration> {
        match self {
            Self::Metrics => Some(Duration::from_secs(5)),
            Self::Facts => Some(Duration::from_secs(60)),
            Self::Files
            | Self::Docker
            | Self::DownloadA
            | Self::DownloadB
            | Self::DownloadC
            | Self::DownloadD
            | Self::UploadA
            | Self::UploadB
            | Self::UploadC
            | Self::UploadD
            | Self::AgentExec
            | Self::Ops
            | Self::CwdProbe
            | Self::FileSlice => None,
        }
    }
}

struct Slot {
    id: i32,
    transfer: bool,
    destination: Option<FileIdentity>,
    remote_path: Option<String>,
    secondary_remote_path: Option<String>,
    mutates_remote: bool,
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

pub(crate) struct Slots {
    work: Mutex<[LaneWork; LANE_COUNT]>,
    ready: [Notify; LANE_COUNT],
    downloads: TransferChannels,
    uploads: TransferChannels,
}

impl Default for Slots {
    fn default() -> Self {
        Self {
            work: Mutex::new(std::array::from_fn(|_| LaneWork::default())),
            ready: std::array::from_fn(|_| Notify::new()),
            downloads: TransferChannels::new(DOWNLOAD_LANES.len()),
            uploads: TransferChannels::new(UPLOAD_LANES.len()),
        }
    }
}

struct TransferChannels {
    capacity: usize,
    permits: Semaphore,
    serial: AtomicBool,
}

impl TransferChannels {
    fn new(capacity: usize) -> Self {
        Self {
            capacity,
            permits: Semaphore::new(capacity),
            serial: AtomicBool::new(false),
        }
    }
}

fn is_transfer(operation: i32) -> bool {
    matches!(operation, 4 | 5 | 7 | 10 | 11)
}

fn mutates_existing_remote_file(operation: i32) -> bool {
    matches!(operation, 3 | 5 | 6 | 7 | 11)
}

fn canonical_remote_key(path: &str) -> Option<String> {
    let trimmed = path.trim_end_matches('/');
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

impl Slot {
    fn touches_remote(&self, key: &str) -> bool {
        self.remote_path.as_deref() == Some(key)
            || self.secondary_remote_path.as_deref() == Some(key)
    }

    fn mutates_remote_key(&self, key: &str) -> bool {
        self.mutates_remote && self.touches_remote(key)
    }
}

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
        self.lock()
            .iter()
            .filter_map(|lane| lane.slot.as_ref())
            .filter(|slot| slot.transfer)
            .count()
    }

    fn has_docker(&self) -> bool {
        self.lock()[Lane::Docker as usize].slot.is_some()
    }

    fn submit(&self, request: SshTool, destination: Option<FileIdentity>) -> Result<(), Problem> {
        let mut work = self.lock();
        if work
            .iter()
            .filter_map(|lane| lane.slot.as_ref())
            .any(|slot| slot.id == request.id)
        {
            return Err(Problem::Invalid);
        }
        // Never permit two concurrent local writers (e.g. download + sniff or two downloads)
        // targeting the same local (device, inode) in a session.
        if destination.is_some()
            && work
                .iter()
                .filter_map(|lane| lane.slot.as_ref())
                .any(|slot| slot.destination == destination)
        {
            return Err(Problem::Busy);
        }

        let occupied = |lane: Lane| work[lane as usize].slot.is_some();
        let remote_key = canonical_remote_key(&request.path);
        let secondary_key = if matches!(request.operation, 3 | 7) {
            canonical_remote_key(&request.other)
        } else {
            None
        };
        let mutates_remote = mutates_existing_remote_file(request.operation);

        let conflicts_with_active = |work: &[LaneWork; LANE_COUNT]| -> bool {
            let check_key = |key: &str, writing: bool| -> bool {
                work.iter()
                    .filter_map(|l| l.slot.as_ref())
                    .any(|slot| {
                        if writing {
                            slot.touches_remote(key)
                        } else {
                            slot.mutates_remote_key(key)
                        }
                    })
            };
            if let Some(ref key) = remote_key {
                let writing_primary = mutates_remote && request.operation != 7;
                if check_key(key, writing_primary) {
                    return true;
                }
            }
            if let Some(ref key2) = secondary_key {
                if check_key(key2, true) {
                    return true;
                }
            }
            false
        };

        let lane = match request.operation {
            0 => Lane::Metrics,
            8 => Lane::Facts,
            agent_exec::OPERATION => Lane::AgentExec,
            ops::CWD_PROBE => Lane::CwdProbe,
            ops::FILE_TAIL_SLICE => Lane::FileSlice,
            ops::DEPLOY_KEY
            | ops::SERVER_OPS
            | ops::SYSTEMD_OPS
            | ops::CRONTAB_OPS
            | ops::FIREWALL_MATRIX
            | ops::NET_DIAG => Lane::Ops,
            4 => {
                // Dedicated download data channels: never block directory browsing (op 1/9),
                // mkdir, chmod, sniff, or unrelated uploads/edits!
                if conflicts_with_active(&work) {
                    return Err(Problem::Busy);
                }
                DOWNLOAD_LANES
                    .into_iter()
                    .find(|&lane| !occupied(lane))
                    .ok_or(Problem::Busy)?
            }
            5 | 7 => {
                // Dedicated upload/copy data channels: decouple large uploads from Lane::Files
                // so directory browsing (`op = 1 / 9`) never stalls behind an active upload!
                if conflicts_with_active(&work) {
                    return Err(Problem::Busy);
                }
                UPLOAD_LANES
                    .into_iter()
                    .find(|&lane| !occupied(lane))
                    .ok_or(Problem::Busy)?
            }
            operation if docker::is_operation(operation) => Lane::Docker,
            _ => {
                if (mutates_remote || request.operation == 10) && conflicts_with_active(&work) {
                    return Err(Problem::Busy);
                }
                Lane::Files
            }
        };
        let target = &mut work[lane as usize];
        if target.slot.is_some()
            || lane.cooldown().is_some_and(|cooldown| {
                target
                    .last_submit
                    .is_some_and(|last| last.elapsed() < cooldown)
            })
        {
            return Err(Problem::Busy);
        }
        target.slot = Some(Slot {
            id: request.id,
            transfer: is_transfer(request.operation),
            destination,
            remote_path: remote_key,
            secondary_remote_path: secondary_key,
            mutates_remote,
            pending: Some(request),
            cancel: Arc::new(Notify::new()),
        });
        target.last_submit = Some(Instant::now());
        self.ready[lane as usize].notify_one();
        Ok(())
    }

    fn cancel(&self, id: i32) -> Result<(), Problem> {
        let work = self.lock();
        if let Some(slot) = work
            .iter()
            .filter_map(|lane| lane.slot.as_ref())
            .find(|slot| slot.id == id)
        {
            slot.cancel.notify_one();
        } else if let Some((_, cancel)) = work[Lane::Files as usize]
            .retained_page
            .as_ref()
            .filter(|(owner, _)| *owner == id)
        {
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
                if let Some(task) = slot.pending.take() {
                    return (task, slot.cancel.clone());
                }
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
        } else if tool.operation == ops::DEPLOY_KEY {
            if tool.file.is_some() {
                return Err(Problem::Invalid);
            }
            let validated = ops::validated_public_key(&tool).ok_or(Problem::Invalid)?;
            tool.path.clear();
            tool.other = validated;
        } else if tool.operation == ops::SERVER_OPS {
            if tool.file.is_some() || ops::parse_ops_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::CWD_PROBE {
            if !ops::valid_cwd_probe(&tool) {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::FILE_TAIL_SLICE {
            if ops::parse_file_slice_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::SYSTEMD_OPS {
            if ops::parse_systemd_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::CRONTAB_OPS {
            if ops::parse_crontab_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::FIREWALL_MATRIX {
            if !ops::valid_firewall_request(&tool) {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::NET_DIAG {
            if ops::parse_net_diag_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if !(0..=docker::STATS).contains(&tool.operation)
            || matches!(tool.operation, 4 | 5 | 10 | 11) != tool.file.is_some()
            || tool.path.len() > 4096
            || tool.other.len() > 4096
            || tool.path.chars().chain(tool.other.chars()).any(char::is_control)
            || (docker_tool && docker::command(&tool).is_none())
            || (!docker_tool
                && matches!(tool.operation, 0 | 8)
                && (!tool.path.is_empty() || !tool.other.is_empty()))
            || (tool.operation == 1 && !matches!(tool.other.as_str(), "" | "perm-v1"))
            || (tool.operation == 9
                && !tool.path.is_empty()
                && !tool.other.is_empty()
                && tool.other != "perm-v1")
            || (tool.operation == 18
                && (tool.path.is_empty() || sftp::parse_chmod_mode(&tool.other).is_none()))
            || (!docker_tool
                && !matches!(tool.operation, 0 | 1 | 4 | 5 | 8 | 9 | 18)
                && matches!(tool.operation, 3 | 7 | 11) == tool.other.is_empty())
            || (matches!(tool.operation, 2..=7 | 10 | 11) && tool.path.is_empty())
        {
            return Err(Problem::Invalid);
        }
        let destination = if matches!(tool.operation, 4 | 10) {
            file_destination_identity(tool.file.as_ref())?
        } else {
            None
        };
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else {
            return Err(Problem::Unavailable);
        };
        if !job.accepting_input {
            return Err(Problem::Closed);
        }
        let wake = wake.clone();
        if docker_tool
            && state
                .jobs
                .values()
                .filter(|job| {
                    !job.retired
                        && !job.closing
                        && job
                            .wake
                            .ssh_tools()
                            .is_some_and(|wake| wake.tools.has_docker())
                })
                .count()
                >= 3
        {
            return Err(Problem::Limit);
        }
        // Count retained slots, not sessions. The core lock serializes admission
        // against result dequeue and removal of finished SSH sessions.
        if is_transfer(tool.operation)
            && state
                .jobs
                .values()
                .filter_map(|job| job.wake.ssh_tools())
                .map(|wake| wake.tools.transfer_count())
                .sum::<usize>()
                >= TRANSFER_LIMIT
        {
            return Err(Problem::Limit);
        }
        wake.tools.submit(tool, destination)
    }

    pub fn cancel_ssh_tool(&self, session: SessionId, id: i32) -> Result<(), Problem> {
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else {
            return Err(Problem::Unavailable);
        };
        wake.tools.cancel(id)
    }
}

pub(super) async fn serve<H: client::Handler>(
    core: &Core,
    session: SessionId,
    wake: &Wake,
    handle: &client::Handle<H>,
) {
    // Box lane futures so debug builds keep a compact stack footprint regardless of lane count.
    tokio::join!(
        Box::pin(run(core, session, &wake.tools, handle, Lane::Metrics)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::Files)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::Facts)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::Docker)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::DownloadA)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::DownloadB)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::DownloadC)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::DownloadD)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::UploadA)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::UploadB)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::UploadC)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::UploadD)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::AgentExec)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::Ops)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::CwdProbe)),
        Box::pin(run(core, session, &wake.tools, handle, Lane::FileSlice)),
    );
}

async fn run<H: client::Handler>(
    core: &Core,
    session: SessionId,
    slots: &Slots,
    handle: &client::Handle<H>,
    lane: Lane,
) {
    let mut cursor = None;
    loop {
        let (job, cancel) = with_idle_cursor(slots.next(lane), &mut cursor, slots).await;
        let id = job.id;
        let operation = job.operation;
        let result = match lane {
            Lane::Metrics => {
                run_command(
                    handle,
                    &cancel,
                    metrics::COMMAND,
                    metrics::MAX_OUTPUT,
                    PROBE_TIMEOUT,
                    |bytes| metrics::parse(&bytes),
                )
                .await
            }
            Lane::Facts => {
                run_command(
                    handle,
                    &cancel,
                    facts::COMMAND,
                    facts::MAX_OUTPUT,
                    PROBE_TIMEOUT,
                    |bytes| facts::parse(&bytes),
                )
                .await
            }
            Lane::Docker => match docker::command(&job) {
                Some(command) => {
                    let duration = match job.operation {
                        docker::PROBE => PROBE_TIMEOUT,
                        docker::START | docker::STOP | docker::RESTART | docker::STATS => {
                            DOCKER_TIMEOUT
                        }
                        _ => PAGE_TIMEOUT,
                    };
                    if job.operation == docker::STATS {
                        run_command(
                            handle,
                            &cancel,
                            &command,
                            ops::MAX_RAW_OUTPUT,
                            duration,
                            docker::trim_stats_lines,
                        )
                        .await
                    } else {
                        run_command(handle, &cancel, &command, MIN_BATCH, duration, Ok).await
                    }
                }
                None => Err(REFUSED),
            },
            Lane::AgentExec => match agent_exec::time_limit(&job.other) {
                Some(limit) => {
                    run_on_channel(handle, &cancel, &job.path, limit, agent_exec::collect).await
                }
                None => Err(MALFORMED),
            },
            Lane::CwdProbe => {
                run_command(
                    handle,
                    &cancel,
                    ops::CWD_PROBE_COMMAND,
                    ops::MAX_RAW_OUTPUT,
                    PROBE_TIMEOUT,
                    |bytes| ops::parse_cwd_output(&bytes),
                )
                .await
            }
            Lane::FileSlice => match ops::parse_file_slice_request(&job) {
                Some(action) => {
                    let cmd = action.command();
                    run_command(
                        handle,
                        &cancel,
                        &cmd,
                        ops::MAX_RAW_OUTPUT,
                        PAGE_TIMEOUT,
                        |bytes| action.parse_output(&bytes),
                    )
                    .await
                }
                None => Err(MALFORMED),
            },
            Lane::Ops if job.operation == ops::DEPLOY_KEY => match ops::validated_public_key(&job)
            {
                Some(pubkey) => {
                    let mut stdin_line = pubkey.into_bytes();
                    stdin_line.push(b'\n');
                    run_command_with_stdin(
                        handle,
                        &cancel,
                        ops::DEPLOY_KEY_COMMAND,
                        &stdin_line,
                        256,
                        PAGE_TIMEOUT,
                        |bytes| ops::parse_deploy_key_output(&bytes),
                    )
                    .await
                }
                None => Err(MALFORMED),
            },
            Lane::Ops if job.operation == ops::SYSTEMD_OPS => match ops::parse_systemd_request(&job)
            {
                Some(action) => {
                    let cmd = action.command();
                    run_command(
                        handle,
                        &cancel,
                        &cmd,
                        ops::MAX_RAW_OUTPUT,
                        PAGE_TIMEOUT,
                        |bytes| action.parse_output(&bytes),
                    )
                    .await
                }
                None => Err(MALFORMED),
            },
            Lane::Ops if job.operation == ops::CRONTAB_OPS => match ops::parse_crontab_request(&job)
            {
                Some(ops::CrontabAction::List) => {
                    run_command(
                        handle,
                        &cancel,
                        ops::CrontabAction::list_command(),
                        ops::MAX_RAW_OUTPUT,
                        PAGE_TIMEOUT,
                        |bytes| ops::CrontabAction::parse_list_output(&bytes),
                    )
                    .await
                }
                Some(ops::CrontabAction::Set { content }) => {
                    run_command_with_stdin(
                        handle,
                        &cancel,
                        ops::CRON_SET_COMMAND,
                        &content,
                        512,
                        PAGE_TIMEOUT,
                        |bytes| ops::CrontabAction::parse_set_output(&bytes),
                    )
                    .await
                }
                None => Err(MALFORMED),
            },
            Lane::Ops if job.operation == ops::FIREWALL_MATRIX => {
                if ops::valid_firewall_request(&job) {
                    run_command(
                        handle,
                        &cancel,
                        ops::firewall_command(),
                        ops::MAX_RAW_OUTPUT,
                        PAGE_TIMEOUT,
                        |bytes| ops::parse_firewall_output(&bytes),
                    )
                    .await
                } else {
                    Err(MALFORMED)
                }
            }
            Lane::Ops if job.operation == ops::NET_DIAG => match ops::parse_net_diag_request(&job) {
                Some(action) => {
                    let cmd = action.command();
                    run_command(
                        handle,
                        &cancel,
                        &cmd,
                        ops::MAX_RAW_OUTPUT,
                        DOCKER_TIMEOUT,
                        |bytes| action.parse_output(&bytes),
                    )
                    .await
                }
                None => Err(MALFORMED),
            },
            Lane::Ops => match ops::parse_ops_request(&job) {
                Some(action) => {
                    let cmd = action.command();
                    run_command(
                        handle,
                        &cancel,
                        &cmd,
                        ops::MAX_RAW_OUTPUT,
                        PAGE_TIMEOUT,
                        |bytes| action.parse_output(&bytes),
                    )
                    .await
                }
                None => Err(MALFORMED),
            },
            Lane::Files if job.operation == 9 => {
                run_page(open_sftp(handle), job, &cancel, &mut cursor, slots).await
            }
            Lane::Files => {
                if job.operation == 1 {
                    close_retained(&mut cursor, slots, Instant::now() + PAGE_TIMEOUT).await;
                }
                with_idle_cursor(
                    run_files(handle, job, &cancel, |copied, total| {
                        push_progress(core, session, id, copied, total);
                    }),
                    &mut cursor,
                    slots,
                )
                .await
            }
            Lane::DownloadA | Lane::DownloadB | Lane::DownloadC | Lane::DownloadD => {
                run_channel_transfer(handle, &slots.downloads, job, &cancel, |copied, total| {
                    push_progress(core, session, id, copied, total);
                })
                .await
            }
            Lane::UploadA | Lane::UploadB | Lane::UploadC | Lane::UploadD => {
                run_channel_transfer(handle, &slots.uploads, job, &cancel, |copied, total| {
                    push_progress(core, session, id, copied, total);
                })
                .await
            }
        };
        let max_result = if matches!(
            operation,
            ops::SERVER_OPS | ops::CWD_PROBE..=ops::NET_DIAG
        ) {
            ops::MAX_TOOL_RESULT
        } else {
            MIN_BATCH
        };
        let (status, bytes) = match result {
            Ok(bytes) if bytes.len() <= max_result => (0, bytes),
            Ok(_) => (5, Vec::new()),
            Err(status) => (status, Vec::new()),
        };
        let mut state = core.lock();
        if writable_job(&mut state, session).is_err() {
            break;
        }
        core.push(
            &mut state,
            session,
            EventKind::SshToolResult { id, status, bytes },
        );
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
    handle: &client::Handle<H>,
    cancel: &Notify,
    command: &str,
    max: usize,
    duration: Duration,
    parse: impl FnOnce(Vec<u8>) -> Result<Vec<u8>, i32>,
) -> Result<Vec<u8>, i32> {
    run_on_channel(handle, cancel, command, duration, async |channel, deadline| {
        parse(collect_probe(channel, max, deadline, false).await?)
    })
    .await
}

async fn run_command_with_stdin<H: client::Handler>(
    handle: &client::Handle<H>,
    cancel: &Notify,
    command: &str,
    stdin_payload: &[u8],
    max: usize,
    duration: Duration,
    parse: impl FnOnce(Vec<u8>) -> Result<Vec<u8>, i32>,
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
            loop {
                if Instant::now() >= deadline { return Err(TIMED_OUT); }
                match channel.wait().await {
                    Some(ChannelMsg::Success) => break,
                    Some(ChannelMsg::WindowAdjusted { .. }) => {}
                    Some(ChannelMsg::Failure | ChannelMsg::OpenFailure(_)) => return Err(REJECTED),
                    _ => return Err(UNAVAILABLE),
                }
            }
            channel.data(stdin_payload).await.map_err(|_| UNAVAILABLE)?;
            channel.eof().await.map_err(|_| UNAVAILABLE)?;
            parse(collect_probe(channel, max, deadline, true).await?)
        } => result,
    };
    if Instant::now() >= deadline {
        Err(TIMED_OUT)
    } else {
        result
    }
}

async fn run_on_channel<H: client::Handler>(
    handle: &client::Handle<H>,
    cancel: &Notify,
    command: &str,
    duration: Duration,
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
    if Instant::now() >= deadline {
        Err(TIMED_OUT)
    } else {
        result
    }
}

async fn collect_probe(
    channel: &mut Channel<client::Msg>,
    max: usize,
    deadline: Instant,
    mut accepted: bool,
) -> Result<Vec<u8>, i32> {
    let mut stdout = Vec::new();
    let mut remaining = max;
    let (mut eof, mut exit) = (false, None);
    loop {
        if Instant::now() >= deadline {
            return Err(TIMED_OUT);
        }
        match channel.wait().await {
            Some(ChannelMsg::Success) if !accepted => accepted = true,
            Some(ChannelMsg::Failure | ChannelMsg::OpenFailure(_)) => return Err(REJECTED),
            Some(ChannelMsg::Data { .. } | ChannelMsg::ExtendedData { .. }) if eof => {
                return Err(MALFORMED);
            }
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
            Some(ChannelMsg::ExitStatus { .. } | ChannelMsg::ExitSignal { .. })
                if exit.is_some() =>
            {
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
    if writable_job(&mut state, session).is_err() {
        return;
    }
    let mut bytes = [0; 16];
    bytes[..8].copy_from_slice(&copied.to_be_bytes());
    bytes[8..].copy_from_slice(&total.unwrap_or(0).to_be_bytes());
    let progress = EventKind::SshToolProgress {
        id,
        total_known: total.is_some(),
        bytes,
    };
    // A stalled consumer gets only the latest sample, never a queue per chunk.
    if let Some(queued) = state.events.iter_mut().rev().find(|event| {
        event.session == session
            && matches!(event.kind, EventKind::SshToolProgress { id: queued, .. } if queued == id)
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

fn take_retained<S>(
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
) -> Option<RetainedCursor<S>> {
    let retained = cursor.take()?;
    slots.set_retained_page(None);
    Some(retained)
}

async fn close_retained<S: AsyncRead + AsyncWrite + Unpin>(
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
    deadline: Instant,
) {
    if let Some(retained) = take_retained(cursor, slots) {
        retained.directory.close(deadline).await;
    }
}

async fn with_idle_cursor<T, S: AsyncRead + AsyncWrite + Unpin>(
    task: impl Future<Output = T>,
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
) -> T {
    let Some(retained) = cursor.as_ref() else {
        return task.await;
    };
    tokio::pin!(task);
    tokio::select! {
        biased;
        _ = retained.cancel.notified() => {},
        _ = sleep_until(retained.expires) => {},
        result = &mut task => return result,
    }
    // A separate Files operation may take minutes. Retire the idle cursor
    // without restarting or delaying that operation's deadline.
    tokio::join!(
        task,
        close_retained(cursor, slots, Instant::now() + PAGE_TIMEOUT)
    )
    .0
}

fn next_cursor_token() -> Result<String, i32> {
    // No token reuse even if a tool ID is reused or a different session starts.
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
        .map(|n| n.to_string())
        .map_err(|_| REFUSED)
}

async fn run_page<S: AsyncRead + AsyncWrite + Unpin>(
    open: impl Future<Output = Result<S, i32>>,
    job: SshTool,
    cancel: &Arc<Notify>,
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
) -> Result<Vec<u8>, i32> {
    let deadline = Instant::now() + PAGE_TIMEOUT;
    let is_fresh_open = job.other.is_empty() || job.other == "perm-v1";
    let include_permissions = job.other == "perm-v1";
    if !is_fresh_open && !cursor.as_ref().is_some_and(|retained| retained.token == job.other) {
        return tokio::select! {
            biased;
            _ = cancel.notified() => Err(CANCELLED),
            result = std::future::ready(Err(CURSOR_MISSING)) => result,
        };
    }
    let mut directory = if is_fresh_open {
        close_retained(cursor, slots, deadline).await;
        None
    } else {
        let retained = take_retained(cursor, slots).unwrap();
        // cancel() for the previous page may have raced with taking the cursor.
        let expired = Instant::now() >= retained.expires
            || tokio::select! {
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
                directory = Some(sftp::Directory::open(open.await?, &job.path, include_permissions).await?);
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
                directory: directory.unwrap(),
                token,
                expires: Instant::now() + CURSOR_IDLE_TIMEOUT,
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

enum OpenSftpError {
    Refused,
    Unavailable,
}

async fn request_sftp<H: client::Handler>(
    handle: &client::Handle<H>,
) -> Result<SftpStream, OpenSftpError> {
    let channel = handle.channel_open_session().await.map_err(|error| match error {
        russh::Error::ChannelOpenFailure(_) => OpenSftpError::Refused,
        _ => OpenSftpError::Unavailable,
    })?;
    let mut guard = CloseChannelOnDrop(Some(channel));
    let channel = guard.0.as_mut().unwrap();
    channel
        .request_subsystem(true, "sftp")
        .await
        .map_err(|_| OpenSftpError::Unavailable)?;
    loop {
        match channel.wait().await {
            Some(ChannelMsg::Success) => return Ok(guard.0.take().unwrap().into_stream()),
            Some(ChannelMsg::WindowAdjusted { .. }) => {}
            Some(ChannelMsg::Failure) => return Err(OpenSftpError::Refused),
            _ => return Err(OpenSftpError::Unavailable),
        }
    }
}

async fn open_sftp<H: client::Handler>(handle: &client::Handle<H>) -> Result<SftpStream, i32> {
    request_sftp(handle).await.map_err(|_| UNAVAILABLE)
}

impl TransferChannels {
    async fn open<S, F: Future<Output = Result<S, OpenSftpError>>>(
        &self,
        request: impl Fn() -> F,
    ) -> Result<(S, SemaphorePermit<'_>), i32> {
        if !self.serial.load(Ordering::Relaxed) {
            let permit = self
                .permits
                .acquire()
                .await
                .expect("transfer permits never close");
            if !self.serial.load(Ordering::Relaxed) {
                let overlapping = self.permits.available_permits() < self.capacity - 1;
                match request().await {
                    Ok(stream) => return Ok((stream, permit)),
                    Err(OpenSftpError::Refused)
                        if overlapping || self.permits.available_permits() == 0 =>
                    {
                        // A server may allow only one data channel. Retry once after all
                        // permits are free; no SFTP request or local write has happened.
                        self.serial.store(true, Ordering::Relaxed);
                    }
                    Err(_) => return Err(UNAVAILABLE),
                }
            }
        }
        let permit = self
            .permits
            .acquire_many(self.capacity as u32)
            .await
            .expect("transfer permits never close");
        request()
            .await
            .map(|stream| (stream, permit))
            .map_err(|_| UNAVAILABLE)
    }
}

#[cfg(unix)]
fn file_destination_identity(
    file: Option<&std::fs::File>,
) -> Result<Option<FileIdentity>, Problem> {
    let metadata = file
        .and_then(|f| f.metadata().ok())
        .filter(|m| m.is_file())
        .ok_or(Problem::Invalid)?;
    Ok(Some((metadata.dev(), metadata.ino())))
}

#[cfg(windows)]
fn file_destination_identity(
    file: Option<&std::fs::File>,
) -> Result<Option<FileIdentity>, Problem> {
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

struct TransferActivity {
    started: Instant,
    last_progress_ms: AtomicU64,
}

impl TransferActivity {
    fn new(started: Instant) -> Arc<Self> {
        Arc::new(Self {
            started,
            last_progress_ms: AtomicU64::new(0),
        })
    }

    fn touch(&self) {
        let elapsed_ms = self.started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64;
        self.last_progress_ms.store(elapsed_ms, Ordering::Relaxed);
    }

    async fn wait_stalled(&self, idle_timeout: Duration, max_timeout: Duration) {
        let hard_deadline = self.started + max_timeout;
        loop {
            let observed_ms = self.last_progress_ms.load(Ordering::Relaxed);
            let idle_deadline =
                (self.started + Duration::from_millis(observed_ms) + idle_timeout).min(hard_deadline);
            if Instant::now() >= idle_deadline {
                return;
            }
            sleep_until(idle_deadline).await;
            if Instant::now() >= hard_deadline {
                return;
            }
            if self.last_progress_ms.load(Ordering::Relaxed) == observed_ms {
                return;
            }
        }
    }
}

struct ProgressStream<S> {
    inner: S,
    activity: Arc<TransferActivity>,
}

impl<S: AsyncRead + Unpin> AsyncRead for ProgressStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let res = Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(res, Poll::Ready(Ok(()))) && buf.filled().len() > before {
            self.activity.touch();
        }
        res
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for ProgressStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let res = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = res {
            if n > 0 {
                self.activity.touch();
            }
        }
        res
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

async fn run_channel_transfer<H: client::Handler>(
    handle: &client::Handle<H>,
    channels: &TransferChannels,
    job: SshTool,
    cancel: &Notify,
    report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let open_deadline = Instant::now() + TRANSFER_IDLE_TIMEOUT;
    let (stream, _permit) = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(open_deadline, channels.open(|| request_sftp(handle))) => result.map_err(|_| TIMED_OUT)??,
    };
    run_sftp_transfer(
        stream,
        job,
        cancel,
        TRANSFER_IDLE_TIMEOUT,
        TRANSFER_MAX_TIMEOUT,
        report,
    )
    .await
}

async fn run_files<H: client::Handler>(
    handle: &client::Handle<H>,
    job: SshTool,
    cancel: &Notify,
    report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let transfer = is_transfer(job.operation);
    let open_deadline =
        Instant::now() + if transfer { TRANSFER_IDLE_TIMEOUT } else { PAGE_TIMEOUT };
    let stream = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(open_deadline, open_sftp(handle)) => result.map_err(|_| TIMED_OUT)??,
    };
    if transfer {
        run_sftp_transfer(
            stream,
            job,
            cancel,
            TRANSFER_IDLE_TIMEOUT,
            TRANSFER_MAX_TIMEOUT,
            report,
        )
        .await
    } else {
        run_sftp_bounded(stream, job, cancel, open_deadline, report).await
    }
}

async fn run_sftp_bounded<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    job: SshTool,
    cancel: &Notify,
    deadline: Instant,
    mut report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let mut published = false;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => Err(CANCELLED),
        result = timeout_at(deadline, sftp::run(
            stream, job.operation, job.path, job.other, job.file, &mut report, &mut published,
        )) => result.unwrap_or(Err(TIMED_OUT)),
    };
    if published {
        Ok(Vec::new())
    } else {
        result
    }
}

async fn run_sftp_transfer<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    job: SshTool,
    cancel: &Notify,
    idle_timeout: Duration,
    max_timeout: Duration,
    mut report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let activity = TransferActivity::new(Instant::now());
    let progress_activity = activity.clone();
    let mut last_copied = 0u64;
    let mut tracked_report = move |copied: u64, total: Option<u64>| {
        if copied > last_copied {
            last_copied = copied;
            progress_activity.touch();
        }
        report(copied, total);
    };
    let metered_stream = ProgressStream {
        inner: stream,
        activity: activity.clone(),
    };
    let mut published = false;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => Err(CANCELLED),
        _ = activity.wait_stalled(idle_timeout, max_timeout) => Err(TIMED_OUT),
        result = sftp::run(
            metered_stream,
            job.operation,
            job.path,
            job.other,
            job.file,
            &mut tracked_report,
            &mut published,
        ) => result,
    };
    // If the server acknowledged the atomic publish, cancellation/timeout of
    // temporary-name cleanup cannot turn that committed upload into a failure.
    if published {
        Ok(Vec::new())
    } else {
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn agent_exec_has_its_own_cancelable_slot() {
        let slots = Slots::default();
        let tool = |id, operation| SshTool {
            id,
            operation,
            path: String::new(),
            other: String::new(),
            file: None,
        };
        slots.submit(tool(1, 4), None).unwrap();
        slots.submit(tool(2, agent_exec::OPERATION), None).unwrap();
        assert_eq!(
            slots.submit(tool(3, agent_exec::OPERATION), None),
            Err(Problem::Busy)
        );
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

    #[test]
    fn downloads_allow_concurrent_directory_browsing_sniffing_and_unrelated_ops() {
        let slots = Slots::default();
        let tool = |id, operation, path: &str| SshTool {
            id,
            operation,
            path: path.into(),
            other: String::new(),
            file: None,
        };
        // Start two concurrent downloads on DownloadA and DownloadB
        slots
            .submit(tool(1, 4, "/data/large-a.iso"), Some((1, 101)))
            .unwrap();
        slots
            .submit(tool(2, 4, "/data/large-b.iso"), Some((1, 102)))
            .unwrap();
        // Directory browse (op == 9) runs concurrently on Lane::Files!
        slots.submit(tool(3, 9, "/data"), None).unwrap();
        slots.release(3);
        // Sniffing another file (op == 10) into a distinct local file runs concurrently!
        slots
            .submit(tool(4, 10, "/etc/nginx/nginx.conf"), Some((1, 103)))
            .unwrap();
        slots.release(4);
        // Sniffing into the EXACT same local (dev, ino) destination is rejected as Busy.
        assert_eq!(
            slots.submit(tool(5, 10, "/etc/hosts"), Some((1, 101))),
            Err(Problem::Busy)
        );
        // Deleting the exact remote file currently being downloaded is rejected as Busy,
        // while deleting a different remote file is permitted.
        assert_eq!(
            slots.submit(tool(6, 6, "/data/large-a.iso"), None),
            Err(Problem::Busy)
        );
        slots.submit(tool(7, 6, "/tmp/other.log"), None).unwrap();
        slots.release(7);
        // Server ops (op == 20) run concurrently on Lane::Ops.
        slots.submit(tool(8, 20, "ps"), None).unwrap();
        // CWD probe (op == 23) and file tail/slice (op == 24) run concurrently in dedicated lanes
        // without blocking SFTP downloads, directory browsing, or Server Ops!
        slots.submit(tool(9, ops::CWD_PROBE, ""), None).unwrap();
        slots
            .submit(
                SshTool {
                    id: 10,
                    operation: ops::FILE_TAIL_SLICE,
                    path: "/var/log/syslog".into(),
                    other: "tail:4096".into(),
                    file: None,
                },
                None,
            )
            .unwrap();
    }

    #[tokio::test]
    async fn transfer_watchdog_renews_on_byte_progress_and_expires_when_stalled() {
        let activity = TransferActivity::new(Instant::now());
        let updater = activity.clone();
        let feeder = async move {
            for _ in 0..4 {
                tokio::time::sleep(Duration::from_millis(25)).await;
                updater.touch();
            }
        };
        let started = Instant::now();
        tokio::join!(
            feeder,
            activity.wait_stalled(Duration::from_millis(60), Duration::from_secs(5))
        );
        // Total runtime ~160ms (> single 60ms idle window), proving automatic renewal on progress.
        assert!(started.elapsed() >= Duration::from_millis(145));
    }

    #[test]
    fn uploads_run_on_dedicated_lanes_without_blocking_directory_browse_or_downloads() {
        let slots = Slots::default();
        let tool = |id, operation, path: &str| SshTool {
            id,
            operation,
            path: path.into(),
            other: String::new(),
            file: None,
        };
        // Fill all 4 dedicated upload lanes concurrently
        for (idx, name) in ["u1.bin", "u2.bin", "u3.bin", "u4.bin"].iter().enumerate() {
            slots
                .submit(tool((idx + 1) as i32, 5, &format!("/upload/{name}")), None)
                .unwrap();
        }
        // Directory browsing (`op == 9` and `op == 1`) on `Lane::Files` STILL runs immediately without blocking!
        slots.submit(tool(10, 9, "/upload"), None).unwrap();
        slots.release(10);
        slots.submit(tool(11, 2, "/upload/subdir"), None).unwrap();
        slots.release(11);

        // 4 concurrent downloads on `DownloadA..D` also run in parallel with the 4 uploads!
        for (idx, name) in ["d1.iso", "d2.iso", "d3.iso", "d4.iso"].iter().enumerate() {
            slots
                .submit(
                    tool((20 + idx) as i32, 4, &format!("/download/{name}")),
                    Some((1, (200 + idx) as u64)),
                )
                .unwrap();
        }
        assert_eq!(slots.transfer_count(), 8);

        // Mutating or downloading the EXACT same remote file currently being uploaded is rejected as Busy
        assert_eq!(
            slots.submit(tool(30, 6, "/upload/u1.bin"), None),
            Err(Problem::Busy)
        );
        assert_eq!(
            slots.submit(tool(31, 4, "/upload/u1.bin"), Some((1, 999))),
            Err(Problem::Busy)
        );
    }
}
