//! C-FFI Bridge for `fastshell-mcp` (`core/crates/ffi/src/mcp_ffi.rs`).
//!
//! Exposes non-blocking async request dispatch, configuration persistence, status queries,
//! one-click MCP client JSON config generation, Zero-Trust text redaction, offline FileSQL/NetDiag
//! helpers, and live Audit Ledger reading to the macOS Swift native app (`app/FastShell`).

use crate::{INVALID, INTERNAL, OK};
use fastshell_mcp::{
    audit::clear_in_dir, audit::list_recent_from_dir, execute_offline_filesql,
    generate_mcp_client_config, run_offline_netdiag, BoxHostFuture, McpBridgeServer,
    McpBridgeStatus, McpGatewayConfig, McpHostHandler, McpToolRequest, ZeroTrustRedactor,
    BRIDGE_STATE_FILENAME,
};
use std::collections::HashMap;
use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use std::{ptr, slice};
use tokio::runtime::{Builder as RuntimeBuilder, Runtime};
use tokio::sync::oneshot;

pub type FsMcpDispatchCallback = Option<
    unsafe extern "C" fn(
        userdata: *mut c_void,
        request_id: u64,
        request_json: *const u8,
        request_len: usize,
    ),
>;

#[derive(Clone, Copy)]
struct SendableUserdata(usize);

impl SendableUserdata {
    fn as_ptr(self) -> *mut c_void {
        self.0 as *mut c_void
    }
}

type PendingReplyMap = HashMap<u64, oneshot::Sender<Result<serde_json::Value, String>>>;

pub struct FsMcpBridge {
    runtime: Runtime,
    server: Mutex<Option<McpBridgeServer>>,
    pending: Arc<Mutex<PendingReplyMap>>,
    app_data_dir: PathBuf,
}

pub struct FsMcpBuffer {
    bytes: Vec<u8>,
}

fn ffi_guard(f: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(INTERNAL)
}

unsafe fn read_utf8_arg(ptr: *const u8, len: usize, max_len: usize) -> Result<String, i32> {
    if len > max_len || (len > 0 && ptr.is_null()) {
        return Err(INVALID);
    }
    if len == 0 {
        return Ok(String::new());
    }
    // SAFETY: caller lends a valid contiguous byte buffer for the duration of the FFI call.
    let bytes = unsafe { slice::from_raw_parts(ptr, len) };
    std::str::from_utf8(bytes)
        .map(str::to_owned)
        .map_err(|_| INVALID)
}

unsafe fn write_out_buffer(out: *mut *mut FsMcpBuffer, bytes: Vec<u8>) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    let boxed = Box::new(FsMcpBuffer { bytes });
    // SAFETY: caller supplies writable aligned pointer storage.
    unsafe {
        out.write(Box::into_raw(boxed));
    }
    OK
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_buffer_bytes(buffer: *const FsMcpBuffer) -> *const u8 {
    // SAFETY: caller lends a live or null `FsMcpBuffer` returned by `fs_mcp_*`.
    let Some(buf) = (unsafe { buffer.as_ref() }) else {
        return ptr::null();
    };
    if buf.bytes.is_empty() {
        ptr::null()
    } else {
        buf.bytes.as_ptr()
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_buffer_len(buffer: *const FsMcpBuffer) -> usize {
    // SAFETY: caller lends a live or null `FsMcpBuffer`.
    let Some(buf) = (unsafe { buffer.as_ref() }) else {
        return 0;
    };
    buf.bytes.len()
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_buffer_free(buffer: *mut FsMcpBuffer) {
    if !buffer.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| {
            // SAFETY: pointer was allocated by `Box::into_raw` in `write_out_buffer` and freed once.
            drop(unsafe { Box::from_raw(buffer) });
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_bridge_start(
    app_data_dir: *const u8,
    app_data_dir_len: usize,
    config_json: *const u8,
    config_json_len: usize,
    callback: FsMcpDispatchCallback,
    userdata: *mut c_void,
    out: *mut *mut FsMcpBridge,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: caller supplies writable output pointer storage.
    unsafe {
        out.write(ptr::null_mut());
    }
    let Some(cb) = callback else {
        return INVALID;
    };
    ffi_guard(|| {
        // SAFETY: input slices are borrowed for this call only.
        let Ok(dir_str) = (unsafe { read_utf8_arg(app_data_dir, app_data_dir_len, 4096) }) else {
            return INVALID;
        };
        if dir_str.trim().is_empty() {
            return INVALID;
        }
        // SAFETY: optional JSON config slice borrowed for this call only.
        let Ok(cfg_str) = (unsafe { read_utf8_arg(config_json, config_json_len, 65_536) }) else {
            return INVALID;
        };

        let dir_path = PathBuf::from(dir_str.trim());
        let initial_cfg = if cfg_str.trim().is_empty() {
            McpGatewayConfig::load_from_dir(&dir_path)
        } else {
            match serde_json::from_str::<McpGatewayConfig>(&cfg_str) {
                Ok(c) => {
                    let _ = c.save_to_dir(&dir_path);
                    c
                }
                Err(_) => return INVALID,
            }
        };

        let Ok(runtime) = RuntimeBuilder::new_multi_thread()
            .worker_threads(2)
            .thread_name("fs-mcp-bridge")
            .enable_all()
            .build()
        else {
            return INTERNAL;
        };

        let pending: Arc<Mutex<PendingReplyMap>> = Arc::new(Mutex::new(HashMap::new()));
        let next_id = Arc::new(AtomicU64::new(1));
        let send_ud = SendableUserdata(userdata as usize);
        let pending_for_cb = Arc::clone(&pending);

        let handler: McpHostHandler = Arc::new(move |req: McpToolRequest| -> BoxHostFuture {
            let pending_map = Arc::clone(&pending_for_cb);
            let req_id = next_id.fetch_add(1, Ordering::Relaxed);
            let ud = send_ud;
            Box::pin(async move {
                let payload = serde_json::to_vec(&req).map_err(|e| e.to_string())?;
                let (tx, rx) = oneshot::channel();
                {
                    let mut guard = pending_map.lock().unwrap_or_else(|e| e.into_inner());
                    guard.insert(req_id, tx);
                }
                // SAFETY: Swift host guarantees `cb` and `userdata` remain valid until `fs_mcp_bridge_stop`
                // returns, and `payload` remains alive across this synchronous callback invocation.
                unsafe {
                    cb(ud.as_ptr(), req_id, payload.as_ptr(), payload.len());
                }

                match tokio::time::timeout(Duration::from_secs(55), rx).await {
                    Ok(Ok(res)) => res,
                    Ok(Err(_)) => Err("FastShell host dropped MCP request without completing".into()),
                    Err(_) => {
                        let mut guard = pending_map.lock().unwrap_or_else(|e| e.into_inner());
                        guard.remove(&req_id);
                        Err("Timed out waiting for FastShell host response".into())
                    }
                }
            })
        });

        let start_res = runtime.block_on(McpBridgeServer::start(
            dir_path.clone(),
            "macos-native",
            initial_cfg,
            handler,
        ));

        let Ok(server) = start_res else {
            return INTERNAL;
        };

        let handle = Box::new(FsMcpBridge {
            runtime,
            server: Mutex::new(Some(server)),
            pending,
            app_data_dir: dir_path,
        });
        // SAFETY: `out` was validated non-null above.
        unsafe {
            out.write(Box::into_raw(handle));
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_bridge_complete(
    bridge: *mut FsMcpBridge,
    request_id: u64,
    is_ok: i32,
    result_json: *const u8,
    result_json_len: usize,
) -> i32 {
    // SAFETY: caller lends a live `FsMcpBridge` handle.
    let Some(handle) = (unsafe { bridge.as_ref() }) else {
        return INVALID;
    };
    ffi_guard(|| {
        // SAFETY: caller lends `result_json` bytes for this call only.
        let Ok(text) = (unsafe { read_utf8_arg(result_json, result_json_len, 16 * 1024 * 1024) }) else {
            return INVALID;
        };
        let tx_opt = {
            let mut guard = handle.pending.lock().unwrap_or_else(|e| e.into_inner());
            guard.remove(&request_id)
        };
        let Some(tx) = tx_opt else {
            return OK;
        };
        if is_ok != 0 {
            let val = serde_json::from_str::<serde_json::Value>(&text)
                .unwrap_or_else(|_| serde_json::Value::String(text));
            let _ = tx.send(Ok(val));
        } else {
            let _ = tx.send(Err(if text.trim().is_empty() {
                "Host execution failed".to_string()
            } else {
                text
            }));
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_bridge_update_config(
    bridge: *mut FsMcpBridge,
    config_json: *const u8,
    config_json_len: usize,
) -> i32 {
    // SAFETY: caller lends a live `FsMcpBridge` handle.
    let Some(handle) = (unsafe { bridge.as_ref() }) else {
        return INVALID;
    };
    ffi_guard(|| {
        // SAFETY: caller lends `config_json` bytes for this call only.
        let Ok(cfg_str) = (unsafe { read_utf8_arg(config_json, config_json_len, 65_536) }) else {
            return INVALID;
        };
        let Ok(cfg) = serde_json::from_str::<McpGatewayConfig>(&cfg_str) else {
            return INVALID;
        };
        let guard = handle.server.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref srv) = *guard {
            if srv.update_config(cfg).is_err() {
                return INTERNAL;
            }
        } else if cfg.save_to_dir(&handle.app_data_dir).is_err() {
            return INTERNAL;
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_bridge_status_json(
    bridge: *const FsMcpBridge,
    app_data_dir: *const u8,
    app_data_dir_len: usize,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: writable output pointer validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: optional bridge pointer and app_data_dir slice borrowed for this call.
        let handle_opt = unsafe { bridge.as_ref() };
        let Ok(dir_str) = (unsafe { read_utf8_arg(app_data_dir, app_data_dir_len, 4096) }) else {
            return INVALID;
        };
        let status = if let Some(h) = handle_opt {
            let guard = h.server.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(ref srv) = *guard {
                srv.status()
            } else {
                offline_status_for_dir(&h.app_data_dir)
            }
        } else {
            let dir = if dir_str.trim().is_empty() {
                fastshell_mcp::primary_app_data_dir()
            } else {
                PathBuf::from(dir_str.trim())
            };
            offline_status_for_dir(&dir)
        };
        let Ok(bytes) = serde_json::to_vec(&status) else {
            return INTERNAL;
        };
        // SAFETY: `out` validated above.
        unsafe { write_out_buffer(out, bytes) }
    })
}

fn offline_status_for_dir(dir: &PathBuf) -> McpBridgeStatus {
    McpBridgeStatus {
        running: false,
        port: None,
        pid: None,
        started_at: None,
        host_kind: None,
        app_data_dir: dir.to_string_lossy().into_owned(),
        bridge_file: dir.join(BRIDGE_STATE_FILENAME).to_string_lossy().into_owned(),
        config: McpGatewayConfig::load_from_dir(dir),
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_bridge_stop(bridge: *mut FsMcpBridge) {
    if !bridge.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| {
            // SAFETY: exclusive ownership transferred back from caller on shutdown.
            let handle = unsafe { Box::from_raw(bridge) };
            if let Some(mut srv) = handle.server.lock().unwrap_or_else(|e| e.into_inner()).take() {
                srv.stop();
            }
            handle.pending.lock().unwrap_or_else(|e| e.into_inner()).clear();
            handle.runtime.shutdown_timeout(Duration::from_millis(250));
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_config_load_json(
    app_data_dir: *const u8,
    app_data_dir_len: usize,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: `out` validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: slice borrowed for this call.
        let Ok(dir_str) = (unsafe { read_utf8_arg(app_data_dir, app_data_dir_len, 4096) }) else {
            return INVALID;
        };
        let dir = if dir_str.trim().is_empty() {
            fastshell_mcp::primary_app_data_dir()
        } else {
            PathBuf::from(dir_str.trim())
        };
        let cfg = McpGatewayConfig::load_from_dir(&dir);
        let Ok(bytes) = serde_json::to_vec(&cfg) else {
            return INTERNAL;
        };
        // SAFETY: `out` validated non-null.
        unsafe { write_out_buffer(out, bytes) }
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_config_save_json(
    app_data_dir: *const u8,
    app_data_dir_len: usize,
    config_json: *const u8,
    config_json_len: usize,
) -> i32 {
    ffi_guard(|| {
        // SAFETY: slices borrowed for this call.
        let Ok(dir_str) = (unsafe { read_utf8_arg(app_data_dir, app_data_dir_len, 4096) }) else {
            return INVALID;
        };
        let Ok(cfg_str) = (unsafe { read_utf8_arg(config_json, config_json_len, 65_536) }) else {
            return INVALID;
        };
        let Ok(cfg) = serde_json::from_str::<McpGatewayConfig>(&cfg_str) else {
            return INVALID;
        };
        let dir = if dir_str.trim().is_empty() {
            fastshell_mcp::primary_app_data_dir()
        } else {
            PathBuf::from(dir_str.trim())
        };
        if cfg.save_to_dir(&dir).is_err() {
            return INTERNAL;
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_audit_list_json(
    app_data_dir: *const u8,
    app_data_dir_len: usize,
    limit: u32,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: `out` validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: slice borrowed for this call.
        let Ok(dir_str) = (unsafe { read_utf8_arg(app_data_dir, app_data_dir_len, 4096) }) else {
            return INVALID;
        };
        let dir = if dir_str.trim().is_empty() {
            fastshell_mcp::primary_app_data_dir()
        } else {
            PathBuf::from(dir_str.trim())
        };
        let items = list_recent_from_dir(&dir, (limit as usize).clamp(1, 500));
        let Ok(bytes) = serde_json::to_vec(&items) else {
            return INTERNAL;
        };
        // SAFETY: `out` validated non-null.
        unsafe { write_out_buffer(out, bytes) }
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_audit_clear(
    app_data_dir: *const u8,
    app_data_dir_len: usize,
) -> i32 {
    ffi_guard(|| {
        // SAFETY: slice borrowed for this call.
        let Ok(dir_str) = (unsafe { read_utf8_arg(app_data_dir, app_data_dir_len, 4096) }) else {
            return INVALID;
        };
        let dir = if dir_str.trim().is_empty() {
            fastshell_mcp::primary_app_data_dir()
        } else {
            PathBuf::from(dir_str.trim())
        };
        if clear_in_dir(&dir).is_err() {
            return INTERNAL;
        }
        OK
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_client_snippet_json(
    client_kind: *const u8,
    client_kind_len: usize,
    fs_bin_path: *const u8,
    fs_bin_path_len: usize,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: `out` validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: slices borrowed for this call.
        let Ok(client) = (unsafe { read_utf8_arg(client_kind, client_kind_len, 128) }) else {
            return INVALID;
        };
        let Ok(bin_path) = (unsafe { read_utf8_arg(fs_bin_path, fs_bin_path_len, 4096) }) else {
            return INVALID;
        };
        let hint = (!bin_path.trim().is_empty()).then_some(bin_path.trim());
        let val = generate_mcp_client_config(&client, hint);
        let Ok(pretty) = serde_json::to_vec_pretty(&val) else {
            return INTERNAL;
        };
        // SAFETY: `out` validated non-null.
        unsafe { write_out_buffer(out, pretty) }
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_redact_utf8(
    input: *const u8,
    input_len: usize,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: `out` validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: slice borrowed for this call.
        let Ok(text) = (unsafe { read_utf8_arg(input, input_len, 16 * 1024 * 1024) }) else {
            return INVALID;
        };
        let redacted = ZeroTrustRedactor::redact_str(&text);
        // SAFETY: `out` validated non-null.
        unsafe { write_out_buffer(out, redacted.into_bytes()) }
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_offline_filesql_json(
    files_json: *const u8,
    files_json_len: usize,
    sql: *const u8,
    sql_len: usize,
    limit: u32,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: `out` validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: slices borrowed for this call.
        let Ok(files_str) = (unsafe { read_utf8_arg(files_json, files_json_len, 256 * 1024) }) else {
            return INVALID;
        };
        let Ok(sql_str) = (unsafe { read_utf8_arg(sql, sql_len, 256 * 1024) }) else {
            return INVALID;
        };
        let files: Vec<String> = if files_str.trim().is_empty() {
            Vec::new()
        } else {
            let Ok(parsed) = serde_json::from_str::<Vec<String>>(&files_str) else {
                return INVALID;
            };
            parsed
        };
        match execute_offline_filesql(&files, &sql_str, (limit as usize).clamp(1, 50_000)) {
            Ok(val) => {
                let payload = serde_json::json!({ "ok": true, "data": val });
                let Ok(bytes) = serde_json::to_vec(&payload) else {
                    return INTERNAL;
                };
                // SAFETY: `out` validated non-null.
                unsafe { write_out_buffer(out, bytes) }
            }
            Err(err) => {
                let payload = serde_json::json!({ "ok": false, "error": err });
                let Ok(bytes) = serde_json::to_vec(&payload) else {
                    return INTERNAL;
                };
                // SAFETY: `out` validated non-null.
                unsafe { write_out_buffer(out, bytes) }
            }
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn fs_mcp_offline_netdiag_json(
    host: *const u8,
    host_len: usize,
    port: u16,
    inspect_tls: i32,
    out: *mut *mut FsMcpBuffer,
) -> i32 {
    if out.is_null() {
        return INVALID;
    }
    // SAFETY: `out` validated non-null.
    unsafe {
        out.write(ptr::null_mut());
    }
    ffi_guard(|| {
        // SAFETY: slice borrowed for this call.
        let Ok(host_str) = (unsafe { read_utf8_arg(host, host_len, 512) }) else {
            return INVALID;
        };
        let Ok(rt) = RuntimeBuilder::new_current_thread().enable_all().build() else {
            return INTERNAL;
        };
        let opt_port = (port > 0).then_some(port);
        match rt.block_on(run_offline_netdiag(&host_str, opt_port, inspect_tls != 0, None)) {
            Ok(report) => {
                let payload = serde_json::json!({ "ok": true, "data": report });
                let Ok(bytes) = serde_json::to_vec(&payload) else {
                    return INTERNAL;
                };
                // SAFETY: `out` validated non-null.
                unsafe { write_out_buffer(out, bytes) }
            }
            Err(err) => {
                let payload = serde_json::json!({ "ok": false, "error": err });
                let Ok(bytes) = serde_json::to_vec(&payload) else {
                    return INTERNAL;
                };
                // SAFETY: `out` validated non-null.
                unsafe { write_out_buffer(out, bytes) }
            }
        }
    })
}
