//! SSH/SFTP Encoding & Path Parsers, Native Telnet (RFC 854/1073/1091), Serial Entrypoints & Mosh Launcher.

use super::serial_port::{spawn_native_serial_worker, NativeSerialConfig};
use super::{
    CustomTerminalHandle, CustomTerminalMsg, EphemeralTunnel, KeyboardQuestion, SessionMeta,
    TerminalEventPayload, TerminalManager, MOSH_MISSING_ERROR,
};
use crate::vault::ConnectionProfile;
use fastshell_engine::{Failure, Problem, SessionId, Size, SshAuth};
#[cfg(unix)]
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

pub(super) fn join_remote_path(parent: &str, child: &str) -> String {
    let p = parent.trim_end_matches('/');
    if p.is_empty() {
        format!("/{child}")
    } else {
        format!("{p}/{child}")
    }
}

pub(super) fn unique_local_destination(parent: &Path, name: &str) -> PathBuf {
    let candidate = parent.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let stem = Path::new(name)
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| name.to_string());
    let ext = Path::new(name)
        .extension()
        .map(|e| format!(".{}", e.to_string_lossy()))
        .unwrap_or_default();
    for idx in 1..1000 {
        let alt = parent.join(format!("{stem} ({idx}){ext}"));
        if !alt.exists() {
            return alt;
        }
    }
    parent.join(format!("{stem}-{}", rand_nonce()))
}

pub(super) fn is_binary_prefix(bytes: &[u8]) -> bool {
    if bytes.is_empty() {
        return false;
    }
    // Allow UTF-16 BOMs before checking NUL bytes
    if bytes.starts_with(&[0xFF, 0xFE]) || bytes.starts_with(&[0xFE, 0xFF]) {
        return false;
    }
    let magics: &[&[u8]] = &[
        b"\x89PNG\r\n\x1a\n",
        b"\xFF\xD8\xFF",
        b"GIF87a",
        b"GIF89a",
        b"%PDF-",
        b"PK\x03\x04",
        b"\x1F\x8B",
        b"\xFD7zXZ\x00",
        b"7z\xBC\xAF\x27\x1C",
        b"Rar!\x1A\x07",
        b"\x28\xB5\x2F\xFD",
        b"\x7FELF",
        b"MZ",
        b"\xCA\xFE\xBA\xBE",
        b"SQLite format 3\x00",
    ];
    if magics.iter().any(|m| bytes.starts_with(m)) {
        return true;
    }
    // Reject NUL bytes or high ratio of non-whitespace control chars
    let mut bad_ctrl = 0usize;
    for &b in bytes.iter().take(8192) {
        if b == 0 {
            return true;
        }
        if b < 0x20 && !matches!(b, b'\t' | b'\n' | b'\r' | 0x0C | 0x1B) {
            bad_ctrl += 1;
        }
    }
    bad_ctrl * 20 > bytes.len().min(8192)
}

pub(super) fn normalize_remote_edit_path(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if !trimmed.starts_with('/') || trimmed.contains('\\') || trimmed.chars().any(char::is_control) {
        return Err("Invalid remote file path".into());
    }
    let parts: Vec<&str> = trimmed.split('/').filter(|s| !s.is_empty()).collect();
    if parts.is_empty() || parts.iter().any(|p| matches!(*p, "." | "..")) {
        return Err("Invalid remote file path".into());
    }
    Ok(format!("/{}", parts.join("/")))
}

pub(super) fn sha256_lower_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

pub(super) fn detect_strict_line_ending(decoded: &str) -> String {
    let bytes = decoded.as_bytes();
    let mut crlf = 0usize;
    let mut lf_only = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\n' {
            if i > 0 && bytes[i - 1] == b'\r' {
                crlf += 1;
            } else {
                lf_only += 1;
            }
        }
        i += 1;
    }
    if crlf > 0 && lf_only == 0 {
        "CRLF".to_string()
    } else {
        "LF".to_string()
    }
}

pub(super) fn decode_remote_text_bytes(bytes: &[u8]) -> Result<(String, String), String> {
    if let Some(rest) = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
        if let Ok(s) = std::str::from_utf8(rest) {
            return Ok((s.to_owned(), "UTF-8 (BOM)".into()));
        }
    }
    if let Some(rest) = bytes.strip_prefix(&[0xFF, 0xFE]) {
        if rest.len() % 2 == 0 {
            let u16s: Vec<u16> = rest
                .chunks_exact(2)
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .collect();
            if let Ok(s) = String::from_utf16(&u16s) {
                return Ok((s, "UTF-16LE".into()));
            }
        }
    }
    if let Some(rest) = bytes.strip_prefix(&[0xFE, 0xFF]) {
        if rest.len() % 2 == 0 {
            let u16s: Vec<u16> = rest
                .chunks_exact(2)
                .map(|c| u16::from_be_bytes([c[0], c[1]]))
                .collect();
            if let Ok(s) = String::from_utf16(&u16s) {
                return Ok((s, "UTF-16BE".into()));
            }
        }
    }
    if let Ok(s) = std::str::from_utf8(bytes) {
        return Ok((s.to_owned(), "UTF-8".into()));
    }

    // Try lossless legacy encodings (matching macOS SFTPTextCodec: GB18030, Big5, Shift_JIS, Windows-1252)
    let candidates: &[(&encoding_rs::Encoding, &str)] = &[
        (encoding_rs::GB18030, "GB18030"),
        (encoding_rs::BIG5, "Big5"),
        (encoding_rs::SHIFT_JIS, "Shift_JIS"),
        (encoding_rs::WINDOWS_1252, "Windows-1252"),
    ];
    for &(enc, label) in candidates {
        if let Some(decoded) = enc.decode_without_bom_handling_and_without_replacement(bytes) {
            let (reencoded, _, had_unmappable) = enc.encode(&decoded);
            if !had_unmappable && reencoded.as_ref() == bytes {
                return Ok((decoded.into_owned(), label.to_string()));
            }
        }
    }

    // Lossless ISO-8859-1 / Latin-1 fallback for single-byte legacy config files
    let latin1: String = bytes.iter().map(|&b| char::from(b)).collect();
    Ok((latin1, "ISO-8859-1".into()))
}

pub(super) fn encode_remote_text_bytes(text: &str, encoding: &str) -> Result<Vec<u8>, String> {
    match encoding {
        "UTF-8 (BOM)" => {
            let mut out = Vec::with_capacity(3 + text.len());
            out.extend_from_slice(&[0xEF, 0xBB, 0xBF]);
            out.extend_from_slice(text.as_bytes());
            Ok(out)
        }
        "UTF-16LE" => {
            let mut out = vec![0xFF, 0xFE];
            for u in text.encode_utf16() {
                out.extend_from_slice(&u.to_le_bytes());
            }
            Ok(out)
        }
        "UTF-16BE" => {
            let mut out = vec![0xFE, 0xFF];
            for u in text.encode_utf16() {
                out.extend_from_slice(&u.to_be_bytes());
            }
            Ok(out)
        }
        "GB18030" | "Big5" | "Shift_JIS" | "Windows-1252" => {
            let enc = match encoding {
                "GB18030" => encoding_rs::GB18030,
                "Big5" => encoding_rs::BIG5,
                "Shift_JIS" => encoding_rs::SHIFT_JIS,
                _ => encoding_rs::WINDOWS_1252,
            };
            let (encoded, _, had_unmappable) = enc.encode(text);
            if had_unmappable {
                return Err("Edited text contains characters incompatible with original file encoding".into());
            }
            Ok(encoded.into_owned())
        }
        "ISO-8859-1" => {
            if !text.chars().all(|c| (c as u32) <= 0xFF) {
                return Err("Edited text contains characters incompatible with original file encoding".into());
            }
            Ok(text.chars().map(|c| c as u8).collect())
        }
        _ => Ok(text.as_bytes().to_vec()),
    }
}

pub(super) fn normalize_win_verbatim_prefix(path: &Path) -> String {
    let raw = path.to_string_lossy().into_owned();
    raw.strip_prefix(r"\\?\").map(str::to_owned).unwrap_or(raw)
}

pub(super) fn clamp_size(rows: u16, cols: u16) -> Size {
    Size {
        rows: rows.clamp(2, 512),
        cols: cols.clamp(10, 512),
        pixel_width: 0,
        pixel_height: 0,
    }
}

pub(super) fn parse_ssh_auth(mode: &str) -> SshAuth {
    match mode {
        "privateKey" => SshAuth::PrivateKey,
        "agent" => SshAuth::Agent,
        "keyboardInteractive" => SshAuth::KeyboardInteractive,
        _ => SshAuth::Password,
    }
}

pub(super) fn default_ssh_agent_path() -> String {
    #[cfg(windows)]
    {
        std::env::var("SSH_AUTH_SOCK").unwrap_or_else(|_| r"\\.\pipe\openssh-ssh-agent".to_string())
    }
    #[cfg(not(windows))]
    {
        std::env::var("SSH_AUTH_SOCK").unwrap_or_default()
    }
}

pub(super) fn normalize_ssh_host(raw: &str) -> String {
    let trimmed = raw.trim();
    let unbracketed = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(trimmed);
    unbracketed.trim_end_matches('.').to_ascii_lowercase()
}

pub(super) fn parse_keyboard_prompt_payload(bytes: &[u8]) -> (String, Vec<KeyboardQuestion>) {
    // Matches core/crates/engine/src/ssh/auth.rs:265 (`keyboard_payload`):
    // [count: u8][name_len: u16][name][instr_len: u16][instr] ([echo: u8][prompt_len: u16][prompt]) * count
    if bytes.is_empty() {
        return (String::new(), Vec::new());
    }
    let count = bytes[0] as usize;
    let mut idx = 1usize;
    let read_u16_str = |buf: &[u8], pos: &mut usize| -> Option<String> {
        if *pos + 2 > buf.len() {
            return None;
        }
        let len = u16::from_be_bytes([buf[*pos], buf[*pos + 1]]) as usize;
        *pos += 2;
        if *pos + len > buf.len() {
            return None;
        }
        let s = String::from_utf8_lossy(&buf[*pos..*pos + len]).into_owned();
        *pos += len;
        Some(s)
    };
    let _name = read_u16_str(bytes, &mut idx).unwrap_or_default();
    let instructions = read_u16_str(bytes, &mut idx).unwrap_or_default();
    let mut questions = Vec::with_capacity(count.min(16));
    for _ in 0..count {
        if idx >= bytes.len() {
            break;
        }
        let echo = bytes[idx] != 0;
        idx += 1;
        let Some(prompt) = read_u16_str(bytes, &mut idx) else {
            break;
        };
        questions.push(KeyboardQuestion { prompt, echo });
    }
    (instructions, questions)
}

pub(super) fn format_problem(p: Problem) -> String {
    match p {
        Problem::Invalid => "Invalid terminal parameter".into(),
        Problem::Closed => "Session is closed".into(),
        Problem::NotFound => "Session not found".into(),
        Problem::Limit => "Maximum concurrent sessions reached".into(),
        Problem::WouldBlock => "Terminal input buffer is full".into(),
        Problem::Busy => "Channel is busy".into(),
        Problem::System => "Operating system error".into(),
        Problem::Unavailable => "Feature unavailable on this session".into(),
        Problem::SshKey(k) => format!("SSH private key error: {k:?}"),
    }
}

pub(super) fn format_failure(f: Failure) -> String {
    match f {
        Failure::Start => "Failed to launch terminal process".into(),
        Failure::Read | Failure::Write | Failure::Resize => "Terminal I/O error".into(),
        Failure::OutputStalled | Failure::DrainTimedOut => "Terminal stream timed out".into(),
        Failure::Internal => "Internal engine error".into(),
        Failure::SshConnect => "Unable to connect to SSH server".into(),
        Failure::SshHostRejected => "Host key verification rejected".into(),
        Failure::SshPromptExpired => "Authentication prompt timed out".into(),
        Failure::SshAuthRejected => "SSH authentication failed".into(),
        Failure::SshShellRejected => "Remote shell request was rejected".into(),
        Failure::SshTransportLost => "SSH connection lost".into(),
        Failure::SshHostChanged => "WARNING: Remote SSH host key has changed!".into(),
        Failure::SshAlgorithm => "Unsupported SSH host key or cipher algorithm".into(),
        Failure::SshKey(k) => format!("SSH key error: {k:?}"),
        Failure::SshAgentUnavailable => "SSH Agent is unavailable or refused signing".into(),
        Failure::MoshBootstrap | Failure::MoshClient => "Mosh bootstrap failed".into(),
    }
}

pub(super) fn format_sftp_status(code: i32) -> String {
    match code {
        1 => "SFTP subsystem unavailable".into(),
        2 => "Remote SFTP operation timed out".into(),
        3 => "Permission denied on remote server".into(),
        4 => "Destination path already exists".into(),
        5 => "Invalid SFTP path or response".into(),
        6 => "Remote file or directory does not exist".into(),
        7 => "Local file I/O error".into(),
        8 => "Operation refused by remote SFTP server".into(),
        9 => "Operation cancelled".into(),
        10 => "Remote file was modified concurrently (conflict detected)".into(),
        11 => "Source file changed during transfer".into(),
        _ => format!("SFTP operation failed (code {code})"),
    }
}

pub(super) fn rand_nonce() -> String {
    static NEXT_NONCE: AtomicU64 = AtomicU64::new(1);
    let seq = NEXT_NONCE.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("{}-{nanos}-{seq}", std::process::id())
}


// ============================================================================
// Native Telnet (RFC 854 / 1073 NAWS / 1091 TTYPE / SGA / ECHO),
// Native Serial (POSIX termios & Win32 DCB), and Explicit Mosh Support
// ============================================================================

const TEL_IAC: u8 = 255;
const TEL_DONT: u8 = 254;
const TEL_DO: u8 = 253;
const TEL_WONT: u8 = 252;
const TEL_WILL: u8 = 251;
const TEL_SB: u8 = 250;
const TEL_SE: u8 = 240;

const TEL_OPT_ECHO: u8 = 1;
const TEL_OPT_SGA: u8 = 3;
const TEL_OPT_TTYPE: u8 = 24;
const TEL_OPT_NAWS: u8 = 31;

enum TelnetParseState {
    Data,
    Iac,
    Negotiate(u8),
    Subneg(u8, Vec<u8>),
    SubnegIac(u8, Vec<u8>),
}

fn encode_telnet_naws(cols: u16, rows: u16) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(13);
    pkt.extend_from_slice(&[TEL_IAC, TEL_SB, TEL_OPT_NAWS]);
    for b in cols
        .to_be_bytes()
        .into_iter()
        .chain(rows.to_be_bytes().into_iter())
    {
        pkt.push(b);
        if b == TEL_IAC {
            pkt.push(TEL_IAC);
        }
    }
    pkt.extend_from_slice(&[TEL_IAC, TEL_SE]);
    pkt
}

fn escape_telnet_outbound(raw: &[u8]) -> Vec<u8> {
    if !raw.contains(&TEL_IAC) {
        return raw.to_vec();
    }
    let mut out = Vec::with_capacity(raw.len() + 8);
    for &b in raw {
        out.push(b);
        if b == TEL_IAC {
            out.push(TEL_IAC);
        }
    }
    out
}

impl TerminalManager {
    pub async fn open_telnet(
        self: &Arc<Self>,
        profile: &ConnectionProfile,
        cols: u16,
        rows: u16,
    ) -> Result<SessionId, String> {
        let host = normalize_ssh_host(&profile.host);
        if host.is_empty() {
            return Err("Telnet host cannot be empty".into());
        }
        let port = if profile.port == 0 { 23 } else { profile.port };
        let mut cur_cols = cols.clamp(10, 512);
        let mut cur_rows = rows.clamp(2, 512);

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = self
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (host.clone(), port)
        };

        let mut tcp = tokio::time::timeout(
            Duration::from_secs(15),
            tokio::net::TcpStream::connect((dial_host.as_str(), dial_port)),
        )
        .await
        .map_err(|_| format!("Telnet connection to {host}:{port} timed out"))?
        .map_err(|e| format!("Telnet connection to {host}:{port} failed: {e}"))?;
        let _ = tcp.set_nodelay(true);

        let sid = self.next_custom_id.fetch_add(1, Ordering::Relaxed);
        let (tx, mut rx) = mpsc::unbounded_channel::<CustomTerminalMsg>();
        let cancel_flag = Arc::new(AtomicBool::new(false));

        self.custom_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sid,
                CustomTerminalHandle {
                    tx: Some(tx),
                    sync_tx: None,
                    cancel_flag: Arc::clone(&cancel_flag),
                    recording: None,
                },
            );

        self.emit(TerminalEventPayload {
            session_id: sid,
            kind: "started".into(),
            data_base64: None,
            challenge: None,
            exit_code: None,
            failure: None,
            tool_progress: None,
        });

        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let _keep_tunnel = tunnel;
            let mut buf = [0u8; 8192];
            let mut state = TelnetParseState::Data;
            let mut naws_enabled = false;
            let mut close_err: Option<String> = None;

            loop {
                tokio::select! {
                    msg = rx.recv() => {
                        let Some(msg) = msg else { break; };
                        match msg {
                            CustomTerminalMsg::Write(bytes) => {
                                let escaped = escape_telnet_outbound(&bytes);
                                if let Err(e) = tcp.write_all(&escaped).await {
                                    close_err = Some(format!("Telnet write error: {e}"));
                                    break;
                                }
                                let _ = tcp.flush().await;
                            }
                            CustomTerminalMsg::Resize(r, c) => {
                                cur_rows = r.clamp(2, 512);
                                cur_cols = c.clamp(10, 512);
                                if naws_enabled {
                                    let naws = encode_telnet_naws(cur_cols, cur_rows);
                                    let _ = tcp.write_all(&naws).await;
                                    let _ = tcp.flush().await;
                                }
                            }
                            CustomTerminalMsg::Close => {
                                let _ = tcp.shutdown().await;
                                break;
                            }
                        }
                    }
                    read_res = tcp.read(&mut buf) => {
                        match read_res {
                            Ok(0) => break,
                            Ok(n) => {
                                let mut clean_out = Vec::with_capacity(n);
                                let mut replies = Vec::new();

                                for &b in &buf[..n] {
                                    state = match std::mem::replace(&mut state, TelnetParseState::Data) {
                                        TelnetParseState::Data => {
                                            if b == TEL_IAC {
                                                TelnetParseState::Iac
                                            } else {
                                                clean_out.push(b);
                                                TelnetParseState::Data
                                            }
                                        }
                                        TelnetParseState::Iac => match b {
                                            TEL_IAC => {
                                                clean_out.push(TEL_IAC);
                                                TelnetParseState::Data
                                            }
                                            TEL_DO | TEL_DONT | TEL_WILL | TEL_WONT => {
                                                TelnetParseState::Negotiate(b)
                                            }
                                            TEL_SB => TelnetParseState::Subneg(0, Vec::new()),
                                            _ => TelnetParseState::Data,
                                        },
                                        TelnetParseState::Negotiate(cmd) => {
                                            match (cmd, b) {
                                                (TEL_DO, TEL_OPT_NAWS) => {
                                                    naws_enabled = true;
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_WILL, TEL_OPT_NAWS]);
                                                    replies.extend_from_slice(&encode_telnet_naws(cur_cols, cur_rows));
                                                }
                                                (TEL_DO, TEL_OPT_TTYPE) => {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_WILL, TEL_OPT_TTYPE]);
                                                }
                                                (TEL_DO, TEL_OPT_SGA) => {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_WILL, TEL_OPT_SGA]);
                                                }
                                                (TEL_WILL, TEL_OPT_SGA) => {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_DO, TEL_OPT_SGA]);
                                                }
                                                (TEL_WILL, TEL_OPT_ECHO) => {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_DO, TEL_OPT_ECHO]);
                                                }
                                                (TEL_DO, opt) => {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_WONT, opt]);
                                                }
                                                (TEL_WILL, opt) => {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_DONT, opt]);
                                                }
                                                (TEL_DONT, TEL_OPT_NAWS) => {
                                                    naws_enabled = false;
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_WONT, TEL_OPT_NAWS]);
                                                }
                                                _ => {}
                                            }
                                            TelnetParseState::Data
                                        }
                                        TelnetParseState::Subneg(0, empty) => {
                                            TelnetParseState::Subneg(b, empty)
                                        }
                                        TelnetParseState::Subneg(opt, mut sb_buf) => {
                                            if b == TEL_IAC {
                                                TelnetParseState::SubnegIac(opt, sb_buf)
                                            } else {
                                                if sb_buf.len() < 512 {
                                                    sb_buf.push(b);
                                                }
                                                TelnetParseState::Subneg(opt, sb_buf)
                                            }
                                        }
                                        TelnetParseState::SubnegIac(opt, mut sb_buf) => {
                                            if b == TEL_IAC {
                                                if sb_buf.len() < 512 {
                                                    sb_buf.push(TEL_IAC);
                                                }
                                                TelnetParseState::Subneg(opt, sb_buf)
                                            } else if b == TEL_SE {
                                                // RFC 1091: IAC SB TTYPE SEND (1) IAC SE -> IAC SB TTYPE IS (0) "xterm-256color" IAC SE
                                                if opt == TEL_OPT_TTYPE && sb_buf.first() == Some(&1) {
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_SB, TEL_OPT_TTYPE, 0]);
                                                    replies.extend_from_slice(b"xterm-256color");
                                                    replies.extend_from_slice(&[TEL_IAC, TEL_SE]);
                                                }
                                                TelnetParseState::Data
                                            } else {
                                                TelnetParseState::Data
                                            }
                                        }
                                    };
                                }

                                if !replies.is_empty() {
                                    let _ = tcp.write_all(&replies).await;
                                    let _ = tcp.flush().await;
                                }
                                if !clean_out.is_empty() {
                                    mgr.emit_custom_output(sid, &clean_out);
                                }
                            }
                            Err(e) => {
                                if !cancel_flag.load(Ordering::Relaxed) {
                                    close_err = Some(format!("Telnet connection closed: {e}"));
                                }
                                break;
                            }
                        }
                    }
                }
            }
            mgr.emit_custom_closed(sid, close_err);
        });

        Ok(sid)
    }

    pub fn open_serial(
        self: &Arc<Self>,
        profile: &ConnectionProfile,
        _cols: u16,
        _rows: u16,
    ) -> Result<SessionId, String> {
        let device = [
            Some(profile.file_path.trim()),
            profile.options.get("serialDevice").map(|s| s.trim()),
            profile.options.get("device").map(|s| s.trim()),
            Some(profile.host.trim()),
        ]
        .into_iter()
        .flatten()
        .find(|s| !s.is_empty())
        .ok_or_else(|| "Serial port device path is required (e.g. COM3 or /dev/cu.usbserial-*)".to_string())?
        .to_string();

        let baud = profile
            .options
            .get("baud")
            .and_then(|s| s.trim().parse::<u32>().ok())
            .filter(|&b| b > 0)
            .or_else(|| (profile.port > 0).then_some(profile.port as u32))
            .unwrap_or(115_200);
        let data_bits = profile
            .options
            .get("dataBits")
            .and_then(|s| s.trim().parse::<u8>().ok())
            .unwrap_or(8)
            .clamp(5, 8);
        let parity = profile
            .options
            .get("parity")
            .map(|s| s.trim().to_ascii_lowercase())
            .unwrap_or_else(|| "none".to_string());
        let stop_bits = profile
            .options
            .get("stopBits")
            .and_then(|s| s.trim().parse::<u8>().ok())
            .unwrap_or(1);
        let flow_control = profile
            .options
            .get("flowControl")
            .map(|s| s.trim().to_ascii_lowercase())
            .unwrap_or_else(|| "none".to_string());

        let cfg = NativeSerialConfig {
            device,
            baud,
            data_bits,
            parity,
            stop_bits: if stop_bits == 2 { 2 } else { 1 },
            flow_control,
        };

        let sid = self.next_custom_id.fetch_add(1, Ordering::Relaxed);
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let sync_tx = spawn_native_serial_worker(Arc::clone(self), sid, cfg, Arc::clone(&cancel_flag))?;

        self.custom_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                sid,
                CustomTerminalHandle {
                    tx: None,
                    sync_tx: Some(sync_tx),
                    cancel_flag,
                    recording: None,
                },
            );

        self.emit(TerminalEventPayload {
            session_id: sid,
            kind: "started".into(),
            data_base64: None,
            challenge: None,
            exit_code: None,
            failure: None,
            tool_progress: None,
        });
        Ok(sid)
    }

    pub fn open_mosh(
        &self,
        profile: &ConnectionProfile,
        cols: u16,
        rows: u16,
    ) -> Result<SessionId, String> {
        if let Some(native_client) = find_native_mosh_client() {
            let size = clamp_size(rows, cols);
            let (mut route, auto_hops) = self.build_ssh_route_and_hops(profile)?;
            // fastshell-engine open_mosh_route supports Password / Agent / KeyboardInteractive on final hop
            if let Some(last) = route.last_mut() {
                if matches!(last.auth, SshAuth::PrivateKey) {
                    last.auth = SshAuth::Agent;
                }
            }
            let sid = self
                .engine
                .open_mosh_route(route, native_client, size)
                .map_err(format_problem)?;
            self.sessions
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(
                    sid,
                    SessionMeta {
                        is_remote: true,
                        profile_id: (!profile.id.is_empty()).then(|| profile.id.clone()),
                        connected: false,
                        hops: auto_hops,
                        forwards: Vec::new(),
                        started_tx: None,
                        recording: None,
                    },
                );
            return Ok(sid);
        }

        #[cfg(windows)]
        {
            if check_wsl_has_mosh_client() {
                // WSL has mosh-client installed, check if full `mosh` Perl/C++ wrapper is also present in WSL
                if !check_wsl_has_mosh_wrapper() {
                    return Err(MOSH_MISSING_ERROR.to_string());
                }
                let host = normalize_ssh_host(&profile.host);
                if host.is_empty() {
                    return Err("Mosh host cannot be empty".into());
                }
                let port = if profile.port == 0 { 22 } else { profile.port };
                let target = if profile.user.trim().is_empty() {
                    host
                } else {
                    format!("{}@{host}", profile.user.trim())
                };
                // Launch interactive WSL mosh session only when WSL mosh is verified present; never fall back to PowerShell
                let sid = self
                    .engine
                    .open_local_with_shell(clamp_size(rows, cols), "wsl.exe".to_string())
                    .map_err(format_problem)?;
                self.sessions
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(
                        sid,
                        SessionMeta {
                            is_remote: true,
                            profile_id: (!profile.id.is_empty()).then(|| profile.id.clone()),
                            connected: true,
                            hops: Vec::new(),
                            forwards: Vec::new(),
                            started_tx: None,
                            recording: None,
                        },
                    );
                let ssh_arg = format!("ssh -p {port}");
                let boot_cmd = format!(
                    "exec mosh --ssh='{}' -- '{}'\r",
                    ssh_arg,
                    target.replace('\'', "'\\''")
                );
                let _ = self.engine.write(sid, boot_cmd.as_bytes());
                return Ok(sid);
            }
        }

        Err(MOSH_MISSING_ERROR.to_string())
    }
}

fn find_native_mosh_client() -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let is_exec = |p: &Path| -> bool {
            p.is_absolute()
                && fs::symlink_metadata(p)
                    .is_ok_and(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        };
        let fixed = [
            "/opt/homebrew/bin/mosh-client",
            "/usr/local/bin/mosh-client",
            "/usr/bin/mosh-client",
            "/opt/local/bin/mosh-client",
        ];
        for cand in fixed {
            let p = Path::new(cand);
            if is_exec(p) {
                return Some(cand.to_string());
            }
        }
        if let Some(path_os) = std::env::var_os("PATH") {
            for dir in std::env::split_paths(&path_os) {
                let cand = dir.join("mosh-client");
                if is_exec(&cand) {
                    return Some(cand.to_string_lossy().into_owned());
                }
            }
        }
        None
    }
    #[cfg(windows)]
    {
        if let Some(path_os) = std::env::var_os("PATH") {
            for dir in std::env::split_paths(&path_os) {
                for bin in ["mosh-client.exe", "mosh-client"] {
                    let cand = dir.join(bin);
                    if cand.is_absolute() && cand.is_file() {
                        return Some(cand.to_string_lossy().into_owned());
                    }
                }
            }
        }
        None
    }
}

#[cfg(windows)]
fn check_wsl_has_mosh_client() -> bool {
    let mut cmd = std::process::Command::new("wsl.exe");
    cmd.args(["which", "mosh-client"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    crate::proc_util::configure_background_std_command(&mut cmd);
    cmd.output()
        .is_ok_and(|o| o.status.success() && !String::from_utf8_lossy(&o.stdout).trim().is_empty())
}

#[cfg(windows)]
fn check_wsl_has_mosh_wrapper() -> bool {
    let mut cmd = std::process::Command::new("wsl.exe");
    cmd.args(["which", "mosh"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    crate::proc_util::configure_background_std_command(&mut cmd);
    cmd.output()
        .is_ok_and(|o| o.status.success() && !String::from_utf8_lossy(&o.stdout).trim().is_empty())
}

