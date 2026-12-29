//! C-FFI extensions for PuTTY `.ppk` (v2/v3 Argon2) conversion and pure-Rust ZMODEM (`rz`/`sz`).

use crate::{code, copy_utf8, guard, key_inputs, INVALID, OK};
use fastshell_engine::{
    zmodem::{self, ZmodemDetector, ZmodemDirection, ZmodemSession, ZmodemStatus},
    Engine, Problem,
};
use std::path::PathBuf;
use std::{ptr, slice};

const LIMIT: i32 = 5;

#[repr(C)]
pub struct FsZmodemDetector {
    _opaque: [u8; 0],
}

#[repr(C)]
pub struct FsZmodemSession {
    _opaque: [u8; 0],
}

#[repr(C)]
pub struct FsZmodemProgress {
    pub file_bytes_done: u64,
    pub file_bytes_total: u64,
    pub files_completed: u32,
    pub files_total: u32,
}

/// Converts a PuTTY `.ppk` v2/v3 (unencrypted, AES-256-CBC, or Argon2id/i/d) private key
/// into canonical unencrypted OpenSSH PEM (`-----BEGIN OPENSSH PRIVATE KEY-----`).
#[no_mangle]
pub unsafe extern "C" fn fs_ssh_convert_ppk_to_openssh(
    ppk: *const u8,
    ppk_len: usize,
    passphrase: *const u8,
    passphrase_len: usize,
    out_pem: *mut u8,
    out_capacity: usize,
    out_len: *mut usize,
) -> i32 {
    if out_len.is_null() || (out_capacity > 0 && out_pem.is_null()) {
        return INVALID;
    }
    // SAFETY: caller provides writable `out_len` storage.
    unsafe {
        out_len.write(0);
    }
    guard(None, || {
        // SAFETY: caller lends input byte buffers for the duration of the call.
        let Some((ppk_slice, pass_slice)) =
            (unsafe { key_inputs(ppk, ppk_len, passphrase, passphrase_len) })
        else {
            return INVALID;
        };
        match Engine::convert_ppk_to_openssh(ppk_slice, pass_slice) {
            Ok(mut pem) => {
                let len = pem.len();
                // SAFETY: `out_len` was checked non-null above.
                unsafe {
                    out_len.write(len);
                }
                let rc = if out_pem.is_null() || out_capacity < len {
                    LIMIT
                } else {
                    // SAFETY: `out_pem` has at least `len <= out_capacity` writable bytes.
                    unsafe {
                        ptr::copy_nonoverlapping(pem.as_ptr(), out_pem, len);
                    }
                    OK
                };
                pem.fill(0);
                rc
            }
            Err(problem) => code(problem),
        }
    })
}

#[no_mangle]
pub extern "C" fn fs_zmodem_detector_create() -> *mut FsZmodemDetector {
    let Ok(ptr) = std::panic::catch_unwind(|| {
        Box::into_raw(Box::new(ZmodemDetector::new())).cast::<FsZmodemDetector>()
    }) else {
        return ptr::null_mut();
    };
    ptr
}

#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_detector_reset(detector: *mut FsZmodemDetector) {
    if let Some(det) = unsafe { detector.cast::<ZmodemDetector>().as_mut() } {
        let _ = guard(None, || {
            det.reset();
            OK
        });
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_detector_destroy(detector: *mut FsZmodemDetector) {
    if !detector.is_null() {
        let _ = guard(None, || {
            drop(unsafe { Box::from_raw(detector.cast::<ZmodemDetector>()) });
            OK
        });
    }
}

/// Feeds terminal output bytes into the ZMODEM sliding-window detector.
/// Returns `0` when no ZMODEM handshake was detected, `1` for remote `sz` (`ZRQINIT` -> download),
/// `2` for remote `rz` (`ZRINIT` -> upload), or `< 0` on invalid arguments.
#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_detector_feed(
    detector: *mut FsZmodemDetector,
    bytes: *const u8,
    len: usize,
    out_zf0: *mut u8,
    out_prefix_len: *mut usize,
) -> i32 {
    let Some(det) = (unsafe { detector.cast::<ZmodemDetector>().as_mut() }) else {
        return -INVALID;
    };
    if len > 0 && bytes.is_null() {
        return -INVALID;
    }
    guard(None, || {
        let chunk = if len == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(bytes, len) }
        };
        match det.feed(chunk) {
            None => 0,
            Some(found) => {
                unsafe {
                    if !out_zf0.is_null() {
                        out_zf0.write(found.receiver_flags_zf0);
                    }
                    if !out_prefix_len.is_null() {
                        out_prefix_len.write(found.prefix_len);
                    }
                }
                match found.direction {
                    ZmodemDirection::Download => 1,
                    ZmodemDirection::Upload => 2,
                }
            }
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_start_receive(
    save_dir: *const u8,
    save_dir_len: usize,
    overwrite: i32,
    out_session: *mut *mut FsZmodemSession,
) -> i32 {
    if out_session.is_null() || !(0..=1).contains(&overwrite) {
        return INVALID;
    }
    unsafe {
        out_session.write(ptr::null_mut());
    }
    guard(None, || {
        let Ok(dir_str) = (unsafe { copy_utf8(save_dir, save_dir_len, 4096) }) else {
            return INVALID;
        };
        if dir_str.is_empty() {
            return INVALID;
        }
        match ZmodemSession::new_receive(PathBuf::from(dir_str), overwrite == 1) {
            Ok(sess) => {
                let raw = Box::into_raw(Box::new(sess)).cast::<FsZmodemSession>();
                unsafe {
                    out_session.write(raw);
                }
                OK
            }
            Err(_) => code(Problem::Invalid),
        }
    })
}

/// Starts a ZMODEM `sz` upload session for one or more newline-separated absolute file paths.
#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_start_send(
    paths_utf8: *const u8,
    paths_len: usize,
    initial_zf0: u8,
    out_session: *mut *mut FsZmodemSession,
) -> i32 {
    if out_session.is_null() {
        return INVALID;
    }
    unsafe {
        out_session.write(ptr::null_mut());
    }
    guard(None, || {
        let Ok(raw_paths) = (unsafe { copy_utf8(paths_utf8, paths_len, 64 * 1024) }) else {
            return INVALID;
        };
        let files: Vec<PathBuf> = raw_paths
            .split('\n')
            .filter(|line| !line.is_empty())
            .map(PathBuf::from)
            .collect();
        if files.is_empty() {
            return INVALID;
        }
        match ZmodemSession::new_send(files, initial_zf0) {
            Ok(sess) => {
                let raw = Box::into_raw(Box::new(sess)).cast::<FsZmodemSession>();
                unsafe {
                    out_session.write(raw);
                }
                OK
            }
            Err(_) => code(Problem::Invalid),
        }
    })
}

/// Feeds incoming PTY bytes into an active ZMODEM session and writes current status (`0` Running,
/// `1` Completed, `2` Aborted, `3` Failed) into `*out_status`.
#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_session_feed(
    session: *mut FsZmodemSession,
    bytes: *const u8,
    len: usize,
    out_status: *mut i32,
) -> i32 {
    let Some(sess) = (unsafe { session.cast::<ZmodemSession>().as_mut() }) else {
        return INVALID;
    };
    if out_status.is_null() || (len > 0 && bytes.is_null()) {
        return INVALID;
    }
    guard(None, || {
        let slice = if len == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(bytes, len) }
        };
        let st = sess.feed(slice);
        unsafe {
            out_status.write(match st {
                ZmodemStatus::Running => 0,
                ZmodemStatus::Completed => 1,
                ZmodemStatus::Aborted => 2,
                ZmodemStatus::Failed => 3,
            });
        }
        OK
    })
}

/// Copies pending outgoing ZMODEM wire bytes into `out_buf`. If `out_buf` is NULL or `out_capacity`
/// is smaller than the pending byte count, leaves the pending buffer intact, writes the required
/// byte count into `*out_len`, and returns `FS_LIMIT` (`5`).
#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_session_take_outgoing(
    session: *mut FsZmodemSession,
    out_buf: *mut u8,
    out_capacity: usize,
    out_len: *mut usize,
) -> i32 {
    let Some(sess) = (unsafe { session.cast::<ZmodemSession>().as_mut() }) else {
        return INVALID;
    };
    if out_len.is_null() || (out_capacity > 0 && out_buf.is_null()) {
        return INVALID;
    }
    unsafe {
        out_len.write(0);
    }
    guard(None, || {
        let len = sess.peek_outgoing().len();
        unsafe {
            out_len.write(len);
        }
        if len == 0 {
            return OK;
        }
        if out_buf.is_null() || out_capacity < len {
            return LIMIT;
        }
        let pending = sess.take_outgoing();
        unsafe {
            ptr::copy_nonoverlapping(pending.as_ptr(), out_buf, len);
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_session_progress(
    session: *const FsZmodemSession,
    out_progress: *mut FsZmodemProgress,
    name_buf: *mut u8,
    name_capacity: usize,
    out_name_len: *mut usize,
) -> i32 {
    let Some(sess) = (unsafe { session.cast::<ZmodemSession>().as_ref() }) else {
        return INVALID;
    };
    if out_progress.is_null() || (name_capacity > 0 && name_buf.is_null()) {
        return INVALID;
    }
    guard(None, || {
        let p = sess.progress();
        unsafe {
            out_progress.write(FsZmodemProgress {
                file_bytes_done: p.file_bytes_done,
                file_bytes_total: p.file_bytes_total,
                files_completed: p.files_completed,
                files_total: p.files_total,
            });
            let name_bytes = p.current_file.as_bytes();
            let copy_len = name_bytes.len().min(name_capacity);
            if copy_len > 0 && !name_buf.is_null() {
                ptr::copy_nonoverlapping(name_bytes.as_ptr(), name_buf, copy_len);
            }
            if !out_name_len.is_null() {
                out_name_len.write(copy_len);
            }
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_abort_sequence(
    out_buf: *mut u8,
    out_capacity: usize,
    out_len: *mut usize,
) -> i32 {
    if out_len.is_null() || (out_capacity > 0 && out_buf.is_null()) {
        return INVALID;
    }
    let seq = zmodem::abort_sequence();
    unsafe {
        out_len.write(seq.len());
    }
    if out_buf.is_null() || out_capacity < seq.len() {
        return LIMIT;
    }
    unsafe {
        ptr::copy_nonoverlapping(seq.as_ptr(), out_buf, seq.len());
    }
    OK
}

#[no_mangle]
pub unsafe extern "C" fn fs_zmodem_session_destroy(session: *mut FsZmodemSession) {
    if !session.is_null() {
        let _ = guard(None, || {
            drop(unsafe { Box::from_raw(session.cast::<ZmodemSession>()) });
            OK
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zmodem_ffi_detector_and_session_roundtrip() {
        let det = fs_zmodem_detector_create();
        assert!(!det.is_null());

        let banner = b"rz waiting.**\x18B0100000023be50\r\n\x11";
        let mut zf0 = 0u8;
        let mut prefix_len = 0usize;
        let kind = unsafe {
            fs_zmodem_detector_feed(
                det,
                banner.as_ptr(),
                banner.len(),
                &raw mut zf0,
                &raw mut prefix_len,
            )
        };
        assert_eq!(kind, 2); // Upload (remote `rz`)
        assert_eq!(zf0, 0x23);
        assert_eq!(prefix_len, b"rz waiting.".len());

        let tmp = std::env::temp_dir().join(format!("fastshell-ffi-zm-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&tmp);
        let src_file = tmp.join("payload.txt");
        std::fs::write(&src_file, b"zmodem-ffi-ok").unwrap();
        let recv_dir = tmp.join("recv");
        std::fs::create_dir_all(&recv_dir).unwrap();

        let mut rx_sess: *mut FsZmodemSession = ptr::null_mut();
        let recv_dir_str = recv_dir.to_string_lossy();
        assert_eq!(
            unsafe {
                fs_zmodem_start_receive(
                    recv_dir_str.as_ptr(),
                    recv_dir_str.len(),
                    1,
                    &raw mut rx_sess,
                )
            },
            OK
        );

        // Drain initial ZRINIT via size-probe (NULL/0 -> LIMIT without losing bytes!) then copy
        let mut needed = 0usize;
        assert_eq!(
            unsafe { fs_zmodem_session_take_outgoing(rx_sess, ptr::null_mut(), 0, &raw mut needed) },
            LIMIT
        );
        assert!(needed > 0);
        let mut rx_out = vec![0u8; needed];
        let mut copied = 0usize;
        assert_eq!(
            unsafe {
                fs_zmodem_session_take_outgoing(
                    rx_sess,
                    rx_out.as_mut_ptr(),
                    rx_out.len(),
                    &raw mut copied,
                )
            },
            OK
        );
        assert_eq!(copied, needed);

        let mut tx_sess: *mut FsZmodemSession = ptr::null_mut();
        let src_str = src_file.to_string_lossy();
        assert_eq!(
            unsafe {
                fs_zmodem_start_send(src_str.as_ptr(), src_str.len(), zf0, &raw mut tx_sess)
            },
            OK
        );

        let mut rx_status = 0i32;
        let mut tx_status = 0i32;
        for _ in 0..16 {
            let mut tx_len = 0usize;
            let _ = unsafe {
                fs_zmodem_session_take_outgoing(tx_sess, ptr::null_mut(), 0, &raw mut tx_len)
            };
            if tx_len > 0 {
                let mut buf = vec![0u8; tx_len];
                unsafe {
                    fs_zmodem_session_take_outgoing(
                        tx_sess,
                        buf.as_mut_ptr(),
                        buf.len(),
                        &raw mut tx_len,
                    );
                    fs_zmodem_session_feed(rx_sess, buf.as_ptr(), tx_len, &raw mut rx_status);
                }
            }
            let mut rx_len = 0usize;
            let _ = unsafe {
                fs_zmodem_session_take_outgoing(rx_sess, ptr::null_mut(), 0, &raw mut rx_len)
            };
            if rx_len > 0 {
                let mut buf = vec![0u8; rx_len];
                unsafe {
                    fs_zmodem_session_take_outgoing(
                        rx_sess,
                        buf.as_mut_ptr(),
                        buf.len(),
                        &raw mut rx_len,
                    );
                    fs_zmodem_session_feed(tx_sess, buf.as_ptr(), rx_len, &raw mut tx_status);
                }
            }
            if rx_status == 1 && tx_status == 1 {
                break;
            }
        }
        assert_eq!(rx_status, 1);
        assert_eq!(tx_status, 1);
        assert_eq!(
            std::fs::read(recv_dir.join("payload.txt")).unwrap(),
            b"zmodem-ffi-ok"
        );

        unsafe {
            fs_zmodem_session_destroy(tx_sess);
            fs_zmodem_session_destroy(rx_sess);
            fs_zmodem_detector_destroy(det);
        }
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(feature = "ssh")]
    #[test]
    fn ppk_v3_argon2_ffi_conversion_works() {
        let ppk = b"PuTTY-User-Key-File-3: ssh-ed25519\n\
Encryption: aes256-cbc\n\
Comment: user@example.com\n\
Public-Lines: 2\n\
AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XF\n\
Sqti\n\
Key-Derivation: Argon2id\n\
Argon2-Memory: 8192\n\
Argon2-Passes: 34\n\
Argon2-Parallelism: 1\n\
Argon2-Salt: 63d1d43f7bf7700720496646a2f5ec17\n\
Private-Lines: 1\n\
DyWtExZ3dxFutnb12tIwXBC6kWdozrvP+r6faHKBGDb4+qEar9XBiC0BmGySMHUi\n\
Private-MAC: 52fd00d4ef47ebc506e4e709486c0c6bc0606e24fe2c6cb1b3d168f4da238a66\n";

        let mut out_len = 0usize;
        // Size probe with NULL buffer returns LIMIT (5) and exact required size
        assert_eq!(
            unsafe {
                fs_ssh_convert_ppk_to_openssh(
                    ppk.as_ptr(),
                    ppk.len(),
                    b"123".as_ptr(),
                    3,
                    ptr::null_mut(),
                    0,
                    &raw mut out_len,
                )
            },
            LIMIT
        );
        assert!(out_len > 100);

        let mut pem = vec![0u8; out_len];
        assert_eq!(
            unsafe {
                fs_ssh_convert_ppk_to_openssh(
                    ppk.as_ptr(),
                    ppk.len(),
                    b"123".as_ptr(),
                    3,
                    pem.as_mut_ptr(),
                    pem.len(),
                    &raw mut out_len,
                )
            },
            OK
        );
        assert!(pem.starts_with(b"-----BEGIN OPENSSH PRIVATE KEY-----\n"));
    }
}
