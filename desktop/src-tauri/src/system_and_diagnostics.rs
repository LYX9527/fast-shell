//! System utilities, Navicat 12/15+ `.ncx` AES-128-CBC decryption, rotating
//! local diagnostics ledger (`Diagnostics-v1`), terminal command audit store
//! (`TerminalCommandAudit-v1`), and GitHub Releases software update checker.

use crate::plugin_manager::APP_VERSION;
use crate::vault::app_data_root;
use aes::Aes128;
use cbc::Decryptor;
use cipher::{BlockModeDecrypt, KeyIvInit};
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

type Aes128CbcDec = Decryptor<Aes128>;

const DIAG_MAX_BYTES: u64 = 50_000_000;
const DIAG_SEGMENT_CAP: u64 = 5_000_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemEnvironmentInfo {
    pub settings_path: String,
    pub settings_exists: bool,
    pub settings_size_bytes: u64,
    pub available_shells: Vec<String>,
    pub monospace_fonts: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiagnosticsStatusInfo {
    pub used_bytes: u64,
    pub max_bytes: u64,
    pub file_count: usize,
    pub dir_path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiagnosticsEntry {
    pub timestamp_ms: u64,
    pub level: String,
    pub category: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalAuditRecord {
    pub id: String,
    pub timestamp_ms: u64,
    pub scope: String,
    pub command: String,
    pub purpose: String,
    /// "allow" | "ask" | "deny"
    pub decision: String,
    pub risk: String,
    pub user_choice: String,
    pub exit_code: Option<i32>,
    pub stdout_preview: String,
    pub stderr_preview: String,
    pub elapsed_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GithubReleaseEntry {
    pub tag_name: String,
    pub version: String,
    pub name: String,
    pub published_at: String,
    pub html_url: String,
    pub body: String,
    pub prerelease: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SoftwareUpdateStatus {
    pub current_version: String,
    pub latest_version: String,
    pub update_available: bool,
    pub page: u32,
    pub has_more: bool,
    pub releases: Vec<GithubReleaseEntry>,
}

/// Decrypts a Navicat 12/15+ `.ncx` hex password (`AES-128-CBC` with standard
/// export key `libcckeylibcckey` and IV `libcciv libcciv `, enforcing strict PKCS#7).
pub fn decrypt_navicat_ncx_password(hex_str: &str) -> Option<String> {
    let hex = hex_str.trim();
    if hex.is_empty() || hex.len() > 544 || hex.len() % 32 != 0 {
        return None;
    }
    let mut buf = Vec::with_capacity(hex.len() / 2);
    let bytes = hex.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let hi = decode_hex_nibble(bytes[i])?;
        let lo = decode_hex_nibble(bytes[i + 1])?;
        buf.push((hi << 4) | lo);
        i += 2;
    }

    let key = b"libcckeylibcckey";
    let iv = b"libcciv libcciv ";
    let decryptor = Aes128CbcDec::new(key.into(), iv.into());
    // Perform raw block decrypt and validate strict PKCS#7 manually just like NavicatConfigImport.swift
    let mut plain = buf;
    decryptor
        .decrypt_padded::<cipher::block_padding::NoPadding>(&mut plain)
        .ok()?;
    let pad = *plain.last()? as usize;
    if !(1..=16).contains(&pad) || plain.len() < pad {
        return None;
    }
    if !plain[plain.len() - pad..].iter().all(|&b| b as usize == pad) {
        return None;
    }
    let content = &plain[..plain.len() - pad];
    if content.is_empty() || content.len() > 256 || content.contains(&0) {
        return None;
    }
    std::str::from_utf8(content).ok().map(str::to_owned)
}

fn decode_hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'A'..=b'F' => Some(b - b'A' + 10),
        b'a'..=b'f' => Some(b - b'a' + 10),
        _ => None,
    }
}

pub fn get_system_environment_info() -> SystemEnvironmentInfo {
    let settings_file = app_data_root().join("desktop_settings.json");
    let meta = fs::metadata(&settings_file).ok();
    let mut shells = Vec::new();
    #[cfg(windows)]
    {
        let candidates = [
            "pwsh.exe",
            "powershell.exe",
            "cmd.exe",
            "wsl.exe",
            r"C:\Program Files\Git\bin\bash.exe",
        ];
        for c in candidates {
            if c.contains('\\') {
                if PathBuf::from(c).exists() {
                    shells.push(c.to_string());
                }
            } else if which_in_path(c) {
                shells.push(c.to_string());
            }
        }
        if shells.is_empty() {
            shells.push("powershell.exe".to_string());
        }
    }
    #[cfg(not(windows))]
    {
        for c in ["/bin/zsh", "/bin/bash", "/opt/homebrew/bin/fish", "/usr/bin/fish", "/bin/sh"] {
            if PathBuf::from(c).exists() {
                shells.push(c.to_string());
            }
        }
    }

    let fonts = if cfg!(windows) {
        vec![
            "Cascadia Mono".into(),
            "JetBrains Mono".into(),
            "Consolas".into(),
            "Fira Code".into(),
            "Source Code Pro".into(),
            "Lucida Console".into(),
        ]
    } else {
        vec![
            "JetBrains Mono".into(),
            "SF Mono".into(),
            "Menlo".into(),
            "Monaco".into(),
            "Fira Code".into(),
        ]
    };

    SystemEnvironmentInfo {
        settings_path: settings_file.to_string_lossy().into_owned(),
        settings_exists: meta.is_some(),
        settings_size_bytes: meta.map(|m| m.len()).unwrap_or(0),
        available_shells: shells,
        monospace_fonts: fonts,
    }
}

#[cfg(windows)]
fn which_in_path(bin_name: &str) -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    for dir in std::env::split_paths(&path_var) {
        if dir.join(bin_name).is_file() {
            return true;
        }
    }
    false
}

pub fn system_open_target(target: &str) -> Result<(), String> {
    let t = target.trim();
    if t.is_empty() {
        return Err("Empty target".into());
    }
    #[cfg(windows)]
    {
        let mut cmd = std::process::Command::new("cmd");
        cmd.args(["/C", "start", "", t]);
        crate::proc_util::configure_background_std_command(&mut cmd);
        cmd.spawn().map_err(|e| e.to_string())?;
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("/usr/bin/open")
            .arg(t)
            .spawn()
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        std::process::Command::new("xdg-open")
            .arg(t)
            .spawn()
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
}

pub fn system_reveal_path(file_path: &str) -> Result<(), String> {
    let p = PathBuf::from(file_path.trim());
    if !p.exists() {
        return Err("File no longer exists on disk".into());
    }
    #[cfg(windows)]
    {
        std::process::Command::new("explorer.exe")
            .arg(format!("/select,{}", p.display()))
            .spawn()
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("/usr/bin/open")
            .args(["-R", &p.to_string_lossy()])
            .spawn()
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Some(parent) = p.parent() {
            std::process::Command::new("xdg-open")
                .arg(parent)
                .spawn()
                .map_err(|e| e.to_string())?;
        }
        return Ok(());
    }
}

// ============================================================================
// Local Diagnostics Ledger (`Diagnostics-v1/segment-*.jsonl`)
// ============================================================================

fn diagnostics_dir() -> PathBuf {
    app_data_root().join("Diagnostics-v1")
}

pub fn diag_get_status() -> DiagnosticsStatusInfo {
    let dir = diagnostics_dir();
    let mut used = 0u64;
    let mut count = 0usize;
    if let Ok(rd) = fs::read_dir(&dir) {
        for entry in rd.flatten() {
            if let Ok(meta) = entry.metadata() {
                if meta.is_file() {
                    used = used.saturating_add(meta.len());
                    count += 1;
                }
            }
        }
    }
    DiagnosticsStatusInfo {
        used_bytes: used,
        max_bytes: DIAG_MAX_BYTES,
        file_count: count,
        dir_path: dir.to_string_lossy().into_owned(),
    }
}

pub fn diag_append_record(category: &str, level: &str, message: &str) -> Result<(), String> {
    let dir = diagnostics_dir();
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let status = diag_get_status();
    if status.used_bytes >= DIAG_MAX_BYTES {
        // Prune oldest segment
        let mut files: Vec<PathBuf> = fs::read_dir(&dir)
            .map_err(|e| e.to_string())?
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|x| x == "jsonl"))
            .collect();
        files.sort();
        if let Some(oldest) = files.first() {
            let _ = fs::remove_file(oldest);
        }
    }

    let active_seg = dir.join("segment-current.jsonl");
    if let Ok(m) = fs::metadata(&active_seg) {
        if m.len() >= DIAG_SEGMENT_CAP {
            let rotated = dir.join(format!("segment-{}.jsonl", now_ms()));
            let _ = fs::rename(&active_seg, rotated);
        }
    }
    let entry = DiagnosticsEntry {
        timestamp_ms: now_ms(),
        level: level.to_string(),
        category: category.to_string(),
        message: message.to_string(),
    };
    let mut line = serde_json::to_string(&entry).map_err(|e| e.to_string())?;
    line.push('\n');
    let mut f = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&active_seg)
        .map_err(|e| e.to_string())?;
    f.write_all(line.as_bytes()).map_err(|e| e.to_string())
}

pub fn diag_preview_records() -> Result<Vec<DiagnosticsEntry>, String> {
    let dir = diagnostics_dir();
    if !dir.exists() {
        return Ok(Vec::new());
    }
    let mut files: Vec<PathBuf> = fs::read_dir(&dir)
        .map_err(|e| e.to_string())?
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "jsonl"))
        .collect();
    files.sort();
    let mut all = Vec::new();
    for fp in files.into_iter().rev().take(2) {
        if let Ok(text) = fs::read_to_string(&fp) {
            for line in text.lines().rev() {
                if let Ok(item) = serde_json::from_str::<DiagnosticsEntry>(line) {
                    all.push(item);
                    if all.len() >= 100 {
                        break;
                    }
                }
            }
        }
        if all.len() >= 100 {
            break;
        }
    }
    Ok(all)
}

pub fn diag_clear_logs() -> Result<DiagnosticsStatusInfo, String> {
    let dir = diagnostics_dir();
    if dir.exists() {
        for entry in fs::read_dir(&dir).map_err(|e| e.to_string())?.flatten() {
            if entry.path().is_file() {
                let _ = fs::remove_file(entry.path());
            }
        }
    }
    Ok(diag_get_status())
}

// ============================================================================
// Terminal Command Audit Store (`TerminalCommandAudit-v1`)
// ============================================================================

fn audit_dir() -> PathBuf {
    app_data_root().join("TerminalCommandAudit-v1")
}

pub fn audit_append_record(mut record: TerminalAuditRecord) -> Result<(), String> {
    let dir = audit_dir();
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    if record.timestamp_ms == 0 {
        record.timestamp_ms = now_ms();
    }
    if record.id.trim().is_empty() {
        record.id = format!("aud-{}", record.timestamp_ms);
    }
    let safe_id: String = record
        .id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect();
    let path = dir.join(format!("{}-{safe_id}.json", record.timestamp_ms));
    let bytes = serde_json::to_vec_pretty(&record).map_err(|e| e.to_string())?;
    fs::write(path, bytes).map_err(|e| e.to_string())
}

pub fn audit_search_records(
    keyword: &str,
    decision: &str,
    since_epoch_ms: Option<u64>,
    limit: usize,
) -> Result<Vec<TerminalAuditRecord>, String> {
    let dir = audit_dir();
    if !dir.exists() {
        return Ok(Vec::new());
    }
    let kw = keyword.trim().to_ascii_lowercase();
    let dec = decision.trim().to_ascii_lowercase();
    let mut files: Vec<PathBuf> = fs::read_dir(&dir)
        .map_err(|e| e.to_string())?
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .collect();
    files.sort();
    files.reverse();

    let mut out = Vec::new();
    for fp in files {
        let Ok(bytes) = fs::read(&fp) else { continue };
        let Ok(rec) = serde_json::from_slice::<TerminalAuditRecord>(&bytes) else {
            continue;
        };
        if let Some(since) = since_epoch_ms {
            if rec.timestamp_ms < since {
                continue;
            }
        }
        if !dec.is_empty() && dec != "all" && rec.decision.to_ascii_lowercase() != dec {
            continue;
        }
        if !kw.is_empty()
            && !rec.command.to_ascii_lowercase().contains(&kw)
            && !rec.purpose.to_ascii_lowercase().contains(&kw)
            && !rec.scope.to_ascii_lowercase().contains(&kw)
        {
            continue;
        }
        out.push(rec);
        if out.len() >= limit {
            break;
        }
    }
    Ok(out)
}

pub fn audit_clear_records() -> Result<(), String> {
    let dir = audit_dir();
    if dir.exists() {
        for entry in fs::read_dir(&dir).map_err(|e| e.to_string())?.flatten() {
            if entry.path().is_file() {
                let _ = fs::remove_file(entry.path());
            }
        }
    }
    Ok(())
}

// ============================================================================
// Concealed Clipboard Copy & Sequence-Number Auto-Clear
// - Windows: Win32 `ExcludeClipboardContentFromMonitorProcessing` + `GetClipboardSequenceNumber()`
// - macOS: `NSPasteboard` `ConcealedType` + `TransientType` + `AutoGeneratedType` + `currentHostOnly`
//   via native Objective-C runtime (`objc_msgSend`) + `changeCount` tracking (no pasteboard read prompt!)
// ============================================================================

#[derive(Clone, Copy)]
struct ConcealedClipboardStamp {
    seq: Option<u64>,
    digest: [u8; 32],
}

static LAST_CONCEALED_STAMP: std::sync::OnceLock<std::sync::Mutex<Option<ConcealedClipboardStamp>>> =
    std::sync::OnceLock::new();

fn concealed_stamp_slot() -> &'static std::sync::Mutex<Option<ConcealedClipboardStamp>> {
    LAST_CONCEALED_STAMP.get_or_init(|| std::sync::Mutex::new(None))
}

pub fn record_concealed_clipboard_stamp(seq: Option<u64>, text: &str) {
    use sha2::{Digest, Sha256};
    let mut digest = [0u8; 32];
    digest.copy_from_slice(&Sha256::digest(text.as_bytes()));
    *concealed_stamp_slot().lock().unwrap_or_else(|e| e.into_inner()) =
        Some(ConcealedClipboardStamp { seq, digest });
}

pub fn take_matching_concealed_stamp_for_clear(
    current_seq: Option<u64>,
    fallback_current_text: Option<&str>,
) -> bool {
    use sha2::{Digest, Sha256};
    let mut slot = concealed_stamp_slot().lock().unwrap_or_else(|e| e.into_inner());
    let Some(saved) = *slot else {
        return false;
    };
    if let (Some(saved_seq), Some(cur_seq)) = (saved.seq, current_seq) {
        *slot = None;
        return saved_seq == cur_seq;
    }
    if let Some(txt) = fallback_current_text {
        let mut cur_digest = [0u8; 32];
        cur_digest.copy_from_slice(&Sha256::digest(txt.as_bytes()));
        *slot = None;
        return cur_digest == saved.digest;
    }
    false
}

#[cfg(target_os = "macos")]
mod macos_pasteboard {
    use core::ffi::{c_char, c_void};
    use std::ffi::CStr;
    use std::ptr;

    const NS_UTF8_STRING_ENCODING: usize = 4;
    const NS_PASTEBOARD_CONTENTS_CURRENT_HOST_ONLY: usize = 1;

    #[link(name = "AppKit", kind = "framework")]
    extern "C" {}

    #[link(name = "Foundation", kind = "framework")]
    extern "C" {}

    #[link(name = "objc")]
    extern "C" {
        fn objc_getClass(name: *const c_char) -> *mut c_void;
        fn sel_registerName(name: *const c_char) -> *mut c_void;
        fn objc_msgSend();
    }

    unsafe fn cls(name: &CStr) -> *mut c_void {
        objc_getClass(name.as_ptr())
    }

    unsafe fn sel(name: &CStr) -> *mut c_void {
        sel_registerName(name.as_ptr())
    }

    struct OwnedNsObject(*mut c_void);
    impl Drop for OwnedNsObject {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe {
                    let release_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) =
                        std::mem::transmute(objc_msgSend as *const c_void);
                    release_fn(self.0, sel(c"release"));
                }
            }
        }
    }

    unsafe fn make_nsstring(s: &str) -> Result<OwnedNsObject, String> {
        let ns_cls = cls(c"NSString");
        if ns_cls.is_null() {
            return Err("NSString class unavailable".into());
        }
        let alloc_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let init_fn: unsafe extern "C" fn(
            *mut c_void,
            *mut c_void,
            *const u8,
            usize,
            usize,
        ) -> *mut c_void = std::mem::transmute(objc_msgSend as *const c_void);
        let raw = alloc_fn(ns_cls, sel(c"alloc"));
        if raw.is_null() {
            return Err("NSString alloc failed".into());
        }
        let initialized = init_fn(
            raw,
            sel(c"initWithBytes:length:encoding:"),
            s.as_ptr(),
            s.len(),
            NS_UTF8_STRING_ENCODING,
        );
        if initialized.is_null() {
            return Err("NSString initWithBytes failed".into());
        }
        Ok(OwnedNsObject(initialized))
    }

    unsafe fn make_empty_nsdata() -> Result<OwnedNsObject, String> {
        let data_cls = cls(c"NSData");
        if data_cls.is_null() {
            return Err("NSData class unavailable".into());
        }
        let alloc_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let init_fn: unsafe extern "C" fn(
            *mut c_void,
            *mut c_void,
            *const u8,
            usize,
        ) -> *mut c_void = std::mem::transmute(objc_msgSend as *const c_void);
        let raw = alloc_fn(data_cls, sel(c"alloc"));
        if raw.is_null() {
            return Err("NSData alloc failed".into());
        }
        let initialized = init_fn(raw, sel(c"initWithBytes:length:"), ptr::null(), 0);
        if initialized.is_null() {
            return Err("NSData init failed".into());
        }
        Ok(OwnedNsObject(initialized))
    }

    unsafe fn general_pasteboard() -> Result<*mut c_void, String> {
        let pb_cls = cls(c"NSPasteboard");
        if pb_cls.is_null() {
            return Err("NSPasteboard class unavailable".into());
        }
        let get_pb: unsafe extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void =
            std::mem::transmute(objc_msgSend as *const c_void);
        let pb = get_pb(pb_cls, sel(c"generalPasteboard"));
        if pb.is_null() {
            Err("NSPasteboard.generalPasteboard returned nil".into())
        } else {
            Ok(pb)
        }
    }

    pub fn change_count() -> Result<u64, String> {
        unsafe {
            let pb = general_pasteboard()?;
            let count_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) -> isize =
                std::mem::transmute(objc_msgSend as *const c_void);
            Ok(count_fn(pb, sel(c"changeCount")) as u64)
        }
    }

    pub fn clear() -> Result<u64, String> {
        unsafe {
            let pb = general_pasteboard()?;
            let clear_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) -> isize =
                std::mem::transmute(objc_msgSend as *const c_void);
            Ok(clear_fn(pb, sel(c"clearContents")) as u64)
        }
    }

    pub fn write_concealed(text: &str) -> Result<u64, String> {
        if text.is_empty() {
            return clear();
        }
        unsafe {
            let pb = general_pasteboard()?;
            let prep_sel = sel(c"prepareForNewContentsWithOptions:");
            let responds_fn: unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> u8 =
                std::mem::transmute(objc_msgSend as *const c_void);
            if responds_fn(pb, sel(c"respondsToSelector:"), prep_sel) != 0 {
                let prep_fn: unsafe extern "C" fn(*mut c_void, *mut c_void, usize) -> isize =
                    std::mem::transmute(objc_msgSend as *const c_void);
                let _ = prep_fn(pb, prep_sel, NS_PASTEBOARD_CONTENTS_CURRENT_HOST_ONLY);
            } else {
                let clear_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) -> isize =
                    std::mem::transmute(objc_msgSend as *const c_void);
                let _ = clear_fn(pb, sel(c"clearContents"));
            }

            let ns_text = make_nsstring(text)?;
            let ns_utf8_type = make_nsstring("public.utf8-plain-text")?;
            let set_str_fn: unsafe extern "C" fn(
                *mut c_void,
                *mut c_void,
                *mut c_void,
                *mut c_void,
            ) -> u8 = std::mem::transmute(objc_msgSend as *const c_void);
            if set_str_fn(pb, sel(c"setString:forType:"), ns_text.0, ns_utf8_type.0) == 0 {
                return Err("NSPasteboard setString:forType: failed".into());
            }

            let empty_data = make_empty_nsdata()?;
            let set_data_fn: unsafe extern "C" fn(
                *mut c_void,
                *mut c_void,
                *mut c_void,
                *mut c_void,
            ) -> u8 = std::mem::transmute(objc_msgSend as *const c_void);
            for marker in [
                "org.nspasteboard.ConcealedType",
                "org.nspasteboard.TransientType",
                "org.nspasteboard.AutoGeneratedType",
            ] {
                if let Ok(ns_marker) = make_nsstring(marker) {
                    let _ = set_data_fn(pb, sel(c"setData:forType:"), empty_data.0, ns_marker.0);
                }
            }

            let count_fn: unsafe extern "C" fn(*mut c_void, *mut c_void) -> isize =
                std::mem::transmute(objc_msgSend as *const c_void);
            Ok(count_fn(pb, sel(c"changeCount")) as u64)
        }
    }
}

#[cfg(target_os = "macos")]
pub fn copy_concealed_secret_macos(text: &str) -> Result<u64, String> {
    macos_pasteboard::write_concealed(text)
}

#[cfg(target_os = "macos")]
pub fn macos_clipboard_change_count() -> Option<u64> {
    macos_pasteboard::change_count().ok()
}

#[cfg(windows)]
pub fn win32_clipboard_sequence_number() -> Option<u64> {
    #[link(name = "User32")]
    extern "system" {
        fn GetClipboardSequenceNumber() -> u32;
    }
    let seq = unsafe { GetClipboardSequenceNumber() };
    (seq != 0).then_some(seq as u64)
}

#[cfg(windows)]
pub fn copy_concealed_secret_win32(text: &str) -> Result<(), String> {
    use core::ffi::c_void;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    const CF_UNICODETEXT: u32 = 13;
    const GMEM_MOVEABLE: u32 = 0x0002;

    #[link(name = "User32")]
    extern "system" {
        fn OpenClipboard(h_wnd_new_owner: *mut c_void) -> i32;
        fn EmptyClipboard() -> i32;
        fn SetClipboardData(u_format: u32, h_mem: *mut c_void) -> *mut c_void;
        fn CloseClipboard() -> i32;
        fn RegisterClipboardFormatW(lpsz_format: *const u16) -> u32;
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn GlobalAlloc(u_flags: u32, dw_bytes: usize) -> *mut c_void;
        fn GlobalLock(h_mem: *mut c_void) -> *mut c_void;
        fn GlobalUnlock(h_mem: *mut c_void) -> i32;
        fn GlobalFree(h_mem: *mut c_void) -> *mut c_void;
        fn GetLastError() -> u32;
    }

    struct ClipboardGuard;
    impl Drop for ClipboardGuard {
        fn drop(&mut self) {
            unsafe {
                let _ = CloseClipboard();
            }
        }
    }

    unsafe fn set_clipboard_raw(format: u32, bytes: &[u8]) -> Result<(), String> {
        let alloc_len = bytes.len().max(1);
        let hmem = GlobalAlloc(GMEM_MOVEABLE, alloc_len);
        if hmem.is_null() {
            return Err(format!("GlobalAlloc failed ({})", GetLastError()));
        }
        let dst = GlobalLock(hmem);
        if dst.is_null() {
            let err = GetLastError();
            let _ = GlobalFree(hmem);
            return Err(format!("GlobalLock failed ({err})"));
        }
        if !bytes.is_empty() {
            ptr::copy_nonoverlapping(bytes.as_ptr(), dst.cast::<u8>(), bytes.len());
        }
        let _ = GlobalUnlock(hmem);

        let placed = SetClipboardData(format, hmem);
        if placed.is_null() {
            let err = GetLastError();
            let _ = GlobalFree(hmem);
            return Err(format!("SetClipboardData({format}) failed ({err})"));
        }
        // Ownership of `hmem` now belongs to the OS clipboard; do NOT call GlobalFree.
        Ok(())
    }

    fn wide_nul(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    let mut opened = false;
    for attempt in 0..5 {
        if unsafe { OpenClipboard(ptr::null_mut()) } != 0 {
            opened = true;
            break;
        }
        if attempt < 4 {
            std::thread::sleep(Duration::from_millis(15));
        }
    }
    if !opened {
        let code = unsafe { GetLastError() };
        return Err(format!("OpenClipboard failed ({code})"));
    }
    let _guard = ClipboardGuard;

    if unsafe { EmptyClipboard() } == 0 {
        let code = unsafe { GetLastError() };
        return Err(format!("EmptyClipboard failed ({code})"));
    }

    let wide_text = wide_nul(text);
    let text_bytes = unsafe {
        std::slice::from_raw_parts(wide_text.as_ptr().cast::<u8>(), wide_text.len() * 2)
    };
    unsafe { set_clipboard_raw(CF_UNICODETEXT, text_bytes)? };

    let fmt_exclude_monitor =
        wide_nul("ExcludeClipboardContentFromMonitorProcessing");
    let fmt_history = wide_nul("CanIncludeInClipboardHistory");
    let fmt_cloud = wide_nul("CanUploadToCloudClipboard");

    let dword_zero = 0u32.to_le_bytes();
    let dword_one = 1u32.to_le_bytes();

    unsafe {
        let id_exclude = RegisterClipboardFormatW(fmt_exclude_monitor.as_ptr());
        if id_exclude != 0 {
            let _ = set_clipboard_raw(id_exclude, &dword_one);
        }
        let id_history = RegisterClipboardFormatW(fmt_history.as_ptr());
        if id_history != 0 {
            let _ = set_clipboard_raw(id_history, &dword_zero);
        }
        let id_cloud = RegisterClipboardFormatW(fmt_cloud.as_ptr());
        if id_cloud != 0 {
            let _ = set_clipboard_raw(id_cloud, &dword_zero);
        }
    }

    Ok(())
}

// ============================================================================
// Software Update Check via GitHub Releases API
// ============================================================================

pub async fn check_github_software_updates(page: u32) -> Result<SoftwareUpdateStatus, String> {
    let p = page.max(1);
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .user_agent(format!("FastShell/{APP_VERSION}"))
        .build()
        .map_err(|e| e.to_string())?;
    let url = format!(
        "https://api.github.com/repos/LYX9527/fast-shell/releases?per_page=10&page={p}"
    );
    let resp = client
        .get(&url)
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
        .map_err(|e| format!("Failed to reach GitHub Releases: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("GitHub API returned HTTP {}", resp.status()));
    }
    let arr: Vec<serde_json::Value> = resp.json().await.map_err(|e| e.to_string())?;
    let has_more = arr.len() >= 10;
    let mut releases = Vec::with_capacity(arr.len());
    for item in arr {
        if item.get("draft").and_then(|v| v.as_bool()) == Some(true) {
            continue;
        }
        let tag = item
            .get("tag_name")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let ver = tag.strip_prefix('v').unwrap_or(&tag).to_string();
        releases.push(GithubReleaseEntry {
            tag_name: tag,
            version: ver,
            name: item
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            published_at: item
                .get("published_at")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            html_url: item
                .get("html_url")
                .and_then(|v| v.as_str())
                .unwrap_or("https://github.com/LYX9527/fast-shell/releases")
                .to_string(),
            body: item
                .get("body")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            prerelease: item
                .get("prerelease")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
        });
    }

    let latest_stable = releases
        .iter()
        .find(|r| !r.prerelease && !r.version.is_empty())
        .map(|r| r.version.clone())
        .unwrap_or_else(|| APP_VERSION.to_string());
    let update_available = compare_semver(&latest_stable, APP_VERSION) > 0;

    Ok(SoftwareUpdateStatus {
        current_version: APP_VERSION.to_string(),
        latest_version: latest_stable,
        update_available,
        page: p,
        has_more,
        releases,
    })
}

fn compare_semver(a: &str, b: &str) -> i32 {
    let parse_parts = |s: &str| -> Vec<u32> {
        s.split(['.', '-'])
            .take(3)
            .map(|p| p.parse::<u32>().unwrap_or(0))
            .collect()
    };
    let pa = parse_parts(a);
    let pb = parse_parts(b);
    for idx in 0..3 {
        let va = pa.get(idx).copied().unwrap_or(0);
        let vb = pb.get(idx).copied().unwrap_or(0);
        if va > vb {
            return 1;
        }
        if va < vb {
            return -1;
        }
    }
    0
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn concealed_clipboard_sequence_stamp_only_clears_when_unchanged() {
        record_concealed_clipboard_stamp(Some(42), "super-secret-pw");
        // Sequence changed to 43 -> user copied something else, must NOT clear!
        assert!(!take_matching_concealed_stamp_for_clear(Some(43), None));

        record_concealed_clipboard_stamp(Some(99), "super-secret-pw");
        // Sequence still 99 -> safe to clear!
        assert!(take_matching_concealed_stamp_for_clear(Some(99), None));
    }
}
