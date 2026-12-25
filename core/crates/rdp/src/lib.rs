//! Independent RDP bridge: one cancelable worker, bounded input, and one latest full frame.
#![deny(unsafe_op_in_unsafe_fn)]
#![allow(clippy::missing_safety_doc)] // C ownership is documented in fastshell_core.h.

mod clipboard;
mod session;

use std::{
    collections::VecDeque,
    ffi::{c_char, CStr},
    panic::{catch_unwind, AssertUnwindSafe},
    ptr,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, MutexGuard,
    },
    thread::{self, JoinHandle},
};
use tokio::sync::{watch, Notify};

const INPUT_CAPACITY: usize = 512;
const DEFAULT_DESKTOP_WIDTH: u16 = 1920;
const DEFAULT_DESKTOP_HEIGHT: u16 = 1080;
const MAX_WIDTH: u16 = 4096;
const MAX_HEIGHT: u16 = 4096;

#[repr(i32)]
#[derive(Clone, Copy)]
enum Phase {
    Connecting = 1,
    Negotiating = 2,
    Verifying = 3,
    Authenticating = 4,
    Active = 5,
    Disconnected = 6,
    Network = 7,
    Protocol = 8,
    Certificate = 9,
    Authentication = 10,
    Timeout = 11,
    ConfirmCertificate = 12,
}

enum Trust {
    Strict { ca_pem: String },
    Fingerprint { pinned: Option<String> },
}

struct CertificateChallenge {
    fingerprint: String,
    confirmed: bool,
}

#[repr(C)]
pub struct FS_RDPOptions {
    host: *const c_char,
    port: u16,
    user: *const c_char,
    domain: *const c_char,
    password: *const c_char,
    ca_pem: *const c_char,
    trust_mode: u8,
    fingerprint: *const c_char,
}

struct Options {
    host: String,
    server_name: Option<String>,
    port: u16,
    user: String,
    domain: Option<String>,
    password: String,
    trust: Trust,
}

impl Options {
    pub(crate) fn tls_server_name(&self) -> &str {
        self.server_name
            .as_deref()
            .filter(|name| !name.is_empty())
            .unwrap_or(&self.host)
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FS_RDPInput {
    kind: u8,
    flags: u8,
    code: u16,
    x: u16,
    y: u16,
    delta: i16,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Input {
    Move(u16, u16),
    Button(u16, u16, u8, bool),
    Wheel(u16, u16, i16, bool),
    Scan(u16, bool),
    Unicode(u16, bool),
    ReleaseAll,
    Shortcut(u16),
    Resize {
        width: u16,
        height: u16,
        scale: u16,
    },
}

impl FS_RDPInput {
    fn validated(self) -> Option<Input> {
        let Self {
            kind,
            flags,
            code,
            x,
            y,
            delta,
        } = self;
        if flags > 1 {
            return None;
        }
        if kind == 8 {
            if !(320..=MAX_WIDTH).contains(&x) || !(240..=MAX_HEIGHT).contains(&y) {
                return None;
            }
            let scale = if code == 0 {
                100
            } else if (100..=500).contains(&code) {
                code
            } else {
                return None;
            };
            return Some(Input::Resize {
                width: x & !1,
                height: y & !1,
                scale,
            });
        }
        if x >= MAX_WIDTH || y >= MAX_HEIGHT {
            return None;
        }
        let on = flags == 1;
        Some(match kind {
            1 => Input::Move(x, y),
            2 if (1..=3).contains(&code) => Input::Button(x, y, code as u8, on),
            3 if delta != 0 => Input::Wheel(x, y, delta.clamp(-255, 255), on),
            4 if (code >> 8 == 0 || code >> 8 == 0xe0) && (1..=0x7f).contains(&(code & 0xff)) => {
                Input::Scan(code, on)
            }
            5 => Input::Unicode(code, on),
            6 => Input::ReleaseAll,
            7 if (1..=6).contains(&code) => Input::Shortcut(code),
            _ => return None,
        })
    }
}

#[derive(Default)]
struct FramePool(Mutex<Vec<Vec<u8>>>);

impl FramePool {
    fn buffers(&self) -> MutexGuard<'_, Vec<Vec<u8>>> {
        self.0.lock().unwrap_or_else(|error| error.into_inner())
    }
}

pub struct RdpFrame {
    width: u16,
    height: u16,
    bytes: Vec<u8>,
    pool: Arc<FramePool>,
}

impl Drop for RdpFrame {
    fn drop(&mut self) {
        let mut buffers = self.pool.buffers();
        // Only recycle a small number of full-screen buffers. A CGImage can outlive
        // the worker, so the pool belongs to the leases as well as the session.
        if buffers.len() < 2 {
            buffers.push(std::mem::take(&mut self.bytes));
        }
    }
}

#[repr(C)]
pub struct FS_RDPFrameInfo {
    width: u16,
    height: u16,
    bytes: *const u8,
    length: usize,
}

#[repr(C)]
pub struct FS_RDPStats {
    received_bytes: u64,
    sent_bytes: u64,
    published_frames: u64,
    width: u16,
    height: u16,
}

#[derive(Default)]
struct Traffic {
    received: AtomicU64,
    sent: AtomicU64,
}

struct State {
    phase: Phase,
    certificate: Option<CertificateChallenge>,
    frame: Option<Box<RdpFrame>>,
    published_frames: u64,
    desktop_size: (u16, u16),
    input: VecDeque<Input>,
}

struct Shared {
    state: Mutex<State>,
    frame_pool: Arc<FramePool>,
    traffic: Arc<Traffic>,
    wake_input: Notify,
    wake_certificate: Notify,
    clipboard: Arc<clipboard::Bridge>,
    wake_clipboard: Notify,
    cancel: watch::Sender<bool>,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|error| error.into_inner())
    }

    fn phase(&self, phase: Phase) {
        let mut state = self.state();
        state.phase = phase;
        state.certificate = None;
        if !matches!(phase, Phase::Active) {
            state.frame = None;
            state.input.clear();
        }
    }

    async fn await_certificate(&self, fingerprint: String) {
        {
            let mut state = self.state();
            state.certificate = Some(CertificateChallenge {
                fingerprint,
                confirmed: false,
            });
            state.phase = Phase::ConfirmCertificate;
        }
        loop {
            if self
                .state()
                .certificate
                .as_ref()
                .is_some_and(|challenge| challenge.confirmed)
            {
                return;
            }
            self.wake_certificate.notified().await;
        }
    }

    fn activate(&self, width: u16, height: u16) {
        let mut state = self.state();
        state.phase = Phase::Active;
        state.desktop_size = (width, height);
    }

    fn publish(&self, width: u16, height: u16, bytes: &[u8]) {
        // Copy outside the shared state lock so input and display ticks never wait
        // for a full-screen bitmap to be copied or for a lease to be recycled.
        let mut buffer = self.frame_pool.buffers().pop().unwrap_or_default();
        buffer.clear();
        buffer.extend_from_slice(bytes);
        let next = Box::new(RdpFrame {
            width,
            height,
            bytes: buffer,
            pool: Arc::clone(&self.frame_pool),
        });
        let previous = {
            let mut state = self.state();
            state.published_frames += 1;
            state.desktop_size = (width, height);
            state.frame.replace(next)
        };
        drop(previous);
    }

    fn input(&self) -> Option<Input> {
        self.state().input.pop_front()
    }
}

pub struct RdpSession {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}

impl Drop for RdpSession {
    fn drop(&mut self) {
        self.shared.cancel.send_replace(true);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

// Required pointers reference NUL-terminated UTF-8 for the duration of fs_rdp_open.
unsafe fn text(pointer: *const c_char, limit: usize) -> Option<String> {
    if pointer.is_null() {
        return None;
    }
    let bytes = unsafe { CStr::from_ptr(pointer) }.to_bytes();
    (bytes.len() <= limit)
        .then(|| std::str::from_utf8(bytes).ok().map(str::to_owned))
        .flatten()
}

fn normalize_tls_server_name(raw: String) -> Option<Option<String>> {
    if raw.is_empty() {
        return Some(None);
    }
    if raw.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return None;
    }
    let cleaned = raw
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(&raw)
        .to_owned();
    if cleaned.is_empty() {
        return None;
    }
    Some(Some(cleaned))
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_open(options: *const FS_RDPOptions) -> *mut RdpSession {
    unsafe { fs_rdp_open_with_sni(options, ptr::null()) }
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_open_with_sni(
    options: *const FS_RDPOptions,
    tls_server_name: *const c_char,
) -> *mut RdpSession {
    catch_unwind(AssertUnwindSafe(|| {
        let options = unsafe { options.as_ref() }?;
        let host = unsafe { text(options.host, 1024) }?;
        let server_name = if tls_server_name.is_null() {
            None
        } else {
            let raw_sni = unsafe { text(tls_server_name, 1024) }?;
            normalize_tls_server_name(raw_sni)?
        };
        let user = unsafe { text(options.user, 512) }?;
        let domain = unsafe { text(options.domain, 512) }?;
        let password = unsafe { text(options.password, 4096) }?;
        let ca_pem = unsafe { text(options.ca_pem, 64 * 1024) }?;
        if host.is_empty() || user.is_empty() || password.is_empty() || options.port == 0 {
            return None;
        }
        let trust = match options.trust_mode {
            0 if options.fingerprint.is_null() => Trust::Strict { ca_pem },
            1 if ca_pem.is_empty() => {
                let pinned = if options.fingerprint.is_null() {
                    None
                } else {
                    Some(unsafe { read_fingerprint(options.fingerprint) }?)
                };
                Trust::Fingerprint { pinned }
            }
            _ => return None,
        };
        let options = Options {
            host,
            server_name,
            port: options.port,
            user,
            domain: (!domain.is_empty()).then_some(domain),
            password,
            trust,
        };
        let (cancel, receiver) = watch::channel(false);
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                phase: Phase::Connecting,
                certificate: None,
                frame: None,
                published_frames: 0,
                desktop_size: (0, 0),
                input: VecDeque::new(),
            }),
            frame_pool: Arc::new(FramePool::default()),
            traffic: Arc::new(Traffic::default()),
            wake_input: Notify::new(),
            wake_certificate: Notify::new(),
            clipboard: Arc::new(clipboard::Bridge::default()),
            wake_clipboard: Notify::new(),
            cancel,
        });
        let handle = Arc::clone(&shared);
        let worker = thread::Builder::new()
            .name("fastshell-rdp".into())
            .spawn(move || {
                let result = catch_unwind(AssertUnwindSafe(|| {
                    session::run(options, &handle, receiver)
                }));
                handle.clipboard.focus(false);
                handle.phase(result.unwrap_or(Phase::Protocol));
            })
            .ok()?;
        Some(Box::into_raw(Box::new(RdpSession {
            shared,
            worker: Some(worker),
        })))
    }))
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_phase(session: *const RdpSession) -> i32 {
    unsafe { session.as_ref() }.map_or(Phase::Disconnected as i32, |session| {
        session.shared.state().phase as i32
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_stats(session: *const RdpSession, out: *mut FS_RDPStats) -> i32 {
    let (Some(session), Some(out)) = (unsafe { session.as_ref() }, unsafe { out.as_mut() }) else {
        return 0;
    };
    let state = session.shared.state();
    if !matches!(state.phase, Phase::Active) {
        return 0;
    }
    *out = FS_RDPStats {
        received_bytes: session.shared.traffic.received.load(Ordering::Relaxed),
        sent_bytes: session.shared.traffic.sent.load(Ordering::Relaxed),
        published_frames: state.published_frames,
        width: state.desktop_size.0,
        height: state.desktop_size.1,
    };
    1
}

const FINGERPRINT_LENGTH: usize = 64;

unsafe fn read_fingerprint(pointer: *const c_char) -> Option<String> {
    let fingerprint = unsafe { text(pointer, FINGERPRINT_LENGTH) }?;
    (fingerprint.len() == FINGERPRINT_LENGTH
        && fingerprint
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')))
    .then_some(fingerprint)
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_pending_fingerprint(
    session: *const RdpSession,
    out: *mut c_char,
    capacity: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_ref() }) else {
        return 0;
    };
    if out.is_null() || capacity <= FINGERPRINT_LENGTH {
        return 0;
    }
    let state = session.shared.state();
    let Some(challenge) = state
        .certificate
        .as_ref()
        .filter(|challenge| !challenge.confirmed)
    else {
        return 0;
    };
    unsafe {
        ptr::copy_nonoverlapping(
            challenge.fingerprint.as_ptr(),
            out.cast(),
            FINGERPRINT_LENGTH,
        );
        *out.add(FINGERPRINT_LENGTH) = 0;
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_confirm_fingerprint(
    session: *const RdpSession,
    fingerprint: *const c_char,
) -> i32 {
    let (Some(session), Some(fingerprint)) = (unsafe { session.as_ref() }, unsafe {
        read_fingerprint(fingerprint)
    }) else {
        return 0;
    };
    let mut state = session.shared.state();
    let Some(challenge) = state.certificate.as_mut() else {
        return 0;
    };
    if challenge.confirmed
        || challenge.fingerprint != fingerprint
        || *session.shared.cancel.borrow()
    {
        return 0;
    }
    challenge.confirmed = true;
    drop(state);
    session.shared.wake_certificate.notify_one();
    1
}

fn enqueue_input(session: &RdpSession, input: Input) -> bool {
    if *session.shared.cancel.borrow() {
        return false;
    }
    let mut state = session.shared.state();
    if !matches!(state.phase, Phase::Active) {
        return false;
    }
    if matches!(input, Input::Resize { .. }) {
        if let Some(existing) = state
            .input
            .iter_mut()
            .find(|queued| matches!(queued, Input::Resize { .. }))
        {
            *existing = input;
        } else if state.input.len() == INPUT_CAPACITY {
            state.input.clear();
            state.input.push_back(Input::ReleaseAll);
            state.input.push_back(input);
        } else {
            state.input.push_back(input);
        }
    } else if let (Input::Move(..), Some(back @ Input::Move(..))) = (input, state.input.back_mut())
    {
        // Collapse only adjacent moves, preserving key, click and wheel ordering.
        *back = input;
    } else if matches!(input, Input::ReleaseAll) || state.input.len() == INPUT_CAPACITY {
        // If admission overflows, reset the remote held-state rather than lose an arbitrary key-up.
        state.input.clear();
        state.input.push_back(Input::ReleaseAll);
    } else {
        state.input.push_back(input);
    }
    drop(state);
    session.shared.wake_input.notify_one();
    true
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_input(session: *const RdpSession, input: FS_RDPInput) {
    let (Some(session), Some(input)) = (unsafe { session.as_ref() }, input.validated()) else {
        return;
    };
    let _ = enqueue_input(session, input);
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_request_resolution(
    session: *const RdpSession,
    width: u16,
    height: u16,
    scale: u16,
) -> i32 {
    let input = FS_RDPInput {
        kind: 8,
        flags: 0,
        code: scale,
        x: width,
        y: height,
        delta: 0,
    };
    let (Some(session), Some(validated)) = (unsafe { session.as_ref() }, input.validated()) else {
        return 0;
    };
    i32::from(enqueue_input(session, validated))
}

fn active_clipboard(session: &RdpSession) -> bool {
    matches!(session.shared.state().phase, Phase::Active) && !*session.shared.cancel.borrow()
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_focus(session: *const RdpSession, focused: bool) {
    if let Some(session) = unsafe { session.as_ref() } {
        session
            .shared
            .clipboard
            .focus(focused && active_clipboard(session));
        session.shared.wake_clipboard.notify_one();
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_suspend(session: *const RdpSession) {
    if let Some(session) = unsafe { session.as_ref() } {
        session
            .shared
            .clipboard
            .scope(false, active_clipboard(session));
        session.shared.wake_clipboard.notify_one();
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_revision(session: *const RdpSession) -> u64 {
    unsafe { session.as_ref() }
        .filter(|s| active_clipboard(s))
        .map_or(0, |s| s.shared.clipboard.revision())
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_capabilities(session: *const RdpSession) -> u8 {
    unsafe { session.as_ref() }
        .filter(|s| active_clipboard(s))
        .map_or(0, |s| s.shared.clipboard.capabilities())
}

fn enqueue_clipboard(session: &RdpSession, command: clipboard::Command) -> bool {
    if !active_clipboard(session) || !session.shared.clipboard.enqueue(command) {
        return false;
    }
    session.shared.wake_clipboard.notify_one();
    true
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_send_text(
    session: *const RdpSession,
    bytes: *const u8,
    length: usize,
    paste: bool,
) -> bool {
    let Some(session) = (unsafe { session.as_ref() }) else {
        return false;
    };
    if bytes.is_null() || length > clipboard::MAX_TEXT_BYTES {
        return false;
    }
    let Ok(value) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(bytes, length) })
    else {
        return false;
    };
    if value.contains('\0') {
        return false;
    }
    enqueue_clipboard(session, clipboard::Command::Text(value.to_owned(), paste))
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_send_files(
    session: *const RdpSession,
    paths: *const *const c_char,
    count: usize,
    paste: bool,
) -> bool {
    let Some(session) = (unsafe { session.as_ref() }) else {
        return false;
    };
    if paths.is_null() || !(1..=clipboard::MAX_FILES).contains(&count) {
        return false;
    }
    let mut files = Vec::with_capacity(count);
    for &path in unsafe { std::slice::from_raw_parts(paths, count) } {
        if path.is_null() {
            return false;
        }
        let bytes = unsafe { CStr::from_ptr(path) }.to_bytes();
        if bytes.len() > 4096 {
            return false;
        }
        #[cfg(unix)]
        let path = {
            use std::os::unix::ffi::OsStrExt as _;
            std::path::PathBuf::from(std::ffi::OsStr::from_bytes(bytes))
        };
        #[cfg(windows)]
        let path = {
            let Ok(text) = std::str::from_utf8(bytes) else {
                return false;
            };
            std::path::PathBuf::from(text)
        };
        if !path.is_absolute() {
            return false;
        }
        files.push(path);
    }
    enqueue_clipboard(session, clipboard::Command::Files(files, paste))
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_receive(session: *const RdpSession) -> bool {
    unsafe { session.as_ref() }
        .is_some_and(|s| enqueue_clipboard(s, clipboard::Command::Receive(None)))
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_receive_revision(
    session: *const RdpSession,
    revision: u64,
) -> bool {
    revision != 0
        && unsafe { session.as_ref() }
            .is_some_and(|s| enqueue_clipboard(s, clipboard::Command::Receive(Some(revision))))
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_take(
    session: *const RdpSession,
    kind: *mut u8,
    count: *mut usize,
) -> *mut clipboard::ResultData {
    let (Some(session), Some(kind), Some(count)) = (
        unsafe { session.as_ref() }.filter(|s| active_clipboard(s)),
        unsafe { kind.as_mut() },
        unsafe { count.as_mut() },
    ) else {
        return ptr::null_mut();
    };
    let Some(result) = session.shared.clipboard.take() else {
        return ptr::null_mut();
    };
    *kind = result.kind as u8;
    *count = result.paths.len();
    Box::into_raw(Box::new(result))
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_text(
    result: *const clipboard::ResultData,
) -> *const c_char {
    unsafe { result.as_ref() }
        .and_then(|r| r.text.as_ref())
        .map_or(ptr::null(), |s| s.as_ptr())
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_path(
    result: *const clipboard::ResultData,
    index: usize,
) -> *const c_char {
    unsafe { result.as_ref() }
        .and_then(|r| r.paths.get(index))
        .map_or(ptr::null(), |s| s.as_ptr())
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_clipboard_release(result: *mut clipboard::ResultData) {
    if !result.is_null() {
        drop(unsafe { Box::from_raw(result) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_take_frame(
    session: *const RdpSession,
    info: *mut FS_RDPFrameInfo,
) -> *mut RdpFrame {
    let (Some(session), Some(info)) = (unsafe { session.as_ref() }, unsafe { info.as_mut() })
    else {
        return ptr::null_mut();
    };
    let Some(frame) = session.shared.state().frame.take() else {
        return ptr::null_mut();
    };
    *info = FS_RDPFrameInfo {
        width: frame.width,
        height: frame.height,
        bytes: frame.bytes.as_ptr(),
        length: frame.bytes.len(),
    };
    Box::into_raw(frame)
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_frame_release(frame: *mut RdpFrame) {
    if !frame.is_null() {
        drop(unsafe { Box::from_raw(frame) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_cancel(session: *const RdpSession) {
    if let Some(session) = unsafe { session.as_ref() } {
        session.shared.cancel.send_replace(true);
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_rdp_destroy(session: *mut RdpSession) {
    if !session.is_null() {
        drop(unsafe { Box::from_raw(session) });
    }
}
