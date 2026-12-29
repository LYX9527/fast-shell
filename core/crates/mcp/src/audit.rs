//! Real-Time MCP & CLI Audit Ledger (`McpAuditLedger`).
//!
//! Records every MCP / CLI / Bridge tool invocation with timestamp, source, client name,
//! tool name, target profile, environment tier, latency, status (`ok` / `blocked` / `error`),
//! whether Zero-Trust Redaction fired, and a sanitized summary.
//! Persisted as `0600` JSONL at `<app_data_dir>/mcp-audit.jsonl` for instant live UI and CLI viewing.

use crate::config::{write_secure_file_0600, AUDIT_LEDGER_FILENAME};
use crate::redactor::ZeroTrustRedactor;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_RETAINED_AUDIT_ENTRIES: usize = 1_500;
const COMPACT_TRIGGER_BYTES: u64 = 2 * 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct McpAuditEntry {
    pub id: String,
    pub timestamp_ms: u64,
    pub timestamp_iso: String,
    /// `"mcp"` | `"cli"` | `"bridge"`
    pub source: String,
    pub client_name: String,
    pub tool_name: String,
    #[serde(default)]
    pub target_profile: String,
    #[serde(default)]
    pub env_tier: String,
    pub duration_ms: u64,
    /// `"ok"` | `"blocked"` | `"error"`
    pub status: String,
    #[serde(default)]
    pub blocked_reason: Option<String>,
    pub redacted: bool,
    pub redaction_count: usize,
    #[serde(default)]
    pub summary: String,
}

impl McpAuditEntry {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        source: impl Into<String>,
        client_name: impl Into<String>,
        tool_name: impl Into<String>,
        target_profile: impl Into<String>,
        env_tier: impl Into<String>,
        duration_ms: u64,
        status: impl Into<String>,
        blocked_reason: Option<String>,
        redacted: bool,
        redaction_count: usize,
        raw_summary: &str,
    ) -> Self {
        let now_ms = now_epoch_millis();
        let rand_suffix: u32 = rand::random();
        let sanitized_summary = truncate_utf8(&ZeroTrustRedactor::redact_str(raw_summary), 240);
        Self {
            id: format!("aud-{now_ms}-{rand_suffix:08x}"),
            timestamp_ms: now_ms,
            timestamp_iso: format_iso8601_utc(now_ms),
            source: source.into(),
            client_name: client_name.into(),
            tool_name: tool_name.into(),
            target_profile: target_profile.into(),
            env_tier: env_tier.into(),
            duration_ms,
            status: status.into(),
            blocked_reason: blocked_reason.map(|r| truncate_utf8(&ZeroTrustRedactor::redact_str(&r), 240)),
            redacted,
            redaction_count,
            summary: sanitized_summary,
        }
    }
}

pub struct McpAuditLedger {
    app_data_dir: PathBuf,
    write_lock: Mutex<()>,
}

impl McpAuditLedger {
    pub fn new(app_data_dir: impl Into<PathBuf>) -> Self {
        Self {
            app_data_dir: app_data_dir.into(),
            write_lock: Mutex::new(()),
        }
    }

    pub fn ledger_path(&self) -> PathBuf {
        self.app_data_dir.join(AUDIT_LEDGER_FILENAME)
    }

    pub fn append(&self, entry: &McpAuditEntry) -> Result<(), String> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        append_to_dir(&self.app_data_dir, entry)
    }

    pub fn list_recent(&self, limit: usize) -> Vec<McpAuditEntry> {
        list_recent_from_dir(&self.app_data_dir, limit)
    }

    pub fn clear(&self) -> Result<(), String> {
        let _guard = self.write_lock.lock().unwrap_or_else(|e| e.into_inner());
        clear_in_dir(&self.app_data_dir)
    }
}

pub fn append_to_dir(app_data_dir: &Path, entry: &McpAuditEntry) -> Result<(), String> {
    fs::create_dir_all(app_data_dir).map_err(|e| e.to_string())?;
    let path = app_data_dir.join(AUDIT_LEDGER_FILENAME);
    let mut line = serde_json::to_vec(entry).map_err(|e| e.to_string())?;
    line.push(b'\n');

    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut f = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(&path)
            .map_err(|e| e.to_string())?;
        f.write_all(&line).map_err(|e| e.to_string())?;
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    }

    #[cfg(not(unix))]
    {
        let mut f = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .map_err(|e| e.to_string())?;
        f.write_all(&line).map_err(|e| e.to_string())?;
    }

    if let Ok(meta) = fs::metadata(&path) {
        if meta.len() > COMPACT_TRIGGER_BYTES {
            let mut recent = list_recent_from_dir(app_data_dir, MAX_RETAINED_AUDIT_ENTRIES);
            recent.reverse(); // chronological oldest -> newest on disk
            let mut buf = Vec::with_capacity(recent.len() * 256);
            for item in &recent {
                if let Ok(mut b) = serde_json::to_vec(item) {
                    b.push(b'\n');
                    buf.extend_from_slice(&b);
                }
            }
            let _ = write_secure_file_0600(&path, &buf);
        }
    }
    Ok(())
}

/// Returns the most recent `limit` entries ordered **newest first** for UI and `fs audit`.
pub fn list_recent_from_dir(app_data_dir: &Path, limit: usize) -> Vec<McpAuditEntry> {
    let cap = limit.clamp(1, MAX_RETAINED_AUDIT_ENTRIES);
    let path = app_data_dir.join(AUDIT_LEDGER_FILENAME);
    let Ok(raw) = fs::read_to_string(&path) else {
        return Vec::new();
    };
    let mut items: Vec<McpAuditEntry> = raw
        .lines()
        .rev()
        .filter(|l| !l.trim().is_empty())
        .filter_map(|l| serde_json::from_str::<McpAuditEntry>(l).ok())
        .take(cap)
        .collect();
    items.sort_by(|a, b| b.timestamp_ms.cmp(&a.timestamp_ms));
    items
}

pub fn clear_in_dir(app_data_dir: &Path) -> Result<(), String> {
    let path = app_data_dir.join(AUDIT_LEDGER_FILENAME);
    if path.exists() {
        write_secure_file_0600(&path, b"")?;
    }
    Ok(())
}

pub fn now_epoch_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn truncate_utf8(s: &str, max_chars: usize) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars).collect();
        out.push('…');
        out
    }
}

pub fn format_iso8601_utc(epoch_ms: u64) -> String {
    let secs = (epoch_ms / 1000) as i64;
    let millis = epoch_ms % 1000;
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400);
    let hr = sod / 3600;
    let min = (sod % 3600) / 60;
    let sec = sod % 60;

    // Howard Hinnant civil_from_days algorithm
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    let year = y + i64::from(m <= 2);

    format!("{year:04}-{m:02}-{d:02}T{hr:02}:{min:02}:{sec:02}.{millis:03}Z")
}
