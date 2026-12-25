//! Native Windows 10/11 ConPTY (`CreatePseudoConsole`) local terminal adapter.
use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io::{self, Read, Write};
use std::net::IpAddr;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{FromRawHandle, RawHandle};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::ptr;
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::sync::Mutex;

use crate::Size;

pub(crate) type WakeSender = SyncSender<()>;
pub(crate) type WakeReceiver = Receiver<()>;

pub(crate) fn wake_pair() -> io::Result<(WakeSender, WakeReceiver)> {
    Ok(mpsc::sync_channel(4))
}

pub(crate) fn notify_wake(sender: &WakeSender) {
    let _ = sender.try_send(());
}

type HANDLE = *mut core::ffi::c_void;
type HPCON = *mut core::ffi::c_void;
type DWORD = u32;
type BOOL = i32;
type HRESULT = i32;

const INVALID_HANDLE_VALUE: HANDLE = -1isize as HANDLE;
const EXTENDED_STARTUPINFO_PRESENT: DWORD = 0x0008_0000;
const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x0000_0400;
const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x0002_0016;
const STILL_ACTIVE: DWORD = 259;
const WAIT_OBJECT_0: DWORD = 0;

#[repr(C)]
#[derive(Clone, Copy)]
struct COORD {
    x: i16,
    y: i16,
}

#[repr(C)]
struct SECURITY_ATTRIBUTES {
    n_length: DWORD,
    lp_security_descriptor: *mut core::ffi::c_void,
    b_inherit_handle: BOOL,
}

#[repr(C)]
struct STARTUPINFOW {
    cb: DWORD,
    lp_reserved: *mut u16,
    lp_desktop: *mut u16,
    lp_title: *mut u16,
    dw_x: DWORD,
    dw_y: DWORD,
    dw_x_size: DWORD,
    dw_y_size: DWORD,
    dw_x_count_chars: DWORD,
    dw_y_count_chars: DWORD,
    dw_fill_attribute: DWORD,
    dw_flags: DWORD,
    w_show_window: u16,
    cb_reserved2: u16,
    lp_reserved2: *mut u8,
    h_std_input: HANDLE,
    h_std_output: HANDLE,
    h_std_error: HANDLE,
}

#[repr(C)]
struct STARTUPINFOEXW {
    startup_info: STARTUPINFOW,
    lp_attribute_list: *mut u8,
}

#[repr(C)]
struct PROCESS_INFORMATION {
    h_process: HANDLE,
    h_thread: HANDLE,
    dw_process_id: DWORD,
    dw_thread_id: DWORD,
}

#[link(name = "kernel32")]
extern "system" {
    fn CreatePipe(
        h_read_pipe: *mut HANDLE,
        h_write_pipe: *mut HANDLE,
        lp_pipe_attributes: *const SECURITY_ATTRIBUTES,
        n_size: DWORD,
    ) -> BOOL;
    fn CloseHandle(h_object: HANDLE) -> BOOL;
    fn CreatePseudoConsole(
        size: COORD,
        h_input: HANDLE,
        h_output: HANDLE,
        dw_flags: DWORD,
        ph_pc: *mut HPCON,
    ) -> HRESULT;
    fn ResizePseudoConsole(h_pc: HPCON, size: COORD) -> HRESULT;
    fn ClosePseudoConsole(h_pc: HPCON);
    fn InitializeProcThreadAttributeList(
        lp_attribute_list: *mut u8,
        dw_attribute_count: DWORD,
        dw_flags: DWORD,
        lp_size: *mut usize,
    ) -> BOOL;
    fn UpdateProcThreadAttribute(
        lp_attribute_list: *mut u8,
        dw_flags: DWORD,
        attribute: usize,
        lp_value: *const core::ffi::c_void,
        cb_size: usize,
        lp_previous_value: *mut core::ffi::c_void,
        lp_return_size: *mut usize,
    ) -> BOOL;
    fn DeleteProcThreadAttributeList(lp_attribute_list: *mut u8);
    fn CreateProcessW(
        lp_application_name: *const u16,
        lp_command_line: *mut u16,
        lp_process_attributes: *const SECURITY_ATTRIBUTES,
        lp_thread_attributes: *const SECURITY_ATTRIBUTES,
        b_inherit_handles: BOOL,
        dw_creation_flags: DWORD,
        lp_environment: *const core::ffi::c_void,
        lp_current_directory: *const u16,
        lp_startup_info: *const STARTUPINFOEXW,
        lp_process_information: *mut PROCESS_INFORMATION,
    ) -> BOOL;
    fn GetExitCodeProcess(h_process: HANDLE, lp_exit_code: *mut DWORD) -> BOOL;
    fn TerminateProcess(h_process: HANDLE, u_exit_code: u32) -> BOOL;
    fn WaitForSingleObject(h_handle: HANDLE, dw_milliseconds: DWORD) -> DWORD;
    fn PeekNamedPipe(
        h_named_pipe: HANDLE,
        lp_buffer: *mut core::ffi::c_void,
        n_buffer_size: DWORD,
        lp_bytes_read: *mut DWORD,
        lp_total_bytes_avail: *mut DWORD,
        lp_bytes_left_this_message: *mut DWORD,
    ) -> BOOL;
}

static SPAWN_GATE: Mutex<()> = Mutex::new(());

fn coord(size: Size) -> COORD {
    COORD {
        x: size.cols.min(512) as i16,
        y: size.rows.min(512) as i16,
    }
}

fn to_wide_nul(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain(std::iter::once(0)).collect()
}

fn resolve_allowed_windows_shell(shell: &str) -> Option<PathBuf> {
    if shell.is_empty() || shell.len() > 4096 || shell.chars().any(char::is_control) {
        return None;
    }
    let path = Path::new(shell);
    let name = path.file_name().and_then(|s| s.to_str())?;
    let lower = name.to_ascii_lowercase();
    if !matches!(
        lower.as_str(),
        "pwsh.exe" | "powershell.exe" | "cmd.exe" | "wsl.exe" | "bash.exe"
    ) {
        return None;
    }
    if path.is_absolute() {
        return std::fs::metadata(path).ok().filter(|m| m.is_file()).map(|_| path.to_path_buf());
    }
    // Bare shell name (e.g. "powershell.exe", "cmd.exe", "wsl.exe", "pwsh.exe")
    if shell != name {
        return None;
    }
    if let Some(sys_root) = env::var_os("SystemRoot") {
        let sys32 = PathBuf::from(&sys_root).join("System32");
        let candidates = [
            sys32
                .join("WindowsPowerShell")
                .join("v1.0")
                .join(&lower),
            sys32.join(&lower),
        ];
        for cand in candidates {
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    if lower == "pwsh.exe" {
        if let Some(pf) = env::var_os("ProgramFiles") {
            let cand = PathBuf::from(pf).join("PowerShell").join("7").join("pwsh.exe");
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    if let Some(path_var) = env::var_os("PATH") {
        for dir in env::split_paths(&path_var) {
            let cand = dir.join(&lower);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

pub(crate) fn allowed_shell(shell: &str) -> bool {
    resolve_allowed_windows_shell(shell).is_some()
}

fn default_windows_shell() -> PathBuf {
    if let Some(sys_root) = env::var_os("SystemRoot") {
        let ps = PathBuf::from(&sys_root)
            .join("System32")
            .join("WindowsPowerShell")
            .join("v1.0")
            .join("powershell.exe");
        if ps.is_file() {
            return ps;
        }
        let cmd = PathBuf::from(sys_root).join("System32").join("cmd.exe");
        if cmd.is_file() {
            return cmd;
        }
    }
    PathBuf::from(r"C:\Windows\System32\cmd.exe")
}

pub(crate) fn login_shell() -> io::Result<Command> {
    login_shell_with(None)
}

pub(crate) fn login_shell_with(override_path: Option<PathBuf>) -> io::Result<Command> {
    let exe = match override_path {
        Some(p) => p
            .to_str()
            .and_then(resolve_allowed_windows_shell)
            .unwrap_or(p),
        None => default_windows_shell(),
    };
    let home = env::var_os("USERPROFILE")
        .map(PathBuf::from)
        .filter(|p| p.is_dir())
        .unwrap_or_else(|| PathBuf::from(r"C:\"));
    let mut cmd = Command::new(&exe);
    cmd.current_dir(home)
        .env("TERM", "xterm-256color")
        .env("COLORTERM", "truecolor")
        .env("TERM_PROGRAM", "FastShell");
    Ok(cmd)
}

#[cfg(feature = "ssh")]
pub(crate) fn valid_mosh_client(executable: &str) -> bool {
    let path = Path::new(executable);
    path.is_absolute()
        && matches!(
            path.file_name().and_then(|n| n.to_str()),
            Some("mosh-client.exe" | "mosh-client")
        )
        && std::fs::metadata(path).is_ok_and(|m| m.is_file())
}

#[cfg(feature = "ssh")]
pub(crate) fn mosh_client_command(executable: &str) -> io::Result<Command> {
    if !valid_mosh_client(executable) {
        return Err(io::Error::from(io::ErrorKind::InvalidInput));
    }
    Ok(Command::new(executable))
}

pub enum ExternalTerminal {
    Telnet { host: String, port: u16 },
    Serial { device: String, baud: u32 },
    Mosh { host: String, user: String },
}

impl ExternalTerminal {
    pub(crate) fn validate(&self, executable: &str) -> bool {
        let path = Path::new(executable);
        if !path.is_absolute()
            || executable.len() > 4096
            || executable.chars().any(char::is_control)
            || !std::fs::metadata(path).is_ok_and(|info| info.is_file())
        {
            return false;
        }
        match self {
            Self::Telnet { host, port } => valid_host(host) && *port > 0,
            Self::Serial { device, baud } => {
                valid_com_port(device)
                    && matches!(
                        baud,
                        1200 | 2400 | 4800 | 9600 | 19200 | 38400 | 57600 | 115200 | 230400
                    )
            }
            Self::Mosh { host, user } => valid_host(host) && valid_user(user),
        }
    }

    pub(crate) fn command(self, executable: String) -> io::Result<Command> {
        let mut command = Command::new(&executable);
        match self {
            Self::Telnet { host, port } => {
                command.args([&host, &port.to_string()]);
            }
            Self::Serial { device, baud } => {
                command.args(["-serial", &device, "-sercfg", &baud.to_string()]);
            }
            Self::Mosh { host, user } => {
                command.args([&format!("{user}@{host}")]);
            }
        }
        Ok(command)
    }
}

fn valid_host(host: &str) -> bool {
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    let host = host.strip_suffix('.').unwrap_or(host);
    !host.is_empty()
        && host.len() <= 253
        && !(host.contains('.') && host.bytes().all(|b| b.is_ascii_digit() || b == b'.'))
        && host.split('.').all(|label| {
            label.len() <= 63
                && label.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
                && label.as_bytes().last().is_some_and(u8::is_ascii_alphanumeric)
                && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

fn valid_user(user: &str) -> bool {
    user.len() <= 64
        && user
            .as_bytes()
            .first()
            .is_some_and(|b| b.is_ascii_alphanumeric() || *b == b'_')
        && user
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}

fn valid_com_port(device: &str) -> bool {
    let upper = device.to_ascii_uppercase();
    upper
        .strip_prefix("COM")
        .is_some_and(|num| !num.is_empty() && num.len() <= 3 && num.bytes().all(|b| b.is_ascii_digit()))
}

fn quote_windows_arg(arg: &OsStr) -> Vec<u16> {
    let wide: Vec<u16> = arg.encode_wide().collect();
    if !wide.is_empty()
        && !wide
            .iter()
            .any(|&c| c == b' ' as u16 || c == b'\t' as u16 || c == b'"' as u16)
    {
        return wide;
    }
    let mut out = vec![b'"' as u16];
    let mut backslashes = 0usize;
    for c in wide {
        if c == b'\\' as u16 {
            backslashes += 1;
        } else if c == b'"' as u16 {
            out.extend(std::iter::repeat_n(b'\\' as u16, backslashes * 2 + 1));
            out.push(b'"' as u16);
            backslashes = 0;
        } else {
            out.extend(std::iter::repeat_n(b'\\' as u16, backslashes));
            out.push(c);
            backslashes = 0;
        }
    }
    out.extend(std::iter::repeat_n(b'\\' as u16, backslashes * 2));
    out.push(b'"' as u16);
    out
}

fn build_command_line(command: &Command) -> Vec<u16> {
    let mut line = quote_windows_arg(command.get_program());
    for arg in command.get_args() {
        line.push(b' ' as u16);
        line.extend(quote_windows_arg(arg));
    }
    line.push(0);
    line
}

fn build_environment_block(command: &Command) -> Vec<u16> {
    let mut vars: std::collections::BTreeMap<String, OsString> = env::vars_os()
        .filter_map(|(k, v)| k.into_string().ok().map(|ks| (ks, v)))
        .collect();
    for (k, v) in command.get_envs() {
        if let Ok(ks) = k.to_os_string().into_string() {
            match v {
                Some(val) => {
                    vars.insert(ks, val.to_os_string());
                }
                None => {
                    vars.remove(&ks);
                }
            }
        }
    }
    let mut block = Vec::new();
    for (k, v) in vars {
        if k.is_empty() || k.contains('=') || k.contains('\0') {
            continue;
        }
        block.extend(OsStr::new(&k).encode_wide());
        block.push(b'=' as u16);
        block.extend(v.encode_wide().take_while(|&c| c != 0));
        block.push(0);
    }
    block.push(0);
    block
}

pub(crate) struct Pty {
    hpc: HPCON,
    reader: Option<File>,
    read_raw: HANDLE,
    writer: Option<File>,
    process: HANDLE,
    reaped: Option<i32>,
}

// SAFETY: Win32 ConPTY and process handles are thread-safe kernel handles owned exclusively by Pty.
unsafe impl Send for Pty {}

struct HandleGuard(HANDLE);
impl Drop for HandleGuard {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            // SAFETY: closing owned Win32 handle on scope exit.
            unsafe {
                CloseHandle(self.0);
            }
        }
    }
}

impl Pty {
    pub(crate) fn spawn(
        command: Command,
        size: Size,
        can_spawn: impl FnOnce() -> bool,
    ) -> io::Result<Option<Self>> {
        let _serialized = SPAWN_GATE.lock().unwrap_or_else(|e| e.into_inner());
        let (mut in_read, mut in_write) = (ptr::null_mut(), ptr::null_mut());
        let (mut out_read, mut out_write) = (ptr::null_mut(), ptr::null_mut());
        // SAFETY: CreatePipe initializes two anonymous pipe pairs for ConPTY I/O.
        unsafe {
            if CreatePipe(&mut in_read, &mut in_write, ptr::null(), 0) == 0 {
                return Err(io::Error::last_os_error());
            }
        }
        let in_read_guard = HandleGuard(in_read);
        let in_write_guard = HandleGuard(in_write);
        // SAFETY: second anonymous pipe pair for ConPTY output.
        unsafe {
            if CreatePipe(&mut out_read, &mut out_write, ptr::null(), 0) == 0 {
                return Err(io::Error::last_os_error());
            }
        }
        let out_read_guard = HandleGuard(out_read);
        let out_write_guard = HandleGuard(out_write);

        let mut hpc: HPCON = ptr::null_mut();
        // SAFETY: CreatePseudoConsole duplicates its side of in_read and out_write.
        let hr = unsafe { CreatePseudoConsole(coord(size), in_read, out_write, 0, &mut hpc) };
        if hr != 0 {
            return Err(io::Error::from_raw_os_error(hr));
        }
        drop(in_read_guard);
        drop(out_write_guard);

        let mut attr_size: usize = 0;
        // SAFETY: sizing query for single pseudo-console attribute.
        unsafe {
            let _ = InitializeProcThreadAttributeList(ptr::null_mut(), 1, 0, &mut attr_size);
        }
        let mut attr_buf = vec![0u8; attr_size.max(64)];
        // SAFETY: buffer was sized by InitializeProcThreadAttributeList.
        let attr_ok = unsafe {
            InitializeProcThreadAttributeList(attr_buf.as_mut_ptr(), 1, 0, &mut attr_size) != 0
        };
        if !attr_ok {
            // SAFETY: hpc is valid from CreatePseudoConsole.
            unsafe { ClosePseudoConsole(hpc) };
            return Err(io::Error::last_os_error());
        }

        // SAFETY: binds hpc to startup attribute list.
        let upd_ok = unsafe {
            UpdateProcThreadAttribute(
                attr_buf.as_mut_ptr(),
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                hpc,
                core::mem::size_of::<HPCON>(),
                ptr::null_mut(),
                ptr::null_mut(),
            ) != 0
        };
        if !upd_ok || !can_spawn() {
            // SAFETY: cleaning up attribute list and ConPTY on early cancel/error.
            unsafe {
                DeleteProcThreadAttributeList(attr_buf.as_mut_ptr());
                ClosePseudoConsole(hpc);
            }
            return if upd_ok {
                Ok(None)
            } else {
                Err(io::Error::last_os_error())
            };
        }

        let mut cmd_line = build_command_line(&command);
        let env_block = build_environment_block(&command);
        let cwd_wide = command.get_current_dir().map(|p| to_wide_nul(p.as_os_str()));
        let si = STARTUPINFOEXW {
            startup_info: STARTUPINFOW {
                cb: core::mem::size_of::<STARTUPINFOEXW>() as DWORD,
                lp_reserved: ptr::null_mut(),
                lp_desktop: ptr::null_mut(),
                lp_title: ptr::null_mut(),
                dw_x: 0,
                dw_y: 0,
                dw_x_size: 0,
                dw_y_size: 0,
                dw_x_count_chars: 0,
                dw_y_count_chars: 0,
                dw_fill_attribute: 0,
                dw_flags: 0,
                w_show_window: 0,
                cb_reserved2: 0,
                lp_reserved2: ptr::null_mut(),
                h_std_input: ptr::null_mut(),
                h_std_output: ptr::null_mut(),
                h_std_error: ptr::null_mut(),
            },
            lp_attribute_list: attr_buf.as_mut_ptr(),
        };
        let mut pi = PROCESS_INFORMATION {
            h_process: ptr::null_mut(),
            h_thread: ptr::null_mut(),
            dw_process_id: 0,
            dw_thread_id: 0,
        };

        // SAFETY: CreateProcessW spawns child attached to ConPTY via STARTUPINFOEXW.
        let spawned = unsafe {
            CreateProcessW(
                ptr::null(),
                cmd_line.as_mut_ptr(),
                ptr::null(),
                ptr::null(),
                0,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                env_block.as_ptr().cast(),
                cwd_wide.as_ref().map_or(ptr::null(), |v| v.as_ptr()),
                &si,
                &mut pi,
            )
        };
        // SAFETY: attribute list is no longer needed once CreateProcessW returns.
        unsafe {
            DeleteProcThreadAttributeList(attr_buf.as_mut_ptr());
        }
        if spawned == 0 {
            let err = io::Error::last_os_error();
            // SAFETY: hpc is valid.
            unsafe { ClosePseudoConsole(hpc) };
            return Err(err);
        }
        // SAFETY: thread handle is not needed after spawn.
        unsafe {
            CloseHandle(pi.h_thread);
        }

        let raw_read = out_read_guard.0;
        let raw_write = in_write_guard.0;
        core::mem::forget(out_read_guard);
        core::mem::forget(in_write_guard);

        // SAFETY: raw_read and raw_write are owned pipe handles transferred to File.
        let (reader, writer) = unsafe {
            (
                File::from_raw_handle(raw_read as RawHandle),
                File::from_raw_handle(raw_write as RawHandle),
            )
        };

        Ok(Some(Self {
            hpc,
            reader: Some(reader),
            read_raw: raw_read,
            writer: Some(writer),
            process: pi.h_process,
            reaped: None,
        }))
    }

    pub(crate) fn resize(&self, size: Size) -> io::Result<()> {
        // SAFETY: hpc is owned by live Pty.
        let hr = unsafe { ResizePseudoConsole(self.hpc, coord(size)) };
        if hr != 0 {
            Err(io::Error::from_raw_os_error(hr))
        } else {
            Ok(())
        }
    }

    pub(crate) fn available_bytes(&self) -> io::Result<Option<usize>> {
        let mut avail: DWORD = 0;
        // SAFETY: PeekNamedPipe queries anonymous pipe unread byte count without blocking.
        let ok = unsafe {
            PeekNamedPipe(
                self.read_raw,
                ptr::null_mut(),
                0,
                ptr::null_mut(),
                &mut avail,
                ptr::null_mut(),
            )
        };
        if ok == 0 {
            let err = io::Error::last_os_error();
            // ERROR_BROKEN_PIPE (109) means EOF
            if err.raw_os_error() == Some(109) {
                return Ok(None);
            }
            return Err(err);
        }
        Ok(Some(avail as usize))
    }

    pub(crate) fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        match self.reader.as_mut().expect("live ConPTY").read(output) {
            Err(e) if e.raw_os_error() == Some(109) => Ok(0),
            res => res,
        }
    }

    pub(crate) fn write(&mut self, input: &[u8]) -> io::Result<usize> {
        self.writer.as_mut().expect("live ConPTY").write(input)
    }

    pub(crate) fn try_wait(&mut self) -> io::Result<Option<i32>> {
        if let Some(code) = self.reaped {
            return Ok(Some(code));
        }
        // SAFETY: non-blocking check on owned process handle.
        let wait_rc = unsafe { WaitForSingleObject(self.process, 0) };
        if wait_rc != WAIT_OBJECT_0 {
            return Ok(None);
        }
        let mut code: DWORD = 0;
        // SAFETY: querying exit code of signalled process handle.
        if unsafe { GetExitCodeProcess(self.process, &mut code) } == 0 {
            return Err(io::Error::last_os_error());
        }
        if code == STILL_ACTIVE {
            return Ok(None);
        }
        let signed = code as i32;
        self.reaped = Some(signed);
        Ok(Some(signed))
    }
}

impl Drop for Pty {
    fn drop(&mut self) {
        drop(self.writer.take());
        if !self.hpc.is_null() {
            // SAFETY: closing owned ConPTY notifies attached console processes.
            unsafe {
                ClosePseudoConsole(self.hpc);
            }
            self.hpc = ptr::null_mut();
        }
        drop(self.reader.take());
        if !self.process.is_null() {
            if self.reaped.is_none() {
                // SAFETY: wait up to 150ms for graceful exit, then terminate.
                unsafe {
                    if WaitForSingleObject(self.process, 150) != WAIT_OBJECT_0 {
                        let _ = TerminateProcess(self.process, 1);
                        let _ = WaitForSingleObject(self.process, 100);
                    }
                }
            }
            // SAFETY: release owned process handle.
            unsafe {
                CloseHandle(self.process);
            }
            self.process = ptr::null_mut();
        }
    }
}
