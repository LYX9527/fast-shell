//! `fastshell-plugin-duckdb`: FastShell `duckdb.fsplugin` out-of-process DuckDB federated SQL engine.
//!
//! Usage:
//!   fastshell-plugin-duckdb --daemon     NDJSON RPC over stdin/stdout (see `fastshell_filesql::daemon`)
//!   fastshell-plugin-duckdb --plugin-info | --version    Prints plugin id / protocol / version JSON

use fastshell_filesql::daemon::{run_daemon, DUCKDB_PLUGIN_ID, DUCKDB_PLUGIN_PROTOCOL};
use std::process::ExitCode;

fn main() -> ExitCode {
    let arg = std::env::args().nth(1).unwrap_or_default();
    match arg.as_str() {
        "--daemon" => match run_daemon() {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("fastshell-plugin-duckdb: daemon I/O error: {e}");
                ExitCode::from(1)
            }
        },
        "--plugin-info" | "--version" | "-V" | "version" => {
            println!(
                "{}",
                serde_json::json!({
                    "id": DUCKDB_PLUGIN_ID,
                    "protocol": DUCKDB_PLUGIN_PROTOCOL,
                    "pluginVersion": env!("CARGO_PKG_VERSION"),
                    "engine": "duckdb",
                    "daemon": true,
                })
            );
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!(
                "fastshell-plugin-duckdb (FastShell duckdb.fsplugin, protocol {DUCKDB_PLUGIN_PROTOCOL})\n\
                 usage: fastshell-plugin-duckdb --daemon | --version"
            );
            ExitCode::from(2)
        }
    }
}
