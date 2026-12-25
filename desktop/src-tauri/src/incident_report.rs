//! Incident Postmortem Report Generator & Zero-Trust PII/Secret Redactor (`incident_report.rs`):
//! - Redacts JWT/Bearer tokens, Cloud AK/SKs, API keys, PEM private keys, URI/CLI/env passwords,
//!   private IPv4 octets, email addresses, and phone numbers
//! - Exports clean Markdown or standalone dark-theme HTML postmortem reports.

use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncidentEvidenceItem {
    pub id: String,
    pub timestamp_ms: u64,
    pub kind: String,
    pub title: String,
    pub source_label: String,
    pub content: String,
    #[serde(default)]
    pub image_data_url: Option<String>,
    #[serde(default)]
    pub tags: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IncidentReportDocument {
    pub title: String,
    pub severity: String,
    pub owner: String,
    pub summary: String,
    pub root_cause: String,
    pub action_items: String,
    pub created_at_ms: u64,
    #[serde(default)]
    pub items: Vec<IncidentEvidenceItem>,
}

fn is_bearer_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'+' | b'/' | b'=')
}

fn is_inline_token_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'+')
}

pub fn redact_sensitive_text(input: &str) -> String {
    // 1. Redact PEM Private Keys block-wise first
    let mut s = redact_pem_blocks(input);
    // 2. Redact URL user:password@host credentials
    s = redact_url_passwords(&s);
    // 3. Redact Bearer tokens, JWTs, API keys, Cloud AKs, emails, private IPs, and secret=value assignments
    s = redact_inline_tokens_and_kv(&s);
    s
}

fn redact_pem_blocks(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(b_idx) = rest.find("-----BEGIN ") {
        out.push_str(&rest[..b_idx]);
        let after = &rest[b_idx..];
        if let Some(nl) = after.find('\n') {
            let hdr = &after[..nl];
            if hdr.contains("PRIVATE KEY") {
                if let Some(end_pos) = after.find("-----END ") {
                    let tail = &after[end_pos..];
                    let skip = tail.find('\n').map(|i| i + 1).unwrap_or(tail.len());
                    out.push_str("[REDACTED_PRIVATE_KEY]");
                    rest = &tail[skip..];
                    continue;
                }
            }
        }
        out.push_str("-----BEGIN ");
        rest = &rest[b_idx + 11..];
    }
    out.push_str(rest);
    out
}

fn redact_url_passwords(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(pos) = rest.find("://") {
        out.push_str(&rest[..pos + 3]);
        rest = &rest[pos + 3..];
        let end_auth = rest
            .find(['/', '?', '#', ' ', '\n', '\r', '\t', '"', '\''])
            .unwrap_or(rest.len());
        let auth_seg = &rest[..end_auth];
        if let Some(at_idx) = auth_seg.rfind('@') {
            let userinfo = &auth_seg[..at_idx];
            if let Some((user, _pw)) = userinfo.split_once(':') {
                out.push_str(user);
                out.push_str(":[REDACTED_SECRET]@");
                out.push_str(&auth_seg[at_idx + 1..]);
                rest = &rest[end_auth..];
                continue;
            }
        }
    }
    out.push_str(rest);
    out
}

fn redact_inline_tokens_and_kv(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut first_line = true;
    for line in s.split('\n') {
        if !first_line {
            out.push('\n');
        }
        first_line = false;
        let masked = redact_single_line(line);
        out.push_str(&masked);
    }
    out
}

fn redact_single_line(line: &str) -> String {
    // Redact Bearer <token>
    let mut working = line.to_string();
    for prefix in ["Bearer ", "bearer "] {
        if let Some(idx) = working.find(prefix) {
            let start = idx + prefix.len();
            let tok_len = working.as_bytes()[start..]
                .iter()
                .take_while(|&&b| is_bearer_char(b))
                .count();
            if tok_len >= 8 {
                working.replace_range(start..start + tok_len, "[REDACTED_TOKEN]");
            }
        }
    }

    // Redact password/secret/token key-value assignments iteratively (zero recursion!)
    for kw in [
        "password", "passwd", "pwd", "secret_access_key", "access_key_secret",
        "secret_key", "secretkey", "client_secret", "api_key", "apikey",
        "access_token", "auth_token", "private_key",
    ] {
        let mut search_from = 0usize;
        loop {
            let lower = working.to_ascii_lowercase();
            if search_from >= lower.len() {
                break;
            }
            let Some(rel) = lower[search_from..].find(kw) else {
                break;
            };
            let pos = search_from + rel;
            let after_kw = pos + kw.len();
            search_from = after_kw;
            if after_kw >= working.len() {
                break;
            }
            let tail = &working[after_kw..];
            let trimmed = tail.trim_start_matches([' ', '"', '\'']);
            if let Some(after_sep) = trimmed.strip_prefix(['=', ':']) {
                let val_trim = after_sep.trim_start();
                if val_trim.trim_start_matches(['"', '\'']).starts_with("[REDACTED") {
                    continue;
                }
                let val_offset = working.len() - val_trim.len();
                let (v_start, v_end) = if let Some(q) = val_trim.chars().next().filter(|&c| c == '"' || c == '\'') {
                    let inner = &val_trim[1..];
                    let end_q = inner.find(q).unwrap_or(inner.len());
                    (val_offset + 1, val_offset + 1 + end_q)
                } else {
                    let len = val_trim
                        .find([' ', '\t', ',', ';', '&', '\r', '}'])
                        .unwrap_or(val_trim.len());
                    (val_offset, val_offset + len)
                };
                if v_end > v_start {
                    working.replace_range(v_start..v_end, "[REDACTED_SECRET]");
                    search_from = v_start + "[REDACTED_SECRET]".len();
                }
            }
        }
    }

    // Token-by-token scan for JWTs, Cloud AKs, sk-* keys, emails, phones, and private IPs
    let mut res = String::with_capacity(working.len());
    let mut i = 0usize;
    let bytes = working.as_bytes();
    while i < bytes.len() {
        if is_inline_token_char(bytes[i]) {
            let start = i;
            while i < bytes.len() && (is_inline_token_char(bytes[i]) || bytes[i] == b'@') {
                i += 1;
            }
            let tok = &working[start..i];
            res.push_str(&classify_and_redact_token(tok));
        } else if let Some(ch) = working[i..].chars().next() {
            res.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    res
}

fn mask_private_ipv4(ip: &str) -> Option<String> {
    let parts: Vec<&str> = ip.split('.').collect();
    if parts.len() != 4 {
        return None;
    }
    let (Ok(a), Ok(b), Ok(_c), Ok(d)) = (
        parts[0].parse::<u8>(),
        parts[1].parse::<u8>(),
        parts[2].parse::<u8>(),
        parts[3].parse::<u8>(),
    ) else {
        return None;
    };
    if a == 10 {
        return Some(format!("10.x.x.{d}"));
    }
    if a == 192 && b == 168 {
        return Some(format!("192.168.x.{d}"));
    }
    if a == 172 && (16..=31).contains(&b) {
        return Some(format!("172.{b}.x.{d}"));
    }
    None
}

fn classify_and_redact_token(tok: &str) -> String {
    // JWT: eyJ... . eyJ... . sig
    let dot_parts: Vec<&str> = tok.split('.').collect();
    if dot_parts.len() == 3 && dot_parts[0].starts_with("eyJ") && dot_parts[1].starts_with("eyJ") && tok.len() >= 32 {
        return "[REDACTED_JWT]".into();
    }
    // API keys
    if (tok.starts_with("sk-") || tok.starts_with("ghp_") || tok.starts_with("github_pat_") || tok.starts_with("xoxb-"))
        && tok.len() >= 18
    {
        return "[REDACTED_API_KEY]".into();
    }
    // AWS / Aliyun AccessKey IDs
    if ((tok.starts_with("AKIA") || tok.starts_with("ASIA")) && tok.len() == 20 && tok.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit()))
        || (tok.starts_with("LTAI") && (16..=28).contains(&tok.len()))
    {
        return "[REDACTED_CLOUD_AK]".into();
    }
    // user@host (SSH user@private-ip or Email address)
    if let Some((user, dom)) = tok.split_once('@') {
        if let Some(masked_ip) = mask_private_ipv4(dom) {
            return format!("{user}@{masked_ip}");
        }
        if !user.is_empty() && dom.contains('.') && !dom.starts_with('.') && !dom.ends_with('.') {
            let first_ch = user.chars().next().unwrap_or('*');
            return format!("{first_ch}***@{dom}");
        }
    }
    // Private IPv4 masking (10.a.b.c, 192.168.a.b, 172.16..31.a.b)
    if let Some(masked_ip) = mask_private_ipv4(tok) {
        return masked_ip;
    }
    // 11-digit mobile phone
    let digits_only = tok.trim_start_matches('+');
    if (11..=13).contains(&digits_only.len()) && digits_only.bytes().all(|b| b.is_ascii_digit()) {
        return format!("{}****{}", &digits_only[..3], &digits_only[digits_only.len() - 4..]);
    }
    tok.to_string()
}

fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

fn format_epoch_ms(ms: u64) -> String {
    let (iso, _) = crate::sync_migration::format_utc_amz_timestamps(ms / 1000);
    if iso.len() >= 15 {
        format!(
            "{}-{}-{} {}:{}:{} UTC",
            &iso[0..4], &iso[4..6], &iso[6..8], &iso[9..11], &iso[11..13], &iso[13..15]
        )
    } else {
        iso
    }
}

pub fn export_incident_report(
    output_path: String,
    format: String,
    redact_secrets: bool,
    report_json: String,
) -> Result<String, String> {
    let out_p = output_path.trim();
    if out_p.is_empty() {
        return Err("Output file path is required".into());
    }
    let mut doc: IncidentReportDocument =
        serde_json::from_str(&report_json).map_err(|e| format!("Invalid incident report JSON: {e}"))?;

    if redact_secrets {
        doc.title = redact_sensitive_text(&doc.title);
        doc.owner = redact_sensitive_text(&doc.owner);
        doc.summary = redact_sensitive_text(&doc.summary);
        doc.root_cause = redact_sensitive_text(&doc.root_cause);
        doc.action_items = redact_sensitive_text(&doc.action_items);
        for it in &mut doc.items {
            it.title = redact_sensitive_text(&it.title);
            it.source_label = redact_sensitive_text(&it.source_label);
            it.content = redact_sensitive_text(&it.content);
        }
    }

    let rendered = if format.trim().eq_ignore_ascii_case("html") || out_p.to_ascii_lowercase().ends_with(".html") {
        render_html_report(&doc, redact_secrets)
    } else {
        render_markdown_report(&doc, redact_secrets)
    };

    if let Some(parent) = Path::new(out_p).parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    fs::write(out_p, rendered.as_bytes()).map_err(|e| format!("Failed to write report: {e}"))?;
    Ok(out_p.to_string())
}

fn render_markdown_report(doc: &IncidentReportDocument, redacted: bool) -> String {
    let mut md = format!(
        "# [{}] {}\n\n- **Owner:** {}\n- **Created:** {}\n- **Zero-Trust Redaction:** {}\n\n## Executive Summary\n\n{}\n\n## Root Cause Analysis\n\n{}\n\n## Action Items\n\n{}\n\n## Evidence Timeline ({})\n\n",
        doc.severity,
        doc.title,
        if doc.owner.is_empty() { "Unassigned" } else { &doc.owner },
        format_epoch_ms(doc.created_at_ms),
        if redacted { "Enabled" } else { "Disabled" },
        doc.summary,
        doc.root_cause,
        doc.action_items,
        doc.items.len()
    );
    for (idx, it) in doc.items.iter().enumerate() {
        md.push_str(&format!(
            "### {}. {} (`{}` — {})\n- **Timestamp:** {}\n\n",
            idx + 1,
            it.title,
            it.kind,
            it.source_label,
            format_epoch_ms(it.timestamp_ms)
        ));
        if !it.content.trim().is_empty() {
            md.push_str("```\n");
            md.push_str(it.content.trim_end());
            md.push_str("\n```\n\n");
        }
        if let Some(ref img) = it.image_data_url.as_ref().filter(|s| s.starts_with("data:image/")) {
            md.push_str(&format!("![{}]({img})\n\n", it.title));
        }
    }
    md
}

fn render_html_report(doc: &IncidentReportDocument, redacted: bool) -> String {
    let sev_color = match doc.severity.as_str() {
        "SEV-1" => "#ef4444",
        "SEV-2" => "#f97316",
        "SEV-3" => "#eab308",
        _ => "#3b82f6",
    };
    let mut body = String::new();
    for (idx, it) in doc.items.iter().enumerate() {
        body.push_str(&format!(
            "<div class=\"card\"><div class=\"hdr\"><span class=\"badge\">#{} {}</span><strong>{}</strong><span class=\"meta\">{} · {}</span></div>",
            idx + 1,
            html_escape(&it.kind),
            html_escape(&it.title),
            html_escape(&it.source_label),
            html_escape(&format_epoch_ms(it.timestamp_ms))
        ));
        if !it.content.trim().is_empty() {
            body.push_str(&format!("<pre>{}</pre>", html_escape(it.content.trim_end())));
        }
        if let Some(ref img) = it.image_data_url.as_ref().filter(|s| s.starts_with("data:image/")) {
            body.push_str(&format!("<img src=\"{}\" alt=\"evidence\"/>", html_escape(img)));
        }
        body.push_str("</div>");
    }
    format!(
        "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"/><title>{title}</title>\
<style>body{{background:#0b0f19;color:#e2e8f0;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;max-width:980px;margin:0 auto;padding:32px;line-height:1.55}}\
h1{{margin:0 0 8px;font-size:26px;display:flex;align-items:center;gap:12px}}\
.sev{{background:{sev_color};color:#fff;padding:3px 10px;border-radius:6px;font-size:13px;font-weight:700}}\
.sub{{color:#94a3b8;font-size:13px;margin-bottom:24px}}\
h2{{color:#f8fafc;font-size:17px;border-bottom:1px solid #1e293b;padding-bottom:6px;margin-top:26px}}\
.sec{{background:#111827;border:1px solid #1f2937;border-radius:8px;padding:14px 16px;white-space:pre-wrap}}\
.card{{background:#111827;border:1px solid #1f2937;border-radius:8px;padding:14px;margin-bottom:14px}}\
.hdr{{display:flex;align-items:center;gap:10px;flex-wrap:wrap;margin-bottom:8px}}\
.badge{{background:#1e293b;color:#38bdf8;padding:2px 8px;border-radius:4px;font-size:12px;font-family:monospace}}\
.meta{{margin-left:auto;color:#64748b;font-size:12px}}\
pre{{background:#030712;border:1px solid #1e293b;border-radius:6px;padding:12px;overflow-x:auto;color:#cbd5e1;font-size:12.5px;margin:6px 0 0}}\
img{{max-width:100%;border-radius:6px;margin-top:10px;border:1px solid #1e293b}}</style></head>\
<body><h1><span class=\"sev\">{sev}</span>{title}</h1>\
<div class=\"sub\">Owner: {owner} · Created: {created} · Zero-Trust Redaction: {red}</div>\
<h2>Executive Summary</h2><div class=\"sec\">{sum}</div>\
<h2>Root Cause Analysis</h2><div class=\"sec\">{rc}</div>\
<h2>Action Items</h2><div class=\"sec\">{act}</div>\
<h2>Evidence Timeline ({cnt})</h2>{body}</body></html>",
        title = html_escape(&doc.title),
        sev = html_escape(&doc.severity),
        owner = html_escape(if doc.owner.is_empty() { "Unassigned" } else { &doc.owner }),
        created = html_escape(&format_epoch_ms(doc.created_at_ms)),
        red = if redacted { "Enabled" } else { "Disabled" },
        sum = html_escape(&doc.summary),
        rc = html_escape(&doc.root_cause),
        act = html_escape(&doc.action_items),
        cnt = doc.items.len(),
        body = body,
    )
}
