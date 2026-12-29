use fastshell_filesql::{types::error_response_json, FederatedDuckSession};
use std::ffi::CString;
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Mutex;
use std::{ptr, slice};

const FS_OK_CODE: i32 = 0;
const FS_INVALID_CODE: i32 = 2;
const FS_INTERNAL_CODE: i32 = 9;
const MAX_FILESQL_RPC_BYTES: usize = 256 * 1024 * 1024; // 256 MiB safety bound for large API/DB payloads

#[repr(C)]
pub struct FsFileSqlSession {
    _opaque: [u8; 0],
}

struct FileSqlFfiHandle {
    inner: Mutex<FederatedDuckSession>,
}

fn write_cstring_out(text: String, out_json: *mut *mut c_char, out_len: *mut usize) -> i32 {
    // Sanitize interior NUL bytes if any ever appear in arbitrary text data
    let clean = if text.as_bytes().contains(&0) {
        text.replace('\0', "\u{fffd}")
    } else {
        text
    };
    let byte_len = clean.len();
    let Ok(cstr) = CString::new(clean) else {
        return FS_INTERNAL_CODE;
    };
    let raw = cstr.into_raw();
    // SAFETY: caller validated `out_json` is non-null and writable; `out_len` is optional.
    unsafe {
        out_json.write(raw);
        if !out_len.is_null() {
            out_len.write(byte_len);
        }
    }
    FS_OK_CODE
}

#[no_mangle]
pub unsafe extern "C" fn fs_filesql_session_open(out: *mut *mut FsFileSqlSession) -> i32 {
    if out.is_null() {
        return FS_INVALID_CODE;
    }
    // SAFETY: caller provides writable pointer storage.
    unsafe {
        out.write(ptr::null_mut());
    }
    catch_unwind(AssertUnwindSafe(|| match FederatedDuckSession::new() {
        Ok(session) => {
            let boxed = Box::new(FileSqlFfiHandle {
                inner: Mutex::new(session),
            });
            // SAFETY: transferring ownership of newly allocated handle to caller.
            unsafe {
                out.write(Box::into_raw(boxed).cast::<FsFileSqlSession>());
            }
            FS_OK_CODE
        }
        Err(_) => FS_INTERNAL_CODE,
    }))
    .unwrap_or(FS_INTERNAL_CODE)
}

#[no_mangle]
pub unsafe extern "C" fn fs_filesql_session_close(session: *mut FsFileSqlSession) {
    if session.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: caller transfers exclusive ownership of a handle created by `fs_filesql_session_open`.
        unsafe {
            drop(Box::from_raw(session.cast::<FileSqlFfiHandle>()));
        }
    }));
}

#[no_mangle]
pub unsafe extern "C" fn fs_filesql_session_call(
    session: *mut FsFileSqlSession,
    request_json: *const u8,
    request_len: usize,
    out_json: *mut *mut c_char,
    out_len: *mut usize,
) -> i32 {
    if out_json.is_null() {
        return FS_INVALID_CODE;
    }
    // SAFETY: caller provides writable output pointers.
    unsafe {
        out_json.write(ptr::null_mut());
        if !out_len.is_null() {
            out_len.write(0);
        }
    }
    if session.is_null()
        || request_json.is_null()
        || request_len == 0
        || request_len > MAX_FILESQL_RPC_BYTES
    {
        return FS_INVALID_CODE;
    }

    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: caller lends a live session handle and valid UTF-8 request slice for the duration of this call.
        let Some(handle) = (unsafe { session.cast::<FileSqlFfiHandle>().as_ref() }) else {
            return FS_INVALID_CODE;
        };
        let bytes = unsafe { slice::from_raw_parts(request_json, request_len) };
        let Ok(req_str) = std::str::from_utf8(bytes) else {
            return write_cstring_out(
                error_response_json("Request JSON is not valid UTF-8"),
                out_json,
                out_len,
            );
        };
        let response = match handle.inner.lock() {
            Ok(mut guard) => guard.handle_rpc_json(req_str),
            Err(_) => error_response_json("DuckDB session mutex poisoned"),
        };
        write_cstring_out(response, out_json, out_len)
    }))
    .unwrap_or(FS_INTERNAL_CODE)
}

#[no_mangle]
pub unsafe extern "C" fn fs_filesql_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `ptr` was allocated by `CString::into_raw` in `fs_filesql_session_call`.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }));
}
