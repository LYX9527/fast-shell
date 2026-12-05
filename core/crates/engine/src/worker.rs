use std::io::{self, Read};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::{net::UnixStream, process::ExitStatusExt};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::{
    pty::Pty, Core, EventKind, Failure, SessionId, Size, MAX_INPUT, MAX_WRITE, READ_CHUNK,
};

const CHECK_CHILD_MS: libc::c_int = 200;
const OUTPUT_TIMEOUT: Duration = Duration::from_secs(8);
const DRAIN_IDLE: Duration = Duration::from_millis(400);
const DRAIN_MAX: Duration = Duration::from_secs(3);

pub(crate) fn run(
    core: Arc<Core>,
    session: SessionId,
    size: Size,
    mut wake: UnixStream,
    command: impl FnOnce() -> io::Result<Command>,
) {
    let result = outcome(&core, session, size, &mut wake, command, Failure::Start);
    core.finish(session, result);
}

#[cfg(feature = "ssh")]
pub(crate) fn run_mosh(
    core: &Core,
    session: SessionId,
    size: Size,
    wake: &mut UnixStream,
    command: impl FnOnce() -> io::Result<Command>,
) -> EventKind {
    match outcome(core, session, size, wake, command, Failure::MoshClient) {
        EventKind::Exited { code, signal } if code != Some(0) || signal.is_some() => {
            EventKind::Failed(Failure::MoshClient)
        }
        event => event,
    }
}

fn outcome(
    core: &Core,
    session: SessionId,
    size: Size,
    wake: &mut UnixStream,
    command: impl FnOnce() -> io::Result<Command>,
    start_failure: Failure,
) -> EventKind {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let Some(plan) = interests(core, session) else {
            return Ok(EventKind::Cancelled);
        };
        let command = command().map_err(|_| start_failure)?;
        let pty = Pty::spawn(command, plan.size.unwrap_or(size), || {
            let state = core.lock();
            !state.shutdown && state.jobs.get(&session).is_some_and(|job| !job.closing)
        })
        .map_err(|_| start_failure)?;
        let Some(pty) = pty else {
            return Ok(EventKind::Cancelled);
        };
        core.started(session);
        pump(core, session, pty, wake)
    }));
    // PTY and child are already closed and reaped before the final event becomes visible.
    match result {
        Ok(Ok(event)) => event,
        Ok(Err(reason)) => EventKind::Failed(reason),
        Err(_) => EventKind::Failed(Failure::Internal),
    }
}

struct Interests {
    size: Option<Size>,
    credit: usize,
    input_queued: bool,
}

fn interests(core: &Core, session: SessionId) -> Option<Interests> {
    let mut state = core.lock();
    if state.shutdown {
        return None;
    }
    let job = state.jobs.get_mut(&session)?;
    if job.closing {
        return None;
    }
    Some(Interests {
        size: job.pending_size.take(),
        credit: job.output_credit(),
        input_queued: job.accepting_input && !job.input.is_empty(),
    })
}

fn stop_input(core: &Core, session: SessionId) {
    let mut state = core.lock();
    if let Some(job) = state.jobs.get_mut(&session) {
        job.accepting_input = false;
        job.input.clear();
    }
}

fn flush_input(core: &Core, session: SessionId, pty: &Pty) -> Result<(), Failure> {
    let mut state = core.lock();
    if state.shutdown {
        return Ok(());
    }
    let job = state.jobs.get_mut(&session).expect("worker owns slot");
    if job.closing || job.input.is_empty() {
        return Ok(());
    }
    let input = job.input.as_slices().0;
    match pty.write(&input[..input.len().min(READ_CHUNK)]) {
        Ok(n) => {
            job.input.drain(..n);
        }
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
            ) =>
        {
            return Ok(())
        }
        Err(error) if matches!(error.raw_os_error(), Some(libc::EIO | libc::EPIPE)) => {
            job.accepting_input = false;
            job.input.clear();
            return Ok(());
        }
        Err(_) => return Err(Failure::Write),
    }
    if job.needs_writable && MAX_INPUT - job.input.len() >= MAX_WRITE {
        job.needs_writable = false;
        if !job.writable_queued {
            job.writable_queued = true;
            core.push(&mut state, session, EventKind::InputReady);
        }
    }
    Ok(())
}

fn poll_once(
    wake: RawFd,
    pty: RawFd,
    interest: libc::c_short,
) -> io::Result<(bool, libc::c_short)> {
    let mut fds = [
        libc::pollfd {
            fd: wake,
            events: libc::POLLIN,
            revents: 0,
        },
        libc::pollfd {
            fd: if interest == 0 { -1 } else { pty },
            events: interest,
            revents: 0,
        },
    ];
    // SAFETY: the array is writable for the given length, descriptors are borrowed by the worker.
    let rc = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, CHECK_CHILD_MS) };
    if rc == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok((fds[0].revents != 0, fds[1].revents))
}

fn pump(
    core: &Core,
    session: SessionId,
    mut pty: Pty,
    wake: &mut UnixStream,
) -> Result<EventKind, Failure> {
    let mut bytes = [0u8; READ_CHUNK];
    let mut eof = false;
    let mut exit = None;
    let mut idle_since: Option<Instant> = None;
    let mut drain_since: Option<Instant> = None;
    let mut blocked_at = None;
    loop {
        let Some(plan) = interests(core, session) else {
            return Ok(EventKind::Cancelled);
        };
        if exit.is_none() {
            if let Some(status) = pty.try_wait().map_err(|_| Failure::Read)? {
                exit = Some(status);
                stop_input(core, session);
            }
        }
        if let Some(status) = exit {
            if eof {
                return Ok(exit_event(status));
            }
        } else if !eof {
            if let Some(size) = plan.size {
                pty.resize(size).map_err(|_| Failure::Resize)?;
            }
        }
        if !eof && plan.credit == 0 {
            idle_since = None;
            drain_since = None;
            if blocked_at.get_or_insert_with(Instant::now).elapsed() >= OUTPUT_TIMEOUT {
                return Err(Failure::OutputStalled);
            }
        } else {
            blocked_at = None;
        }
        let readable = !eof && plan.credit > 0;
        let writable = !eof && exit.is_none() && plan.input_queued;
        let requested =
            (if readable { libc::POLLIN } else { 0 }) | (if writable { libc::POLLOUT } else { 0 });
        let (notified, readiness) = match poll_once(wake.as_raw_fd(), pty.fd(), requested) {
            Ok(result) => result,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return Err(Failure::Read),
        };
        if notified {
            let _ = wake.read(&mut [0u8; 256]);
        }
        if readiness & libc::POLLNVAL != 0 {
            return Err(Failure::Read);
        }
        let tty_hangup = readiness & (libc::POLLHUP | libc::POLLERR) != 0;
        if readable && (readiness & libc::POLLIN != 0 || tty_hangup) {
            let capacity = plan.credit.min(bytes.len());
            match pty.read(&mut bytes[..capacity]) {
                Ok(0) => {
                    eof = true;
                    stop_input(core, session);
                }
                Ok(count) => {
                    idle_since = None;
                    core.output(session, &bytes[..count]);
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock && tty_hangup => {
                    eof = true;
                    stop_input(core, session);
                }
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                    ) => {}
                Err(_) => return Err(Failure::Read),
            }
        }
        if !eof && writable && readiness & libc::POLLOUT != 0 {
            flush_input(core, session, &pty)?;
        }
        if !eof && writable && tty_hangup {
            stop_input(core, session);
        }
        if let Some(status) = exit {
            if eof {
                return Ok(exit_event(status));
            }
            if readable {
                // An exhausted consumer is not evidence that the kernel's PTY is drained.
                if readiness == 0
                    && idle_since.get_or_insert_with(Instant::now).elapsed() >= DRAIN_IDLE
                {
                    return Ok(exit_event(status));
                }
                if drain_since.get_or_insert_with(Instant::now).elapsed() >= DRAIN_MAX {
                    return Err(Failure::DrainTimedOut);
                }
            }
        }
    }
}

fn exit_event(status: std::process::ExitStatus) -> EventKind {
    EventKind::Exited {
        code: status.code(),
        signal: status.signal(),
    }
}
