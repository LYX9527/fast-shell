use fastshell_core::{
    fs_filesql_session_call, fs_filesql_session_close, fs_filesql_session_open,
    fs_filesql_string_free, FsFileSqlSession,
};
use serde_json::{json, Value};
use std::ffi::CStr;
use std::os::raw::c_char;
use std::{fs, ptr};

/// Locates a locally built `fastshell-plugin-duckdb` (duckdb.fsplugin daemon) for tests:
/// `FASTSHELL_DUCKDB_PLUGIN_BIN`, then `core/crates/filesql/target/{release,debug}`, then
/// `build/rust-duckdb-plugin/<target>/release`. `None` => tests assert the structured
/// `DUCKDB_PLUGIN_NOT_INSTALLED` path instead.
fn test_duckdb_plugin_bin() -> Option<std::path::PathBuf> {
    if let Ok(p) = std::env::var("FASTSHELL_DUCKDB_PLUGIN_BIN") {
        let p = std::path::PathBuf::from(p);
        if p.is_file() {
            return Some(p);
        }
    }
    let core = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let name = if cfg!(windows) { "fastshell-plugin-duckdb.exe" } else { "fastshell-plugin-duckdb" };
    [
        core.join("crates/filesql/target/release").join(name),
        core.join("crates/filesql/target/debug").join(name),
        core.join("../build/rust-duckdb-plugin/aarch64-apple-darwin/release").join(name),
        core.join("../build/rust-duckdb-plugin/x86_64-apple-darwin/release").join(name),
    ]
    .into_iter()
    .find(|p| p.is_file())
}

unsafe fn call_ffi_rpc(session: *mut FsFileSqlSession, payload: Value) -> Value {
    let encoded = payload.to_string();
    let mut out_ptr: *mut c_char = ptr::null_mut();
    let mut out_len: usize = 0;
    let rc = unsafe {
        fs_filesql_session_call(
            session,
            encoded.as_ptr(),
            encoded.len(),
            &raw mut out_ptr,
            &raw mut out_len,
        )
    };
    assert_eq!(rc, 0, "fs_filesql_session_call should return FS_OK (0)");
    assert!(!out_ptr.is_null(), "out_json pointer must not be null");
    let text = unsafe { CStr::from_ptr(out_ptr) }
        .to_str()
        .expect("valid UTF-8 C string")
        .to_owned();
    assert_eq!(text.len(), out_len);
    unsafe {
        fs_filesql_string_free(out_ptr);
    }
    serde_json::from_str(&text).expect("valid JSON RPC response")
}

#[test]
fn c_ffi_round_trip_federated_duckdb_session() {
    let tmp_dir = std::env::temp_dir().join(format!(
        "fastshell-ffi-filesql-{}",
        std::process::id()
    ));
    fs::create_dir_all(&tmp_dir).unwrap();
    let csv_file = tmp_dir.join("regions.csv");
    fs::write(&csv_file, "code,tax_rate\nCN,0.06\nUS,0.08\n").unwrap();

    let plugin = test_duckdb_plugin_bin();
    let plugin_env = plugin.clone().unwrap_or_else(|| tmp_dir.join("missing-duckdb-plugin"));
    // SAFETY: set before the first FFI call spawns any plugin daemon in this test process.
    unsafe { std::env::set_var("FASTSHELL_DUCKDB_PLUGIN_BIN", &plugin_env) };

    let mut session: *mut FsFileSqlSession = ptr::null_mut();
    assert_eq!(unsafe { fs_filesql_session_open(&raw mut session) }, 0);
    assert!(!session.is_null());

    if plugin.is_none() {
        // Lazy open succeeded; the first RPC reports the structured plugin-missing code.
        let r = unsafe { call_ffi_rpc(session, json!({ "op": "listTables" })) };
        assert_eq!(r["ok"], json!(false));
        assert_eq!(r["code"], json!("DUCKDB_PLUGIN_NOT_INSTALLED"));
        eprintln!("note: fastshell-plugin-duckdb not built; verified DUCKDB_PLUGIN_NOT_INSTALLED path only");
        unsafe { fs_filesql_session_close(session) };
        let _ = fs::remove_dir_all(&tmp_dir);
        return;
    }

    // 1. Mount local CSV via C-FFI
    let m1 = unsafe {
        call_ffi_rpc(
            session,
            json!({
                "op": "mountFile",
                "path": csv_file.to_string_lossy(),
                "sourceKind": "local"
            }),
        )
    };
    assert_eq!(m1["ok"], json!(true));
    assert_eq!(m1["data"]["alias"], json!("regions"));
    assert_eq!(m1["data"]["fileAlias"], json!("file_1"));
    assert_eq!(m1["data"]["shortAlias"], json!("t1"));

    // 2. Mount API JSON via C-FFI
    let m2 = unsafe {
        call_ffi_rpc(
            session,
            json!({
                "op": "mountApiJson",
                "name": "invoices",
                "jsonBody": r#"{"data":[{"inv_id":1,"region":"CN","subtotal":1000.0},{"inv_id":2,"region":"US","subtotal":500.0}]}"#
            }),
        )
    };
    assert_eq!(m2["ok"], json!(true));
    assert_eq!(m2["data"]["alias"], json!("api_invoices"));

    // 3. Mount DB Result via C-FFI
    let m3 = unsafe {
        call_ffi_rpc(
            session,
            json!({
                "op": "mountDbResult",
                "name": "paid_flags",
                "columns": [{"name": "inv_id", "dataType": "BIGINT"}, {"name": "approved", "dataType": "BOOLEAN"}],
                "rows": [[1, true], [2, false]]
            }),
        )
    };
    assert_eq!(m3["ok"], json!(true));
    assert_eq!(m3["data"]["alias"], json!("db_paid_flags"));

    // 4. Execute cross-source JOIN query via C-FFI
    let q = unsafe {
        call_ffi_rpc(
            session,
            json!({
                "op": "query",
                "sql": "SELECT i.inv_id, ROUND(i.subtotal * (1.0 + r.tax_rate), 2) AS gross FROM api_invoices i JOIN file_1 r ON i.region = r.code JOIN db_paid_flags p ON i.inv_id = p.inv_id WHERE p.approved = true;"
            }),
        )
    };
    assert_eq!(q["ok"], json!(true));
    assert_eq!(q["data"]["rows"], json!([[1, 1060.0]]));
    assert_eq!(q["data"]["resultTruncated"], json!(false));

    // 5. Reject null pointers cleanly without crashing
    assert_eq!(unsafe { fs_filesql_session_open(ptr::null_mut()) }, 2);
    unsafe {
        fs_filesql_session_close(session);
        fs_filesql_session_close(ptr::null_mut());
        fs_filesql_string_free(ptr::null_mut());
    }
    let _ = fs::remove_dir_all(&tmp_dir);
}
