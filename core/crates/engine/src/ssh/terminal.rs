//! PTY startup, terminal I/O and exit reporting for the final hop.

use super::{
    connection::{net, NETWORK_LIMIT},
    tools,
    trust::Handle,
    Wake, OUTPUT_LIMIT,
};
use crate::{
    writable_job, Core, EventKind, Failure, SessionId, Size, MAX_INPUT, MAX_WRITE, READ_CHUNK,
};
use russh::{client, Channel, ChannelMsg, Sig};
use std::sync::Arc;
use tokio::time::timeout;

pub(super) async fn run_shell(
    core: &Core,
    session: SessionId,
    wake: &Wake,
    handle: Handle,
    initial: Size,
    agent_forwarding: bool,
) -> Result<EventKind, Failure> {
    let mut channel = net(handle.channel_open_session(), Failure::SshShellRejected).await?;
    let mut early_output = Vec::new();
    request_pty(core, session, &mut channel, initial, &mut early_output).await?;
    #[cfg(unix)]
    let _agent_guard = if agent_forwarding {
        try_enable_agent_forwarding(wake, &mut channel, &mut early_output).await?
    } else {
        None
    };
    #[cfg(not(unix))]
    let _ = agent_forwarding;
    net(channel.request_shell(true), Failure::SshShellRejected).await?;
    confirm_request(&mut channel, &mut early_output).await?;
    let handle = Arc::new(handle);
    let _forwards = wake.forwards.enable(&handle);
    let _docker = wake.docker.enable(&handle);
    core.started(session);
    output(core, session, wake, &early_output).await?;
    let (mut read, write) = channel.split();
    tokio::select! {
        result = read_output(core, session, wake, &mut read) => result,
        result = write_input(core, session, wake, &write) => result,
        _ = tools::serve(core, session, wake, &handle) => Err(Failure::SshTransportLost),
    }
}

#[cfg(unix)]
async fn try_enable_agent_forwarding<'a>(
    wake: &'a Wake,
    channel: &mut Channel<client::Msg>,
    early_output: &mut Vec<u8>,
) -> Result<Option<super::trust::AgentForwardGuard<'a>>, Failure> {
    // SAFETY: geteuid has no arguments or memory preconditions.
    let uid = unsafe { libc::geteuid() };
    let Ok(Ok(Some(socket))) = timeout(
        NETWORK_LIMIT,
        tokio::task::spawn_blocking(move || super::auth::trusted_agent_path(String::new(), uid)),
    )
    .await
    else {
        return Ok(None);
    };
    if net(channel.agent_forward(true), Failure::SshShellRejected)
        .await
        .is_err()
    {
        return Ok(None);
    }
    if confirm_optional_request(channel, early_output).await? {
        Ok(Some(wake.agent_forward.enable(socket, uid)))
    } else {
        // Server declined auth-agent-req@openssh.com; cleanly no-op without failing shell startup.
        Ok(None)
    }
}

#[cfg(unix)]
async fn confirm_optional_request(
    channel: &mut Channel<client::Msg>,
    early_output: &mut Vec<u8>,
) -> Result<bool, Failure> {
    const STARTUP_LIMIT: usize = 32 * 1024;
    timeout(NETWORK_LIMIT, async {
        loop {
            match channel.wait().await {
                Some(ChannelMsg::Success) => return Ok(true),
                Some(ChannelMsg::Failure) => return Ok(false),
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

pub(super) async fn request_pty(
    core: &Core,
    session: SessionId,
    channel: &mut Channel<client::Msg>,
    initial: Size,
    early_output: &mut Vec<u8>,
) -> Result<(), Failure> {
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
    confirm_request(channel, early_output).await
}

pub(super) async fn confirm_request(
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

pub(super) async fn output(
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

pub(super) async fn read_output(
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

pub(super) async fn write_input(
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

#[cfg(unix)]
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

#[cfg(windows)]
fn signal_number(signal: Sig) -> i32 {
    match signal {
        Sig::HUP => 1,
        Sig::INT => 2,
        Sig::QUIT => 3,
        Sig::ILL => 4,
        Sig::ABRT => 6,
        Sig::FPE => 8,
        Sig::KILL => 9,
        Sig::USR1 => 10,
        Sig::SEGV => 11,
        Sig::Custom(name) if name == "USR2" => 12,
        Sig::PIPE => 13,
        Sig::ALRM => 14,
        Sig::TERM => 15,
        _ => -1,
    }
}
