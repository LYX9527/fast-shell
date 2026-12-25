//! Dynamic IronRDP Bridge, Bidirectional CLIPRDR Clipboard, and Native System RDP Launcher.

use super::{compute_rdp_dirty_rect, verify_tunneled_rdp_cert, DesktopRectPayload, RdpTrafficStats, RemoteDesktopEvent, RemoteDesktopHost};
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::{app_data_root, ConnectionProfile, SecretVault};
use base64::Engine as _;
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::{Arc, OnceLock};
use tauri::{AppHandle, Emitter};

const FS_RDP_CLIPBOARD_KIND_TEXT: u8 = 3;
const FS_RDP_CLIPBOARD_KIND_FILES: u8 = 4;


#[repr(C)]
struct FsRdpOptions {
    host: *const c_char,
    port: u16,
    user: *const c_char,
    domain: *const c_char,
    password: *const c_char,
    ca_pem: *const c_char,
    trust_mode: u8,
    fingerprint: *const c_char,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FsRdpInput {
    pub kind: u8,
    pub flags: u8,
    pub code: u16,
    pub x: u16,
    pub y: u16,
    pub delta: i16,
}

#[repr(C)]
#[derive(Default)]
struct FsRdpFrameInfo {
    width: u16,
    height: u16,
    bytes: *const u8,
    length: usize,
}

#[repr(C)]
#[derive(Default)]
struct FsRdpStats {
    received_bytes: u64,
    sent_bytes: u64,
    published_frames: u64,
    width: u16,
    height: u16,
}

struct RdpDylibApi {
    _lib: libloading::Library,
    open: unsafe extern "C" fn(*const FsRdpOptions) -> *mut c_void,
    open_with_sni: Option<unsafe extern "C" fn(*const FsRdpOptions, *const c_char) -> *mut c_void>,
    phase: unsafe extern "C" fn(*const c_void) -> i32,
    stats: unsafe extern "C" fn(*const c_void, *mut FsRdpStats) -> i32,
    pending_fp: unsafe extern "C" fn(*const c_void, *mut c_char, usize) -> i32,
    confirm_fp: unsafe extern "C" fn(*const c_void, *const c_char) -> i32,
    input: unsafe extern "C" fn(*const c_void, FsRdpInput),
    request_resolution: Option<unsafe extern "C" fn(*const c_void, u16, u16, u16) -> i32>,
    clipboard_focus: Option<unsafe extern "C" fn(*const c_void, bool)>,
    clipboard_revision: Option<unsafe extern "C" fn(*const c_void) -> u64>,
    clipboard_receive_rev: Option<unsafe extern "C" fn(*const c_void, u64) -> bool>,
    clipboard_take: Option<unsafe extern "C" fn(*const c_void, *mut u8, *mut usize) -> *mut c_void>,
    clipboard_text: Option<unsafe extern "C" fn(*const c_void) -> *const c_char>,
    clipboard_path: Option<unsafe extern "C" fn(*const c_void, usize) -> *const c_char>,
    clipboard_release: Option<unsafe extern "C" fn(*mut c_void)>,
    send_text: unsafe extern "C" fn(*const c_void, *const u8, usize, bool) -> bool,
    send_files: Option<unsafe extern "C" fn(*const c_void, *const *const c_char, usize, bool) -> bool>,
    take_frame: unsafe extern "C" fn(*const c_void, *mut FsRdpFrameInfo) -> *mut c_void,
    release_frame: unsafe extern "C" fn(*mut c_void),
    cancel: unsafe extern "C" fn(*const c_void),
    destroy: unsafe extern "C" fn(*mut c_void),
}

unsafe impl Send for RdpDylibApi {}
unsafe impl Sync for RdpDylibApi {}

static RDP_API: OnceLock<Result<RdpDylibApi, String>> = OnceLock::new();

fn load_rdp_api() -> Result<&'static RdpDylibApi, String> {
    RDP_API
        .get_or_init(|| unsafe {
            let lib_name = if cfg!(windows) {
                "fastshell_rdp.dll"
            } else if cfg!(target_os = "macos") {
                "libfastshell_rdp.dylib"
            } else {
                "libfastshell_rdp.so"
            };
            let mut candidates: Vec<PathBuf> = Vec::new();
            if let Ok(exe) = std::env::current_exe() {
                if let Some(dir) = exe.parent() {
                    candidates.push(dir.join("Plugins").join(lib_name));
                    candidates.push(dir.join("resources").join("Plugins").join(lib_name));
                    candidates.push(dir.join(lib_name));
                    if let Some(up1) = dir.parent() {
                        candidates.push(up1.join("Resources").join("Plugins").join(lib_name));
                        if let Some(up2) = up1.parent() {
                            if let Some(up3) = up2.parent() {
                                candidates.push(
                                    up3.join("rdp-cdylib")
                                        .join("target")
                                        .join("release")
                                        .join(lib_name),
                                );
                            }
                        }
                    }
                }
            }
            candidates.push(app_data_root().join("plugins").join(lib_name));

            let path = candidates
                .into_iter()
                .find(|p| p.is_file())
                .ok_or_else(|| format!("Embedded RDP library ({lib_name}) not found"))?;
            let lib = libloading::Library::new(&path)
                .map_err(|e| format!("Failed to load {}: {e}", path.display()))?;
            let open = *lib.get(b"fs_rdp_open\0").map_err(|e| e.to_string())?;
            let open_with_sni = lib.get(b"fs_rdp_open_with_sni\0").ok().map(|s| *s);
            let phase = *lib.get(b"fs_rdp_phase\0").map_err(|e| e.to_string())?;
            let stats = *lib.get(b"fs_rdp_stats\0").map_err(|e| e.to_string())?;
            let pending_fp = *lib
                .get(b"fs_rdp_pending_fingerprint\0")
                .map_err(|e| e.to_string())?;
            let confirm_fp = *lib
                .get(b"fs_rdp_confirm_fingerprint\0")
                .map_err(|e| e.to_string())?;
            let input = *lib.get(b"fs_rdp_input\0").map_err(|e| e.to_string())?;
            let request_resolution = lib
                .get(b"fs_rdp_request_resolution\0")
                .ok()
                .map(|s| *s);
            let clipboard_focus = lib.get(b"fs_rdp_clipboard_focus\0").ok().map(|s| *s);
            let clipboard_revision = lib.get(b"fs_rdp_clipboard_revision\0").ok().map(|s| *s);
            let clipboard_receive_rev = lib
                .get(b"fs_rdp_clipboard_receive_revision\0")
                .ok()
                .map(|s| *s);
            let clipboard_take = lib.get(b"fs_rdp_clipboard_take\0").ok().map(|s| *s);
            let clipboard_text = lib.get(b"fs_rdp_clipboard_text\0").ok().map(|s| *s);
            let clipboard_path = lib.get(b"fs_rdp_clipboard_path\0").ok().map(|s| *s);
            let clipboard_release = lib.get(b"fs_rdp_clipboard_release\0").ok().map(|s| *s);
            let send_text = *lib
                .get(b"fs_rdp_clipboard_send_text\0")
                .map_err(|e| e.to_string())?;
            let send_files = lib.get(b"fs_rdp_clipboard_send_files\0").ok().map(|s| *s);
            let take_frame = *lib.get(b"fs_rdp_take_frame\0").map_err(|e| e.to_string())?;
            let release_frame = *lib
                .get(b"fs_rdp_frame_release\0")
                .map_err(|e| e.to_string())?;
            let cancel = *lib.get(b"fs_rdp_cancel\0").map_err(|e| e.to_string())?;
            let destroy = *lib.get(b"fs_rdp_destroy\0").map_err(|e| e.to_string())?;
            Ok(RdpDylibApi {
                _lib: lib,
                open,
                open_with_sni,
                phase,
                stats,
                pending_fp,
                confirm_fp,
                input,
                request_resolution,
                clipboard_focus,
                clipboard_revision,
                clipboard_receive_rev,
                clipboard_take,
                clipboard_text,
                clipboard_path,
                clipboard_release,
                send_text,
                send_files,
                take_frame,
                release_frame,
                cancel,
                destroy,
            })
        })
        .as_ref()
        .map_err(Clone::clone)
}

struct RdpPtr(*mut c_void);
unsafe impl Send for RdpPtr {}
unsafe impl Sync for RdpPtr {}

struct RdpClipboardLease {
    ptr: *mut c_void,
    release: unsafe extern "C" fn(*mut c_void),
}
unsafe impl Send for RdpClipboardLease {}
unsafe impl Sync for RdpClipboardLease {}

impl Drop for RdpClipboardLease {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { (self.release)(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[cfg(windows)]
fn place_files_on_windows_clipboard(paths: &[String]) {
    use std::os::windows::ffi::OsStrExt;
    const CF_HDROP: u32 = 15;
    const GMEM_MOVEABLE: u32 = 0x0002;
    const GMEM_ZEROINIT: u32 = 0x0040;

    #[repr(C)]
    struct DropFilesHdr {
        p_files: u32,
        pt_x: i32,
        pt_y: i32,
        f_nc: i32,
        f_wide: i32,
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn GlobalAlloc(flags: u32, bytes: usize) -> *mut c_void;
        fn GlobalLock(mem: *mut c_void) -> *mut u8;
        fn GlobalUnlock(mem: *mut c_void) -> i32;
        fn GlobalFree(mem: *mut c_void) -> *mut c_void;
    }
    #[link(name = "User32")]
    extern "system" {
        fn OpenClipboard(new_owner: *mut c_void) -> i32;
        fn EmptyClipboard() -> i32;
        fn SetClipboardData(format: u32, mem: *mut c_void) -> *mut c_void;
        fn CloseClipboard() -> i32;
    }

    let mut utf16_units: Vec<u16> = Vec::new();
    for p in paths {
        utf16_units.extend(std::ffi::OsStr::new(p).encode_wide());
        utf16_units.push(0);
    }
    utf16_units.push(0); // double NUL terminator

    let hdr_size = std::mem::size_of::<DropFilesHdr>();
    let total_bytes = hdr_size + utf16_units.len() * 2;
    unsafe {
        let hmem = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, total_bytes);
        if hmem.is_null() {
            return;
        }
        let dst = GlobalLock(hmem);
        if dst.is_null() {
            let _ = GlobalFree(hmem);
            return;
        }
        let hdr = DropFilesHdr {
            p_files: hdr_size as u32,
            pt_x: 0,
            pt_y: 0,
            f_nc: 0,
            f_wide: 1,
        };
        std::ptr::copy_nonoverlapping(
            (&hdr as *const DropFilesHdr).cast::<u8>(),
            dst,
            hdr_size,
        );
        std::ptr::copy_nonoverlapping(
            utf16_units.as_ptr().cast::<u8>(),
            dst.add(hdr_size),
            utf16_units.len() * 2,
        );
        let _ = GlobalUnlock(hmem);
        if OpenClipboard(std::ptr::null_mut()) != 0 {
            let _ = EmptyClipboard();
            if SetClipboardData(CF_HDROP, hmem).is_null() {
                let _ = GlobalFree(hmem);
            }
            let _ = CloseClipboard();
        } else {
            let _ = GlobalFree(hmem);
        }
    }
}

pub(super) struct RdpActiveSession {
    ptr: Arc<std::sync::Mutex<Option<RdpPtr>>>,
    _clip_lease: Arc<std::sync::Mutex<Option<RdpClipboardLease>>>,
    _tunnel: Option<EphemeralTunnel>,
}

impl RemoteDesktopHost {
    pub async fn rdp_connect(
        &self,
        profile: &ConnectionProfile,
        password_override: Option<String>,
        term_mgr: &Arc<TerminalManager>,
        app: AppHandle,
    ) -> Result<u64, String> {
        let api = load_rdp_api()?;
        let orig_host = if profile.host.trim().is_empty() {
            "127.0.0.1".to_string()
        } else {
            profile.host.trim().to_string()
        };
        let port = if profile.port == 0 { 3389 } else { profile.port };
        let pw = match password_override.filter(|s| !s.is_empty()) {
            Some(p) => p,
            None => SecretVault::get(&format!("profile:{}:password", profile.id))
                .ok()
                .flatten()
                .unwrap_or_default(),
        };
        if pw.is_empty() {
            return Err("RDP password is required".into());
        }

        let mut tunnel: Option<EphemeralTunnel> = None;
        let (dial_host, dial_port) = if !profile.ssh_tunnel_profile_id.trim().is_empty() {
            let t = term_mgr
                .open_ephemeral_tunnel(&profile.ssh_tunnel_profile_id, &orig_host, port)
                .await?;
            let lp = t.local_port;
            tunnel = Some(t);
            ("127.0.0.1".to_string(), lp)
        } else {
            (orig_host.clone(), port)
        };

        let (domain_str, user_str) = if let Some((d, u)) = profile.user.split_once('\\') {
            (d.trim().to_string(), u.trim().to_string())
        } else {
            (
                profile.options.get("domain").cloned().unwrap_or_default(),
                profile.user.trim().to_string(),
            )
        };

        // Strict CA mode whenever profile.tls_mode == "verify" (even when ca_pem is empty -> uses OS root store!)
        let strict_ca = profile.tls_mode == "verify";
        let (effective_trust_mode, effective_ca_pem, effective_pinned_fp) =
            if strict_ca && tunnel.is_some() {
                // When tunneling through 127.0.0.1:local_port, FsRdpOptions only has a single `host` pointer.
                // Perform pre-flight X.224 -> TLS verification against the ORIGINAL `orig_host` (system roots + ca_pem),
                // then pin the exact verified leaf SHA-256 certificate fingerprint for the tunneled IronRDP connection!
                let verified_fp =
                    verify_tunneled_rdp_cert("127.0.0.1", dial_port, &orig_host, &profile.ca_pem)
                        .await?;
                (1u8, String::new(), verified_fp)
            } else if strict_ca {
                (0u8, profile.ca_pem.trim().to_string(), String::new())
            } else {
                let pinned_fp = profile
                    .options
                    .get("pinnedFingerprint")
                    .cloned()
                    .unwrap_or_default();
                (1u8, String::new(), pinned_fp)
            };

        let c_host = CString::new(dial_host).map_err(|e| e.to_string())?;
        let c_user = CString::new(user_str).map_err(|e| e.to_string())?;
        let c_domain = CString::new(domain_str).map_err(|e| e.to_string())?;
        let c_pw = CString::new(pw).map_err(|e| e.to_string())?;
        let c_ca = CString::new(effective_ca_pem).map_err(|e| e.to_string())?;
        let c_fp = (!effective_pinned_fp.is_empty() && effective_trust_mode == 1)
            .then(|| CString::new(effective_pinned_fp).ok())
            .flatten();

        let c_sni = tunnel
            .is_some()
            .then(|| CString::new(orig_host.as_str()).ok())
            .flatten();

        let raw_ptr = {
            let opts = FsRdpOptions {
                host: c_host.as_ptr(),
                port: dial_port,
                user: c_user.as_ptr(),
                domain: c_domain.as_ptr(),
                password: c_pw.as_ptr(),
                ca_pem: c_ca.as_ptr(),
                trust_mode: effective_trust_mode,
                fingerprint: c_fp.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
            };
            unsafe {
                if let (Some(open_sni_fn), Some(ref sni_cstr)) = (api.open_with_sni, &c_sni) {
                    open_sni_fn(&opts, sni_cstr.as_ptr())
                } else {
                    (api.open)(&opts)
                }
            }
        };
        if raw_ptr.is_null() {
            return Err("Failed to initialize embedded IronRDP session".into());
        }

        let session_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let ptr_holder = Arc::new(std::sync::Mutex::new(Some(RdpPtr(raw_ptr))));
        let loop_holder = Arc::clone(&ptr_holder);
        let clip_lease_holder: Arc<std::sync::Mutex<Option<RdpClipboardLease>>> =
            Arc::new(std::sync::Mutex::new(None));
        let loop_clip_lease = Arc::clone(&clip_lease_holder);

        tokio::spawn(async move {
            let b64 = base64::engine::general_purpose::STANDARD;
            let mut last_phase: i32 = 0;
            let mut emitted_fp = String::new();
            let mut last_clip_rev: u64 = 0;
            let mut stats_tick: u32 = 0;
            let mut prev_fb: Vec<u8> = Vec::new();
            let mut prev_w: u16 = 0;
            let mut prev_h: u16 = 0;
            loop {
                tokio::time::sleep(std::time::Duration::from_millis(22)).await;
                let cur_ptr = {
                    let g = loop_holder.lock().unwrap_or_else(|e| e.into_inner());
                    let Some(RdpPtr(p)) = *g else { break };
                    p
                };
                let phase = unsafe { (api.phase)(cur_ptr) };
                if phase != last_phase {
                    last_phase = phase;
                    if phase == 5 {
                        if let Some(focus_fn) = api.clipboard_focus {
                            unsafe { focus_fn(cur_ptr, true) };
                        }
                    }
                    let phase_msg = match phase {
                        1 => "connecting",
                        2 => "negotiating",
                        3 => "verifying",
                        4 => "authenticating",
                        5 => "active",
                        6 => "disconnected",
                        7 => "error:network",
                        8 => "error:protocol",
                        9 => "error:certificate",
                        10 => "error:authentication",
                        11 => "error:timeout",
                        12 => "confirmCertificate",
                        _ => "disconnected",
                    };
                    let _ = app.emit(
                        "remote_desktop://event",
                        RemoteDesktopEvent {
                            session_id,
                            kind: if (7..=11).contains(&phase) {
                                "error".into()
                            } else if phase == 6 {
                                "disconnected".into()
                            } else {
                                "phase".into()
                            },
                            width: 0,
                            height: 0,
                            rect: None,
                            message: Some(phase_msg.into()),
                            fingerprint: None,
                            stats: None,
                        },
                    );
                    if (6..=11).contains(&phase) {
                        break;
                    }
                }

                if phase == 12 {
                    let mut fp_buf = [0u8; 68];
                    let ok = unsafe {
                        (api.pending_fp)(cur_ptr, fp_buf.as_mut_ptr().cast(), fp_buf.len())
                    };
                    if ok == 1 {
                        let fp = String::from_utf8_lossy(&fp_buf[..64]).into_owned();
                        if fp != emitted_fp {
                            emitted_fp = fp.clone();
                            let _ = app.emit(
                                "remote_desktop://event",
                                RemoteDesktopEvent {
                                    session_id,
                                    kind: "certChallenge".into(),
                                    width: 0,
                                    height: 0,
                                    rect: None,
                                    message: None,
                                    fingerprint: Some(fp),
                                    stats: None,
                                },
                            );
                        }
                    }
                } else if phase == 5 {
                    let mut info = FsRdpFrameInfo::default();
                    let frame_ptr = unsafe { (api.take_frame)(cur_ptr, &mut info) };
                    if !frame_ptr.is_null() {
                        if !info.bytes.is_null() && info.length > 0 {
                            let slice =
                                unsafe { std::slice::from_raw_parts(info.bytes, info.length) };
                            if let Some((rx, ry, rw, rh, dirty_rgba)) = compute_rdp_dirty_rect(
                                slice,
                                info.width,
                                info.height,
                                &mut prev_fb,
                                &mut prev_w,
                                &mut prev_h,
                            ) {
                                let encoded = b64.encode(&dirty_rgba);
                                let _ = app.emit(
                                    "remote_desktop://event",
                                    RemoteDesktopEvent {
                                        session_id,
                                        kind: "rect".into(),
                                        width: info.width,
                                        height: info.height,
                                        rect: Some(DesktopRectPayload {
                                            x: rx,
                                            y: ry,
                                            w: rw,
                                            h: rh,
                                            rgba_base64: encoded,
                                        }),
                                        message: None,
                                        fingerprint: None,
                                        stats: None,
                                    },
                                );
                            }
                        }
                        unsafe { (api.release_frame)(frame_ptr) };
                    }

                    // Poll CLIPRDR remote clipboard offers & completed transfers
                    if let (Some(rev_fn), Some(recv_fn)) =
                        (api.clipboard_revision, api.clipboard_receive_rev)
                    {
                        let rev = unsafe { rev_fn(cur_ptr) };
                        if rev != 0 && rev != last_clip_rev {
                            if let Some(focus_fn) = api.clipboard_focus {
                                unsafe { focus_fn(cur_ptr, true) };
                            }
                            if unsafe { recv_fn(cur_ptr, rev) } {
                                last_clip_rev = rev;
                            }
                        }
                    }

                    if let (Some(take_fn), Some(release_fn)) =
                        (api.clipboard_take, api.clipboard_release)
                    {
                        let mut clip_kind: u8 = 0;
                        let mut clip_count: usize = 0;
                        let res_ptr =
                            unsafe { take_fn(cur_ptr, &mut clip_kind, &mut clip_count) };
                        if !res_ptr.is_null() {
                            if clip_kind == FS_RDP_CLIPBOARD_KIND_TEXT {
                                if let Some(text_fn) = api.clipboard_text {
                                    let c_str = unsafe { text_fn(res_ptr) };
                                    if !c_str.is_null() {
                                        let text = unsafe { CStr::from_ptr(c_str) }
                                            .to_string_lossy()
                                            .into_owned();
                                        let _ = app.emit(
                                            "remote_desktop://event",
                                            RemoteDesktopEvent {
                                                session_id,
                                                kind: "clipboard".into(),
                                                width: 0,
                                                height: 0,
                                                rect: None,
                                                message: Some(text),
                                                fingerprint: None,
                                                stats: None,
                                            },
                                        );
                                    }
                                }
                                unsafe { release_fn(res_ptr) };
                            } else if clip_kind == FS_RDP_CLIPBOARD_KIND_FILES {
                                let mut paths = Vec::new();
                                if let Some(path_fn) = api.clipboard_path {
                                    paths.reserve(clip_count.min(64));
                                    for idx in 0..clip_count.min(64) {
                                        let p_ptr = unsafe { path_fn(res_ptr, idx) };
                                        if !p_ptr.is_null() {
                                            paths.push(
                                                unsafe { CStr::from_ptr(p_ptr) }
                                                    .to_string_lossy()
                                                    .into_owned(),
                                            );
                                        }
                                    }
                                }
                                // Retain lease so the backing temp directory stays alive until next file copy or disconnect!
                                *loop_clip_lease.lock().unwrap_or_else(|e| e.into_inner()) =
                                    Some(RdpClipboardLease {
                                        ptr: res_ptr,
                                        release: release_fn,
                                    });
                                if !paths.is_empty() {
                                    #[cfg(windows)]
                                    place_files_on_windows_clipboard(&paths);

                                    let dir_path = paths
                                        .first()
                                        .and_then(|p| std::path::Path::new(p).parent())
                                        .map(|d| d.to_string_lossy().into_owned())
                                        .unwrap_or_default();
                                    let _ = app.emit(
                                        "rdp:files-received",
                                        serde_json::json!({
                                            "sessionId": session_id,
                                            "dirPath": dir_path,
                                            "paths": paths,
                                            "files": paths,
                                        }),
                                    );
                                    let _ = app.emit(
                                        "remote_desktop://event",
                                        RemoteDesktopEvent {
                                            session_id,
                                            kind: "clipboard".into(),
                                            width: 0,
                                            height: 0,
                                            rect: None,
                                            message: Some(paths.join("\n")),
                                            fingerprint: None,
                                            stats: None,
                                        },
                                    );
                                }
                            } else {
                                unsafe { release_fn(res_ptr) };
                            }
                        }
                    }

                    stats_tick += 1;
                    if stats_tick % 30 == 0 {
                        let mut st = FsRdpStats::default();
                        if unsafe { (api.stats)(cur_ptr, &mut st) } == 1 {
                            let _ = app.emit(
                                "remote_desktop://event",
                                RemoteDesktopEvent {
                                    session_id,
                                    kind: "stats".into(),
                                    width: st.width,
                                    height: st.height,
                                    rect: None,
                                    message: None,
                                    fingerprint: None,
                                    stats: Some(RdpTrafficStats {
                                        received_bytes: st.received_bytes,
                                        sent_bytes: st.sent_bytes,
                                        published_frames: st.published_frames,
                                        width: st.width,
                                        height: st.height,
                                    }),
                                },
                            );
                        }
                    }
                }
            }
        });

        self.rdp_sessions.lock().await.insert(
            session_id,
            RdpActiveSession {
                ptr: ptr_holder,
                _clip_lease: clip_lease_holder,
                _tunnel: tunnel,
            },
        );
        Ok(session_id)
    }

    pub async fn rdp_confirm_cert(
        &self,
        session_id: u64,
        fingerprint: String,
    ) -> Result<(), String> {
        let api = load_rdp_api()?;
        let sess = self.rdp_sessions.lock().await;
        let active = sess.get(&session_id).ok_or("RDP session not found")?;
        let guard = active.ptr.lock().unwrap_or_else(|e| e.into_inner());
        let Some(RdpPtr(p)) = *guard else {
            return Err("RDP session closed".into());
        };
        let c_fp =
            CString::new(fingerprint.trim().to_ascii_lowercase()).map_err(|e| e.to_string())?;
        let ok = unsafe { (api.confirm_fp)(p, c_fp.as_ptr()) };
        if ok == 1 {
            Ok(())
        } else {
            Err("Failed to confirm RDP server certificate".into())
        }
    }

    pub async fn rdp_send_input(&self, session_id: u64, input: FsRdpInput) -> Result<(), String> {
        let api = load_rdp_api()?;
        let sess = self.rdp_sessions.lock().await;
        let active = sess.get(&session_id).ok_or("RDP session not found")?;
        let guard = active.ptr.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(RdpPtr(p)) = *guard {
            unsafe { (api.input)(p, input) };
        }
        Ok(())
    }

    pub async fn rdp_resize(
        &self,
        session_id: u64,
        width: u16,
        height: u16,
        scale: Option<u16>,
    ) -> Result<bool, String> {
        if !(320..=8192).contains(&width) || !(240..=8192).contains(&height) {
            return Err(format!(
                "RDP resolution {width}x{height} out of valid range (320..=8192 x 240..=8192)"
            ));
        }
        let raw_scale = scale.unwrap_or(100);
        let eff_scale = if raw_scale == 0 {
            100
        } else {
            raw_scale.clamp(100, 500)
        };
        let api = load_rdp_api()?;
        let sess = self.rdp_sessions.lock().await;
        let active = sess.get(&session_id).ok_or("RDP session not found")?;
        let guard = active.ptr.lock().unwrap_or_else(|e| e.into_inner());
        let Some(RdpPtr(p)) = *guard else {
            return Err("RDP session closed".into());
        };
        if let Some(req_res_fn) = api.request_resolution {
            let rc = unsafe { req_res_fn(p, width, height, eff_scale) };
            Ok(rc == 1)
        } else {
            unsafe {
                (api.input)(
                    p,
                    FsRdpInput {
                        kind: 8,
                        flags: 0,
                        code: eff_scale,
                        x: width,
                        y: height,
                        delta: 0,
                    },
                );
            }
            Ok(true)
        }
    }

    pub async fn rdp_clipboard_focus(
        &self,
        session_id: u64,
        focused: bool,
    ) -> Result<(), String> {
        let api = load_rdp_api()?;
        let sess = self.rdp_sessions.lock().await;
        let active = sess.get(&session_id).ok_or("RDP session not found")?;
        let guard = active.ptr.lock().unwrap_or_else(|e| e.into_inner());
        if let (Some(RdpPtr(p)), Some(focus_fn)) = (guard.as_ref(), api.clipboard_focus) {
            unsafe { focus_fn(*p, focused) };
        }
        Ok(())
    }

    pub async fn rdp_clipboard_send(
        &self,
        session_id: u64,
        text: String,
        paste: bool,
    ) -> Result<(), String> {
        let api = load_rdp_api()?;
        let sess = self.rdp_sessions.lock().await;
        let active = sess.get(&session_id).ok_or("RDP session not found")?;
        let guard = active.ptr.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(RdpPtr(p)) = *guard {
            if let Some(focus_fn) = api.clipboard_focus {
                unsafe { focus_fn(p, true) };
            }
            if let (Some(take_fn), Some(release_fn)) = (api.clipboard_take, api.clipboard_release) {
                let mut k = 0u8;
                let mut c = 0usize;
                let pending = unsafe { take_fn(p, &mut k, &mut c) };
                if !pending.is_null() {
                    unsafe { release_fn(pending) };
                }
            }
            let ok = unsafe { (api.send_text)(p, text.as_ptr(), text.len(), paste) };
            if !ok {
                return Err("Clipboard channel unavailable".into());
            }
        }
        Ok(())
    }

    pub async fn rdp_clipboard_send_files(
        &self,
        session_id: u64,
        paths: Vec<String>,
        paste: bool,
    ) -> Result<(), String> {
        if paths.is_empty() {
            return Err("No file paths provided".into());
        }
        let api = load_rdp_api()?;
        let send_files_fn = api
            .send_files
            .ok_or_else(|| "Embedded RDP library does not support file clipboard".to_string())?;
        let c_paths: Vec<CString> = paths
            .into_iter()
            .map(|p| CString::new(p).map_err(|_| "Invalid file path".to_string()))
            .collect::<Result<Vec<_>, _>>()?;

        let sess = self.rdp_sessions.lock().await;
        let active = sess.get(&session_id).ok_or("RDP session not found")?;
        let guard = active.ptr.lock().unwrap_or_else(|e| e.into_inner());
        let ptrs: Vec<*const c_char> = c_paths.iter().map(|s| s.as_ptr()).collect();
        if let Some(RdpPtr(p)) = *guard {
            if let Some(focus_fn) = api.clipboard_focus {
                unsafe { focus_fn(p, true) };
            }
            if let (Some(take_fn), Some(release_fn)) = (api.clipboard_take, api.clipboard_release) {
                let mut k = 0u8;
                let mut c = 0usize;
                let pending = unsafe { take_fn(p, &mut k, &mut c) };
                if !pending.is_null() {
                    unsafe { release_fn(pending) };
                }
            }
            let ok = unsafe { send_files_fn(p, ptrs.as_ptr(), ptrs.len(), paste) };
            if !ok {
                return Err("RDP file clipboard channel unavailable".into());
            }
        }
        Ok(())
    }

    pub async fn rdp_disconnect(&self, session_id: u64) -> Result<(), String> {
        if let Some(active) = self.rdp_sessions.lock().await.remove(&session_id) {
            if let Ok(api) = load_rdp_api() {
                let raw = active.ptr.lock().unwrap_or_else(|e| e.into_inner()).take();
                if let Some(RdpPtr(p)) = raw {
                    unsafe {
                        (api.cancel)(p);
                        (api.destroy)(p);
                    }
                }
            }
        }
        Ok(())
    }

    pub fn launch_system_rdp(profile: &ConnectionProfile) -> Result<(), String> {
        let host = profile.host.trim();
        if host.is_empty() {
            return Err("RDP host is empty".into());
        }
        let port = if profile.port == 0 { 3389 } else { profile.port };
        let endpoint = format!("{host}:{port}");
        #[cfg(windows)]
        {
            std::process::Command::new("mstsc.exe")
                .arg(format!("/v:{endpoint}"))
                .spawn()
                .map_err(|e| format!("Failed to start Windows Remote Desktop (mstsc.exe): {e}"))?;
            return Ok(());
        }
        #[cfg(target_os = "macos")]
        {
            let rdp_content = format!(
                "full address:s:{endpoint}\nusername:s:{}\nprompt for credentials:i:1\n",
                profile.user.trim()
            );
            let tmp = std::env::temp_dir().join(format!("fastshell-{}.rdp", profile.id));
            std::fs::write(&tmp, rdp_content).map_err(|e| e.to_string())?;
            std::process::Command::new("/usr/bin/open")
                .arg(&tmp)
                .spawn()
                .map_err(|e| format!("Failed to open .rdp session: {e}"))?;
            return Ok(());
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            let _ = endpoint;
            Err("System RDP launcher is available on Windows and macOS".into())
        }
    }
}

