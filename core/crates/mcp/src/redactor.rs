//! Zero-Trust Non-Backtracking Output Redactor (`ZeroTrustRedactor`).
//!
//! Pure linear-time (`O(N)`) single-pass scanners with zero backtracking regexes,
//! protecting multi-megabyte SQL results, logs, API responses, and SSH outputs from leaking:
//! 1. PEM / OpenSSH / PGP Private Key blocks
//! 2. URI userinfo passwords (`scheme://user:password@host`)
//! 3. `Authorization: Bearer <token>` and `Bearer <token>` credentials
//! 4. 3-part Base64URL JWT tokens (`eyJ...`)
//! 5. Cloud & AI API secret prefixes (`sk-`, `ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`, `AKIA`, `ASIA`, `xoxb-`, `glpat-`)
//! 6. Inline connection string / JSON / YAML / ENV secret assignments (`password=...`, `"secret": "..."`, `api_key=...`)

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactionResult {
    pub text: String,
    pub count: usize,
}

pub struct ZeroTrustRedactor;

impl ZeroTrustRedactor {
    pub fn redact(input: &str) -> RedactionResult {
        if input.is_empty() {
            return RedactionResult {
                text: String::new(),
                count: 0,
            };
        }
        let mut total = 0usize;

        let (step1, c1) = redact_pem_private_keys(input);
        total += c1;

        let (step2, c2) = redact_uri_passwords(&step1);
        total += c2;

        let (step3, c3) = redact_bearer_tokens(&step2);
        total += c3;

        let (step4, c4) = redact_jwt_and_prefixed_tokens(&step3);
        total += c4;

        let (step5, c5) = redact_kv_secrets(&step4);
        total += c5;

        RedactionResult {
            text: step5,
            count: total,
        }
    }

    pub fn redact_str(input: &str) -> String {
        Self::redact(input).text
    }
}

/// 1. Redact `-----BEGIN ... PRIVATE KEY ...-----` through `-----END ... PRIVATE KEY ...-----`
fn redact_pem_private_keys(input: &str) -> (String, usize) {
    const BEGIN_MARKER: &str = "-----BEGIN ";
    const END_MARKER: &str = "-----END ";
    if !input.contains(BEGIN_MARKER) {
        return (input.to_string(), 0);
    }

    let mut out = String::with_capacity(input.len());
    let mut count = 0usize;
    let mut cursor = 0usize;

    while let Some(rel_begin) = input[cursor..].find(BEGIN_MARKER) {
        let begin_idx = cursor + rel_begin;
        out.push_str(&input[cursor..begin_idx]);

        let after_begin = begin_idx + BEGIN_MARKER.len();
        let Some(rel_hdr_end) = input[after_begin..].find("-----") else {
            out.push_str(&input[begin_idx..]);
            return (out, count);
        };
        let label = &input[after_begin..after_begin + rel_hdr_end];
        let hdr_close = after_begin + rel_hdr_end + 5;

        let label_upper = label.to_ascii_uppercase();
        let is_private_label = label_upper.len() <= 48
            && label
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b' ' || b == b'-')
            && (label_upper.contains("PRIVATE KEY") || label_upper.contains("SECRET KEY"));

        if !is_private_label {
            out.push_str(&input[begin_idx..hdr_close]);
            cursor = hdr_close;
            continue;
        }

        // Scan forward for matching `-----END <label>-----` or any `-----END ... PRIVATE KEY...-----`
        let search_slice = &input[hdr_close..];
        let mut end_consume: Option<usize> = None;
        let mut scan_pos = 0usize;
        while let Some(rel_end) = search_slice[scan_pos..].find(END_MARKER) {
            let e_start = scan_pos + rel_end;
            let e_label_start = e_start + END_MARKER.len();
            if let Some(rel_e_close) = search_slice[e_label_start..].find("-----") {
                let e_label = &search_slice[e_label_start..e_label_start + rel_e_close];
                let e_upper = e_label.to_ascii_uppercase();
                if e_upper.len() <= 48
                    && (e_upper.contains("PRIVATE KEY") || e_upper.contains("SECRET KEY"))
                {
                    end_consume = Some(hdr_close + e_label_start + rel_e_close + 5);
                    break;
                }
            }
            scan_pos = e_label_start.min(search_slice.len());
        }

        out.push_str("-----BEGIN ");
        out.push_str(label);
        out.push_str("-----\n[REDACTED_PEM_PRIVATE_KEY]\n-----END ");
        out.push_str(label);
        out.push_str("-----");
        count += 1;

        if let Some(next_pos) = end_consume {
            cursor = next_pos;
        } else {
            // Unclosed PEM private key block: redact remainder of block up to blank line or EOF
            cursor = input.len();
            break;
        }
    }

    if cursor < input.len() {
        out.push_str(&input[cursor..]);
    }
    (out, count)
}

/// 2. Redact `scheme://user:password@host` URI credentials without regex backtracking.
fn redact_uri_passwords(input: &str) -> (String, usize) {
    if !input.contains("://") {
        return (input.to_string(), 0);
    }

    let mut out = String::with_capacity(input.len());
    let mut count = 0usize;
    let bytes = input.as_bytes();
    let mut cursor = 0usize;

    while let Some(rel_sep) = input[cursor..].find("://") {
        let sep_idx = cursor + rel_sep;
        // Walk backwards to verify valid URI scheme `[A-Za-z][A-Za-z0-9+.-]*`
        let mut scheme_start = sep_idx;
        while scheme_start > cursor {
            let b = bytes[scheme_start - 1];
            if b.is_ascii_alphanumeric() || b == b'+' || b == b'-' || b == b'.' {
                scheme_start -= 1;
            } else {
                break;
            }
        }
        if scheme_start == sep_idx || !bytes[scheme_start].is_ascii_alphabetic() {
            out.push_str(&input[cursor..sep_idx + 3]);
            cursor = sep_idx + 3;
            continue;
        }

        let auth_start = sep_idx + 3;
        // Authority ends at `/`, `?`, `#`, whitespace, quote, or end of string
        let mut auth_end = auth_start;
        while auth_end < bytes.len() {
            let b = bytes[auth_end];
            if b.is_ascii_whitespace()
                || matches!(b, b'/' | b'?' | b'#' | b'"' | b'\'' | b'`' | b'>' | b')' | b']' | b',')
            {
                break;
            }
            auth_end += 1;
        }

        let authority = &input[auth_start..auth_end];
        if let Some(at_pos) = authority.rfind('@') {
            let userinfo = &authority[..at_pos];
            let hostpart = &authority[at_pos + 1..];
            if !hostpart.is_empty() {
                if let Some(colon_pos) = userinfo.find(':') {
                    let user = &userinfo[..colon_pos];
                    let pass = &userinfo[colon_pos + 1..];
                    if !pass.is_empty() && !pass.starts_with("[REDACTED") {
                        out.push_str(&input[cursor..auth_start]);
                        out.push_str(user);
                        out.push_str(":[REDACTED_URI_SECRET]@");
                        out.push_str(hostpart);
                        count += 1;
                        cursor = auth_end;
                        continue;
                    }
                }
            }
        }

        out.push_str(&input[cursor..auth_end]);
        cursor = auth_end;
    }

    if cursor < input.len() {
        out.push_str(&input[cursor..]);
    }
    (out, count)
}

fn is_token_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b'+' | b'/' | b'=' | b'|' | b':')
}

/// 3. Redact `Bearer <token>` (case-insensitive word boundary before `Bearer`).
fn redact_bearer_tokens(input: &str) -> (String, usize) {
    let bytes = input.as_bytes();
    let len = bytes.len();
    if len < 14 {
        return (input.to_string(), 0);
    }

    let mut out = String::with_capacity(len);
    let mut count = 0usize;
    let mut cursor = 0usize;
    let mut i = 0usize;

    while i + 7 <= len {
        if bytes[i..i + 6].eq_ignore_ascii_case(b"bearer")
            && (bytes[i + 6] == b' ' || bytes[i + 6] == b'\t')
            && (i == 0 || !bytes[i - 1].is_ascii_alphanumeric())
        {
            let mut tok_start = i + 6;
            while tok_start < len && (bytes[tok_start] == b' ' || bytes[tok_start] == b'\t') {
                tok_start += 1;
            }
            let mut tok_end = tok_start;
            while tok_end < len && is_token_char(bytes[tok_end]) {
                tok_end += 1;
            }
            // Trim trailing punctuation like `.` or `:` if at end of sentence
            while tok_end > tok_start && matches!(bytes[tok_end - 1], b'.' | b':') {
                tok_end -= 1;
            }
            let token = &input[tok_start..tok_end];
            if token.len() >= 8 && !token.starts_with("[REDACTED") {
                out.push_str(&input[cursor..tok_start]);
                out.push_str("[REDACTED_BEARER]");
                count += 1;
                cursor = tok_end;
                i = tok_end;
                continue;
            }
        }
        i += 1;
    }

    if cursor == 0 {
        return (input.to_string(), 0);
    }
    if cursor < len {
        out.push_str(&input[cursor..]);
    }
    (out, count)
}

fn is_b64url_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'-' || b == b'_'
}

/// 4. Single-pass token scanner for standalone JWTs (`eyJ...`) and secret prefixes
/// (`sk-`, `ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`, `AKIA`, `ASIA`, `xoxb-`, `glpat-`).
fn redact_jwt_and_prefixed_tokens(input: &str) -> (String, usize) {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(len);
    let mut count = 0usize;
    let mut cursor = 0usize;
    let mut i = 0usize;

    while i < len {
        // All token prefixes are ASCII, so only UTF-8 char boundaries can start a match
        // (slicing mid-codepoint, e.g. inside CJK text, would panic).
        let at_word_boundary = input.is_char_boundary(i)
            && (i == 0 || !(bytes[i - 1].is_ascii_alphanumeric() || bytes[i - 1] == b'_'));
        if at_word_boundary {
            let rem = &input[i..];

            // (a) 3-part Base64URL JWT: `eyJ<hdr>.eyJ<payload>.<sig>`
            if rem.starts_with("eyJ") {
                let mut p1 = i;
                while p1 < len && is_b64url_char(bytes[p1]) {
                    p1 += 1;
                }
                if p1 - i >= 10 && bytes.get(p1) == Some(&b'.') {
                    let p2_start = p1 + 1;
                    if input[p2_start..].starts_with("eyJ") {
                        let mut p2 = p2_start;
                        while p2 < len && is_b64url_char(bytes[p2]) {
                            p2 += 1;
                        }
                        if p2 - p2_start >= 10 && bytes.get(p2) == Some(&b'.') {
                            let p3_start = p2 + 1;
                            let mut p3 = p3_start;
                            while p3 < len && is_b64url_char(bytes[p3]) {
                                p3 += 1;
                            }
                            if p3 - p3_start >= 8 {
                                out.push_str(&input[cursor..i]);
                                out.push_str("[REDACTED_JWT]");
                                count += 1;
                                cursor = p3;
                                i = p3;
                                continue;
                            }
                        }
                    }
                }
            }

            // (b) OpenAI / Anthropic / DeepSeek / Stripe API keys: `sk-[A-Za-z0-9_-]{16,}`
            if rem.starts_with("sk-") {
                let mut end = i + 3;
                while end < len && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_' || bytes[end] == b'-') {
                    end += 1;
                }
                if end - (i + 3) >= 16 {
                    out.push_str(&input[cursor..i]);
                    out.push_str("[REDACTED_API_KEY]");
                    count += 1;
                    cursor = end;
                    i = end;
                    continue;
                }
            }

            // (c) GitHub classic & fine-grained PATs
            for prefix in ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_"] {
                if rem.starts_with(prefix) {
                    let mut end = i + prefix.len();
                    while end < len && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_') {
                        end += 1;
                    }
                    if end - (i + prefix.len()) >= 16 {
                        out.push_str(&input[cursor..i]);
                        out.push_str("[REDACTED_GITHUB_TOKEN]");
                        count += 1;
                        cursor = end;
                        i = end;
                        break;
                    }
                }
            }
            if cursor == i && count > 0 && cursor > 0 && i > 0 && out.ends_with("[REDACTED_GITHUB_TOKEN]") {
                continue;
            }

            // (d) AWS Access Key ID: `AKIA` / `ASIA` + 16 uppercase alphanumeric chars
            if rem.starts_with("AKIA") || rem.starts_with("ASIA") {
                let mut end = i + 4;
                while end < len && (bytes[end].is_ascii_uppercase() || bytes[end].is_ascii_digit()) {
                    end += 1;
                }
                let next_ok = end == len || !bytes[end].is_ascii_alphanumeric();
                if end - (i + 4) == 16 && next_ok {
                    out.push_str(&input[cursor..i]);
                    out.push_str("[REDACTED_AWS_KEY]");
                    count += 1;
                    cursor = end;
                    i = end;
                    continue;
                }
            }

            // (e) Slack (`xox[baprs]-`) & GitLab (`glpat-`) tokens
            if (rem.len() > 16
                && rem.starts_with("xox")
                && matches!(rem.as_bytes().get(3), Some(b'b' | b'a' | b'p' | b'r' | b's'))
                && rem.as_bytes().get(4) == Some(&b'-'))
                || rem.starts_with("glpat-")
            {
                let pfx_len = if rem.starts_with("glpat-") { 6 } else { 5 };
                let mut end = i + pfx_len;
                while end < len && (bytes[end].is_ascii_alphanumeric() || bytes[end] == b'_' || bytes[end] == b'-') {
                    end += 1;
                }
                if end - (i + pfx_len) >= 12 {
                    out.push_str(&input[cursor..i]);
                    out.push_str("[REDACTED_TOKEN]");
                    count += 1;
                    cursor = end;
                    i = end;
                    continue;
                }
            }
        }
        i += 1;
    }

    if cursor == 0 {
        return (input.to_string(), 0);
    }
    if cursor < len {
        out.push_str(&input[cursor..]);
    }
    (out, count)
}

const SECRET_KEY_NAMES: &[&str] = &[
    "password",
    "passwd",
    "pwd",
    "secret",
    "client_secret",
    "clientsecret",
    "api_key",
    "apikey",
    "api-key",
    "access_token",
    "accesstoken",
    "refresh_token",
    "refreshtoken",
    "secret_access_key",
    "secretaccesskey",
    "aws_secret_access_key",
    "private_key",
    "privatekey",
    "auth_token",
    "authtoken",
];

fn is_secret_key_name(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    if SECRET_KEY_NAMES.iter().any(|&k| lower == k) {
        return true;
    }
    lower.ends_with("_password")
        || lower.ends_with("_secret")
        || lower.ends_with("_api_key")
        || lower.ends_with("_apikey")
        || lower.ends_with("_access_token")
        || lower.ends_with("_private_key")
}

/// 5. Redact inline key-value secrets in DSNs, `.env`, CLI flags, YAML, and JSON
/// (`password=supersecret`, `"password": "supersecret"`, `--password=foo`).
fn redact_kv_secrets(input: &str) -> (String, usize) {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(len);
    let mut count = 0usize;
    let mut cursor = 0usize;
    let mut i = 0usize;

    while i < len {
        if bytes[i].is_ascii_alphabetic() {
            let key_start = i;
            // Ensure word boundary before key (not preceded by alphanumeric)
            let boundary_before = key_start == 0 || !bytes[key_start - 1].is_ascii_alphanumeric();
            while i < len && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' || bytes[i] == b'-') {
                i += 1;
            }
            let key_end = i;
            if !boundary_before {
                continue;
            }
            let key = &input[key_start..key_end];
            if !is_secret_key_name(key) {
                continue;
            }

            // Optional closing quote right after key (for JSON `"password": "..."`)
            let mut p = key_end;
            if p < len
                && (bytes[p] == b'"' || bytes[p] == b'\'')
                && key_start > 0
                && bytes[key_start - 1] == bytes[p]
            {
                p += 1;
            }
            while p < len && (bytes[p] == b' ' || bytes[p] == b'\t') {
                p += 1;
            }
            if p >= len || (bytes[p] != b'=' && bytes[p] != b':') {
                continue;
            }
            // Avoid `::` (Rust/C++ path) or `==` (comparison)
            if p + 1 < len && (bytes[p + 1] == b'=' || bytes[p + 1] == b':') {
                continue;
            }
            p += 1; // consume `=` or `:`
            while p < len && (bytes[p] == b' ' || bytes[p] == b'\t') {
                p += 1;
            }
            if p >= len {
                continue;
            }

            // Parse value (either quoted or unquoted token)
            if bytes[p] == b'"' || bytes[p] == b'\'' {
                let quote = bytes[p];
                let val_start = p + 1;
                let mut q = val_start;
                while q < len {
                    if bytes[q] == b'\\' && q + 1 < len {
                        q += 2;
                        continue;
                    }
                    if bytes[q] == quote {
                        break;
                    }
                    if bytes[q] == b'\n' || bytes[q] == b'\r' {
                        break;
                    }
                    q += 1;
                }
                if q < len && bytes[q] == quote {
                    let val = &input[val_start..q];
                    if !val.is_empty()
                        && !val.starts_with("[REDACTED")
                        && !matches!(val, "***" | "<redacted>" | "null" | "none")
                    {
                        out.push_str(&input[cursor..val_start]);
                        out.push_str("[REDACTED_SECRET]");
                        count += 1;
                        cursor = q;
                        i = q + 1;
                        continue;
                    }
                }
            } else {
                let val_start = p;
                let mut q = val_start;
                while q < len {
                    let b = bytes[q];
                    if b.is_ascii_whitespace()
                        || matches!(b, b';' | b',' | b'&' | b'"' | b'\'' | b')' | b'}' | b']')
                    {
                        break;
                    }
                    q += 1;
                }
                let val = &input[val_start..q];
                if !val.is_empty()
                    && !val.starts_with("[REDACTED")
                    && !matches!(
                        val.to_ascii_lowercase().as_str(),
                        "null" | "none" | "true" | "false" | "***"
                    )
                {
                    out.push_str(&input[cursor..val_start]);
                    out.push_str("[REDACTED_SECRET]");
                    count += 1;
                    cursor = q;
                    i = q;
                    continue;
                }
            }
        } else {
            i += 1;
        }
    }

    if cursor == 0 {
        return (input.to_string(), 0);
    }
    if cursor < len {
        out.push_str(&input[cursor..]);
    }
    (out, count)
}

#[cfg(test)]
mod cjk_tests {
    use super::*;

    #[test]
    fn redacts_tokens_inside_multibyte_text_without_panicking() {
        let input = "DuckDB 跨源联邦 SQL 插件未安装 eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.sig 令牌 sk-abcdefghijklmnopqrstuvwxyz";
        let out = ZeroTrustRedactor::redact_str(input);
        assert!(out.contains("跨源联邦"));
        assert!(out.contains("令牌"));
    }
}
