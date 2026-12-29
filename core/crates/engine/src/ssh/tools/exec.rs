use super::sftp_lanes::{
    close_retained, open_sftp, run_channel_transfer, run_files, run_page, with_idle_cursor,
};
use super::{
    agent_exec, docker, ops, Lane, Slots, CANCELLED, DOCKER_TIMEOUT, MALFORMED, PAGE_TIMEOUT,
    PROBE_TIMEOUT, REFUSED, REJECTED, TIMED_OUT, UNAVAILABLE,
};
use crate::ssh::{facts, metrics, Core, EventKind, SessionId, Wake};
use crate::{writable_job, MIN_BATCH};
use russh::{client, Channel, ChannelMsg};
use std::time::Duration;
use tokio::{
    sync::Notify,
    time::{sleep_until, Instant},
};

pub(in crate::ssh) async fn serve<H: client::Handler>(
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
            Lane::Ops if job.operation == ops::SYSTEMD_OPS => {
                match ops::parse_systemd_request(&job) {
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
                }
            }
            Lane::Ops if job.operation == ops::CRONTAB_OPS => {
                match ops::parse_crontab_request(&job) {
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
                }
            }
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
            Lane::Ops if job.operation == ops::NET_DIAG => match ops::parse_net_diag_request(&job)
            {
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

pub(super) struct CloseChannelOnDrop(pub(super) Option<Channel<client::Msg>>);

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
