#![deny(unsafe_op_in_unsafe_fn)]
#![allow(clippy::missing_safety_doc)] // Pointer and concurrency contracts live in fastshell_core.h.

use fastshell_engine::{
    Batch, Engine, EventKind, ExternalTerminal, Failure, Problem, Size, SshAuth, SshEndpoint,
    SshKeyError, SshPrompt, SshTool, MAX_KEY_PASSPHRASE, MAX_PRIVATE_KEY, MAX_SSH_AGENT_PATH,
    MAX_SSH_AUTH_PAYLOAD, MAX_WRITE,
};
use std::os::fd::BorrowedFd;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::{ptr, slice, time::Duration};

const ABI_VERSION: u32 = 7;
const OK: i32 = 0;
const TIMEOUT: i32 = 1;
const INVALID: i32 = 2;
const INTERNAL: i32 = 9;

#[repr(C)]
pub struct FsEngine {
    _opaque: [u8; 0],
}
#[repr(C)]
pub struct FsBatch {
    _opaque: [u8; 0],
}

#[repr(C)]
pub struct FsSize {
    rows: u16,
    cols: u16,
    pixel_width: u16,
    pixel_height: u16,
}

impl From<FsSize> for Size {
    fn from(value: FsSize) -> Self {
        Self {
            rows: value.rows,
            cols: value.cols,
            pixel_width: value.pixel_width,
            pixel_height: value.pixel_height,
        }
    }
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

fn code(problem: Problem) -> i32 {
    match problem {
        Problem::Invalid => INVALID,
        Problem::Closed => 3,
        Problem::NotFound => 4,
        Problem::Limit => 5,
        Problem::WouldBlock => 6,
        Problem::Busy => 7,
        Problem::System => 8,
        Problem::Unavailable => 10,
        Problem::SshKey(error) => 11 + key_error_offset(error),
    }
}

fn key_error_offset(error: SshKeyError) -> i32 {
    match error {
        SshKeyError::Invalid => 0,
        SshKeyError::Unsupported => 1,
        SshKeyError::PassphraseRequired => 2,
        SshKeyError::DecryptFailed => 3,
    }
}

fn guard(engine: Option<&Engine>, f: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| {
        if let Some(engine) = engine {
            let _ = catch_unwind(AssertUnwindSafe(|| engine.shutdown()));
        }
        INTERNAL
    })
}

unsafe fn use_engine(handle: *mut FsEngine, f: impl FnOnce(&Engine) -> i32) -> i32 {
    // SAFETY: C callers lend a live handle and serialize destruction after the last call.
    let Some(engine) = (unsafe { handle.cast::<Engine>().as_ref() }) else {
        return INVALID;
    };
    guard(Some(engine), || f(engine))
}

#[no_mangle]
pub extern "C" fn fs_abi_version() -> u32 {
    ABI_VERSION
}

#[no_mangle]
pub unsafe extern "C" fn fs_engine_create(version: u32, out: *mut *mut FsEngine) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller provides writable, properly aligned output storage.
    unsafe {
        out.write(ptr::null_mut());
    }
    if version != ABI_VERSION {
        return INVALID;
    }
    guard(None, || {
        let engine = Box::into_raw(Box::<Engine>::default()).cast();
        // SAFETY: same output storage; engine is transferred to the caller.
        unsafe {
            out.write(engine);
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_local(engine: *mut FsEngine, size: FsSize, out: *mut u64) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller provides writable output and a live or null handle.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| match engine.open_local(size.into()) {
            Ok(session) => {
                out.write(session);
                OK
            }
            Err(problem) => code(problem),
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_local_integrated_bash(
    engine: *mut FsEngine, size: FsSize, token: *const u8, token_len: usize, out: *mut u64,
) -> i32 {
    if out.is_null() { return INVALID; }
    // SAFETY: caller supplies a readable nonce, writable output and a live or null handle.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            let Ok(token) = copy_utf8(token, token_len, 32) else { return INVALID; };
            match engine.open_local_integrated_bash(size.into(), token) {
                Ok(id) => { out.write(id); OK }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_local_with_shell(
    engine: *mut FsEngine,
    size: FsSize,
    shell: *const u8,
    shell_len: usize,
    out: *mut u64,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller supplies a live handle, readable UTF-8 bytes and writable output.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            let Ok(shell) = copy_utf8(shell, shell_len, 4096) else {
                return INVALID;
            };
            match engine.open_local_with_shell(size.into(), shell) {
                Ok(session) => {
                    out.write(session);
                    OK
                }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_external(
    engine: *mut FsEngine,
    size: FsSize,
    kind: i32,
    executable: *const u8,
    executable_len: usize,
    target: *const u8,
    target_len: usize,
    user: *const u8,
    user_len: usize,
    number: u32,
    out: *mut u64,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller supplies a live handle, readable UTF-8 inputs and writable output.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            let (Ok(executable), Ok(target), Ok(user)) = (
                copy_utf8(executable, executable_len, 4096),
                copy_utf8(target, target_len, 264),
                copy_utf8(user, user_len, 64),
            ) else {
                return INVALID;
            };
            let terminal = match kind {
                1 if user.is_empty() && (1..=u16::MAX as u32).contains(&number) => {
                    ExternalTerminal::Telnet {
                        host: target,
                        port: number as u16,
                    }
                }
                2 if user.is_empty() => ExternalTerminal::Serial { device: target, baud: number },
                3 if number == 0 => ExternalTerminal::Mosh { host: target, user },
                _ => return INVALID,
            };
            match engine.open_external(size.into(), executable, terminal) {
                Ok(session) => {
                    out.write(session);
                    OK
                }
                Err(problem) => code(problem),
            }
        })
    }
}

/// Nonzero only in a build that includes the patched SSH transport.
#[no_mangle]
pub extern "C" fn fs_ssh_available() -> i32 {
    i32::from(cfg!(feature = "ssh"))
}

unsafe fn copy_utf8(bytes: *const u8, length: usize, limit: usize) -> Result<String, i32> {
    if length > limit || (length > 0 && bytes.is_null()) {
        return Err(INVALID);
    }
    if length == 0 {
        return Ok(String::new());
    }
    // SAFETY: caller lends initialized storage for the validated length until return.
    let bytes = unsafe { slice::from_raw_parts(bytes, length) };
    std::str::from_utf8(bytes)
        .map(str::to_owned)
        .map_err(|_| INVALID)
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_ssh(
    engine: *mut FsEngine,
    size: FsSize,
    host: *const u8,
    host_len: usize,
    port: u16,
    user: *const u8,
    user_len: usize,
    out: *mut u64,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller supplies live buffers and writable output per the C contract.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            let Ok(host) = copy_utf8(host, host_len, 253) else {
                return INVALID;
            };
            let Ok(user) = copy_utf8(user, user_len, 255) else {
                return INVALID;
            };
            if host.is_empty() || user.is_empty() || port == 0 {
                return INVALID;
            }
            match engine.open_ssh(host, port, user, size.into()) {
                Ok(session) => {
                    out.write(session);
                    OK
                }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_mosh(
    engine: *mut FsEngine,
    size: FsSize,
    host: *const u8,
    host_len: usize,
    port: u16,
    user: *const u8,
    user_len: usize,
    auth: i32,
    client: *const u8,
    client_len: usize,
    out: *mut u64,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller lends live buffers and writable output per the C contract.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            if !cfg!(feature = "ssh") {
                return code(Problem::Unavailable);
            }
            let auth = match auth {
                0 => SshAuth::Password,
                1 => SshAuth::Agent,
                2 => SshAuth::KeyboardInteractive,
                _ => return INVALID,
            };
            let (Ok(host), Ok(user), Ok(client)) = (
                copy_utf8(host, host_len, 253),
                copy_utf8(user, user_len, 255),
                copy_utf8(client, client_len, 4096),
            ) else {
                return INVALID;
            };
            let endpoint = SshEndpoint {
                host,
                port,
                user,
                auth,
            };
            match engine.open_mosh(endpoint, client, size.into()) {
                Ok(session) => {
                    out.write(session);
                    OK
                }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_mosh_route(
    engine: *mut FsEngine, size: FsSize, route: *const u8, length: usize,
    client: *const u8, client_len: usize, out: *mut u64,
) -> i32 {
    if out.is_null() { return INVALID; }
    // SAFETY: caller lends live route/client buffers and output storage for this call only.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            if !cfg!(feature = "ssh") { return code(Problem::Unavailable); }
            let (Ok(text), Ok(client)) = (copy_utf8(route, length, 4 * 520), copy_utf8(client, client_len, 4096))
            else { return INVALID; };
            let Ok(endpoints) = parse_ssh_route(&text) else { return INVALID; };
            match engine.open_mosh_route(endpoints, client, size.into()) {
                Ok(id) => { out.write(id); OK }
                Err(problem) => code(problem),
            }
        })
    }
}

fn parse_ssh_route(text: &str) -> Result<Vec<SshEndpoint>, i32> {
    let mut endpoints = Vec::new();
    for line in text.split('\n') {
        let mut fields = line.split('\t');
        let (Some(host), Some(port), Some(user)) = (fields.next(), fields.next(), fields.next())
        else { return Err(INVALID); };
        let auth = match fields.next() {
            None => SshAuth::Password,
            Some("key") => SshAuth::PrivateKey,
            Some("interactive") => SshAuth::KeyboardInteractive,
            Some("agent") => SshAuth::Agent,
            _ => return Err(INVALID),
        };
        let port = port.parse().map_err(|_| INVALID)?;
        if endpoints.len() == 4 || fields.next().is_some() { return Err(INVALID); }
        endpoints.push(SshEndpoint { host: host.to_owned(), port, user: user.to_owned(), auth });
    }
    Ok(endpoints)
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_ssh_route(
    engine: *mut FsEngine, size: FsSize, route: *const u8, length: usize, out: *mut u64,
) -> i32 {
    if out.is_null() { return INVALID; }
    // SAFETY: caller lends the route and output storage for this call only.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            let Ok(text) = copy_utf8(route, length, 4 * 520) else { return INVALID; };
            let Ok(endpoints) = parse_ssh_route(&text) else { return INVALID; };
            match engine.open_ssh_route(endpoints, size.into()) {
                Ok(id) => { out.write(id); OK }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_ssh_route_integrated_bash(
    engine: *mut FsEngine, size: FsSize, route: *const u8, length: usize,
    token: *const u8, token_len: usize, out: *mut u64,
) -> i32 {
    if out.is_null() { return INVALID; }
    // SAFETY: caller lends route, nonce, and writable output storage for this call.
    unsafe {
        out.write(0);
        use_engine(engine, |engine| {
            let Ok(text) = copy_utf8(route, length, 4 * 520) else { return INVALID; };
            let Ok(endpoints) = parse_ssh_route(&text) else { return INVALID; };
            let Ok(token) = copy_utf8(token, token_len, 32) else { return INVALID; };
            match engine.open_ssh_route_integrated_bash(endpoints, size.into(), token) {
                Ok(id) => { out.write(id); OK }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_open_docker(
    engine: *mut FsEngine, parent: u64, size: FsSize, interactive: i32,
    container: *const u8, container_len: usize, socket: *const u8, socket_len: usize,
    out: *mut u64,
) -> i32 {
    if out.is_null() { return INVALID; }
    // SAFETY: caller lends the byte buffers and output storage for this call only.
    unsafe {
        out.write(0);
        if !(0..=1).contains(&interactive) || container_len != 64 { return INVALID; }
        use_engine(engine, |engine| {
            let Ok(container) = copy_utf8(container, container_len, 64) else { return INVALID; };
            let Ok(socket) = copy_utf8(socket, socket_len, 8) else { return INVALID; };
            match engine.open_docker(parent, size.into(), interactive == 1, &container, &socket) {
                Ok(id) => { out.write(id); OK }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_tool(
    engine: *mut FsEngine, session: u64, id: i32, operation: i32,
    path: *const u8, path_len: usize, other: *const u8, other_len: usize, fd: i32,
) -> i32 {
    if id <= 0 || !(0..=16).contains(&operation) || (if matches!(operation, 4 | 5 | 10 | 11) { fd < 0 } else { fd != -1 })
        || (matches!(operation, 8 | 12) && (path_len != 0 || other_len != 0))
        || (operation == 9 && path_len != 0 && other_len != 0) {
        return INVALID;
    }
    // SAFETY: buffers and (for transfers only) the open FD are borrowed until return.
    unsafe {
        use_engine(engine, |engine| {
            let Ok(path) = copy_utf8(path, path_len, 4096) else { return INVALID; };
            let Ok(other) = copy_utf8(other, other_len, 4096) else { return INVALID; };
            let file = if fd >= 0 {
                let Ok(owned) = BorrowedFd::borrow_raw(fd).try_clone_to_owned() else { return code(Problem::System); };
                let file = std::fs::File::from(owned);
                if !file.metadata().is_ok_and(|m| m.is_file()) { return INVALID; }
                Some(file)
            } else { None };
            engine.ssh_tool(session, SshTool { id, operation, path, other, file }).map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_cancel_ssh_tool(engine: *mut FsEngine, session: u64, id: i32) -> i32 {
    if id <= 0 { return INVALID; }
    // SAFETY: caller lends a live handle as documented by the C ABI.
    unsafe { use_engine(engine, |engine| engine.cancel_ssh_tool(session, id).map_or_else(code, |_| OK)) }
}

#[repr(C)]
pub struct FsForwardStatus {
    connections: u32,
    last_error: i32,
    stopping: i32,
}

#[no_mangle]
pub unsafe extern "C" fn fs_start_forward(
    engine: *mut FsEngine, session: u64, id: i32, ipv6: i32, local_port: u16,
    host: *const u8, host_len: usize, remote_port: u16, bound: *mut u16,
) -> i32 {
    if bound.is_null() { return INVALID; }
    // SAFETY: caller provides live output storage and lends the host bytes during the call.
    unsafe {
        bound.write(0);
        if id <= 0 || !(0..=1).contains(&ipv6) || remote_port == 0 { return INVALID; }
        use_engine(engine, |engine| {
            let Ok(host) = copy_utf8(host, host_len, 253) else { return INVALID; };
            if host.is_empty() { return INVALID; }
            match engine.start_forward(session, id, ipv6 == 1, local_port, host, remote_port) {
                Ok(port) => { bound.write(port); OK }
                Err(problem) => code(problem),
            }
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_start_dynamic_forward(
    engine: *mut FsEngine, session: u64, id: i32, ipv6: i32, port: u16, bound: *mut u16,
) -> i32 {
    if bound.is_null() { return INVALID; }
    // SAFETY: caller lends a live handle and writable port storage.
    unsafe {
        bound.write(0);
        if id <= 0 || !(0..=1).contains(&ipv6) { return INVALID; }
        use_engine(engine, |engine| match engine.start_dynamic_forward(session, id, ipv6 == 1, port) {
            Ok(port) => { bound.write(port); OK }
            Err(problem) => code(problem),
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_start_remote_forward(
    engine: *mut FsEngine, session: u64, id: i32, ipv6: i32, port: u16, target: u16,
) -> i32 {
    if id <= 0 || !(0..=1).contains(&ipv6) || target == 0 { return INVALID; }
    // SAFETY: caller lends a live handle for this call.
    unsafe { use_engine(engine, |engine| engine.start_remote_forward(session, id, ipv6 == 1, port, target).map_or_else(code, |_| OK)) }
}

#[no_mangle]
pub unsafe extern "C" fn fs_stop_forward(engine: *mut FsEngine, session: u64, id: i32) -> i32 {
    if id <= 0 { return INVALID; }
    // SAFETY: caller lends a live handle for this call.
    unsafe { use_engine(engine, |engine| engine.stop_forward(session, id).map_or_else(code, |_| OK)) }
}

#[no_mangle]
pub unsafe extern "C" fn fs_forward_status(
    engine: *mut FsEngine, session: u64, id: i32, out: *mut FsForwardStatus,
) -> i32 {
    // SAFETY: same contract as the extended query; no extra port storage is requested.
    unsafe { fs_forward_status_with_port(engine, session, id, out, std::ptr::null_mut()) }
}

#[no_mangle]
pub unsafe extern "C" fn fs_forward_status_with_port(
    engine: *mut FsEngine, session: u64, id: i32, out: *mut FsForwardStatus, port: *mut u16,
) -> i32 {
    if out.is_null() { return INVALID; }
    // SAFETY: caller lends a live handle, writable status, and optional writable port.
    unsafe {
        if !port.is_null() { port.write(0); }
        out.write(FsForwardStatus { connections: 0, last_error: 0, stopping: 0 });
        if id <= 0 { return INVALID; }
        use_engine(engine, |engine| match engine.forward_status(session, id) {
            Ok(status) => {
                out.write(FsForwardStatus {
                    connections: status.connections,
                    last_error: status.last_error,
                    stopping: i32::from(status.stopping),
                });
                if !port.is_null() { port.write(status.listening_port); }
                OK
            }
            Err(problem) => code(problem),
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_approve_host(
    engine: *mut FsEngine,
    session: u64,
    challenge: i32,
) -> i32 {
    if challenge <= 0 {
        return INVALID;
    }
    // SAFETY: caller lends a live or null handle.
    unsafe {
        use_engine(engine, |engine| {
            engine
                .approve_host(session, challenge)
                .map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_password(
    engine: *mut FsEngine,
    session: u64,
    challenge: i32,
    bytes: *const u8,
    length: usize,
) -> i32 {
    if challenge <= 0 {
        return INVALID;
    }
    // SAFETY: caller lends initialized secret bytes until this call returns.
    unsafe {
        use_engine(engine, |engine| {
            let Ok(password) = copy_utf8(bytes, length, 4096) else {
                return INVALID;
            };
            engine
                .ssh_password(session, challenge, password)
                .map_or_else(code, |_| OK)
        })
    }
}

unsafe fn key_inputs<'a>(
    key: *const u8,
    length: usize,
    passphrase: *const u8,
    passphrase_length: usize,
) -> Option<(&'a [u8], &'a [u8])> {
    if !(1..=MAX_PRIVATE_KEY).contains(&length)
        || key.is_null()
        || passphrase_length > MAX_KEY_PASSPHRASE
        || (passphrase_length > 0 && passphrase.is_null())
    {
        return None;
    }
    // SAFETY: each nonempty buffer is borrowed from the caller for this call only.
    let passphrase = if passphrase_length == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(passphrase, passphrase_length) }
    };
    Some((unsafe { slice::from_raw_parts(key, length) }, passphrase))
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_keyboard_response(
    engine: *mut FsEngine,
    session: u64,
    challenge: i32,
    bytes: *const u8,
    length: usize,
) -> i32 {
    if challenge <= 0 || length > MAX_SSH_AUTH_PAYLOAD || (length != 0 && bytes.is_null()) {
        return INVALID;
    }
    // SAFETY: caller lends initialized secret bytes until return.
    let responses = if length == 0 { &[] } else { unsafe { slice::from_raw_parts(bytes, length) } };
    unsafe {
        use_engine(engine, |engine| {
            engine.ssh_keyboard_response(session, challenge, responses).map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_agent(
    engine: *mut FsEngine,
    session: u64,
    challenge: i32,
    path: *const u8,
    length: usize,
) -> i32 {
    if challenge <= 0 {
        return INVALID;
    }
    // SAFETY: caller lends the optional socket path and live engine for this call.
    unsafe {
        use_engine(engine, |engine| {
            let Ok(path) = copy_utf8(path, length, MAX_SSH_AGENT_PATH) else { return INVALID; };
            engine.ssh_agent(session, challenge, path).map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_private_key(
    engine: *mut FsEngine,
    session: u64,
    challenge: i32,
    key: *const u8,
    length: usize,
    passphrase: *const u8,
    passphrase_length: usize,
) -> i32 {
    if challenge <= 0 {
        return INVALID;
    }
    // SAFETY: caller lends a live or null handle and both buffers until return.
    unsafe {
        use_engine(engine, |engine| {
            let Some((key, passphrase)) = key_inputs(key, length, passphrase, passphrase_length) else {
                return INVALID;
            };
            engine.ssh_private_key(session, challenge, key, passphrase).map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_ssh_validate_private_key(
    key: *const u8,
    length: usize,
    passphrase: *const u8,
    passphrase_length: usize,
) -> i32 {
    guard(None, || {
        // SAFETY: caller lends both buffers until return.
        let Some((key, passphrase)) = (unsafe { key_inputs(key, length, passphrase, passphrase_length) }) else {
            return INVALID;
        };
        Engine::validate_ssh_private_key(key, passphrase).map_or_else(code, |_| OK)
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_write(
    engine: *mut FsEngine,
    session: u64,
    bytes: *const u8,
    length: usize,
) -> i32 {
    if length > MAX_WRITE || (length != 0 && bytes.is_null()) {
        return INVALID;
    }
    // SAFETY: for nonempty input the caller lends an initialized contiguous buffer until return.
    unsafe {
        use_engine(engine, |engine| {
            let bytes = if length == 0 {
                &[]
            } else {
                slice::from_raw_parts(bytes, length)
            };
            engine.write(session, bytes).map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_resize(engine: *mut FsEngine, session: u64, size: FsSize) -> i32 {
    // SAFETY: caller lends a live or null handle.
    unsafe {
        use_engine(engine, |engine| {
            engine
                .resize(session, size.into())
                .map_or_else(code, |_| OK)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_close(engine: *mut FsEngine, session: u64) -> i32 {
    // SAFETY: caller lends a live or null handle.
    unsafe {
        use_engine(engine, |engine| {
            engine.close(session).map_or_else(code, |_| OK)
        })
    }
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

#[no_mangle]
pub unsafe extern "C" fn fs_shutdown(engine: *mut FsEngine) -> i32 {
    // SAFETY: caller lends a live or null handle.
    unsafe {
        use_engine(engine, |engine| {
            engine.shutdown();
            OK
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_engine_destroy(engine: *mut FsEngine) {
    if !engine.is_null() {
        // SAFETY: exclusive destruction is allowed after all callers and batches are done.
        let _ = guard(None, || {
            drop(unsafe { Box::from_raw(engine.cast::<Engine>()) });
            OK
        });
    }
}
