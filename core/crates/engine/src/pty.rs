use std::env;
use std::ffi::{CStr, OsStr, OsString};
use std::fs::File;
use std::io::{self, Read, Write};
use std::mem::MaybeUninit;
use std::net::IpAddr;
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{FileTypeExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

use crate::Size;

static SPAWN_GATE: Mutex<()> = Mutex::new(());

struct Account {
    shell: PathBuf,
    home: PathBuf,
    name: OsString,
}

fn account() -> io::Result<Account> {
    let mut buffer = vec![0; 8192];
    loop {
        let mut fields = MaybeUninit::<libc::passwd>::uninit();
        let mut found = std::ptr::null_mut();
        // SAFETY: result pointers and storage are valid; data is copied before storage drops.
        let result = unsafe {
            libc::getpwuid_r(
                libc::getuid(),
                fields.as_mut_ptr(),
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut found,
            )
        };
        if result == libc::ERANGE && buffer.len() < 1024 * 1024 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if result != 0 {
            return Err(io::Error::from_raw_os_error(result));
        }
        if found.is_null() {
            return Err(io::Error::new(io::ErrorKind::NotFound, "local account"));
        }
        // SAFETY: on success, POSIX supplies a record with NUL-terminated non-null fields.
        let read = |value: *const libc::c_char| {
            if value.is_null() {
                OsString::new()
            } else {
                OsString::from_vec(unsafe { CStr::from_ptr(value) }.to_bytes().to_vec())
            }
        };
        // SAFETY: the non-null result points to the initialized record.
        let fields = unsafe { fields.assume_init() };
        return Ok(Account {
            shell: read(fields.pw_shell).into(),
            home: read(fields.pw_dir).into(),
            name: read(fields.pw_name),
        });
    }
}

/// Explicit overrides are executables listed by the OS administrator, not command lines.
/// Validate in native code as well as in the settings UI before accepting a PTY request.
pub(crate) fn allowed_shell(shell: &str) -> bool {
    if !absolute_path(shell) {
        return false;
    }
    let Ok(file) = File::open("/etc/shells") else { return false };
    let mut entries = String::new();
    if file.take(65_537).read_to_string(&mut entries).is_err() || entries.len() > 65_536 {
        return false;
    }
    let listed = entries
        .lines()
        .any(|line| line.split('#').next().is_some_and(|part| part.trim() == shell));
    listed && std::fs::metadata(shell).is_ok_and(|info| {
        info.is_file() && info.permissions().mode() & 0o111 != 0
    })
}

pub(crate) fn login_shell() -> io::Result<Command> {
    login_shell_with(None)
}

pub(crate) fn login_shell_with(override_path: Option<PathBuf>) -> io::Result<Command> {
    let account = account()?;
    let fallback = if cfg!(target_os = "macos") {
        "/bin/zsh"
    } else {
        "/bin/sh"
    };
    let shell = override_path.as_deref().unwrap_or_else(|| {
        if account.shell.is_absolute() && account.shell.is_file() {
            account.shell.as_path()
        } else {
            Path::new(fallback)
        }
    });
    let mut argv0 = OsString::from("-");
    argv0.push(shell.file_name().unwrap_or(OsStr::new("sh")));
    let mut command = terminal_command(shell, &account);
    command.arg0(argv0).arg("-i").env("SHELL", shell);
    inherit_absolute_path(&mut command, "SSH_AUTH_SOCK");
    Ok(command)
}

pub(crate) fn integrated_bash(startup: crate::bash_startup::BashStartup) -> io::Result<Command> {
    let mut command = terminal_command(Path::new("/bin/sh"), &account()?);
    command.arg("-c").arg(startup.command()).env("SHELL", "/bin/bash");
    inherit_absolute_path(&mut command, "SSH_AUTH_SOCK");
    Ok(command)
}

const SYSTEM_PATH: &str = "/usr/bin:/bin:/usr/sbin:/sbin";
const COMMON_UTILITY_PATH: &str = "/usr/local/bin:/opt/homebrew/bin";

fn terminal_command(executable: &Path, account: &Account) -> Command {
    let home = if account.home.is_dir() {
        account.home.as_path()
    } else {
        Path::new("/")
    };
    let locale = env::var("LANG").ok().filter(|value| {
        let lower = value.to_ascii_lowercase();
        lower.contains("utf-8") || lower.contains("utf8")
    });
    let default_locale = if cfg!(target_os = "macos") {
        "en_US.UTF-8"
    } else {
        "C.UTF-8"
    };
    let mut command = Command::new(executable);
    command
        .current_dir(home)
        .env_clear()
        .env("HOME", home)
        .env("USER", &account.name)
        .env("LOGNAME", &account.name)
        .env("PATH", format!("{SYSTEM_PATH}:{COMMON_UTILITY_PATH}"))
        .env("TERM", "xterm-256color")
        .env("TERM_PROGRAM", "FastShell")
        .env("LANG", locale.as_deref().unwrap_or(default_locale));
    inherit_absolute_path(&mut command, "TMPDIR");
    command
}

#[cfg(feature = "ssh")]
pub(crate) fn valid_mosh_client(executable: &str) -> bool {
    absolute_path(executable)
        && Path::new(executable).file_name() == Some(OsStr::new("mosh-client"))
        && std::fs::symlink_metadata(executable)
            .is_ok_and(|info| info.is_file() && info.permissions().mode() & 0o111 != 0)
}

#[cfg(feature = "ssh")]
pub(crate) fn mosh_client_command(executable: &str) -> io::Result<Command> {
    if !valid_mosh_client(executable) {
        return Err(io::Error::from(io::ErrorKind::InvalidInput));
    }
    let mut command = terminal_command(Path::new(executable), &account()?);
    // This helper never launches SSH, searches PATH, or inherits an agent socket.
    command.env_remove("PATH");
    Ok(command)
}

fn inherit_absolute_path(command: &mut Command, key: &str) {
    if let Some(value) = env::var_os(key).filter(|value| Path::new(value).is_absolute()) {
        command.env(key, value);
    }
}

/// External utilities have fixed argument layouts. The UI and C callers cannot pass flags,
/// shell snippets, SSH command strings, remote commands, or credentials.
pub enum ExternalTerminal {
    Telnet { host: String, port: u16 },
    Serial { device: String, baud: u32 },
    Mosh { host: String, user: String },
}

impl ExternalTerminal {
    pub(crate) fn validate(&self, executable: &str) -> bool {
        if !absolute_path(executable)
            || !std::fs::metadata(executable)
                .is_ok_and(|info| info.is_file() && info.permissions().mode() & 0o111 != 0)
        {
            return false;
        }
        match self {
            Self::Telnet { host, port } => valid_host(host) && *port > 0,
            Self::Serial { device, baud } => {
                valid_serial_device(device)
                    && matches!(
                        baud,
                        1200 | 2400 | 4800 | 9600 | 19200 | 38400 | 57600 | 115200 | 230400
                    )
            }
            Self::Mosh { host, user } => {
                valid_host(host) && valid_user(user) && !executable.contains(':')
            }
        }
    }

    pub(crate) fn command(self, executable: String) -> io::Result<Command> {
        let executable = Path::new(&executable);
        let mut command = terminal_command(executable, &account()?);
        match self {
            Self::Telnet { host, port } => {
                // BSD telnet flags: skip .telnetrc and disable the local command escape.
                command.args(["-c", "-E", &host, &port.to_string()]);
            }
            Self::Serial { device, baud } => {
                // Taylor cu: direct device mode with local command escapes disabled.
                command.args(["-E", "", "-l", &device, "-s", &baud.to_string(), "dir"]);
            }
            Self::Mosh { host, user } => {
                let destination = format!("{user}@{host}");
                command.args(["--ssh=/usr/bin/ssh", "--", &destination]);
                inherit_absolute_path(&mut command, "SSH_AUTH_SOCK");
                // Mosh finds its local mosh-client beside the chosen launcher or at a common install path.
                if let Some(parent) = executable.parent() {
                    let path = env::join_paths(
                        env::split_paths(SYSTEM_PATH)
                            .chain(std::iter::once(parent.to_path_buf()))
                            .chain(env::split_paths(COMMON_UTILITY_PATH)),
                    )
                    .map_err(io::Error::other)?;
                    command.env("PATH", path);
                }
            }
        }
        Ok(command)
    }
}

fn absolute_path(path: &str) -> bool {
    path.starts_with('/') && path.len() <= 4096 && !path.chars().any(char::is_control)
}

fn valid_host(host: &str) -> bool {
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    let host = host.strip_suffix('.').unwrap_or(host);
    !host.is_empty()
        && host.len() <= 253
        && !(host.contains('.') && host.bytes().all(|byte| byte.is_ascii_digit() || byte == b'.'))
        && host.split('.').all(|label| {
            label.len() <= 63
                && label.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
                && label.as_bytes().last().is_some_and(u8::is_ascii_alphanumeric)
                && label.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
}

fn valid_user(user: &str) -> bool {
    user.len() <= 64
        && user.as_bytes().first().is_some_and(|byte| byte.is_ascii_alphanumeric() || *byte == b'_')
        && user.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"_.-".contains(&byte))
}

fn valid_serial_device(device: &str) -> bool {
    device.strip_prefix("/dev/cu.").is_some_and(|suffix| {
        !suffix.is_empty()
            && suffix.len() <= 255
            && suffix.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"_.-".contains(&byte))
            && std::fs::symlink_metadata(device).is_ok_and(|info| info.file_type().is_char_device())
    })
}

pub(crate) struct Pty {
    master: Option<File>,
    child: Child,
    reaped: bool,
}

fn winsize(size: Size) -> libc::winsize {
    libc::winsize {
        ws_row: size.rows,
        ws_col: size.cols,
        ws_xpixel: size.pixel_width,
        ws_ypixel: size.pixel_height,
    }
}

fn check(result: libc::c_int) -> io::Result<()> {
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

impl Pty {
    pub(crate) fn spawn(
        mut command: Command,
        size: Size,
        can_spawn: impl FnOnce() -> bool,
    ) -> io::Result<Option<Self>> {
        let _serialized = SPAWN_GATE.lock().unwrap_or_else(|error| error.into_inner());
        let (mut master, mut slave) = (-1, -1);
        let mut size = winsize(size);
        // SAFETY: the descriptors are out-parameters; both are newly owned on success.
        let (master, slave) = unsafe {
            check(libc::openpty(
                &mut master,
                &mut slave,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::addr_of_mut!(size),
            ))?;
            (File::from_raw_fd(master), File::from_raw_fd(slave))
        };
        // SAFETY: live descriptors are borrowed from File; the master alone is nonblocking.
        unsafe {
            check(libc::fcntl(
                master.as_raw_fd(),
                libc::F_SETFD,
                libc::FD_CLOEXEC,
            ))?;
            check(libc::fcntl(
                slave.as_raw_fd(),
                libc::F_SETFD,
                libc::FD_CLOEXEC,
            ))?;
            let flags = libc::fcntl(master.as_raw_fd(), libc::F_GETFL);
            check(flags)?;
            check(libc::fcntl(
                master.as_raw_fd(),
                libc::F_SETFL,
                flags | libc::O_NONBLOCK,
            ))?;
        }
        command
            .stdin(Stdio::from(slave.try_clone()?))
            .stdout(Stdio::from(slave.try_clone()?))
            .stderr(Stdio::from(slave));
        // SAFETY: post-fork code uses only stack data and OS calls (no locking/allocation).
        unsafe {
            command.pre_exec(|| {
                check(libc::setsid())?;
                check(libc::ioctl(libc::STDIN_FILENO, libc::TIOCSCTTY as _, 0))?;
                let mut mask = MaybeUninit::<libc::sigset_t>::uninit();
                check(libc::sigemptyset(mask.as_mut_ptr()))?;
                check(libc::sigprocmask(
                    libc::SIG_SETMASK,
                    mask.as_ptr(),
                    std::ptr::null_mut(),
                ))?;
                for signal in [
                    libc::SIGHUP,
                    libc::SIGINT,
                    libc::SIGQUIT,
                    libc::SIGTERM,
                    libc::SIGPIPE,
                    libc::SIGCHLD,
                ] {
                    if libc::signal(signal, libc::SIG_DFL) == libc::SIG_ERR {
                        return Err(io::Error::last_os_error());
                    }
                }
                Ok(())
            });
        }
        // This is the launch commit point, after waiting for the gate and configuring the PTY.
        if !can_spawn() {
            return Ok(None);
        }
        let child = command.spawn()?;
        drop(command);
        Ok(Some(Self {
            master: Some(master),
            child,
            reaped: false,
        }))
    }

    pub(crate) fn fd(&self) -> RawFd {
        self.master.as_ref().expect("live PTY").as_raw_fd()
    }

    pub(crate) fn resize(&self, size: Size) -> io::Result<()> {
        // SAFETY: the live PTY borrows a correctly initialized winsize for this call only.
        unsafe {
            check(libc::ioctl(
                self.fd(),
                libc::TIOCSWINSZ as _,
                &winsize(size) as *const _,
            ))
        }
    }

    pub(crate) fn read(&self, output: &mut [u8]) -> io::Result<usize> {
        match self.master.as_ref().expect("live PTY").read(output) {
            Err(error) if error.raw_os_error() == Some(libc::EIO) => Ok(0),
            result => result,
        }
    }

    pub(crate) fn write(&self, input: &[u8]) -> io::Result<usize> {
        self.master.as_ref().expect("live PTY").write(input)
    }

    pub(crate) fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        let status = self.child.try_wait()?;
        self.reaped = status.is_some();
        Ok(status)
    }
}

impl Drop for Pty {
    fn drop(&mut self) {
        // Close the controlling tty before escalating to a kill of our own unreaped child.
        drop(self.master.take());
        if self.reaped {
            return;
        }
        let deadline = Instant::now() + Duration::from_millis(200);
        while Instant::now() < deadline {
            match self.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(10)),
                Err(_) => break,
            }
        }
        if matches!(self.child.try_wait(), Ok(None)) {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
    }
}
