//! Native Serial Port Enumeration & Worker (POSIX `termios` & Win32 `DCB`).

use super::TerminalManager;
use fastshell_engine::SessionId;
#[cfg(unix)]
use std::fs;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
#[cfg(unix)]
use std::time::Duration;

pub(super) struct NativeSerialConfig {
    pub(super) device: String,
    pub(super) baud: u32,
    pub(super) data_bits: u8,
    pub(super) parity: String,
    pub(super) stop_bits: u8,
    pub(super) flow_control: String,
}

#[cfg(unix)]
pub fn list_serial_ports() -> Result<Vec<String>, String> {
    let mut preferred = Vec::new();
    let mut others = Vec::new();
    if let Ok(rd) = fs::read_dir("/dev") {
        for entry in rd.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let full = format!("/dev/{name}");
            let is_usb_serial = name.starts_with("cu.usb")
                || name.starts_with("cu.SLAB")
                || name.starts_with("cu.wch")
                || name.starts_with("ttyUSB")
                || name.starts_with("ttyACM")
                || name.starts_with("ttyAMA");
            if is_usb_serial {
                preferred.push(full);
            } else if name.starts_with("cu.") || name.starts_with("rfcomm") {
                others.push(full);
            }
        }
    }
    preferred.sort();
    others.sort();
    preferred.extend(others);
    preferred.dedup();
    Ok(preferred)
}

#[cfg(windows)]
pub fn list_serial_ports() -> Result<Vec<String>, String> {
    use std::ffi::OsString;
    use std::os::windows::ffi::{OsStrExt, OsStringExt};

    const HKEY_LOCAL_MACHINE: usize = 0x8000_0002;
    const KEY_READ: u32 = 0x20019;
    const REG_SZ: u32 = 1;

    #[link(name = "Advapi32")]
    extern "system" {
        fn RegOpenKeyExW(
            hkey: usize,
            subkey: *const u16,
            options: u32,
            sam: u32,
            result: *mut usize,
        ) -> i32;
        fn RegEnumValueW(
            hkey: usize,
            index: u32,
            value_name: *mut u16,
            value_name_len: *mut u32,
            reserved: *mut u32,
            value_type: *mut u32,
            data: *mut u8,
            data_len: *mut u32,
        ) -> i32;
        fn RegCloseKey(hkey: usize) -> i32;
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn QueryDosDeviceW(
            device_name: *const u16,
            target_path: *mut u16,
            max: u32,
        ) -> u32;
    }

    let mut ports: Vec<String> = Vec::new();
    let subkey: Vec<u16> = std::ffi::OsStr::new(r"HARDWARE\DEVICEMAP\SERIALCOMM")
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let mut hkey: usize = 0;
    // SAFETY: Standard Win32 read-only registry enumeration of SERIALCOMM with bounded stack buffers.
    unsafe {
        if RegOpenKeyExW(HKEY_LOCAL_MACHINE, subkey.as_ptr(), 0, KEY_READ, &mut hkey) == 0 {
            let mut idx = 0u32;
            loop {
                let mut name_buf = [0u16; 256];
                let mut name_len = name_buf.len() as u32;
                let mut data_buf = [0u16; 256];
                let mut data_bytes = (data_buf.len() * 2) as u32;
                let mut val_type = 0u32;
                let rc = RegEnumValueW(
                    hkey,
                    idx,
                    name_buf.as_mut_ptr(),
                    &mut name_len,
                    std::ptr::null_mut(),
                    &mut val_type,
                    data_buf.as_mut_ptr().cast(),
                    &mut data_bytes,
                );
                if rc != 0 {
                    break;
                }
                if val_type == REG_SZ && data_bytes >= 2 {
                    let u16_count = (data_bytes as usize) / 2;
                    let slice = &data_buf[..u16_count];
                    let end = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
                    let s = OsString::from_wide(&slice[..end])
                        .to_string_lossy()
                        .trim()
                        .to_string();
                    if !s.is_empty() {
                        ports.push(s);
                    }
                }
                idx += 1;
            }
            let _ = RegCloseKey(hkey);
        }

        // Supplement by probing COM1..=COM64 via QueryDosDeviceW
        let mut target_buf = [0u16; 512];
        for n in 1..=64u16 {
            let com = format!("COM{n}");
            let wide: Vec<u16> = std::ffi::OsStr::new(&com)
                .encode_wide()
                .chain(std::iter::once(0))
                .collect();
            if QueryDosDeviceW(wide.as_ptr(), target_buf.as_mut_ptr(), target_buf.len() as u32) != 0
                && !ports.iter().any(|p| p.eq_ignore_ascii_case(&com))
            {
                ports.push(com);
            }
        }
    }

    ports.sort_by_key(|p| {
        p.strip_prefix("COM")
            .or_else(|| p.strip_prefix("com"))
            .and_then(|n| n.parse::<u32>().ok())
            .unwrap_or(u32::MAX)
    });
    ports.dedup_by(|a, b| a.eq_ignore_ascii_case(b));
    Ok(ports)
}

#[cfg(unix)]
pub(super) fn spawn_native_serial_worker(
    mgr: Arc<TerminalManager>,
    session_id: SessionId,
    cfg: NativeSerialConfig,
    cancel_flag: Arc<AtomicBool>,
) -> Result<std::sync::mpsc::Sender<Vec<u8>>, String> {
    use std::ffi::CString;

    let c_path = CString::new(cfg.device.as_str())
        .map_err(|_| "Invalid serial device path".to_string())?;
    // SAFETY: POSIX open/isatty/tcgetattr/tcsetattr on user-specified TTY device descriptor.
    let fd = unsafe {
        libc::open(
            c_path.as_ptr(),
            libc::O_RDWR | libc::O_NOCTTY | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(format!(
            "Cannot open serial port '{}': {}",
            cfg.device,
            std::io::Error::last_os_error()
        ));
    }

    let setup_res = unsafe {
        if libc::isatty(fd) != 1 {
            Err(format!("'{}' is not a TTY / serial character device", cfg.device))
        } else {
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            {
                let _ = libc::ioctl(fd, libc::TIOCEXCL as _);
            }
            let mut tio: libc::termios = std::mem::zeroed();
            if libc::tcgetattr(fd, &mut tio) != 0 {
                Err(format!(
                    "tcgetattr failed on '{}': {}",
                    cfg.device,
                    std::io::Error::last_os_error()
                ))
            } else {
                libc::cfmakeraw(&mut tio);
                tio.c_cflag |= libc::CLOCAL | libc::CREAD;

                tio.c_cflag &= !libc::CSIZE;
                tio.c_cflag |= match cfg.data_bits {
                    5 => libc::CS5,
                    6 => libc::CS6,
                    7 => libc::CS7,
                    _ => libc::CS8,
                };

                match cfg.parity.as_str() {
                    "even" => {
                        tio.c_cflag |= libc::PARENB;
                        tio.c_cflag &= !libc::PARODD;
                    }
                    "odd" => {
                        tio.c_cflag |= libc::PARENB | libc::PARODD;
                    }
                    _ => {
                        tio.c_cflag &= !libc::PARENB;
                    }
                }

                if cfg.stop_bits == 2 {
                    tio.c_cflag |= libc::CSTOPB;
                } else {
                    tio.c_cflag &= !libc::CSTOPB;
                }

                match cfg.flow_control.as_str() {
                    "rtscts" => {
                        tio.c_cflag |= libc::CRTSCTS;
                        tio.c_iflag &= !(libc::IXON | libc::IXOFF | libc::IXANY);
                    }
                    "xonxoff" => {
                        tio.c_cflag &= !libc::CRTSCTS;
                        tio.c_iflag |= libc::IXON | libc::IXOFF;
                    }
                    _ => {
                        tio.c_cflag &= !libc::CRTSCTS;
                        tio.c_iflag &= !(libc::IXON | libc::IXOFF | libc::IXANY);
                    }
                }

                tio.c_cc[libc::VMIN] = 0;
                tio.c_cc[libc::VTIME] = 1;

                let speed_ok = set_unix_termios_baud(&mut tio, cfg.baud);
                if !speed_ok || libc::tcsetattr(fd, libc::TCSANOW, &tio) != 0 {
                    #[cfg(target_os = "macos")]
                    {
                        // macOS IOSSIOSPEED ioctl fallback for arbitrary custom baud rates
                        const IOSSIOSPEED: libc::c_ulong = 0x8004_5402;
                        let mut custom_speed: libc::speed_t = cfg.baud as libc::speed_t;
                        if libc::tcsetattr(fd, libc::TCSANOW, &tio) == 0
                            && libc::ioctl(fd, IOSSIOSPEED, &mut custom_speed) == 0
                        {
                            let _ = libc::tcflush(fd, libc::TCIOFLUSH);
                            Ok(())
                        } else {
                            Err(format!(
                                "Failed to configure baud {} on '{}': {}",
                                cfg.baud,
                                cfg.device,
                                std::io::Error::last_os_error()
                            ))
                        }
                    }
                    #[cfg(not(target_os = "macos"))]
                    {
                        Err(format!(
                            "Failed to configure serial parameters (baud {}) on '{}': {}",
                            cfg.baud,
                            cfg.device,
                            std::io::Error::last_os_error()
                        ))
                    }
                } else {
                    let _ = libc::tcflush(fd, libc::TCIOFLUSH);
                    Ok(())
                }
            }
        }
    };

    if let Err(e) = setup_res {
        unsafe {
            let _ = libc::close(fd);
        }
        return Err(e);
    }

    let (tx, rx) = std::sync::mpsc::channel::<Vec<u8>>();
    std::thread::Builder::new()
        .name(format!("fastshell-serial-{session_id}"))
        .spawn(move || {
            let mut rbuf = [0u8; 4096];
            let mut close_err: Option<String> = None;

            while !cancel_flag.load(Ordering::Relaxed) {
                while let Ok(chunk) = rx.try_recv() {
                    let mut written = 0usize;
                    while written < chunk.len() && !cancel_flag.load(Ordering::Relaxed) {
                        let n = unsafe {
                            libc::write(
                                fd,
                                chunk[written..].as_ptr().cast(),
                                chunk.len() - written,
                            )
                        };
                        if n > 0 {
                            written += n as usize;
                        } else {
                            let err = std::io::Error::last_os_error();
                            if err.kind() == std::io::ErrorKind::WouldBlock
                                || err.kind() == std::io::ErrorKind::Interrupted
                            {
                                std::thread::sleep(Duration::from_millis(5));
                                continue;
                            }
                            close_err = Some(format!("Serial write error: {err}"));
                            cancel_flag.store(true, Ordering::SeqCst);
                            break;
                        }
                    }
                }
                if cancel_flag.load(Ordering::Relaxed) {
                    break;
                }

                let mut pfd = libc::pollfd {
                    fd,
                    events: libc::POLLIN,
                    revents: 0,
                };
                let prc = unsafe { libc::poll(&mut pfd, 1, 35) };
                if prc < 0 {
                    let err = std::io::Error::last_os_error();
                    if err.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    close_err = Some(format!("Serial poll error: {err}"));
                    break;
                }
                if (pfd.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL)) != 0 {
                    close_err = Some("Serial device disconnected".into());
                    break;
                }
                if (pfd.revents & libc::POLLIN) != 0 {
                    let n = unsafe { libc::read(fd, rbuf.as_mut_ptr().cast(), rbuf.len()) };
                    if n > 0 {
                        mgr.emit_custom_output(session_id, &rbuf[..n as usize]);
                    } else if n == 0 {
                        break;
                    } else {
                        let err = std::io::Error::last_os_error();
                        if err.kind() != std::io::ErrorKind::WouldBlock
                            && err.kind() != std::io::ErrorKind::Interrupted
                        {
                            close_err = Some(format!("Serial read error: {err}"));
                            break;
                        }
                    }
                }
            }

            unsafe {
                let _ = libc::close(fd);
            }
            mgr.emit_custom_closed(session_id, close_err);
        })
        .map_err(|e| {
            unsafe {
                let _ = libc::close(fd);
            }
            format!("Failed to start serial I/O thread: {e}")
        })?;

    Ok(tx)
}

#[cfg(target_os = "macos")]
unsafe fn set_unix_termios_baud(tio: &mut libc::termios, baud: u32) -> bool {
    unsafe { libc::cfsetspeed(tio, baud as libc::speed_t) == 0 }
}

#[cfg(all(unix, not(target_os = "macos")))]
unsafe fn set_unix_termios_baud(tio: &mut libc::termios, baud: u32) -> bool {
    let speed = match baud {
        1200 => libc::B1200,
        2400 => libc::B2400,
        4800 => libc::B4800,
        9600 => libc::B9600,
        19200 => libc::B19200,
        38400 => libc::B38400,
        57600 => libc::B57600,
        115200 => libc::B115200,
        230400 => libc::B230400,
        _ => return false,
    };
    unsafe { libc::cfsetispeed(tio, speed) == 0 && libc::cfsetospeed(tio, speed) == 0 }
}

#[cfg(windows)]
pub(super) fn spawn_native_serial_worker(
    mgr: Arc<TerminalManager>,
    session_id: SessionId,
    cfg: NativeSerialConfig,
    cancel_flag: Arc<AtomicBool>,
) -> Result<std::sync::mpsc::Sender<Vec<u8>>, String> {
    use std::os::windows::ffi::OsStrExt;

    const GENERIC_READ: u32 = 0x8000_0000;
    const GENERIC_WRITE: u32 = 0x4000_0000;
    const OPEN_EXISTING: u32 = 3;
    const INVALID_HANDLE_VALUE: isize = -1;
    const PURGE_TXCLEAR: u32 = 0x0004;
    const PURGE_RXCLEAR: u32 = 0x0008;

    #[repr(C)]
    struct DCB {
        dcb_length: u32,
        baud_rate: u32,
        flags: u32,
        w_reserved: u16,
        x_on_lim: u16,
        x_off_lim: u16,
        byte_size: u8,
        parity: u8,
        pub(super) stop_bits: u8,
        x_on_char: i8,
        x_off_char: i8,
        error_char: i8,
        eof_char: i8,
        evt_char: i8,
        w_reserved1: u16,
    }

    #[repr(C)]
    struct COMMTIMEOUTS {
        read_interval_timeout: u32,
        read_total_timeout_multiplier: u32,
        read_total_timeout_constant: u32,
        write_total_timeout_multiplier: u32,
        write_total_timeout_constant: u32,
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn CreateFileW(
            file_name: *const u16,
            desired_access: u32,
            share_mode: u32,
            security_attrs: *const core::ffi::c_void,
            creation_disposition: u32,
            flags_and_attrs: u32,
            template_file: isize,
        ) -> isize;
        fn SetupComm(file: isize, in_queue: u32, out_queue: u32) -> i32;
        fn GetCommState(file: isize, dcb: *mut DCB) -> i32;
        fn SetCommState(file: isize, dcb: *const DCB) -> i32;
        fn SetCommTimeouts(file: isize, timeouts: *const COMMTIMEOUTS) -> i32;
        fn PurgeComm(file: isize, flags: u32) -> i32;
        fn ReadFile(
            file: isize,
            buffer: *mut u8,
            bytes_to_read: u32,
            bytes_read: *mut u32,
            overlapped: *mut core::ffi::c_void,
        ) -> i32;
        fn WriteFile(
            file: isize,
            buffer: *const u8,
            bytes_to_write: u32,
            bytes_written: *mut u32,
            overlapped: *mut core::ffi::c_void,
        ) -> i32;
        fn CloseHandle(object: isize) -> i32;
    }

    let clean_dev = cfg.device.trim().trim_start_matches(r"\\.\");
    let win_path = format!(r"\\.\{clean_dev}");
    let wide_path: Vec<u16> = std::ffi::OsStr::new(&win_path)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();

    // SAFETY: Standard Win32 synchronous serial port initialization via CreateFileW + DCB + COMMTIMEOUTS.
    let handle = unsafe {
        CreateFileW(
            wide_path.as_ptr(),
            GENERIC_READ | GENERIC_WRITE,
            0,
            std::ptr::null(),
            OPEN_EXISTING,
            0,
            0,
        )
    };
    if handle == INVALID_HANDLE_VALUE || handle == 0 {
        return Err(format!(
            "Cannot open serial port '{}': {}",
            cfg.device,
            std::io::Error::last_os_error()
        ));
    }

    let config_res = unsafe {
        let _ = SetupComm(handle, 16384, 16384);
        let mut dcb: DCB = std::mem::zeroed();
        dcb.dcb_length = std::mem::size_of::<DCB>() as u32;
        if GetCommState(handle, &mut dcb) == 0 {
            Err(format!(
                "GetCommState failed on '{}': {}",
                cfg.device,
                std::io::Error::last_os_error()
            ))
        } else {
            dcb.baud_rate = cfg.baud;
            dcb.byte_size = cfg.data_bits;
            dcb.parity = match cfg.parity.as_str() {
                "odd" => 1,
                "even" => 2,
                _ => 0,
            };
            dcb.stop_bits = if cfg.stop_bits == 2 { 2 } else { 0 };

            // Bit 0: fBinary = 1, Bit 1: fParity, Bit 2: fOutxCtsFlow, Bits 4..5: fDtrControl,
            // Bit 8: fOutX, Bit 9: fInX, Bits 12..13: fRtsControl
            let mut flags: u32 = 1; // fBinary
            if dcb.parity != 0 {
                flags |= 1 << 1; // fParity
            }
            flags |= 1 << 4; // DTR_CONTROL_ENABLE (1)
            match cfg.flow_control.as_str() {
                "rtscts" => {
                    flags |= 1 << 2; // fOutxCtsFlow
                    flags |= 2 << 12; // RTS_CONTROL_HANDSHAKE (2)
                }
                "xonxoff" => {
                    flags |= 1 << 8; // fOutX
                    flags |= 1 << 9; // fInX
                    flags |= 1 << 12; // RTS_CONTROL_ENABLE (1)
                }
                _ => {
                    flags |= 1 << 12; // RTS_CONTROL_ENABLE (1)
                }
            }
            dcb.flags = flags;
            if dcb.x_on_char == 0 {
                dcb.x_on_char = 0x11;
            }
            if dcb.x_off_char == 0 {
                dcb.x_off_char = 0x13;
            }

            if SetCommState(handle, &dcb) == 0 {
                Err(format!(
                    "SetCommState failed on '{}': {}",
                    cfg.device,
                    std::io::Error::last_os_error()
                ))
            } else {
                let timeouts = COMMTIMEOUTS {
                    read_interval_timeout: 15,
                    read_total_timeout_multiplier: 0,
                    read_total_timeout_constant: 35,
                    write_total_timeout_multiplier: 0,
                    write_total_timeout_constant: 500,
                };
                if SetCommTimeouts(handle, &timeouts) == 0 {
                    Err(format!(
                        "SetCommTimeouts failed on '{}': {}",
                        cfg.device,
                        std::io::Error::last_os_error()
                    ))
                } else {
                    let _ = PurgeComm(handle, PURGE_RXCLEAR | PURGE_TXCLEAR);
                    Ok(())
                }
            }
        }
    };

    if let Err(e) = config_res {
        unsafe {
            let _ = CloseHandle(handle);
        }
        return Err(e);
    }

    let (tx, rx) = std::sync::mpsc::channel::<Vec<u8>>();
    std::thread::Builder::new()
        .name(format!("fastshell-win-serial-{session_id}"))
        .spawn(move || {
            let mut rbuf = [0u8; 4096];
            let mut close_err: Option<String> = None;

            while !cancel_flag.load(Ordering::Relaxed) {
                while let Ok(chunk) = rx.try_recv() {
                    let mut written_total = 0usize;
                    while written_total < chunk.len() && !cancel_flag.load(Ordering::Relaxed) {
                        let mut written = 0u32;
                        let ok = unsafe {
                            WriteFile(
                                handle,
                                chunk[written_total..].as_ptr(),
                                (chunk.len() - written_total) as u32,
                                &mut written,
                                std::ptr::null_mut(),
                            )
                        };
                        if ok == 0 {
                            close_err = Some(format!(
                                "Serial WriteFile failed: {}",
                                std::io::Error::last_os_error()
                            ));
                            cancel_flag.store(true, Ordering::SeqCst);
                            break;
                        }
                        if written == 0 {
                            break;
                        }
                        written_total += written as usize;
                    }
                }
                if cancel_flag.load(Ordering::Relaxed) {
                    break;
                }

                let mut got = 0u32;
                let ok = unsafe {
                    ReadFile(
                        handle,
                        rbuf.as_mut_ptr(),
                        rbuf.len() as u32,
                        &mut got,
                        std::ptr::null_mut(),
                    )
                };
                if ok == 0 {
                    if !cancel_flag.load(Ordering::Relaxed) {
                        close_err = Some(format!(
                            "Serial ReadFile failed: {}",
                            std::io::Error::last_os_error()
                        ));
                    }
                    break;
                }
                if got > 0 {
                    mgr.emit_custom_output(session_id, &rbuf[..got as usize]);
                }
            }

            unsafe {
                let _ = CloseHandle(handle);
            }
            mgr.emit_custom_closed(session_id, close_err);
        })
        .map_err(|e| {
            unsafe {
                let _ = CloseHandle(handle);
            }
            format!("Failed to start Windows serial I/O thread: {e}")
        })?;

    Ok(tx)
}
