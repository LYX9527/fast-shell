//! `fs` — FastShell CLI & Model Context Protocol (`fs mcp serve`) Binary.
//!
//! Subcommands:
//! - `fs status [--json]`
//! - `fs connections list [--kind <kind>] [--env <tier>] [--json]`
//! - `fs sql query --profile <id|name> --sql "<SELECT ...>" [--limit <n>] [--json]`
//! - `fs sql schema --profile <id|name> [--table <t>] [--json]`
//! - `fs filesql query --file <path> [--file <path2> ...] --sql "<SELECT ...>" [--limit <n>] [--json]`
//! - `fs redis inspect --profile <id|name> [--pattern <pat>] [--key <k>] [--command <cmd>] [--json]`
//! - `fs k8s inspect --profile <id|name> --resource <pods|deployments|services|events|logs> [-n <ns>] [--name <pod>] [--container <c>] [--tail <n>] [--json]`
//! - `fs s3 ls --profile <id|name> [--bucket <b>] [--prefix <p>] [--json]`
//! - `fs ssh exec --profile <id|name> -- <readonly_cmd> [args...]`
//! - `fs api run --request <id|name> [--json]`
//! - `fs netdiag --host <host> [--port <p>] [--tls] [--sni <sni>] [--json]`
//! - `fs redact [--file <path>]`
//! - `fs audit [--limit 50] [--json]`
//! - `fs mcp serve`
//! - `fs mcp config [--client claude|cursor|antigravity]`

use fastshell_mcp::{
    dispatch_tool_smart, generate_mcp_client_config, primary_app_data_dir, run_stdio_mcp_server,
    McpAuditLedger, McpToolRequest, McpToolResponse, ZeroTrustRedactor, MCP_SERVER_VERSION,
};
use serde_json::{json, Value};
use std::fs;
use std::io::{self, Read};
use std::process::ExitCode;

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run_cli(args).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(msg) => {
            eprintln!("error: {msg}");
            ExitCode::from(1)
        }
    }
}

async fn run_cli(args: Vec<String>) -> Result<(), String> {
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print_help();
        return Ok(());
    }
    if matches!(args[0].as_str(), "-V" | "--version" | "version") {
        println!("fs (fastshell-mcp) {MCP_SERVER_VERSION}");
        return Ok(());
    }

    match args[0].as_str() {
        "mcp" => cmd_mcp(&args[1..]).await,
        "status" => cmd_status(&args[1..]).await,
        "connections" => cmd_connections(&args[1..]).await,
        "sql" => cmd_sql(&args[1..]).await,
        "filesql" => cmd_filesql(&args[1..]).await,
        "redis" => cmd_redis(&args[1..]).await,
        "k8s" => cmd_k8s(&args[1..]).await,
        "s3" => cmd_s3(&args[1..]).await,
        "ssh" => cmd_ssh(&args[1..]).await,
        "api" => cmd_api(&args[1..]).await,
        "netdiag" => cmd_netdiag(&args[1..]).await,
        "redact" => cmd_redact(&args[1..]).await,
        "audit" => cmd_audit(&args[1..]),
        other => Err(format!(
            "Unknown subcommand '{other}'. Run 'fs --help' for usage."
        )),
    }
}

async fn cmd_mcp(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("help");
    match sub {
        "serve" => run_stdio_mcp_server().await,
        "config" => {
            let mut client = "claude".to_string();
            let mut bin_override: Option<String> = None;
            let mut i = 1usize;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--client" | "-c" => {
                        client = next_arg(rest, &mut i, "--client")?;
                    }
                    "--bin" => {
                        bin_override = Some(next_arg(rest, &mut i, "--bin")?);
                    }
                    "-h" | "--help" => {
                        println!("Usage: fs mcp config [--client claude|cursor|antigravity]");
                        return Ok(());
                    }
                    flag => return Err(format!("Unknown option '{flag}' for 'fs mcp config'")),
                }
                i += 1;
            }
            let snippet = generate_mcp_client_config(&client, bin_override.as_deref());
            println!(
                "{}",
                serde_json::to_string_pretty(&snippet).map_err(|e| e.to_string())?
            );
            Ok(())
        }
        _ => {
            println!("Usage:\n  fs mcp serve\n  fs mcp config [--client claude|cursor|antigravity]");
            Ok(())
        }
    }
}

async fn cmd_status(rest: &[String]) -> Result<(), String> {
    let as_json = rest.iter().any(|a| a == "--json");
    let resp = invoke_cli_tool("status", json!({})).await?;
    let data = resp.data.unwrap_or_else(|| json!({}));
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&data).map_err(|e| e.to_string())?
        );
        return Ok(());
    }
    let online = data
        .get("bridgeOnline")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    println!("FastShell MCP & CLI Gateway v{MCP_SERVER_VERSION}");
    if online {
        let port = data.get("port").and_then(|v| v.as_u64()).unwrap_or(0);
        let pid = data.get("pid").and_then(|v| v.as_u64()).unwrap_or(0);
        let host = data.get("hostKind").and_then(|v| v.as_str()).unwrap_or("-");
        println!("  Bridge Status : ONLINE (127.0.0.1:{port}, pid={pid}, host={host})");
    } else {
        println!("  Bridge Status : OFFLINE (standalone offline mode active)");
    }
    println!(
        "  App Data Dir  : {}",
        data.get("appDataDir").and_then(|v| v.as_str()).unwrap_or("-")
    );
    if let Some(cfg) = data.get("config") {
        let prod_lock = cfg
            .get("prodReadOnlyLock")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let redaction = cfg
            .get("zeroTrustRedaction")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        println!(
            "  PROD RO Lock  : {}",
            if prod_lock { "ENABLED" } else { "DISABLED" }
        );
        println!(
            "  Zero-Trust    : {}",
            if redaction {
                "ENABLED (PEM/JWT/Bearer/URI/API-Key Redaction)"
            } else {
                "DISABLED"
            }
        );
    }
    let duck = fastshell_filesql_client::plugin_status();
    match duck.path.as_deref() {
        Some(path) if duck.installed => println!("  DuckDB Plugin : INSTALLED (duckdb.fsplugin, protocol {}, {path})", duck.protocol),
        _ => println!(
            "  DuckDB Plugin : {} (install/import duckdb.fsplugin in the Plugin Center for `fs filesql`)",
            duck.code.as_deref().unwrap_or("DUCKDB_PLUGIN_NOT_INSTALLED")
        ),
    }
    Ok(())
}

async fn cmd_connections(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("list");
    let slice = if sub == "list" || sub == "ls" {
        &rest[1.min(rest.len())..]
    } else if sub.starts_with('-') {
        rest
    } else {
        return Err(format!(
            "Unknown connections subcommand '{sub}' (expected 'fs connections list')"
        ));
    };

    let mut kind = String::new();
    let mut env = String::new();
    let mut as_json = false;
    let mut i = 0usize;
    while i < slice.len() {
        match slice[i].as_str() {
            "--kind" | "-k" => kind = next_arg(slice, &mut i, "--kind")?,
            "--env" | "-e" => env = next_arg(slice, &mut i, "--env")?,
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs connections list'")),
        }
        i += 1;
    }

    let resp = invoke_cli_tool("connections.list", json!({ "kind": kind, "env": env })).await?;
    let data = resp.data.unwrap_or_else(|| json!({}));
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&data).map_err(|e| e.to_string())?
        );
        return Ok(());
    }

    let arr = data
        .get("connections")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    if arr.is_empty() {
        println!("No matching saved connections found.");
        return Ok(());
    }
    println!(
        "{:<24} {:<12} {:<12} {:<8} {:<28} {}",
        "NAME", "KIND", "ENGINE", "ENV", "ADDRESS", "ID"
    );
    println!("{}", "-".repeat(104));
    for item in arr {
        let name = item.get("name").and_then(|v| v.as_str()).unwrap_or("-");
        let k = item.get("kind").and_then(|v| v.as_str()).unwrap_or("-");
        let eng = item.get("engine").and_then(|v| v.as_str()).unwrap_or("-");
        let tier = item
            .get("envTier")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("-");
        let addr = item.get("address").and_then(|v| v.as_str()).unwrap_or("-");
        let id = item.get("id").and_then(|v| v.as_str()).unwrap_or("-");
        println!(
            "{:<24} {:<12} {:<12} {:<8} {:<28} {}",
            trunc(name, 23),
            trunc(k, 11),
            trunc(eng, 11),
            trunc(tier, 7),
            trunc(addr, 27),
            id
        );
    }
    Ok(())
}

async fn cmd_sql(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    match sub {
        "query" => {
            let mut profile = String::new();
            let mut sql = String::new();
            let mut limit = 500u64;
            let mut as_json = false;
            let mut i = 1usize;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--profile" | "-p" => profile = next_arg(rest, &mut i, "--profile")?,
                    "--sql" | "-q" => sql = next_arg(rest, &mut i, "--sql")?,
                    "--limit" | "-l" => {
                        limit = next_arg(rest, &mut i, "--limit")?
                            .parse::<u64>()
                            .map_err(|_| "Invalid --limit integer".to_string())?;
                    }
                    "--json" => as_json = true,
                    flag => return Err(format!("Unknown option '{flag}' for 'fs sql query'")),
                }
                i += 1;
            }
            if profile.is_empty() || sql.is_empty() {
                return Err(
                    "Usage: fs sql query --profile <id|name> --sql \"<SELECT ...>\" [--limit <n>] [--json]"
                        .into(),
                );
            }
            let resp = invoke_cli_tool(
                "sql.query",
                json!({ "profile": profile, "sql": sql, "limit": limit }),
            )
            .await?;
            print_tabular_or_json(&resp.data.unwrap_or_else(|| json!({})), as_json)
        }
        "schema" => {
            let mut profile = String::new();
            let mut table: Option<String> = None;
            let mut as_json = false;
            let mut i = 1usize;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--profile" | "-p" => profile = next_arg(rest, &mut i, "--profile")?,
                    "--table" | "-t" => table = Some(next_arg(rest, &mut i, "--table")?),
                    "--json" => as_json = true,
                    flag => return Err(format!("Unknown option '{flag}' for 'fs sql schema'")),
                }
                i += 1;
            }
            if profile.is_empty() {
                return Err(
                    "Usage: fs sql schema --profile <id|name> [--table <t>] [--json]".into(),
                );
            }
            let resp = invoke_cli_tool(
                "sql.schema",
                json!({ "profile": profile, "table": table }),
            )
            .await?;
            println!(
                "{}",
                serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
                    .map_err(|e| e.to_string())?
            );
            let _ = as_json;
            Ok(())
        }
        _ => Err(
            "Usage:\n  fs sql query --profile <id|name> --sql \"<SELECT ...>\"\n  fs sql schema --profile <id|name> [--table <t>]"
                .into(),
        ),
    }
}

async fn cmd_filesql(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    if sub != "query" {
        return Err(
            "Usage: fs filesql query --file <path> [--file <path2>] --sql \"<SELECT ...>\" [--json]"
                .into(),
        );
    }
    let mut files = Vec::new();
    let mut sql = String::new();
    let mut limit = 1000u64;
    let mut as_json = false;
    let mut i = 1usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--file" | "-f" => files.push(next_arg(rest, &mut i, "--file")?),
            "--sql" | "-q" => sql = next_arg(rest, &mut i, "--sql")?,
            "--limit" | "-l" => {
                limit = next_arg(rest, &mut i, "--limit")?
                    .parse::<u64>()
                    .map_err(|_| "Invalid --limit integer".to_string())?;
            }
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs filesql query'")),
        }
        i += 1;
    }
    if sql.is_empty() {
        return Err(
            "Usage: fs filesql query --file <path> [--file <path2>] --sql \"<SELECT ...>\" [--json]"
                .into(),
        );
    }
    let resp = invoke_cli_tool(
        "filesql.query",
        json!({ "files": files, "sql": sql, "limit": limit }),
    )
    .await?;
    print_tabular_or_json(&resp.data.unwrap_or_else(|| json!({})), as_json)
}

async fn cmd_redis(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    if sub != "inspect" {
        return Err(
            "Usage: fs redis inspect --profile <id|name> [--pattern <pat>] [--key <k>] [--json]"
                .into(),
        );
    }
    let mut profile = String::new();
    let mut pattern: Option<String> = None;
    let mut key: Option<String> = None;
    let mut command: Option<String> = None;
    let mut as_json = false;
    let mut i = 1usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--profile" | "-p" => profile = next_arg(rest, &mut i, "--profile")?,
            "--pattern" => pattern = Some(next_arg(rest, &mut i, "--pattern")?),
            "--key" | "-k" => key = Some(next_arg(rest, &mut i, "--key")?),
            "--command" | "-c" => command = Some(next_arg(rest, &mut i, "--command")?),
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs redis inspect'")),
        }
        i += 1;
    }
    if profile.is_empty() {
        return Err(
            "Usage: fs redis inspect --profile <id|name> [--pattern <pat>] [--key <k>]".into(),
        );
    }
    let _ = as_json;
    let resp = invoke_cli_tool(
        "redis.inspect",
        json!({
            "profile": profile,
            "pattern": pattern,
            "key": key,
            "command": command,
        }),
    )
    .await?;
    println!(
        "{}",
        serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
            .map_err(|e| e.to_string())?
    );
    Ok(())
}

async fn cmd_k8s(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    if sub != "inspect" {
        return Err(
            "Usage: fs k8s inspect --profile <id|name> --resource <pods|deployments|services|events|logs> [-n <ns>] [--name <pod>]"
                .into(),
        );
    }
    let mut profile = String::new();
    let mut resource = "pods".to_string();
    let mut namespace = "default".to_string();
    let mut name: Option<String> = None;
    let mut container: Option<String> = None;
    let mut tail_lines = 200u64;
    let mut as_json = false;
    let mut i = 1usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--profile" | "-p" => profile = next_arg(rest, &mut i, "--profile")?,
            "--resource" | "-r" => resource = next_arg(rest, &mut i, "--resource")?,
            "--namespace" | "-n" => namespace = next_arg(rest, &mut i, "--namespace")?,
            "--name" => name = Some(next_arg(rest, &mut i, "--name")?),
            "--container" | "-c" => container = Some(next_arg(rest, &mut i, "--container")?),
            "--tail" => {
                tail_lines = next_arg(rest, &mut i, "--tail")?
                    .parse::<u64>()
                    .map_err(|_| "Invalid --tail integer".to_string())?;
            }
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs k8s inspect'")),
        }
        i += 1;
    }
    if profile.is_empty() {
        return Err(
            "Usage: fs k8s inspect --profile <id|name> --resource <pods|deployments|services|events|logs> [-n <ns>] [--name <pod>]"
                .into(),
        );
    }
    let _ = as_json;
    let resp = invoke_cli_tool(
        "k8s.inspect",
        json!({
            "profile": profile,
            "resource": resource,
            "namespace": namespace,
            "name": name,
            "container": container,
            "tailLines": tail_lines,
        }),
    )
    .await?;
    println!(
        "{}",
        serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
            .map_err(|e| e.to_string())?
    );
    Ok(())
}

async fn cmd_s3(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    if sub != "ls" && sub != "list" {
        return Err(
            "Usage: fs s3 ls --profile <id|name> [--bucket <b>] [--prefix <p>] [--json]".into(),
        );
    }
    let mut profile = String::new();
    let mut bucket: Option<String> = None;
    let mut prefix: Option<String> = None;
    let mut as_json = false;
    let mut i = 1usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--profile" | "-p" => profile = next_arg(rest, &mut i, "--profile")?,
            "--bucket" | "-b" => bucket = Some(next_arg(rest, &mut i, "--bucket")?),
            "--prefix" => prefix = Some(next_arg(rest, &mut i, "--prefix")?),
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs s3 ls'")),
        }
        i += 1;
    }
    if profile.is_empty() {
        return Err("Usage: fs s3 ls --profile <id|name> [--bucket <b>] [--prefix <p>]".into());
    }
    let _ = as_json;
    let resp = invoke_cli_tool(
        "s3.ls",
        json!({
            "profile": profile,
            "bucket": bucket,
            "prefix": prefix,
        }),
    )
    .await?;
    println!(
        "{}",
        serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
            .map_err(|e| e.to_string())?
    );
    Ok(())
}

async fn cmd_ssh(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    if sub != "exec" {
        return Err("Usage: fs ssh exec --profile <id|name> -- <readonly_cmd> [args...]".into());
    }
    let mut profile = String::new();
    let mut argv: Vec<String> = Vec::new();
    let mut as_json = false;
    let mut i = 1usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--" => {
                argv.extend_from_slice(&rest[i + 1..]);
                break;
            }
            "--profile" | "-p" => profile = next_arg(rest, &mut i, "--profile")?,
            "--json" => as_json = true,
            other if other.starts_with('-') && argv.is_empty() => {
                return Err(format!(
                    "Unknown option '{other}' before '--' in 'fs ssh exec'"
                ));
            }
            _ => {
                argv.extend_from_slice(&rest[i..]);
                break;
            }
        }
        i += 1;
    }
    if profile.is_empty() || argv.is_empty() {
        return Err("Usage: fs ssh exec --profile <id|name> -- <readonly_cmd> [args...]".into());
    }
    let resp = invoke_cli_tool("ssh.exec", json!({ "profile": profile, "argv": argv })).await?;
    let data = resp.data.unwrap_or_else(|| json!({}));
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&data).map_err(|e| e.to_string())?
        );
        return Ok(());
    }
    if let Some(stdout) = data.get("stdout").and_then(|v| v.as_str()) {
        print!("{stdout}");
        if !stdout.is_empty() && !stdout.ends_with('\n') {
            println!();
        }
    }
    if let Some(stderr) = data
        .get("stderr")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        eprint!("{stderr}");
        if !stderr.ends_with('\n') {
            eprintln!();
        }
    }
    let exit_code = data.get("exitCode").and_then(|v| v.as_i64()).unwrap_or(0);
    if exit_code != 0 {
        return Err(format!("Remote command exited with status {exit_code}"));
    }
    Ok(())
}

async fn cmd_api(rest: &[String]) -> Result<(), String> {
    let sub = rest.first().map(|s| s.as_str()).unwrap_or("");
    if sub != "run" {
        return Err("Usage: fs api run --request <id|name> [--json]".into());
    }
    let mut request = String::new();
    let mut as_json = false;
    let mut i = 1usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--request" | "-r" => request = next_arg(rest, &mut i, "--request")?,
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs api run'")),
        }
        i += 1;
    }
    if request.is_empty() {
        return Err("Usage: fs api run --request <id|name> [--json]".into());
    }
    let _ = as_json;
    let resp = invoke_cli_tool("api.run", json!({ "request": request })).await?;
    println!(
        "{}",
        serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
            .map_err(|e| e.to_string())?
    );
    Ok(())
}

async fn cmd_netdiag(rest: &[String]) -> Result<(), String> {
    let mut host = String::new();
    let mut port: Option<u16> = None;
    let mut tls = false;
    let mut sni: Option<String> = None;
    let mut as_json = false;
    let mut i = 0usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--host" | "-H" => host = next_arg(rest, &mut i, "--host")?,
            "--port" | "-p" => {
                port = Some(
                    next_arg(rest, &mut i, "--port")?
                        .parse::<u16>()
                        .map_err(|_| "Invalid --port (expected 1..65535)".to_string())?,
                );
            }
            "--tls" => tls = true,
            "--sni" => sni = Some(next_arg(rest, &mut i, "--sni")?),
            "--json" => as_json = true,
            other if !other.starts_with('-') && host.is_empty() => host = other.to_string(),
            flag => return Err(format!("Unknown option '{flag}' for 'fs netdiag'")),
        }
        i += 1;
    }
    if host.is_empty() {
        return Err("Usage: fs netdiag --host <host> [--port <p>] [--tls] [--json]".into());
    }
    let resp = invoke_cli_tool(
        "netdiag",
        json!({ "host": host, "port": port, "tls": tls, "sni": sni }),
    )
    .await?;
    let data = resp.data.unwrap_or_else(|| json!({}));
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&data).map_err(|e| e.to_string())?
        );
        return Ok(());
    }
    println!(
        "NetDiag Target: {} (DNS {:.2} ms -> {:?})",
        data.get("host").and_then(|v| v.as_str()).unwrap_or("-"),
        data.get("dnsLatencyMs")
            .and_then(|v| v.as_f64())
            .unwrap_or(0.0),
        data.get("resolvedIps")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str()).collect::<Vec<_>>())
            .unwrap_or_default()
    );
    if let Some(matrix) = data.get("tcpMatrix").and_then(|v| v.as_array()) {
        println!("  PORT    SERVICE     STATUS      LATENCY    DETAIL");
        for row in matrix {
            let p = row.get("port").and_then(|v| v.as_u64()).unwrap_or(0);
            let svc = row.get("service").and_then(|v| v.as_str()).unwrap_or("-");
            let ok = row
                .get("reachable")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let lat = row
                .get("latencyMs")
                .and_then(|v| v.as_f64())
                .map(|ms| format!("{ms:.2} ms"))
                .unwrap_or_else(|| "-".into());
            let detail = row
                .get("bannerOrError")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            println!(
                "  {:<7} {:<11} {:<11} {:<10} {}",
                p,
                svc,
                if ok { "OPEN" } else { "CLOSED" },
                lat,
                detail
            );
        }
    }
    if data
        .get("tlsInspected")
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
    {
        println!(
            "  TLS: protocol={} cipher={} verified={} ({})",
            data.get("tlsProtocol")
                .and_then(|v| v.as_str())
                .unwrap_or("-"),
            data.get("tlsCipher")
                .and_then(|v| v.as_str())
                .unwrap_or("-"),
            data.get("tlsVerified")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
            data.get("tlsVerifyNote")
                .and_then(|v| v.as_str())
                .unwrap_or("")
        );
        if let Some(chain) = data.get("certChain").and_then(|v| v.as_array()) {
            for cert in chain {
                println!(
                    "    [{}] {} | expires={} ({}d) | SAN={:?}",
                    cert.get("role").and_then(|v| v.as_str()).unwrap_or("cert"),
                    cert.get("subject").and_then(|v| v.as_str()).unwrap_or("-"),
                    cert.get("validTo").and_then(|v| v.as_str()).unwrap_or("-"),
                    cert.get("daysRemaining")
                        .and_then(|v| v.as_i64())
                        .unwrap_or(0),
                    cert.get("sanList")
                        .and_then(|v| v.as_array())
                        .map(|a| a.iter().filter_map(|x| x.as_str()).collect::<Vec<_>>())
                        .unwrap_or_default()
                );
            }
        }
    }
    Ok(())
}

async fn cmd_redact(rest: &[String]) -> Result<(), String> {
    let mut file_path: Option<String> = None;
    let mut as_json = false;
    let mut i = 0usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--file" | "-f" => file_path = Some(next_arg(rest, &mut i, "--file")?),
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs redact'")),
        }
        i += 1;
    }

    let raw = if let Some(ref fp) = file_path {
        fs::read_to_string(fp).map_err(|e| format!("Failed to read '{fp}': {e}"))?
    } else {
        let mut buf = String::new();
        io::stdin()
            .read_to_string(&mut buf)
            .map_err(|e| format!("Failed to read stdin: {e}"))?;
        buf
    };

    let res = ZeroTrustRedactor::redact(&raw);
    // Also record in audit ledger via smart dispatcher
    let _ = dispatch_tool_smart(McpToolRequest {
        tool: "redact".into(),
        params: json!({ "text": raw }),
        source: "cli".into(),
        client_name: "fs-cli".into(),
    })
    .await;

    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "redactedText": res.text,
                "redacted": res.count > 0,
                "redactionCount": res.count,
            }))
            .map_err(|e| e.to_string())?
        );
    } else {
        print!("{}", res.text);
        if !res.text.ends_with('\n') {
            println!();
        }
    }
    Ok(())
}

fn cmd_audit(rest: &[String]) -> Result<(), String> {
    let mut limit = 50usize;
    let mut as_json = false;
    let mut i = 0usize;
    while i < rest.len() {
        match rest[i].as_str() {
            "--limit" | "-l" => {
                limit = next_arg(rest, &mut i, "--limit")?
                    .parse::<usize>()
                    .map_err(|_| "Invalid --limit integer".to_string())?;
            }
            "--json" => as_json = true,
            flag => return Err(format!("Unknown option '{flag}' for 'fs audit'")),
        }
        i += 1;
    }

    let entries = McpAuditLedger::new(primary_app_data_dir()).list_recent(limit);
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&entries).map_err(|e| e.to_string())?
        );
        return Ok(());
    }
    if entries.is_empty() {
        println!("No MCP/CLI audit entries recorded yet.");
        return Ok(());
    }
    println!(
        "{:<24} {:<6} {:<16} {:<18} {:<8} {:<8} {}",
        "TIMESTAMP", "SRC", "TOOL", "TARGET", "STATUS", "REDACT", "SUMMARY"
    );
    println!("{}", "-".repeat(104));
    for e in entries {
        println!(
            "{:<24} {:<6} {:<16} {:<18} {:<8} {:<8} {}",
            e.timestamp_iso,
            trunc(&e.source, 5),
            trunc(&e.tool_name, 15),
            trunc(&e.target_profile, 17),
            e.status.to_uppercase(),
            if e.redacted {
                format!("YES({})", e.redaction_count)
            } else {
                "-".into()
            },
            trunc(
                e.blocked_reason.as_deref().unwrap_or(&e.summary),
                42
            )
        );
    }
    Ok(())
}

async fn invoke_cli_tool(tool: &str, params: Value) -> Result<McpToolResponse, String> {
    let resp = dispatch_tool_smart(McpToolRequest {
        tool: tool.to_string(),
        params,
        source: "cli".to_string(),
        client_name: "fs-cli".to_string(),
    })
    .await;
    if resp.ok {
        Ok(resp)
    } else {
        Err(resp
            .error
            .unwrap_or_else(|| format!("Tool '{tool}' failed")))
    }
}

fn print_tabular_or_json(data: &Value, as_json: bool) -> Result<(), String> {
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(data).map_err(|e| e.to_string())?
        );
        return Ok(());
    }
    let Some(cols) = data.get("columns").and_then(|v| v.as_array()) else {
        println!(
            "{}",
            serde_json::to_string_pretty(data).map_err(|e| e.to_string())?
        );
        return Ok(());
    };
    let col_names: Vec<String> = cols
        .iter()
        .map(|c| c.as_str().unwrap_or("").to_string())
        .collect();
    let empty_rows = Vec::new();
    let rows = data
        .get("rows")
        .and_then(|v| v.as_array())
        .unwrap_or(&empty_rows);

    let mut widths: Vec<usize> = col_names.iter().map(|c| c.len().max(4)).collect();
    let mut formatted_rows: Vec<Vec<String>> = Vec::with_capacity(rows.len());
    for row in rows {
        let mut cells = Vec::with_capacity(col_names.len());
        if let Some(arr) = row.as_array() {
            for (idx, val) in arr.iter().enumerate() {
                let s = match val {
                    Value::Null => "NULL".into(),
                    Value::String(st) => st.replace('\n', "\\n"),
                    other => other.to_string(),
                };
                if let Some(w) = widths.get_mut(idx) {
                    *w = (*w).max(s.len()).min(42);
                }
                cells.push(s);
            }
        }
        formatted_rows.push(cells);
    }

    let header_line: Vec<String> = col_names
        .iter()
        .enumerate()
        .map(|(i, c)| format!("{:<width$}", trunc(c, widths[i]), width = widths[i]))
        .collect();
    println!("{}", header_line.join(" | "));
    let sep_line: Vec<String> = widths.iter().map(|w| "-".repeat(*w)).collect();
    println!("{}", sep_line.join("-+-"));
    for r in &formatted_rows {
        let line: Vec<String> = (0..col_names.len())
            .map(|i| {
                let cell = r.get(i).map(|s| s.as_str()).unwrap_or("");
                format!("{:<width$}", trunc(cell, widths[i]), width = widths[i])
            })
            .collect();
        println!("{}", line.join(" | "));
    }
    println!(
        "({} rows, {} ms)",
        formatted_rows.len(),
        data.get("elapsedMs").and_then(|v| v.as_u64()).unwrap_or(0)
    );
    Ok(())
}

fn next_arg(args: &[String], idx: &mut usize, flag: &str) -> Result<String, String> {
    *idx += 1;
    args.get(*idx)
        .cloned()
        .ok_or_else(|| format!("Missing value for '{flag}'"))
}

fn trunc(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else if max <= 1 {
        "…".to_string()
    } else {
        let mut out: String = s.chars().take(max - 1).collect();
        out.push('…');
        out
    }
}

fn print_help() {
    println!(
        "FastShell CLI & Zero-Trust MCP Server (fs v{MCP_SERVER_VERSION})

USAGE:
  fs <COMMAND> [OPTIONS]

COMMANDS:
  status                                  Show FastShell MCP Bridge status & security guardrails
  connections list [--kind K] [--env E]   List sanitized saved connection profiles
  sql query --profile P --sql Q           Execute a read-only SQL query via FastShell or offline SQLite
  sql schema --profile P [--table T]      Inspect database tables, views, and columns
  filesql query --file F --sql Q          Run ad-hoc read-only SQL over CSV/TSV/JSON/Parquet files
  redis inspect --profile P [--key K]     Inspect Redis keys or run whitelisted read-only commands
  k8s inspect --profile P --resource R    Inspect Kubernetes pods/deployments/services/events/logs
  s3 ls --profile P [--prefix PFX]        List S3/OSS/MinIO buckets or objects
  ssh exec --profile P -- <cmd> [args...] Run whitelisted read-only diagnostic command (no shell injection)
  api run --request R                     Run a saved API Workbench request (PROD read-only guarded)
  netdiag --host H [--port P] [--tls]     Concurrent 8-port TCP matrix + DNS + TLS X.509 chain diagnosis
  redact [--file PATH]                    Zero-Trust secret redaction (PEM, URI, Bearer, JWT, sk-, AKIA)
  audit [--limit 50]                      View recent MCP & CLI tool invocation audit ledger
  mcp serve                               Start standard Model Context Protocol JSON-RPC 2.0 stdio server
  mcp config [--client claude|cursor|antigravity]
                                          Print ready-to-paste mcpServers JSON configuration"
    );
}
