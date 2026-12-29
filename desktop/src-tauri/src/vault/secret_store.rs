//! Cross-Platform Encrypted Credential Vault (`SecretVault`) and OpenSSH / Navicat NCX Parsers.
//!
//! Security Architecture:
//! - Single random 256-bit local master key (pure single-line ASCII Base64, never multiline, < 64B):
//!   - macOS: Managed natively via `Security.framework` (`SecItemCopyMatching` / `SecItemAdd` / `SecItemUpdate`),
//!     completely eliminating `/usr/bin/security -w <secret>` `argv` process-table leaks and multiline Hex corruption!
//!   - Windows: Managed via Win32 Credential Manager (`CredWriteW` / `CredReadW`), never exceeding the 2,560-byte blob cap.
//!   - Linux / headless fallback: Derived via PBKDF2-HMAC-SHA256 from machine identity (`/etc/machine-id`), Unix UID,
//!     and a `0600` local random 256-bit salt file (`<vault_dir>/.master.salt`).
//! - All individual secrets (passwords, passphrases, RSA-4096 / Ed25519 SSH private keys, sync tokens) are encrypted locally
//!   with `AES-256-GCM` (`FSV1:<nonce_b64>:<ciphertext_b64>`) using account & Profile-ID AAD binding
//!   (`fastshell.vault.v1|scope=<profile_scope>|account=<account>`), with transparent read-migration for legacy entries.

use super::{app_data_root, now_epoch_secs, ConnectionProfile, SshHopConfig};
use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Key, Nonce,
};
use base64::Engine as _;
use sha2::{Digest, Sha256};
use ssh_key::{getrandom::SysRng, rand_core::TryRng};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

const MASTER_KEY_ACCOUNT: &str = "__fastshell_vault_master_key_v1__";
const MASTER_KEY_PREFIX: &str = "fsvmk1:";
const ENVELOPE_PREFIX: &str = "FSV1:";

static MASTER_KEY_CACHE: OnceLock<Mutex<HashMap<PathBuf, [u8; 32]>>> = OnceLock::new();

fn master_key_cache() -> &'static Mutex<HashMap<PathBuf, [u8; 32]>> {
    MASTER_KEY_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

pub struct SecretVault;

impl SecretVault {
    pub fn set(account: &str, secret: &str) -> Result<(), String> {
        let clean_acc = account.trim();
        if clean_acc.is_empty() {
            return Err("Vault account cannot be empty".into());
        }
        if secret.is_empty() {
            return Self::delete(clean_acc);
        }
        let dir = active_vault_dir();
        let master_key = resolve_or_init_master_key(&dir)?;
        let envelope = encrypt_vault_envelope(&master_key, clean_acc, secret.as_bytes())?;
        write_file_vault(&dir, clean_acc, &envelope)?;

        // Proactively purge any legacy unencrypted OS keychain entry for this account
        if test_vault_dir().is_none() && clean_acc != MASTER_KEY_ACCOUNT {
            #[cfg(windows)]
            {
                let _ = win32_cred::delete(clean_acc);
            }
            #[cfg(target_os = "macos")]
            {
                let _ = macos_keychain::delete(clean_acc);
            }
        }
        Ok(())
    }

    pub fn get(account: &str) -> Result<Option<String>, String> {
        let clean_acc = account.trim();
        if clean_acc.is_empty() {
            return Ok(None);
        }
        let dir = active_vault_dir();
        if let Some(raw) = read_file_vault(&dir, clean_acc) {
            if raw.starts_with(ENVELOPE_PREFIX) {
                let master_key = resolve_or_init_master_key(&dir)?;
                let plain_bytes = decrypt_vault_envelope(&master_key, clean_acc, &raw)?;
                let text = String::from_utf8(plain_bytes)
                    .map_err(|e| format!("Decrypted vault secret is not valid UTF-8: {e}"))?;
                return Ok(Some(text));
            }
            // Legacy plaintext `.vault/<sha256>` file: transparently migrate in-place to AES-256-GCM
            if !raw.is_empty() {
                if let Ok(master_key) = resolve_or_init_master_key(&dir) {
                    if let Ok(enc) = encrypt_vault_envelope(&master_key, clean_acc, raw.as_bytes()) {
                        let _ = write_file_vault(&dir, clean_acc, &enc);
                    }
                }
                return Ok(Some(raw));
            }
            return Ok(None);
        }

        // Smooth migration fallback from legacy per-account OS credential stores
        if test_vault_dir().is_none() && clean_acc != MASTER_KEY_ACCOUNT {
            let legacy_opt: Option<String> = {
                #[cfg(windows)]
                {
                    win32_cred::read(clean_acc).ok().flatten()
                }
                #[cfg(target_os = "macos")]
                {
                    macos_keychain::read_legacy_with_hex_repair(clean_acc)
                        .ok()
                        .flatten()
                }
                #[cfg(all(not(windows), not(target_os = "macos")))]
                {
                    None
                }
            };
            if let Some(legacy_secret) = legacy_opt.filter(|s| !s.is_empty()) {
                if let Ok(master_key) = resolve_or_init_master_key(&dir) {
                    if let Ok(enc) =
                        encrypt_vault_envelope(&master_key, clean_acc, legacy_secret.as_bytes())
                    {
                        if write_file_vault(&dir, clean_acc, &enc).is_ok() {
                            #[cfg(windows)]
                            {
                                let _ = win32_cred::delete(clean_acc);
                            }
                            #[cfg(target_os = "macos")]
                            {
                                let _ = macos_keychain::delete(clean_acc);
                            }
                        }
                    }
                }
                return Ok(Some(legacy_secret));
            }
        }

        Ok(None)
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let clean_acc = account.trim();
        if clean_acc.is_empty() {
            return Ok(());
        }
        let dir = active_vault_dir();
        delete_file_vault(&dir, clean_acc);
        if test_vault_dir().is_none() && clean_acc != MASTER_KEY_ACCOUNT {
            #[cfg(windows)]
            {
                let _ = win32_cred::delete(clean_acc);
            }
            #[cfg(target_os = "macos")]
            {
                let _ = macos_keychain::delete(clean_acc);
            }
        }
        Ok(())
    }
}

fn test_vault_dir() -> Option<PathBuf> {
    std::env::var("FASTSHELL_TEST_VAULT_DIR")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
}

fn active_vault_dir() -> PathBuf {
    test_vault_dir().unwrap_or_else(|| app_data_root().join(".vault"))
}

fn extract_profile_scope(account: &str) -> &str {
    if let Some(rest) = account.strip_prefix("profile:") {
        if let Some((pid, _)) = rest.split_once(':') {
            if !pid.is_empty() {
                return &account[..("profile:".len() + pid.len())];
            }
        }
    } else if let Some(rest) = account.strip_prefix("ssh_key_vault:") {
        if let Some((kid, _)) = rest.split_once(':') {
            if !kid.is_empty() {
                return &account[..("ssh_key_vault:".len() + kid.len())];
            }
        }
    }
    "global"
}

pub(crate) fn vault_aad_for_account(account: &str) -> Vec<u8> {
    let scope = extract_profile_scope(account);
    format!("fastshell.vault.v1|scope={scope}|account={account}").into_bytes()
}

pub(crate) fn encrypt_vault_envelope(
    master_key: &[u8; 32],
    account: &str,
    plaintext: &[u8],
) -> Result<String, String> {
    let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from(*master_key));
    let mut nonce_bytes = [0u8; 12];
    SysRng
        .try_fill_bytes(&mut nonce_bytes)
        .map_err(|e| format!("OS CSPRNG error: {e}"))?;
    let aad = vault_aad_for_account(account);
    let ct = cipher
        .encrypt(
            &Nonce::from(nonce_bytes),
            Payload {
                msg: plaintext,
                aad: &aad,
            },
        )
        .map_err(|_| "Vault AES-256-GCM encryption failed".to_string())?;
    let b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD;
    Ok(format!(
        "{ENVELOPE_PREFIX}{}:{}",
        b64.encode(nonce_bytes),
        b64.encode(ct)
    ))
}

pub(crate) fn decrypt_vault_envelope(
    master_key: &[u8; 32],
    account: &str,
    envelope: &str,
) -> Result<Vec<u8>, String> {
    let body = envelope
        .trim()
        .strip_prefix(ENVELOPE_PREFIX)
        .ok_or_else(|| "Malformed vault envelope header".to_string())?;
    let (nonce_b64, ct_b64) = body
        .split_once(':')
        .ok_or_else(|| "Malformed vault envelope segments".to_string())?;
    let b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD;
    let nonce_vec = b64
        .decode(nonce_b64)
        .map_err(|e| format!("Invalid vault nonce Base64: {e}"))?;
    let nonce_arr: [u8; 12] = nonce_vec
        .try_into()
        .map_err(|_| "Invalid vault nonce length".to_string())?;
    let ct = b64
        .decode(ct_b64)
        .map_err(|e| format!("Invalid vault ciphertext Base64: {e}"))?;
    let cipher = Aes256Gcm::new(&Key::<Aes256Gcm>::from(*master_key));
    let aad = vault_aad_for_account(account);
    cipher
        .decrypt(
            &Nonce::from(nonce_arr),
            Payload {
                msg: &ct,
                aad: &aad,
            },
        )
        .map_err(|_| {
            "Vault AES-256-GCM authentication failed (tampered ciphertext or mismatched Profile ID AAD)"
                .to_string()
        })
}

fn encode_master_key_ascii(key: &[u8; 32]) -> String {
    format!(
        "{MASTER_KEY_PREFIX}{}",
        base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(key)
    )
}

fn decode_master_key_ascii(encoded: &str) -> Option<[u8; 32]> {
    let trimmed = encoded.trim();
    let b64_part = trimmed.strip_prefix(MASTER_KEY_PREFIX).unwrap_or(trimmed);
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(b64_part)
        .or_else(|_| base64::engine::general_purpose::STANDARD.decode(b64_part))
        .ok()?;
    bytes.try_into().ok()
}

fn derive_local_fallback_key(dir: &Path) -> Result<[u8; 32], String> {
    ensure_vault_dir(dir)?;
    let salt_path = dir.join(".master.salt");
    let salt: Vec<u8> = match fs::read(&salt_path) {
        Ok(b) if b.len() >= 32 => b,
        _ => {
            let mut fresh = [0u8; 32];
            SysRng
                .try_fill_bytes(&mut fresh)
                .map_err(|e| format!("OS CSPRNG error: {e}"))?;
            write_restricted_bytes(&salt_path, &fresh)?;
            fresh.to_vec()
        }
    };

    let mut identity = Vec::with_capacity(128);
    identity.extend_from_slice(b"com.fastshell.workbench.local-vault-kdf.v1|");
    #[cfg(unix)]
    {
        // SAFETY: `geteuid` is a pure POSIX syscall with no memory preconditions.
        let uid = unsafe { libc::geteuid() };
        identity.extend_from_slice(format!("uid={uid}|").as_bytes());
    }
    for mid_path in ["/etc/machine-id", "/var/lib/dbus/machine-id"] {
        if let Ok(mid) = fs::read_to_string(mid_path) {
            let clean = mid.trim();
            if !clean.is_empty() {
                identity.extend_from_slice(clean.as_bytes());
                break;
            }
        }
    }
    if let Ok(user) = std::env::var("USERNAME").or_else(|_| std::env::var("USER")) {
        identity.extend_from_slice(user.as_bytes());
    }

    let mut derived = [0u8; 32];
    pbkdf2::pbkdf2_hmac::<Sha256>(&identity, &salt, 120_000, &mut derived);
    Ok(derived)
}

fn resolve_or_init_master_key(dir: &Path) -> Result<[u8; 32], String> {
    {
        let cache = master_key_cache().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(k) = cache.get(dir) {
            return Ok(*k);
        }
    }

    // Isolated test vault directories use local derived key so parallel tests never touch the user's real OS Keychain.
    if test_vault_dir().is_some() {
        let key = derive_local_fallback_key(dir)?;
        master_key_cache()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(dir.to_path_buf(), key);
        return Ok(key);
    }

    let key: [u8; 32] = {
        #[cfg(target_os = "macos")]
        {
            match macos_keychain::read(MASTER_KEY_ACCOUNT)?
                .and_then(|s| decode_master_key_ascii(&s))
            {
                Some(existing) => existing,
                None => {
                    let mut fresh = [0u8; 32];
                    SysRng
                        .try_fill_bytes(&mut fresh)
                        .map_err(|e| format!("OS CSPRNG error: {e}"))?;
                    let ascii = encode_master_key_ascii(&fresh);
                    match macos_keychain::write(MASTER_KEY_ACCOUNT, &ascii) {
                        Ok(()) => fresh,
                        Err(_) => derive_local_fallback_key(dir)?,
                    }
                }
            }
        }
        #[cfg(windows)]
        {
            match win32_cred::read(MASTER_KEY_ACCOUNT)?
                .and_then(|s| decode_master_key_ascii(&s))
            {
                Some(existing) => existing,
                None => {
                    let mut fresh = [0u8; 32];
                    SysRng
                        .try_fill_bytes(&mut fresh)
                        .map_err(|e| format!("OS CSPRNG error: {e}"))?;
                    let ascii = encode_master_key_ascii(&fresh);
                    win32_cred::write(MASTER_KEY_ACCOUNT, &ascii)?;
                    fresh
                }
            }
        }
        #[cfg(all(not(windows), not(target_os = "macos")))]
        {
            derive_local_fallback_key(dir)?
        }
    };

    master_key_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(dir.to_path_buf(), key);
    Ok(key)
}

fn ensure_vault_dir(dir: &Path) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

fn write_restricted_bytes(path: &Path, data: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        ensure_vault_dir(parent)?;
    }
    let tmp = path.with_extension("vault.tmp");
    fs::write(&tmp, data).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        e.to_string()
    })
}

fn safe_vault_filename(account: &str) -> String {
    let digest = Sha256::digest(account.as_bytes());
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn write_file_vault(dir: &Path, account: &str, content: &str) -> Result<(), String> {
    ensure_vault_dir(dir)?;
    let path = dir.join(safe_vault_filename(account));
    write_restricted_bytes(&path, content.as_bytes())
}

fn read_file_vault(dir: &Path, account: &str) -> Option<String> {
    let path = dir.join(safe_vault_filename(account));
    fs::read_to_string(path).ok()
}

fn delete_file_vault(dir: &Path, account: &str) {
    let path = dir.join(safe_vault_filename(account));
    let _ = fs::remove_file(path);
}

/// Repairs legacy multiline PEM private keys that were corrupted into hex strings when
/// older versions called `/usr/bin/security find-generic-password -w` on multiline secrets.
pub(crate) fn repair_legacy_security_hex_secret(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() >= 64
        && trimmed.len() % 2 == 0
        && trimmed.bytes().all(|b| b.is_ascii_hexdigit())
    {
        if let Ok(decoded) = hex::decode(trimmed) {
            if let Ok(utf8) = String::from_utf8(decoded) {
                if utf8.contains("-----BEGIN ") || utf8.contains('\n') {
                    return utf8;
                }
            }
        }
    }
    raw.to_string()
}

#[cfg(target_os = "macos")]
mod macos_keychain {
    //! Direct native `Security.framework` C FFI (`SecItemCopyMatching` / `SecItemAdd` / `SecItemUpdate` / `SecItemDelete`).
    //! Never spawns `/usr/bin/security`, completely eliminating `ps` / `KERN_PROCARGS2` `argv` secret leaks!
    use super::repair_legacy_security_hex_secret;
    use core::ffi::c_void;
    use std::ptr;

    const SERVICE: &str = "com.fastshell.workbench.desktop";
    const UTF8_ENCODING: u32 = 0x0800_0100; // kCFStringEncodingUTF8
    const ERR_SEC_SUCCESS: i32 = 0;
    const ERR_SEC_ITEM_NOT_FOUND: i32 = -25300;
    const ERR_SEC_DUPLICATE_ITEM: i32 = -25299;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        static kCFBooleanTrue: *const c_void;

        fn CFStringCreateWithBytes(
            alloc: *const c_void,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external_representation: u8,
        ) -> *const c_void;
        fn CFDataCreate(alloc: *const c_void, bytes: *const u8, length: isize) -> *const c_void;
        fn CFDataGetLength(the_data: *const c_void) -> isize;
        fn CFDataGetBytePtr(the_data: *const c_void) -> *const u8;
        fn CFDictionaryCreate(
            allocator: *const c_void,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> *const c_void;
        fn CFRelease(cf: *const c_void);
    }

    #[link(name = "Security", kind = "framework")]
    extern "C" {
        static kSecClass: *const c_void;
        static kSecClassGenericPassword: *const c_void;
        static kSecAttrService: *const c_void;
        static kSecAttrAccount: *const c_void;
        static kSecValueData: *const c_void;
        static kSecReturnData: *const c_void;
        static kSecMatchLimit: *const c_void;
        static kSecMatchLimitOne: *const c_void;

        fn SecItemAdd(attributes: *const c_void, result: *mut *const c_void) -> i32;
        fn SecItemCopyMatching(query: *const c_void, result: *mut *const c_void) -> i32;
        fn SecItemUpdate(query: *const c_void, attributes_to_update: *const c_void) -> i32;
        fn SecItemDelete(query: *const c_void) -> i32;
    }

    struct CfGuard(*const c_void);
    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    fn cf_string(s: &str) -> Result<CfGuard, String> {
        let p = unsafe {
            CFStringCreateWithBytes(
                ptr::null(),
                s.as_ptr(),
                s.len() as isize,
                UTF8_ENCODING,
                0,
            )
        };
        if p.is_null() {
            Err("CFStringCreateWithBytes failed".into())
        } else {
            Ok(CfGuard(p))
        }
    }

    fn cf_data(bytes: &[u8]) -> Result<CfGuard, String> {
        let p = unsafe { CFDataCreate(ptr::null(), bytes.as_ptr(), bytes.len() as isize) };
        if p.is_null() {
            Err("CFDataCreate failed".into())
        } else {
            Ok(CfGuard(p))
        }
    }

    fn cf_dict(keys: &[*const c_void], vals: &[*const c_void]) -> Result<CfGuard, String> {
        debug_assert_eq!(keys.len(), vals.len());
        let p = unsafe {
            CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr(),
                vals.as_ptr(),
                keys.len() as isize,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks,
            )
        };
        if p.is_null() {
            Err("CFDictionaryCreate failed".into())
        } else {
            Ok(CfGuard(p))
        }
    }

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let svc = cf_string(SERVICE)?;
        let acc = cf_string(account)?;
        let data = cf_data(secret.as_bytes())?;

        let add_keys = unsafe { [kSecClass, kSecAttrService, kSecAttrAccount, kSecValueData] };
        let add_vals = unsafe { [kSecClassGenericPassword, svc.0, acc.0, data.0] };
        let add_dict = cf_dict(&add_keys, &add_vals)?;

        let status = unsafe { SecItemAdd(add_dict.0, ptr::null_mut()) };
        if status == ERR_SEC_SUCCESS {
            return Ok(());
        }
        if status == ERR_SEC_DUPLICATE_ITEM {
            let q_keys = unsafe { [kSecClass, kSecAttrService, kSecAttrAccount] };
            let q_vals = unsafe { [kSecClassGenericPassword, svc.0, acc.0] };
            let q_dict = cf_dict(&q_keys, &q_vals)?;
            let u_keys = unsafe { [kSecValueData] };
            let u_vals = [data.0];
            let u_dict = cf_dict(&u_keys, &u_vals)?;
            let upd = unsafe { SecItemUpdate(q_dict.0, u_dict.0) };
            if upd == ERR_SEC_SUCCESS {
                return Ok(());
            }
            return Err(format!("macOS Keychain SecItemUpdate failed ({upd})"));
        }
        Err(format!("macOS Keychain SecItemAdd failed ({status})"))
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let svc = cf_string(SERVICE)?;
        let acc = cf_string(account)?;
        let keys = unsafe {
            [
                kSecClass,
                kSecAttrService,
                kSecAttrAccount,
                kSecReturnData,
                kSecMatchLimit,
            ]
        };
        let vals = unsafe {
            [
                kSecClassGenericPassword,
                svc.0,
                acc.0,
                kCFBooleanTrue,
                kSecMatchLimitOne,
            ]
        };
        let query = cf_dict(&keys, &vals)?;
        let mut out_ref: *const c_void = ptr::null();
        let status = unsafe { SecItemCopyMatching(query.0, &mut out_ref) };
        if status == ERR_SEC_ITEM_NOT_FOUND {
            return Ok(None);
        }
        if status != ERR_SEC_SUCCESS || out_ref.is_null() {
            return Err(format!("macOS Keychain SecItemCopyMatching failed ({status})"));
        }
        let _guard = CfGuard(out_ref);
        let bytes = unsafe {
            let len = CFDataGetLength(out_ref);
            let ptr_bytes = CFDataGetBytePtr(out_ref);
            if len <= 0 || ptr_bytes.is_null() {
                &[][..]
            } else {
                std::slice::from_raw_parts(ptr_bytes, len as usize)
            }
        };
        Ok(Some(String::from_utf8_lossy(bytes).into_owned()))
    }

    pub fn read_legacy_with_hex_repair(account: &str) -> Result<Option<String>, String> {
        Ok(read(account)?.map(|s| repair_legacy_security_hex_secret(&s)))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let svc = cf_string(SERVICE)?;
        let acc = cf_string(account)?;
        let keys = unsafe { [kSecClass, kSecAttrService, kSecAttrAccount] };
        let vals = unsafe { [kSecClassGenericPassword, svc.0, acc.0] };
        let query = cf_dict(&keys, &vals)?;
        let status = unsafe { SecItemDelete(query.0) };
        if status == ERR_SEC_SUCCESS || status == ERR_SEC_ITEM_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("macOS Keychain SecItemDelete failed ({status})"))
        }
    }
}

#[cfg(windows)]
mod win32_cred {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    const CRED_TYPE_GENERIC: u32 = 1;
    const CRED_PERSIST_LOCAL_MACHINE: u32 = 2;
    const ERROR_NOT_FOUND: u32 = 1168;

    #[repr(C)]
    struct FILETIME {
        dw_low_date_time: u32,
        dw_high_date_time: u32,
    }

    #[repr(C)]
    struct CREDENTIALW {
        flags: u32,
        cred_type: u32,
        target_name: *mut u16,
        comment: *mut u16,
        last_written: FILETIME,
        credential_blob_size: u32,
        credential_blob: *mut u8,
        persist: u32,
        attribute_count: u32,
        attributes: *mut core::ffi::c_void,
        target_alias: *mut u16,
        user_name: *mut u16,
    }

    #[link(name = "Advapi32")]
    extern "system" {
        fn CredWriteW(credential: *const CREDENTIALW, flags: u32) -> i32;
        fn CredReadW(target_name: *const u16, cred_type: u32, flags: u32, credential: *mut *mut CREDENTIALW) -> i32;
        fn CredDeleteW(target_name: *const u16, cred_type: u32, flags: u32) -> i32;
        fn CredFree(buffer: *mut core::ffi::c_void);
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn GetLastError() -> u32;
    }

    fn target_wide(account: &str) -> Vec<u16> {
        let name = format!("FastShell/{account}");
        OsStr::new(&name).encode_wide().chain(std::iter::once(0)).collect()
    }

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let mut target = target_wide(account);
        let mut user: Vec<u16> = OsStr::new(account).encode_wide().chain(std::iter::once(0)).collect();
        let mut blob = secret.as_bytes().to_vec();
        let cred = CREDENTIALW {
            flags: 0,
            cred_type: CRED_TYPE_GENERIC,
            target_name: target.as_mut_ptr(),
            comment: ptr::null_mut(),
            last_written: FILETIME {
                dw_low_date_time: 0,
                dw_high_date_time: 0,
            },
            credential_blob_size: blob.len() as u32,
            credential_blob: blob.as_mut_ptr(),
            persist: CRED_PERSIST_LOCAL_MACHINE,
            attribute_count: 0,
            attributes: ptr::null_mut(),
            target_alias: ptr::null_mut(),
            user_name: user.as_mut_ptr(),
        };
        // SAFETY: All pointers in `cred` reference live stack buffers valid for the duration of `CredWriteW`.
        let ok = unsafe { CredWriteW(&cred, 0) };
        if ok != 0 {
            Ok(())
        } else {
            let code = unsafe { GetLastError() };
            Err(format!("Windows Credential Manager write failed ({code})"))
        }
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let target = target_wide(account);
        let mut pcred: *mut CREDENTIALW = ptr::null_mut();
        // SAFETY: `target` is NUL-terminated UTF-16 and `pcred` receives an OS-allocated CREDENTIALW freed via `CredFree`.
        let ok = unsafe { CredReadW(target.as_ptr(), CRED_TYPE_GENERIC, 0, &mut pcred) };
        if ok == 0 {
            let code = unsafe { GetLastError() };
            if code == ERROR_NOT_FOUND {
                return Ok(None);
            }
            return Err(format!("Windows Credential Manager read failed ({code})"));
        }
        let result = unsafe {
            let cred = &*pcred;
            let bytes = if cred.credential_blob.is_null() || cred.credential_blob_size == 0 {
                &[][..]
            } else {
                std::slice::from_raw_parts(cred.credential_blob, cred.credential_blob_size as usize)
            };
            let text = String::from_utf8_lossy(bytes).into_owned();
            CredFree(pcred.cast());
            text
        };
        Ok(Some(result))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let target = target_wide(account);
        // SAFETY: `target` is NUL-terminated UTF-16.
        let ok = unsafe { CredDeleteW(target.as_ptr(), CRED_TYPE_GENERIC, 0) };
        if ok != 0 {
            return Ok(());
        }
        let code = unsafe { GetLastError() };
        if code == ERROR_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("Windows Credential Manager delete failed ({code})"))
        }
    }
}

/// Parses an OpenSSH `~/.ssh/config` text into `ConnectionProfile` entries.
pub fn parse_openssh_config(content: &str) -> Vec<ConnectionProfile> {
    #[derive(Default)]
    struct RawHost {
        aliases: Vec<String>,
        hostname: Option<String>,
        user: Option<String>,
        port: Option<u16>,
        identity_file: Option<String>,
        proxy_jump: Option<String>,
    }

    let mut blocks: Vec<RawHost> = Vec::new();
    let mut current: Option<RawHost> = None;

    for raw_line in content.lines() {
        let trimmed = raw_line.split('#').next().unwrap_or("").trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.splitn(2, |c: char| c.is_whitespace() || c == '=');
        let Some(key) = parts.next().map(|s| s.trim().to_ascii_lowercase()) else {
            continue;
        };
        let Some(val) = parts.next().map(|s| s.trim().trim_matches('"').to_string()) else {
            continue;
        };
        if val.is_empty() {
            continue;
        }
        if key == "host" {
            if let Some(prev) = current.take() {
                blocks.push(prev);
            }
            let aliases: Vec<String> = val
                .split_whitespace()
                .filter(|a| !a.contains('*') && !a.contains('?') && !a.starts_with('!'))
                .map(|s| s.to_string())
                .collect();
            if !aliases.is_empty() {
                current = Some(RawHost {
                    aliases,
                    ..Default::default()
                });
            }
        } else if let Some(cur) = current.as_mut() {
            match key.as_str() {
                "hostname" => cur.hostname = Some(val),
                "user" => cur.user = Some(val),
                "port" => cur.port = val.parse::<u16>().ok(),
                "identityfile" => cur.identity_file = Some(expand_tilde(&val)),
                "proxyjump" => cur.proxy_jump = Some(val),
                _ => {}
            }
        }
    }
    if let Some(prev) = current {
        blocks.push(prev);
    }

    let mut by_alias: BTreeMap<String, usize> = BTreeMap::new();
    for (idx, b) in blocks.iter().enumerate() {
        for a in &b.aliases {
            by_alias.insert(a.clone(), idx);
        }
    }

    let default_user = std::env::var("USERNAME")
        .or_else(|_| std::env::var("USER"))
        .unwrap_or_else(|_| "root".to_string());

    let mut out = Vec::new();
    for b in &blocks {
        for alias in &b.aliases {
            let host = b.hostname.clone().unwrap_or_else(|| alias.clone());
            let port = b.port.unwrap_or(22);
            let user = b.user.clone().unwrap_or_else(|| default_user.clone());
            let (auth_mode, key_path) = if let Some(ref kf) = b.identity_file {
                ("privateKey".to_string(), kf.clone())
            } else {
                ("password".to_string(), String::new())
            };

            let mut hops = Vec::new();
            if let Some(ref pj) = b.proxy_jump {
                for jump_spec in pj.split(',').take(2) {
                    let jump_spec = jump_spec.trim();
                    if jump_spec.is_empty() || jump_spec.eq_ignore_ascii_case("none") {
                        continue;
                    }
                    if let Some(&j_idx) = by_alias.get(jump_spec) {
                        let jb = &blocks[j_idx];
                        let j_host = jb.hostname.clone().unwrap_or_else(|| jump_spec.to_string());
                        let j_port = jb.port.unwrap_or(22);
                        let j_user = jb.user.clone().unwrap_or_else(|| default_user.clone());
                        let (j_auth, j_key) = if let Some(ref jkf) = jb.identity_file {
                            ("privateKey".to_string(), jkf.clone())
                        } else {
                            ("agent".to_string(), String::new())
                        };
                        hops.push(SshHopConfig {
                            host: j_host,
                            port: j_port,
                            user: j_user,
                            auth_type: j_auth,
                            private_key_path: j_key,
                            agent_path: String::new(),
                            secret_id: String::new(),
                        });
                    } else {
                        let (j_user, host_port) = jump_spec
                            .split_once('@')
                            .map(|(u, hp)| (u.to_string(), hp))
                            .unwrap_or_else(|| (default_user.clone(), jump_spec));
                        let (j_host, j_port) = host_port
                            .rsplit_once(':')
                            .and_then(|(h, p)| p.parse::<u16>().ok().map(|port| (h.to_string(), port)))
                            .unwrap_or_else(|| (host_port.to_string(), 22));
                        hops.push(SshHopConfig {
                            host: j_host,
                            port: j_port,
                            user: j_user,
                            auth_type: "agent".to_string(),
                            private_key_path: String::new(),
                            agent_path: String::new(),
                            secret_id: String::new(),
                        });
                    }
                }
            }

            out.push(ConnectionProfile {
                id: format!("ssh-import-{}", sanitize_id(alias)),
                name: alias.clone(),
                group: "SSH Config".to_string(),
                group_id: None,
                icon: "terminal".to_string(),
                kind: "ssh".to_string(),
                engine: String::new(),
                host,
                port,
                user,
                database: String::new(),
                file_path: key_path,
                tls_mode: "automatic".to_string(),
                ca_pem: String::new(),
                ssh_tunnel_profile_id: String::new(),
                ssh_hops: hops,
                auth_mode,
                options: BTreeMap::new(),
                pinned: false,
                tags: Vec::new(),
                updated_at: now_epoch_secs(),
            });
        }
    }
    out
}

/// Reads a UTF-8 (with or without BOM), UTF-16LE, or UTF-16BE text file cleanly.
pub fn read_import_file_lossless(path: &Path) -> Result<String, String> {
    let bytes = fs::read(path).map_err(|e| format!("Cannot read {}: {e}", path.display()))?;
    if bytes.len() > 8 * 1024 * 1024 {
        return Err("Import file exceeds 8 MiB safety limit".into());
    }
    if bytes.starts_with(&[0xFF, 0xFE]) {
        let (cow, _, had_errors) = encoding_rs::UTF_16LE.decode(&bytes[2..]);
        if had_errors {
            return Err("Invalid UTF-16LE encoding in import file".into());
        }
        return Ok(cow.into_owned());
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        let (cow, _, had_errors) = encoding_rs::UTF_16BE.decode(&bytes[2..]);
        if had_errors {
            return Err("Invalid UTF-16BE encoding in import file".into());
        }
        return Ok(cow.into_owned());
    }
    let slice = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(&bytes);
    String::from_utf8(slice.to_vec())
        .map_err(|e| format!("Import file is not valid UTF-8 or UTF-16: {e}"))
}

fn normalize_ncx_key(raw: &str) -> String {
    let local = raw.rsplit(':').next().unwrap_or(raw);
    local
        .chars()
        .filter(|c| !matches!(*c, '_' | '-' | '.'))
        .flat_map(|c| c.to_lowercase())
        .collect()
}

fn is_ncx_truthy(val: &str) -> bool {
    !matches!(
        val.trim().to_ascii_lowercase().as_str(),
        "" | "false" | "0" | "no" | "off" | "disabled"
    )
}

/// Parses a Navicat `.ncx` XML export into `(ConnectionProfile, Option<String>)` pairs,
/// preserving & resolving SSH tunnel settings (matching an existing SSH profile or synthesizing
/// a companion SSH jump profile before the database profile) and supporting all SQL/Redis `ConnType`s.
pub fn parse_navicat_ncx_entries_with_existing(
    xml_text: &str,
    existing_profiles: &[ConnectionProfile],
) -> Result<Vec<(ConnectionProfile, Option<String>)>, String> {
    let lower_probe = xml_text.to_ascii_lowercase();
    if lower_probe.contains("<!doctype") || lower_probe.contains("<!entity") {
        return Err("Navicat NCX must not contain DTD or ENTITY declarations".into());
    }
    let doc = roxmltree::Document::parse(xml_text).map_err(|e| format!("Invalid NCX XML: {e}"))?;
    let mut out: Vec<(ConnectionProfile, Option<String>)> = Vec::new();
    let mut known_ssh: Vec<(String, u16, String, String)> = existing_profiles
        .iter()
        .filter(|p| p.kind == "ssh" && !p.host.trim().is_empty())
        .map(|p| {
            (
                p.host.trim().to_ascii_lowercase(),
                if p.port == 0 { 22 } else { p.port },
                p.user.trim().to_string(),
                p.id.clone(),
            )
        })
        .collect();

    for (idx, node) in doc
        .descendants()
        .filter(|n| n.tag_name().name().eq_ignore_ascii_case("Connection"))
        .enumerate()
    {
        let mut fields: BTreeMap<String, String> = BTreeMap::new();
        for attr in node.attributes() {
            let k = normalize_ncx_key(attr.name());
            if !k.is_empty() {
                fields.insert(k, attr.value().trim().to_string());
            }
        }
        for child in node.children().filter(|c| c.is_element()) {
            let k = normalize_ncx_key(child.tag_name().name());
            if !k.is_empty() && !fields.contains_key(&k) {
                if let Some(txt) = child.text() {
                    let t = txt.trim();
                    if !t.is_empty() {
                        fields.insert(k, t.to_string());
                    }
                }
            }
        }

        let get_f = |keys: &[&str]| -> String {
            for k in keys {
                if let Some(v) = fields.get(*k) {
                    if !v.is_empty() {
                        return v.clone();
                    }
                }
            }
            String::new()
        };

        let mut name = get_f(&["connectionname", "name"]);
        if name.is_empty() {
            let fallback_h = get_f(&["host", "databasefilename", "databasefile"]);
            if fallback_h.is_empty() {
                continue;
            }
            name = format!("Navicat {}", idx + 1);
        }

        let conn_type = get_f(&["conntype"]).to_ascii_uppercase();
        let (kind, engine, default_port) = match conn_type.as_str() {
            "MYSQL" | "" => ("database", "mysql", 3306u16),
            "MARIADB" => ("database", "mariadb", 3306),
            "PGSQL" | "POSTGRESQL" | "POSTGRES" => ("database", "postgres", 5432),
            "SQLITE" | "SQLITE3" => ("database", "sqlite", 0),
            "MSSQL" | "SQLSERVER" | "SQL SERVER" => ("database", "sqlserver", 1433),
            "ORACLE" | "ORA" => ("database", "oracle", 1521),
            "DM" | "DAMENG" => ("database", "dm", 5236),
            "KINGBASE" | "KINGBASEES" => ("database", "kingbase", 54321),
            "CLICKHOUSE" => ("database", "clickhouse", 8123),
            "REDIS" => ("redis", "", 6379),
            _ => ("database", "mysql", 3306),
        };

        let mut host = get_f(&["host"]);
        let mut raw_port = get_f(&["port"]);
        if engine == "sqlserver" {
            if !host.contains(':') {
                if let Some((h_part, p_part)) = host.split_once(',') {
                    let hp = h_part.trim().to_string();
                    let pp = p_part.trim().to_string();
                    host = hp;
                    if raw_port.is_empty() && !pp.is_empty() {
                        raw_port = pp;
                    }
                }
            }
            if let Some((h_part, _inst)) = host.split_once('\\') {
                host = h_part.trim().to_string();
            }
        }
        if host.is_empty() && engine != "sqlite" {
            host = "127.0.0.1".to_string();
        }
        let port = raw_port
            .parse::<u16>()
            .ok()
            .filter(|&p| p > 0 || engine == "sqlite")
            .unwrap_or(default_port);

        let mut user = get_f(&["username", "user"]);
        if user.is_empty() && engine == "sqlserver" {
            user = "sa".to_string();
        }

        let file_path = expand_tilde(&get_f(&[
            "databasefilename",
            "databasefile",
            "databasefilepath",
            "databasepath",
            "sqlitefile",
            "sqlitefilepath",
            "filepath",
        ]));
        let database = if engine == "oracle" {
            let ora = get_f(&[
                "servicename",
                "sid",
                "database",
                "databasename",
                "initialdatabase",
            ]);
            if ora.is_empty() {
                "ORCL".to_string()
            } else {
                ora
            }
        } else {
            get_f(&[
                "database",
                "databasename",
                "initialdatabase",
                "defaultdatabase",
                "dbname",
                "initialcatalog",
            ])
        };

        let tls_mode = if engine != "sqlite" && is_ncx_truthy(&get_f(&["ssl", "usessl", "sslenabled"])) {
            "verify".to_string()
        } else {
            "automatic".to_string()
        };

        let cipher_hex = {
            let c = get_f(&["encryptedpassword", "password"]);
            (!c.is_empty()).then_some(c)
        };

        let mut options = BTreeMap::new();
        if cipher_hex.is_some() {
            options.insert("ncxHasPassword".into(), "true".into());
        }

        // Parse Navicat SSH tunnel attributes/tags
        let ssh_toggle_raw = fields
            .get("ssh")
            .or_else(|| fields.get("usessh"))
            .or_else(|| fields.get("sshenabled"))
            .or_else(|| fields.get("sshtunnel"));
        let ssh_host = get_f(&["sshhost", "sshhostname"]);
        let ssh_enabled = match ssh_toggle_raw {
            Some(v) => is_ncx_truthy(v) && !ssh_host.is_empty(),
            None => !ssh_host.is_empty(),
        };

        let mut ssh_tunnel_profile_id = String::new();
        if ssh_enabled && engine != "sqlite" {
            let ssh_port = get_f(&["sshport"])
                .parse::<u16>()
                .ok()
                .filter(|&p| p > 0)
                .unwrap_or(22);
            let ssh_user = {
                let u = get_f(&["sshusername", "sshuser"]);
                if u.is_empty() {
                    "root".to_string()
                } else {
                    u
                }
            };
            let ssh_key = expand_tilde(&get_f(&[
                "sshprivatekey",
                "sshprivatekeyfile",
                "sshprivatekeypath",
            ]));
            let ssh_auth_raw = get_f(&[
                "sshauthenmethod",
                "sshauthmethod",
                "sshauthtype",
                "sshauthentication",
            ])
            .to_ascii_lowercase();
            let ssh_cipher = {
                let c = get_f(&["sshencryptedpassword", "sshpassword"]);
                (!c.is_empty()).then_some(c)
            };

            options.insert("ncxSshHost".into(), ssh_host.clone());
            options.insert("ncxSshPort".into(), ssh_port.to_string());
            options.insert("ncxSshUser".into(), ssh_user.clone());

            let host_lower = ssh_host.to_ascii_lowercase();
            if let Some((_, _, _, existing_id)) = known_ssh
                .iter()
                .find(|(h, p, u, _)| h == &host_lower && *p == ssh_port && u == &ssh_user)
            {
                ssh_tunnel_profile_id = existing_id.clone();
            } else {
                let jump_id = format!(
                    "ncx-ssh-{}",
                    sanitize_id(&format!("{ssh_user}-{host_lower}-{ssh_port}"))
                );
                let prefers_key =
                    !ssh_key.is_empty() || ssh_auth_raw.contains("key") || ssh_auth_raw == "1";
                let jump_auth = if prefers_key {
                    if !ssh_key.is_empty() {
                        "privateKey"
                    } else if ssh_cipher.is_some() {
                        "password"
                    } else {
                        "agent"
                    }
                } else {
                    "password"
                };
                let mut jump_opts = BTreeMap::new();
                if ssh_cipher.is_some() {
                    jump_opts.insert("ncxHasPassword".into(), "true".into());
                }
                let jump_profile = ConnectionProfile {
                    id: jump_id.clone(),
                    name: format!("{ssh_host} (Navicat SSH)"),
                    group: "Navicat".to_string(),
                    group_id: None,
                    icon: "bastion".to_string(),
                    kind: "ssh".to_string(),
                    engine: String::new(),
                    host: ssh_host.clone(),
                    port: ssh_port,
                    user: ssh_user.clone(),
                    database: String::new(),
                    file_path: ssh_key,
                    tls_mode: "automatic".to_string(),
                    ca_pem: String::new(),
                    ssh_tunnel_profile_id: String::new(),
                    ssh_hops: Vec::new(),
                    auth_mode: jump_auth.to_string(),
                    options: jump_opts,
                    pinned: false,
                    tags: Vec::new(),
                    updated_at: now_epoch_secs(),
                };
                known_ssh.push((host_lower, ssh_port, ssh_user, jump_id.clone()));
                out.push((jump_profile, ssh_cipher));
                ssh_tunnel_profile_id = jump_id;
            }
        }

        let id_tag = if engine.is_empty() { kind } else { engine };
        out.push((
            ConnectionProfile {
                id: format!("ncx-{}-{}", id_tag, sanitize_id(&name)),
                name,
                group: "Navicat".to_string(),
                group_id: None,
                icon: if kind == "redis" {
                    "layers".to_string()
                } else {
                    "database".to_string()
                },
                kind: kind.to_string(),
                engine: engine.to_string(),
                host,
                port,
                user,
                database,
                file_path: if engine == "sqlite" && file_path.is_empty() {
                    get_f(&["database", "databasename"])
                } else {
                    file_path
                },
                tls_mode,
                ca_pem: String::new(),
                ssh_tunnel_profile_id,
                ssh_hops: Vec::new(),
                auth_mode: "password".to_string(),
                options,
                pinned: false,
                tags: Vec::new(),
                updated_at: now_epoch_secs(),
            },
            cipher_hex,
        ));
    }
    Ok(out)
}

/// Parses a Navicat `.ncx` XML export into `(ConnectionProfile, Option<String>)` pairs
/// (the optional second item is the raw hex ciphertext when `Password` / `EncryptedPassword` is present).
#[allow(dead_code)]
pub fn parse_navicat_ncx_entries(
    xml_text: &str,
) -> Result<Vec<(ConnectionProfile, Option<String>)>, String> {
    parse_navicat_ncx_entries_with_existing(xml_text, &[])
}

#[allow(dead_code)]
pub fn parse_navicat_ncx(xml_text: &str) -> Result<Vec<ConnectionProfile>, String> {
    Ok(parse_navicat_ncx_entries(xml_text)?
        .into_iter()
        .map(|(p, _)| p)
        .collect())
}

fn expand_tilde(path: &str) -> String {
    if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
            return PathBuf::from(home).join(rest).to_string_lossy().into_owned();
        }
    }
    path.to_string()
}

fn sanitize_id(raw: &str) -> String {
    raw.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn aes_gcm_envelope_enforces_profile_id_aad_and_supports_large_multiline_keys() {
        let mk = [0x42u8; 32];
        let large_pem = format!(
            "-----BEGIN OPENSSH PRIVATE KEY-----\n{}\n-----END OPENSSH PRIVATE KEY-----\n",
            "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n".repeat(70)
        );
        assert!(large_pem.len() > 4096);

        let env = encrypt_vault_envelope(&mk, "profile:prod-db-1:password", large_pem.as_bytes())
            .expect("encrypt large multiline secret");
        assert!(env.starts_with("FSV1:"));
        assert!(!env.contains("BEGIN OPENSSH PRIVATE KEY"));

        let roundtrip =
            decrypt_vault_envelope(&mk, "profile:prod-db-1:password", &env).expect("decrypt");
        assert_eq!(String::from_utf8(roundtrip).unwrap(), large_pem);

        // Redirecting ciphertext to a different Profile ID MUST fail GCM AAD authentication!
        let swapped = decrypt_vault_envelope(&mk, "profile:dev-db-2:password", &env);
        assert!(swapped.is_err());
    }

    #[test]
    fn repairs_legacy_macos_security_hex_encoded_multiline_pem() {
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjE=\n-----END OPENSSH PRIVATE KEY-----\n";
        let corrupted_hex = hex::encode(pem.as_bytes());
        let repaired = repair_legacy_security_hex_secret(&corrupted_hex);
        assert_eq!(repaired, pem);

        // Normal hex-looking short token without PEM/newline stays untouched
        let plain_token = "deadbeefcafebabe0123456789abcdef0123456789abcdef0123456789abcdef";
        assert_eq!(repair_legacy_security_hex_secret(plain_token), plain_token);
    }
}
