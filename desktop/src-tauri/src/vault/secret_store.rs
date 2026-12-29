//! Cross-Platform Encrypted Credential Vault (`SecretVault`).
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

use super::app_data_root;
pub use super::config_importers::{
    parse_navicat_ncx, parse_navicat_ncx_entries, parse_navicat_ncx_entries_with_existing,
    parse_openssh_config, read_import_file_lossless,
};
#[cfg(target_os = "macos")]
use super::os_keychain::macos_keychain;
#[cfg(windows)]
use super::os_keychain::win32_cred;
use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Key, Nonce,
};
use base64::Engine as _;
use sha2::{Digest, Sha256};
use ssh_key::{getrandom::SysRng, rand_core::TryRng};
use std::collections::HashMap;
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
