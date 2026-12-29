//! `fastshell-mcp`: FastShell Zero-Trust Local MCP Server, Loopback Bridge, Policy Engine,
//! Non-Backtracking Secret Redactor, Audit Ledger, and Offline Ops Engine.

pub mod audit;
pub mod bridge;
pub mod config;
pub mod mcp_stdio;
pub mod offline;
pub mod offline_netdiag;
pub mod policy;
pub mod redactor;

pub use audit::{McpAuditEntry, McpAuditLedger};
pub use bridge::{
    BoxHostFuture, DiscoveredBridge, McpBridgeClient, McpBridgeServer, McpBridgeStateFile,
    McpBridgeStatus, McpHostHandler, McpToolRequest, McpToolResponse,
};
pub use config::{
    discover_app_data_dirs, generate_mcp_client_config, primary_app_data_dir,
    resolve_fs_binary_path, write_secure_file_0600, McpCapabilityDomains, McpGatewayConfig,
    AUDIT_LEDGER_FILENAME, BRIDGE_STATE_FILENAME, GATEWAY_CONFIG_FILENAME, MCP_SERVER_VERSION,
};
pub use mcp_stdio::{build_mcp_tools_manifest, run_stdio_mcp_server, serve_mcp_over_streams};
pub use offline::{
    dispatch_tool_smart, execute_offline_filesql, offline_list_connections, offline_sqlite_query,
    offline_sqlite_schema, SanitizedConnectionSummary,
};
pub use offline_netdiag::{
    parse_der_cert_chain, run_offline_netdiag, NetDiagPortProbe, NetDiagReport, NetDiagTlsCert,
    DEFAULT_TCP_MATRIX_PORTS,
};
pub use policy::{PolicyGuard, PolicyVerdict};
pub use redactor::{RedactionResult, ZeroTrustRedactor};
