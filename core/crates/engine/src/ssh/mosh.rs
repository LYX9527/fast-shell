//! Bootstrap a detached Mosh server over the trusted SSH connection, then run the UDP client.

use super::{connection::NETWORK_LIMIT, trust::Handle, Wake};
use crate::{pty, pty_wake_pair, worker, writable_job, Core, EventKind, Failure, SessionId, Size};
use russh::{client, Channel, ChannelMsg};
use std::{net::IpAddr, process::Command, sync::Arc};
use tokio::time::{timeout_at, Instant};
use zeroize::Zeroizing;

const SERVER_COMMAND: &str = "/bin/sh -c 'PATH=\"$PATH:/usr/local/bin:/opt/homebrew/bin:/opt/local/bin:/home/linuxbrew/.linuxbrew/bin\"; export PATH; exec mosh-server new -s'";
const MAX_STDOUT: usize = 8 * 1024;
const MAX_STDERR: usize = 8 * 1024;
const KEY_LEN: usize = 22;
const FAILED: Failure = Failure::MoshBootstrap;

// No Debug or Display: never expose the session key or bootstrap text in logs or events.
pub(super) struct Bootstrap {
    port: u16,
    key: Zeroizing<[u8; KEY_LEN]>,
}

impl Bootstrap {
    fn parse(stdout: &[u8], exit_status: Option<u32>) -> Result<Self, Failure> {
        if exit_status != Some(0) || stdout.len() > MAX_STDOUT {
            return Err(FAILED);
        }
        let mut result = None;
        for line in stdout.split(|&byte| byte == b'\n') {
            let line = line.strip_suffix(b"\r").unwrap_or(line);
            let mut fields = line.split(|&byte| byte == b' ');
            if fields.next() != Some(&b"MOSH"[..]) || fields.next() != Some(&b"CONNECT"[..]) {
                continue;
            }
            if result.is_some() {
                return Err(FAILED);
            }
            let port = fields
                .next()
                .filter(|bytes| {
                    (1..=5).contains(&bytes.len()) && bytes.iter().all(u8::is_ascii_digit)
                })
                .and_then(|bytes| std::str::from_utf8(bytes).ok()?.parse::<u16>().ok())
                .filter(|&port| port != 0)
                .ok_or(FAILED)?;
            let key = fields.next().filter(|key| valid_key(key)).ok_or(FAILED)?;
            if fields.next().is_some() {
                return Err(FAILED);
            }
            let mut secret = Zeroizing::new([0; KEY_LEN]);
            secret.copy_from_slice(key);
            result = Some(Self { port, key: secret });
        }
        result.ok_or(FAILED)
    }

    fn configure_client(self, command: &mut Command, peer: IpAddr) {
        // The address is the direct SSH peer or a local resolution of the configured final host;
        // the server's output can supply only the port and session key.
        let key = std::str::from_utf8(&self.key[..]).expect("validated ASCII session key");
        command
            .arg(peer.to_string())
            .arg(self.port.to_string())
            .env("MOSH_KEY", key);
        // Command copies the key into the child environment and is dropped just after spawn.
    }
}

fn valid_key(key: &[u8]) -> bool {
    // A 128-bit key is standard base64 without the trailing two '=' characters.
    key.len() == KEY_LEN
        && key
            .iter()
            .all(|&byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'/'))
        && matches!(key[KEY_LEN - 1], b'A' | b'Q' | b'g' | b'w')
}

/// Resolve locally only for a routed SSH bootstrap; UDP is never sent through a jump.
pub(super) async fn resolve_udp_peer(host: &str) -> Result<IpAddr, Failure> {
    if let Ok(peer) = host.parse() {
        return Ok(peer);
    }
    let mut addresses = timeout_at(
        Instant::now() + NETWORK_LIMIT,
        tokio::net::lookup_host((host, 0)),
    )
    .await
    .map_err(|_| Failure::MoshClient)?
    .map_err(|_| Failure::MoshClient)?;
    addresses
        .next()
        .map(|address| address.ip())
        .ok_or(Failure::MoshClient)
}

pub(super) async fn read_bootstrap(handle: &Handle) -> Result<Bootstrap, Failure> {
    let deadline = Instant::now() + NETWORK_LIMIT;
    let result = timeout_at(deadline, async {
        let mut channel = handle.channel_open_session().await.map_err(|_| FAILED)?;
        collect(&mut channel, deadline).await
    })
    .await
    .map_err(|_| FAILED)?;
    if Instant::now() >= deadline {
        return Err(FAILED);
    }
    result
}

async fn collect(
    channel: &mut Channel<client::Msg>,
    deadline: Instant,
) -> Result<Bootstrap, Failure> {
    channel
        .exec(true, SERVER_COMMAND)
        .await
        .map_err(|_| FAILED)?;
    channel.eof().await.map_err(|_| FAILED)?;

    // Reserve the whole budget to avoid moving key-containing bytes during growth.
    let mut stdout = Zeroizing::new(Vec::with_capacity(MAX_STDOUT));
    let mut stderr_left = MAX_STDERR;
    let (mut accepted, mut eof, mut exit_status) = (false, false, None);
    loop {
        if Instant::now() >= deadline {
            return Err(FAILED);
        }
        match channel.wait().await {
            Some(ChannelMsg::Success) if !accepted => accepted = true,
            Some(ChannelMsg::Success | ChannelMsg::Failure | ChannelMsg::OpenFailure(_)) => {
                return Err(FAILED);
            }
            Some(ChannelMsg::Data { data }) if !eof && data.len() <= MAX_STDOUT - stdout.len() => {
                stdout.extend_from_slice(&data);
            }
            Some(ChannelMsg::ExtendedData { data, .. }) if !eof => {
                stderr_left = stderr_left.checked_sub(data.len()).ok_or(FAILED)?;
            }
            Some(ChannelMsg::Data { .. } | ChannelMsg::ExtendedData { .. }) => return Err(FAILED),
            Some(ChannelMsg::Eof) => eof = true,
            Some(ChannelMsg::ExitStatus {
                exit_status: status,
            }) if exit_status.is_none() => {
                exit_status = Some(status);
            }
            Some(ChannelMsg::ExitStatus { .. } | ChannelMsg::ExitSignal { .. }) => {
                return Err(FAILED)
            }
            // EOF may precede the exit status. Close proves the captured stdout is complete.
            Some(ChannelMsg::Close) if accepted => return Bootstrap::parse(&stdout, exit_status),
            Some(ChannelMsg::Close) | None => return Err(FAILED),
            _ => {}
        }
    }
}

pub(super) async fn handoff(
    core: &Arc<Core>,
    session: SessionId,
    ssh_wake: &Arc<Wake>,
    size: Size,
    executable: String,
    peer: IpAddr,
    bootstrap: Bootstrap,
) -> Result<(), EventKind> {
    let (sender, mut receiver) =
        pty_wake_pair().map_err(|_| EventKind::Failed(Failure::MoshClient))?;
    {
        let mut state = core.lock();
        let job = writable_job(&mut state, session).map_err(|_| EventKind::Cancelled)?;
        if !matches!(&job.wake, crate::Wake::Ssh(wake) if Arc::ptr_eq(wake, ssh_wake)) {
            return Err(EventKind::Failed(Failure::Internal));
        }
        job.challenge.clear();
        job.wake = crate::Wake::Local(sender);
    }
    // The session limit also bounds the blocking workers. Close/shutdown now wake the
    // local worker; it checks shared cancellation before and at the PTY launch gate.
    let worker_core = Arc::clone(core);
    match tokio::task::spawn_blocking(move || {
        let event = worker::run_mosh(&worker_core, session, size, &mut receiver, move || {
            let mut command = pty::mosh_client_command(&executable)?;
            bootstrap.configure_client(&mut command, peer);
            Ok(command)
        });
        // Keep the receiving end open until the final event retires the job.
        (event, receiver)
    })
    .await
    {
        Ok((event, receiver)) => {
            core.finish(session, event);
            drop(receiver);
        }
        Err(_) => return Err(EventKind::Failed(Failure::Internal)),
    }
    Ok(())
}
