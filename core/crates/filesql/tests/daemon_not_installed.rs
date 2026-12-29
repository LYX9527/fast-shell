//! Separate test process: a missing plugin yields the structured `DUCKDB_PLUGIN_NOT_INSTALLED` code.

use fastshell_filesql_client::{DuckdbPluginClient, PluginErrorCode, DUCKDB_PLUGIN_BIN_ENV};

#[test]
fn missing_plugin_reports_structured_not_installed_error() {
    let bogus = std::env::temp_dir().join(format!("no-such-duckdb-plugin-{}", std::process::id()));
    // SAFETY: single-threaded setup in a dedicated test binary.
    unsafe { std::env::set_var(DUCKDB_PLUGIN_BIN_ENV, &bogus) };
    let client = DuckdbPluginClient::new();
    let err = client
        .session_call_raw("s", r#"{"op":"listTables"}"#)
        .unwrap_err();
    assert_eq!(err.code, PluginErrorCode::NotInstalled);
    let env: serde_json::Value = serde_json::from_str(&err.to_envelope_json()).unwrap();
    assert_eq!(env["code"], "DUCKDB_PLUGIN_NOT_INSTALLED");
    assert_eq!(env["ok"], false);
    let one_shot = client.one_shot_query(&[], "SELECT 1", None).unwrap_err();
    assert!(one_shot.starts_with("DUCKDB_PLUGIN_NOT_INSTALLED: "), "{one_shot}");
    assert!(!fastshell_filesql_client::plugin_status().installed);
}
