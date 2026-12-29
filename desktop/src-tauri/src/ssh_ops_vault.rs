//! Managed SSH Key Vault (`ssh_ops_vault.rs`):
//! - Generates Ed25519 / RSA (2048/3072/4096) / ECDSA P-256/P-384 SSH keypairs in pure Rust
//! - Imports OpenSSH, PEM (PKCS#1, PKCS#8, Encrypted PKCS#8, SEC1 EC, Encrypted PEM),
//!   and PuTTY `.ppk` v2 & v3 private keys, converting all formats into standard OpenSSH private keys
//! - Persists public keys & metadata in SQLite `kv` (`ssh_key_vault`), writes private keys to
//!   `<app_data_root>/keys/<id>.key` (`0600` permissions), and backs up private key material in `SecretVault`.

use crate::vault::{SecretVault, WorkbenchStore};
use serde::{Deserialize, Serialize};
use ssh_key::{
    getrandom::SysRng,
    private::{KeypairData, RsaKeypair},
    rand_core::UnwrapErr,
    Algorithm, EcdsaCurve, HashAlg, LineEnding, PrivateKey,
};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

pub const SSH_KEY_VAULT_KV_KEY: &str = "ssh_key_vault";
pub const VAULT_SSH_KEY_URI_PREFIX: &str = "vault://ssh_key_vault/";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshVaultKeyItem {
    pub id: String,
    pub name: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub public_key: String,
    pub private_key_path: String,
    pub created_at: u64,
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn next_vault_key_id() -> String {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    format!("sshkey-{ms:x}-{n:x}")
}

pub fn keys_dir(store: &WorkbenchStore) -> PathBuf {
    store.root_dir().join("keys")
}

pub fn vault_ssh_key_uri(id: &str) -> String {
    format!("{VAULT_SSH_KEY_URI_PREFIX}{}", id.trim())
}

fn extract_managed_key_id_from_ref(raw_path_or_uri: &str) -> Option<String> {
    let trimmed = raw_path_or_uri.trim();
    if let Some(id) = trimmed.strip_prefix(VAULT_SSH_KEY_URI_PREFIX) {
        let clean = id.trim();
        if !clean.is_empty() {
            return Some(clean.to_string());
        }
    }
    let p = Path::new(trimmed);
    let stem = p.file_stem()?.to_str()?.trim();
    let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("");
    let parent_name = p
        .parent()
        .and_then(| d| d.file_name())
        .and_then(|n| n.to_str())
        .unwrap_or("");
    if ext.eq_ignore_ascii_case("key") && parent_name == "keys" && stem.starts_with("sshkey-") {
        return Some(stem.to_string());
    }
    None
}

/// Resolves private key bytes from either an encrypted `SecretVault` URI (`vault://ssh_key_vault/<id>`),
/// a legacy `<app_data_root>/keys/<id>.key` managed file (auto-migrating it into `SecretVault` and deleting
/// the plaintext file on disk), or a user-selected external private key file path (`~/.ssh/id_ed25519`, `.ppk`, etc.).
pub(crate) fn load_private_key_bytes_from_path_or_vault(path_or_uri: &str) -> Result<Vec<u8>, String> {
    let trimmed = path_or_uri.trim();
    if trimmed.is_empty() {
        return Err("Private key path is empty".into());
    }
    if let Some(managed_id) = extract_managed_key_id_from_ref(trimmed) {
        let vault_acc = format!("ssh_key_vault:{managed_id}:private_key");
        if let Ok(Some(pem)) = SecretVault::get(&vault_acc) {
            if !pem.trim().is_empty() {
                // Clean up any leftover legacy plaintext `.key` file on disk
                if !trimmed.starts_with(VAULT_SSH_KEY_URI_PREFIX) {
                    let legacy_path = PathBuf::from(trimmed);
                    if legacy_path.is_file() {
                        let _ = fs::remove_file(&legacy_path);
                    }
                }
                return Ok(pem.into_bytes());
            }
        }
        // Migrate legacy plaintext `.key` file on disk into encrypted `SecretVault`
        if !trimmed.starts_with(VAULT_SSH_KEY_URI_PREFIX) {
            let legacy_path = PathBuf::from(trimmed);
            if legacy_path.is_file() {
                let bytes = fs::read(&legacy_path)
                    .map_err(|e| format!("Cannot read legacy managed key '{}': {e}", legacy_path.display()))?;
                if let Ok(pem_str) = std::str::from_utf8(&bytes) {
                    if SecretVault::set(&vault_acc, pem_str).is_ok() {
                        let _ = fs::remove_file(&legacy_path);
                    }
                }
                return Ok(bytes);
            }
        }
        return Err(format!("Managed SSH key '{managed_id}' not found in encrypted SecretVault"));
    }

    let expanded = expand_path_tilde(trimmed);
    fs::read(&expanded).map_err(|e| format!("Cannot read private key file '{}': {e}", expanded.display()))
}

fn load_vault_items(store: &WorkbenchStore) -> Result<Vec<SshVaultKeyItem>, String> {
    match store.kv_get(SSH_KEY_VAULT_KV_KEY)? {
        Some(json_str) if !json_str.trim().is_empty() => serde_json::from_str(&json_str)
            .map_err(|e| format!("Corrupted ssh_key_vault metadata: {e}")),
        _ => Ok(Vec::new()),
    }
}

fn save_vault_items(store: &WorkbenchStore, items: &[SshVaultKeyItem]) -> Result<(), String> {
    let json_str = serde_json::to_string(items).map_err(|e| e.to_string())?;
    store.kv_set(SSH_KEY_VAULT_KV_KEY, &json_str)
}

pub fn vault_list_keys(store: &WorkbenchStore) -> Result<Vec<SshVaultKeyItem>, String> {
    let mut items = load_vault_items(store)?;
    let kdir = keys_dir(store);
    let mut updated = false;
    for item in &mut items {
        let vault_acc = format!("ssh_key_vault:{}:private_key", item.id);
        let expected_legacy = kdir.join(format!("{}.key", item.id));
        let cur_path = PathBuf::from(&item.private_key_path);

        // Migrate any legacy plaintext `.key` file on disk into encrypted `SecretVault` and delete the plaintext file.
        let has_in_vault = SecretVault::get(&vault_acc)
            .ok()
            .flatten()
            .is_some_and(|s| !s.trim().is_empty());
        if !has_in_vault {
            let legacy_candidate = if !item.private_key_path.starts_with(VAULT_SSH_KEY_URI_PREFIX)
                && cur_path.is_file()
            {
                Some(cur_path.clone())
            } else if expected_legacy.is_file() {
                Some(expected_legacy.clone())
            } else {
                None
            };
            if let Some(lp) = legacy_candidate {
                if let Ok(pem) = fs::read_to_string(&lp) {
                    if !pem.trim().is_empty() && SecretVault::set(&vault_acc, &pem).is_ok() {
                        let _ = fs::remove_file(&lp);
                    }
                }
            }
        } else {
            if !item.private_key_path.starts_with(VAULT_SSH_KEY_URI_PREFIX) && cur_path.is_file() {
                let _ = fs::remove_file(&cur_path);
            }
            if expected_legacy.is_file() {
                let _ = fs::remove_file(&expected_legacy);
            }
        }

        let target_uri = vault_ssh_key_uri(&item.id);
        if item.private_key_path != target_uri
            && SecretVault::get(&vault_acc)
                .ok()
                .flatten()
                .is_some_and(|s| !s.trim().is_empty())
        {
            item.private_key_path = target_uri;
            updated = true;
        }
    }
    if updated {
        let _ = save_vault_items(store, &items);
    }
    Ok(items)
}

pub fn vault_delete_key(store: &WorkbenchStore, id: &str) -> Result<(), String> {
    let trimmed = id.trim();
    if trimmed.is_empty() {
        return Err("Key ID is required".into());
    }
    let mut items = load_vault_items(store)?;
    if let Some(pos) = items.iter().position(|k| k.id == trimmed) {
        let removed = items.remove(pos);
        if !removed.private_key_path.is_empty()
            && !removed.private_key_path.starts_with(VAULT_SSH_KEY_URI_PREFIX)
        {
            let _ = fs::remove_file(&removed.private_key_path);
        }
    }
    let fallback_file = keys_dir(store).join(format!("{trimmed}.key"));
    let _ = fs::remove_file(fallback_file);
    let _ = SecretVault::delete(&format!("ssh_key_vault:{trimmed}:private_key"));
    save_vault_items(store, &items)
}

fn format_algorithm_label(key: &PrivateKey) -> String {
    match key.algorithm() {
        Algorithm::Ed25519 => "ed25519".into(),
        Algorithm::Rsa { .. } => {
            if let KeypairData::Rsa(ref kp) = key.key_data() {
                let bits = kp.public().n().as_positive_bytes().unwrap_or(&[]).len() * 8;
                if bits >= 4000 {
                    return "rsa-4096".into();
                } else if bits <= 2056 {
                    return "rsa-2048".into();
                } else if (3000..4000).contains(&bits) {
                    return "rsa-3072".into();
                }
            }
            "rsa".into()
        }
        Algorithm::Ecdsa { curve } => match curve {
            EcdsaCurve::NistP256 => "ecdsa-p256".into(),
            EcdsaCurve::NistP384 => "ecdsa-p384".into(),
            EcdsaCurve::NistP521 => "ecdsa-p521".into(),
        },
        other => other.to_string(),
    }
}

fn persist_private_key_into_vault(
    store: &WorkbenchStore,
    name: &str,
    mut unencrypted_key: PrivateKey,
    encrypt_passphrase: Option<&str>,
) -> Result<SshVaultKeyItem, String> {
    let clean_name = if name.trim().is_empty() {
        "FastShell SSH Key"
    } else {
        name.trim()
    };
    unencrypted_key.set_comment(clean_name);

    let pub_openssh = unencrypted_key
        .public_key()
        .to_openssh()
        .map_err(|e| format!("Failed to encode OpenSSH public key: {e}"))?;
    let fingerprint = unencrypted_key.fingerprint(HashAlg::Sha256).to_string();
    let algo_label = format_algorithm_label(&unencrypted_key);

    let key_to_serialize = match encrypt_passphrase.filter(|s| !s.is_empty()) {
        Some(pw) => unencrypted_key
            .encrypt(&mut SysRng, pw.as_bytes())
            .map_err(|e| format!("Failed to encrypt OpenSSH private key: {e}"))?,
        None => unencrypted_key,
    };

    let openssh_pem = key_to_serialize
        .to_openssh(LineEnding::LF)
        .map_err(|e| format!("Failed to serialize OpenSSH private key: {e}"))?;

    let id = next_vault_key_id();
    SecretVault::set(
        &format!("ssh_key_vault:{id}:private_key"),
        openssh_pem.as_str(),
    )?;
    let vault_uri = vault_ssh_key_uri(&id);

    let item = SshVaultKeyItem {
        id,
        name: clean_name.to_string(),
        algorithm: algo_label,
        fingerprint,
        public_key: pub_openssh,
        private_key_path: vault_uri,
        created_at: now_secs(),
    };

    let mut items = load_vault_items(store)?;
    items.push(item.clone());
    save_vault_items(store, &items)?;
    Ok(item)
}

pub async fn vault_generate_key(
    store: std::sync::Arc<WorkbenchStore>,
    name: String,
    algorithm: String,
    passphrase: Option<String>,
    bits: Option<usize>,
) -> Result<SshVaultKeyItem, String> {
    tokio::task::spawn_blocking(move || {
        let mut rng = UnwrapErr(SysRng);
        let algo_norm = algorithm.trim().to_ascii_lowercase();
        let priv_key = match algo_norm.as_str() {
            "ed25519" | "ssh-ed25519" | "" => PrivateKey::random(&mut rng, Algorithm::Ed25519)
                .map_err(|e| format!("Ed25519 key generation failed: {e}"))?,
            "rsa" | "ssh-rsa" => {
                let target_bits = match bits {
                    Some(2048) => 2048,
                    Some(4096) => 4096,
                    Some(3072) | None => 3072,
                    Some(other_bits) => {
                        return Err(format!(
                            "Unsupported RSA key size {other_bits} (supported: 2048, 3072, 4096)"
                        ));
                    }
                };
                let kp = RsaKeypair::random(&mut rng, target_bits)
                    .map_err(|e| format!("RSA-{target_bits} key generation failed: {e}"))?;
                PrivateKey::new(KeypairData::Rsa(kp), name.trim())
                    .map_err(|e| format!("RSA key assembly failed: {e}"))?
            }
            "rsa-3072" | "rsa3072" | "ssh-rsa-3072" => {
                let kp = RsaKeypair::random(&mut rng, 3072)
                    .map_err(|e| format!("RSA-3072 key generation failed: {e}"))?;
                PrivateKey::new(KeypairData::Rsa(kp), name.trim())
                    .map_err(|e| format!("RSA key assembly failed: {e}"))?
            }
            "rsa-2048" | "rsa2048" | "ssh-rsa-2048" => {
                let kp = RsaKeypair::random(&mut rng, 2048)
                    .map_err(|e| format!("RSA-2048 key generation failed: {e}"))?;
                PrivateKey::new(KeypairData::Rsa(kp), name.trim())
                    .map_err(|e| format!("RSA key assembly failed: {e}"))?
            }
            "rsa-4096" | "rsa4096" | "ssh-rsa-4096" => {
                let kp = RsaKeypair::random(&mut rng, 4096)
                    .map_err(|e| format!("RSA-4096 key generation failed: {e}"))?;
                PrivateKey::new(KeypairData::Rsa(kp), name.trim())
                    .map_err(|e| format!("RSA key assembly failed: {e}"))?
            }
            "ecdsa" | "ecdsa-p256" | "ecdsap256" | "nistp256" => PrivateKey::random(
                &mut rng,
                Algorithm::Ecdsa {
                    curve: EcdsaCurve::NistP256,
                },
            )
            .map_err(|e| format!("ECDSA-P256 key generation failed: {e}"))?,
            "ecdsa-p384" | "ecdsap384" | "nistp384" => PrivateKey::random(
                &mut rng,
                Algorithm::Ecdsa {
                    curve: EcdsaCurve::NistP384,
                },
            )
            .map_err(|e| format!("ECDSA-P384 key generation failed: {e}"))?,
            other => {
                return Err(format!(
                    "Unsupported SSH key algorithm '{other}' (supported: ed25519, rsa, rsa-2048, rsa-3072, rsa-4096, rsa4096, ecdsa-p256, ecdsa-p384)"
                ))
            }
        };

        persist_private_key_into_vault(&store, &name, priv_key, passphrase.as_deref())
    })
    .await
    .map_err(|e| format!("Key generation worker panicked: {e}"))?
}

fn expand_path_tilde(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(trimmed)
}

/// Sanitizes PuTTY `.ppk` v2 / v3 text (normalizing CRLF -> LF, stripping trailing blank lines
/// and non-standard auxiliary headers) before converting to an unencrypted `ssh_key::PrivateKey`.
fn decode_putty_ppk_to_openssh(text: &str, passphrase: Option<&str>) -> Result<PrivateKey, String> {
    let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
    let mut clean_lines: Vec<&str> = Vec::new();
    let mut raw_lines = normalized.lines().peekable();

    let Some(first_header) = raw_lines.find(|l| !l.trim().is_empty()) else {
        return Err("Empty PuTTY PPK file".into());
    };
    clean_lines.push(first_header.trim());

    while let Some(line) = raw_lines.next() {
        let trimmed = line.trim_end();
        if trimmed.is_empty() {
            continue;
        }
        let Some((key, val)) = trimmed.split_once(':') else {
            continue;
        };
        let k = key.trim();
        let v = val.trim();
        match k {
            "Public-Lines" | "Private-Lines" => {
                let count: usize = v
                    .parse()
                    .map_err(|_| format!("Invalid {k} count in PPK file"))?;
                clean_lines.push(trimmed);
                for _ in 0..count {
                    let b64_line = raw_lines
                        .next()
                        .ok_or_else(|| format!("Truncated {k} payload in PPK file"))?;
                    clean_lines.push(b64_line.trim());
                }
            }
            "Encryption"
            | "Comment"
            | "Private-MAC"
            | "Key-Derivation"
            | "Argon2-Memory"
            | "Argon2-Passes"
            | "Argon2-Parallelism"
            | "Argon2-Salt" => {
                clean_lines.push(trimmed);
            }
            _ => {
                // Ignore non-standard third-party PPK metadata headers (e.g. Private-Hash)
            }
        }
    }

    let sanitized_ppk = clean_lines.join("\n");
    let pass_opt = passphrase
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    PrivateKey::from_ppk(&sanitized_ppk, pass_opt).map_err(|e| {
        let msg = e.to_string();
        let lower = msg.to_ascii_lowercase();
        if lower.contains("encrypted") {
            "This PuTTY .ppk private key is encrypted; please provide its passphrase".into()
        } else if lower.contains("mac") {
            "Incorrect passphrase or corrupted PuTTY .ppk MAC".into()
        } else {
            format!("Failed to parse PuTTY .ppk private key: {msg}")
        }
    })
}

/// Normalizes raw private key bytes for SSH authentication: if `raw_bytes` is a PuTTY `.ppk` (v2/v3)
/// private key, converts it via `ssh_key::PrivateKey::from_ppk` into standard unencrypted OpenSSH PEM
/// bytes so `fastshell-engine` can authenticate directly with `.ppk` file paths!
pub(crate) fn normalize_private_key_for_auth(
    raw_bytes: &[u8],
    passphrase: Option<&str>,
) -> Result<(Vec<u8>, Vec<u8>), String> {
    let stripped = raw_bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(raw_bytes);
    if let Ok(text) = std::str::from_utf8(stripped) {
        let trimmed = text.trim_start();
        if trimmed.starts_with("PuTTY-User-Key-File-") {
            let decoded = decode_putty_ppk_to_openssh(trimmed, passphrase)?;
            let openssh_pem = decoded
                .to_openssh(LineEnding::LF)
                .map_err(|e| format!("Failed to convert PuTTY .ppk to OpenSSH key: {e}"))?;
            return Ok((openssh_pem.as_bytes().to_vec(), Vec::new()));
        }
    }
    Ok((
        raw_bytes.to_vec(),
        passphrase.unwrap_or_default().as_bytes().to_vec(),
    ))
}

fn decode_any_private_key(raw_text: &str, passphrase: Option<&str>) -> Result<PrivateKey, String> {
    let trimmed = raw_text.trim();
    if trimmed.is_empty() {
        return Err("Private key content is empty".into());
    }

    if trimmed.starts_with("PuTTY-User-Key-File-") {
        return decode_putty_ppk_to_openssh(trimmed, passphrase);
    }

    if trimmed.starts_with("-----BEGIN OPENSSH PRIVATE KEY-----") {
        let key = PrivateKey::from_openssh(trimmed.as_bytes())
            .map_err(|e| format!("Invalid OpenSSH private key: {e}"))?;
        if key.is_encrypted() {
            let pw = passphrase
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "This OpenSSH private key is encrypted; passphrase required".to_string())?;
            return key
                .decrypt(pw.as_bytes())
                .map_err(|_| "Incorrect passphrase for OpenSSH private key".to_string());
        }
        return Ok(key);
    }

    if trimmed.starts_with("-----BEGIN ") {
        let pass_opt = passphrase.filter(|s| !s.is_empty());
        return russh::keys::decode_secret_key(trimmed, pass_opt).map_err(|e| {
            if pass_opt.is_none() && trimmed.contains("ENCRYPTED") {
                "This PEM private key is encrypted; passphrase required".to_string()
            } else {
                format!("Failed to decode PEM private key: {e}")
            }
        });
    }

    Err("Unrecognized SSH private key format (supported: OpenSSH, PEM PKCS#1/PKCS#8/EC, PuTTY .ppk v2/v3)".into())
}

pub async fn vault_import_key(
    store: std::sync::Arc<WorkbenchStore>,
    name: String,
    content_or_path: String,
    passphrase: Option<String>,
) -> Result<SshVaultKeyItem, String> {
    tokio::task::spawn_blocking(move || {
        let trimmed_input = content_or_path.trim();
        if trimmed_input.is_empty() {
            return Err("Private key content or file path is required".into());
        }

        let (key_text, inferred_name) = if !trimmed_input.contains('\n')
            && !trimmed_input.starts_with("-----BEGIN ")
            && !trimmed_input.starts_with("PuTTY-User-Key-File-")
        {
            let candidate = expand_path_tilde(trimmed_input);
            let meta = fs::metadata(&candidate)
                .map_err(|e| format!("Cannot read private key file '{}': {e}", candidate.display()))?;
            if meta.len() > 512 * 1024 {
                return Err("Private key file exceeds 512 KiB safety limit".into());
            }
            let bytes = fs::read(&candidate)
                .map_err(|e| format!("Cannot read private key file '{}': {e}", candidate.display()))?;
            let stem = candidate
                .file_stem()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_else(|| "Imported Key".into());
            (String::from_utf8_lossy(&bytes).into_owned(), stem)
        } else {
            (trimmed_input.to_string(), "Imported Key".to_string())
        };

        let decoded = decode_any_private_key(&key_text, passphrase.as_deref())?;
        let final_name = if name.trim().is_empty() {
            let comment = decoded.comment().as_str().unwrap_or("").trim();
            if !comment.is_empty() {
                comment.to_string()
            } else {
                inferred_name
            }
        } else {
            name.trim().to_string()
        };

        // Preserve passphrase protection when importing passphrase-encrypted private keys,
        // and store exclusively inside the encrypted SecretVault (no plaintext `.key` file on disk).
        persist_private_key_into_vault(&store, &final_name, decoded, passphrase.as_deref())
    })
    .await
    .map_err(|e| format!("Key import worker panicked: {e}"))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[tokio::test]
    async fn imported_encrypted_ssh_key_preserves_passphrase_and_writes_no_plaintext_file() {
        let _env_guard = crate::vault::TEST_ENV_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let tmp_root = std::env::temp_dir().join(format!(
            "fastshell-sshvault-test-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let test_vault = tmp_root.join("vault");
        std::env::set_var("FASTSHELL_APP_DATA_DIR", &tmp_root);
        std::env::set_var("FASTSHELL_TEST_VAULT_DIR", &test_vault);

        let store = Arc::new(WorkbenchStore::new());
        let generated = vault_generate_key(
            Arc::clone(&store),
            "enc_ed25519".into(),
            "ed25519".into(),
            Some("S3cr3tPass!".into()),
            None,
        )
        .await
        .expect("generate encrypted key");

        assert!(generated.private_key_path.starts_with(VAULT_SSH_KEY_URI_PREFIX));
        assert!(!keys_dir(&store).join(format!("{}.key", generated.id)).exists());

        let stored_pem = String::from_utf8(
            load_private_key_bytes_from_path_or_vault(&generated.private_key_path)
                .expect("load from vault"),
        )
        .unwrap();
        let parsed_gen = PrivateKey::from_openssh(stored_pem.as_bytes()).unwrap();
        assert!(parsed_gen.is_encrypted(), "Generated key must remain encrypted");

        // Now import that encrypted key with its passphrase and verify passphrase protection is preserved!
        let imported = vault_import_key(
            Arc::clone(&store),
            "imported_enc".into(),
            stored_pem,
            Some("S3cr3tPass!".into()),
        )
        .await
        .expect("import encrypted key");
        assert!(imported.private_key_path.starts_with(VAULT_SSH_KEY_URI_PREFIX));
        assert!(!keys_dir(&store).join(format!("{}.key", imported.id)).exists());

        let imported_bytes =
            load_private_key_bytes_from_path_or_vault(&imported.private_key_path).unwrap();
        let parsed_imp = PrivateKey::from_openssh(&imported_bytes).unwrap();
        assert!(
            parsed_imp.is_encrypted(),
            "Imported passphrase-protected SSH key must preserve passphrase encryption"
        );
        assert!(parsed_imp.decrypt(b"wrong").is_err());
        assert!(parsed_imp.decrypt(b"S3cr3tPass!").is_ok());

        let _ = fs::remove_dir_all(&tmp_root);
    }
}
