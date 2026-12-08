//! Opaque event batches and their borrowed C representations.

use super::{code, guard, key_error_offset, use_engine, FsEngine, INVALID, OK};
use fastshell_engine::{Batch, EventKind, Failure, SshPrompt};
use std::{ptr, time::Duration};

const TIMEOUT: i32 = 1;

#[repr(C)]
pub struct FsBatch {
    _opaque: [u8; 0],
}

#[repr(C)]
pub struct FsEvent {
    session: u64,
    kind: i32,
    value: i32,
    signal: i32,
    hop: i32,
    bytes: *const u8,
    length: usize,
}

#[no_mangle]
pub unsafe extern "C" fn fs_wait_batch(
    engine: *mut FsEngine,
    max_bytes: u32,
    timeout_ms: u32,
    out: *mut *mut FsBatch,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller provides writable output and a live or null handle.
    unsafe {
        out.write(ptr::null_mut());
        if timeout_ms > 60_000 {
            return INVALID;
        }
        use_engine(engine, |engine| {
            match engine.wait_batch(max_bytes as usize, Duration::from_millis(timeout_ms.into())) {
                Ok(Some(batch)) => {
                    out.write(Box::into_raw(Box::new(batch)).cast());
                    OK
                }
                Ok(None) => TIMEOUT,
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_batch_count(batch: *const FsBatch) -> usize {
    // SAFETY: a non-null batch is live until its one release.
    unsafe { batch.cast::<Batch>().as_ref() }.map_or(0, |batch| batch.events().len())
}

#[no_mangle]
pub unsafe extern "C" fn fs_batch_at(
    batch: *const FsBatch,
    index: usize,
    out: *mut FsEvent,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: a non-null batch is live until its one release.
    let Some(event) =
        (unsafe { batch.cast::<Batch>().as_ref() }).and_then(|batch| batch.events().get(index))
    else {
        return INVALID;
    };
    let mut view = FsEvent {
        session: event.session,
        kind: 0,
        value: 0,
        signal: 0,
        hop: -1,
        bytes: ptr::null(),
        length: 0,
    };
    view.kind = match &event.kind {
        EventKind::Started => 1,
        EventKind::Output(bytes) => {
            view.bytes = bytes.as_ptr();
            view.length = bytes.len();
            2
        }
        EventKind::InputReady => 3,
        EventKind::Exited { code, signal } => {
            view.value = code.unwrap_or(-1);
            view.signal = signal.unwrap_or(0);
            4
        }
        EventKind::Cancelled => 5,
        EventKind::Failed(failure) => {
            view.value = match failure {
                Failure::Start => 1,
                Failure::Read => 2,
                Failure::Write => 3,
                Failure::Resize => 4,
                Failure::OutputStalled => 5,
                Failure::DrainTimedOut => 6,
                Failure::Internal => 7,
                Failure::SshConnect => 8,
                Failure::SshHostRejected => 9,
                Failure::SshPromptExpired => 10,
                Failure::SshAuthRejected => 11,
                Failure::SshShellRejected => 12,
                Failure::SshTransportLost => 13,
                Failure::SshHostChanged => 14,
                Failure::SshAlgorithm => 15,
                Failure::SshKey(error) => 16 + key_error_offset(*error),
                Failure::SshAgentUnavailable => 20,
                Failure::MoshBootstrap => 21,
                Failure::MoshClient => 22,
            };
            6
        }
        EventKind::SshChallenge { id, hop, prompt, bytes } => {
            view.value = *id;
            view.hop = i32::from(*hop);
            view.signal = match prompt {
                SshPrompt::HostKey => 1,
                SshPrompt::Password => 2,
                SshPrompt::PrivateKey => 3,
                SshPrompt::KeyboardInteractive => 4,
                SshPrompt::Agent => 5,
            };
            if !bytes.is_empty() {
                view.bytes = bytes.as_ptr();
                view.length = bytes.len();
            }
            7
        }
        EventKind::SshToolResult { id, status, bytes } => {
            view.value = *id;
            view.signal = *status;
            if !bytes.is_empty() {
                view.bytes = bytes.as_ptr();
                view.length = bytes.len();
            }
            8
        }
        EventKind::SshToolProgress { id, total_known, bytes } => {
            view.value = *id;
            view.signal = i32::from(*total_known);
            view.bytes = bytes.as_ptr();
            view.length = bytes.len();
            9
        }
    };
    // SAFETY: caller supplies aligned output storage; payload borrows the batch.
    unsafe {
        out.write(view);
    }
    OK
}

#[no_mangle]
pub unsafe extern "C" fn fs_release_batch(batch: *mut FsBatch) {
    if !batch.is_null() {
        // SAFETY: ownership was transferred by fs_wait_batch and may be returned once.
        let _ = guard(None, || {
            drop(unsafe { Box::from_raw(batch.cast::<Batch>()) });
            OK
        });
    }
}
