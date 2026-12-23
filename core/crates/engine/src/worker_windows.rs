//! Windows ConPTY worker loop matching Unix credit backpressure and lifecycle semantics.
use std::io;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::{
    pty::{Pty, WakeReceiver},
    Core, EventKind, Failure, SessionId, Size, MAX_INPUT, MAX_WRITE, READ_CHUNK,
};

const POLL_SLICE: Duration = Duration::from_millis(12);
const OUTPUT_TIMEOUT: Duration = Duration::from_secs(8);
const DRAIN_IDLE: Duration = Duration::from_millis(400);
const DRAIN_MAX: Duration = Duration::from_secs(3);

pub(crate) fn run(
    core: Arc<Core>,
    session: SessionId,
    size: Size,
    mut wake: WakeReceiver,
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
    wake: &mut WakeReceiver,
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
    wake: &mut WakeReceiver,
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

fn flush_input(core: &Core, session: SessionId, pty: &mut Pty) -> Result<(), Failure> {
    let chunk: Vec<u8> = {
        let state = core.lock();
        if state.shutdown {
            return Ok(());
        }
        let job = state.jobs.get(&session).expect("worker owns slot");
        if job.closing || job.input.is_empty() {
            return Ok(());
        }
        let slice = job.input.as_slices().0;
        slice[..slice.len().min(READ_CHUNK)].to_vec()
    };
    let written = match pty.write(&chunk) {
        Ok(n) => n,
        Err(e) if e.kind() == io::ErrorKind::BrokenPipe || e.raw_os_error() == Some(109) || e.raw_os_error() == Some(232) => {
            stop_input(core, session);
            return Ok(());
        }
        Err(_) => return Err(Failure::Write),
    };
    let mut state = core.lock();
    if state.shutdown {
        return Ok(());
    }
    if let Some(job) = state.jobs.get_mut(&session) {
        let drain_len = written.min(job.input.len());
        job.input.drain(..drain_len);
        if job.needs_writable && MAX_INPUT - job.input.len() >= MAX_WRITE {
            job.needs_writable = false;
            if !job.writable_queued {
                job.writable_queued = true;
                core.push(&mut state, session, EventKind::InputReady);
            }
        }
    }
    Ok(())
}

fn pump(
    core: &Core,
    session: SessionId,
    mut pty: Pty,
    wake: &mut WakeReceiver,
) -> Result<EventKind, Failure> {
    let mut bytes = [0u8; READ_CHUNK];
    let mut eof = false;
    let mut exit: Option<i32> = None;
    let mut idle_since: Option<Instant> = None;
    let mut drain_since: Option<Instant> = None;
    let mut blocked_at: Option<Instant> = None;

    loop {
        let Some(plan) = interests(core, session) else {
            return Ok(EventKind::Cancelled);
        };
        if exit.is_none() {
            if let Some(code) = pty.try_wait().map_err(|_| Failure::Read)? {
                exit = Some(code);
                stop_input(core, session);
            }
        }
        if let Some(code) = exit {
            if eof {
                return Ok(EventKind::Exited {
                    code: Some(code),
                    signal: None,
                });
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

        let mut did_work = false;
        if !eof && exit.is_none() && plan.input_queued {
            flush_input(core, session, &mut pty)?;
            did_work = true;
        }

        if !eof && plan.credit > 0 {
            match pty.available_bytes() {
                Ok(None) => {
                    eof = true;
                    stop_input(core, session);
                }
                Ok(Some(avail)) if avail > 0 => {
                    let cap = plan.credit.min(bytes.len()).min(avail);
                    match pty.read(&mut bytes[..cap]) {
                        Ok(0) => {
                            eof = true;
                            stop_input(core, session);
                        }
                        Ok(n) => {
                            idle_since = None;
                            did_work = true;
                            core.output(session, &bytes[..n]);
                        }
                        Err(_) => return Err(Failure::Read),
                    }
                }
                Ok(Some(_)) => {}
                Err(_) => return Err(Failure::Read),
            }
        }

        if let Some(code) = exit {
            if eof {
                return Ok(EventKind::Exited {
                    code: Some(code),
                    signal: None,
                });
            }
            if plan.credit > 0 {
                if !did_work && idle_since.get_or_insert_with(Instant::now).elapsed() >= DRAIN_IDLE
                {
                    return Ok(EventKind::Exited {
                        code: Some(code),
                        signal: None,
                    });
                }
                if drain_since.get_or_insert_with(Instant::now).elapsed() >= DRAIN_MAX {
                    return Err(Failure::DrainTimedOut);
                }
            }
        }

        if !did_work {
            let _ = wake.recv_timeout(POLL_SLICE);
            while wake.try_recv().is_ok() {}
        }
    }
}
