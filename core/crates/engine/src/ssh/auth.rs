//! SSH user authentication, after host verification on the same transport.

use super::{
    challenge::{ask, ask_counted, Answer, MAX_KEYBOARD_PROMPTS},
    connection::{net, NETWORK_LIMIT},
    trust::Handle,
};
use crate::{Core, Failure, SessionId, SshAuth, SshKeyError, SshPrompt, MAX_SSH_AUTH_PAYLOAD};
use russh::{
    client::{AuthResult, KeyboardInteractiveAuthResponse, Prompt},
    keys::{
        agent::{client::AgentClient, AgentIdentity},
        key::ALL_KEY_TYPES,
        ssh_key::{self, Certificate},
        Algorithm, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey,
    },
    AgentAuthError, MethodKind,
};
#[cfg(unix)]
use std::os::unix::fs::{FileTypeExt, MetadataExt};
#[cfg(unix)]
use std::path::PathBuf;
use std::{
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    time::timeout,
};
#[cfg(unix)]
use tokio::net::UnixStream;
#[cfg(windows)]
use tokio::net::windows::named_pipe::ClientOptions;

const MAX_KEYBOARD_ROUNDS: usize = 32;
const KEYBOARD_LIMIT: Duration = Duration::from_secs(300);
const MAX_AGENT_IDENTITIES: usize = 32;
const AGENT_SIGN_LIMIT: Duration = Duration::from_secs(60);
const AGENT_LIMIT: Duration = Duration::from_secs(120);

// The OpenSSH default is 16; cap work encoded by the file before starting bcrypt.
const MAX_BCRYPT_ROUNDS: u32 = 512;
const MAX_ARGON2_MEMORY_KIB: u32 = 512 * 1024;
const MAX_ARGON2_PASSES: u32 = 256;
const MAX_ARGON2_PARALLELISM: u32 = 64;

pub(crate) fn decode_private_key(key: &[u8], passphrase: &[u8]) -> Result<PrivateKey, SshKeyError> {
    let stripped = key.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(key);
    let key = stripped.trim_ascii();
    let decoded = if key.starts_with(b"-----BEGIN OPENSSH PRIVATE KEY-----") {
        let key = PrivateKey::from_openssh(key).map_err(|error| match error {
            ssh_key::Error::AlgorithmUnknown | ssh_key::Error::AlgorithmUnsupported { .. } => {
                SshKeyError::Unsupported
            }
            _ => SshKeyError::Invalid,
        })?;
        if key.is_encrypted() {
            if !matches!(key.kdf(), ssh_key::Kdf::Bcrypt { rounds, .. } if (1..=MAX_BCRYPT_ROUNDS).contains(rounds))
            {
                return Err(SshKeyError::Unsupported);
            }
            if passphrase.is_empty() {
                return Err(SshKeyError::PassphraseRequired);
            }
            key.decrypt(passphrase)
                .map_err(|_| SshKeyError::DecryptFailed)?
        } else {
            key
        }
    } else if key.starts_with(b"-----BEGIN ") {
        decode_legacy_pem_key(key, passphrase)?
    } else if key.starts_with(b"PuTTY-User-Key-File-") {
        decode_putty_ppk_key(key, passphrase)?
    } else {
        return Err(SshKeyError::Invalid);
    };

    validate_key_algorithm(&decoded)?;
    Ok(decoded)
}

pub(crate) fn convert_ppk_to_openssh(
    ppk: &[u8],
    passphrase: &[u8],
) -> Result<zeroize::Zeroizing<Vec<u8>>, SshKeyError> {
    let stripped = ppk.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(ppk);
    let trimmed = stripped.trim_ascii();
    if !trimmed.starts_with(b"PuTTY-User-Key-File-") {
        return Err(SshKeyError::Invalid);
    }
    let decoded = decode_putty_ppk_key(trimmed, passphrase)?;
    validate_key_algorithm(&decoded)?;
    let openssh = decoded
        .to_openssh(ssh_key::LineEnding::LF)
        .map_err(|_| SshKeyError::Invalid)?;
    Ok(zeroize::Zeroizing::new(openssh.as_bytes().to_vec()))
}

fn decode_putty_ppk_key(raw: &[u8], passphrase: &[u8]) -> Result<PrivateKey, SshKeyError> {
    let text = std::str::from_utf8(raw).map_err(|_| SshKeyError::Invalid)?;
    let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
    let mut clean_lines: Vec<&str> = Vec::new();
    let mut lines = normalized.lines();

    let first_header = lines
        .find(|l| !l.trim().is_empty())
        .ok_or(SshKeyError::Invalid)?
        .trim();
    if !first_header.starts_with("PuTTY-User-Key-File-2:")
        && !first_header.starts_with("PuTTY-User-Key-File-3:")
    {
        return Err(SshKeyError::Unsupported);
    }
    clean_lines.push(first_header);

    let mut encryption = "none";
    while let Some(line) = lines.next() {
        let trimmed = line.trim_end();
        if trimmed.is_empty() {
            continue;
        }
        let Some((raw_k, raw_v)) = trimmed.split_once(':') else {
            return Err(SshKeyError::Invalid);
        };
        let k = raw_k.trim();
        let v = raw_v.trim();
        match k {
            "Public-Lines" | "Private-Lines" => {
                let count: usize = v.parse().map_err(|_| SshKeyError::Invalid)?;
                if count == 0 || count > 2048 {
                    return Err(SshKeyError::Invalid);
                }
                clean_lines.push(trimmed);
                for _ in 0..count {
                    let b64_line = lines.next().ok_or(SshKeyError::Invalid)?.trim();
                    clean_lines.push(b64_line);
                }
            }
            "Encryption" => {
                encryption = v;
                clean_lines.push(trimmed);
            }
            "Argon2-Memory" => {
                let mem: u32 = v.parse().map_err(|_| SshKeyError::Invalid)?;
                if !(8..=MAX_ARGON2_MEMORY_KIB).contains(&mem) {
                    return Err(SshKeyError::Unsupported);
                }
                clean_lines.push(trimmed);
            }
            "Argon2-Passes" => {
                let passes: u32 = v.parse().map_err(|_| SshKeyError::Invalid)?;
                if !(1..=MAX_ARGON2_PASSES).contains(&passes) {
                    return Err(SshKeyError::Unsupported);
                }
                clean_lines.push(trimmed);
            }
            "Argon2-Parallelism" => {
                let lanes: u32 = v.parse().map_err(|_| SshKeyError::Invalid)?;
                if !(1..=MAX_ARGON2_PARALLELISM).contains(&lanes) {
                    return Err(SshKeyError::Unsupported);
                }
                clean_lines.push(trimmed);
            }
            "Comment" | "Private-MAC" | "Key-Derivation" | "Argon2-Salt" => {
                clean_lines.push(trimmed);
            }
            _ => {
                // Ignore third-party metadata headers such as `Private-Hash`
            }
        }
    }

    let is_encrypted = !encryption.eq_ignore_ascii_case("none");
    if is_encrypted && !encryption.eq_ignore_ascii_case("aes256-cbc") {
        return Err(SshKeyError::Unsupported);
    }
    let pass_opt = if is_encrypted {
        if passphrase.is_empty() {
            return Err(SshKeyError::PassphraseRequired);
        }
        let pw = std::str::from_utf8(passphrase).map_err(|_| SshKeyError::DecryptFailed)?;
        Some(pw.to_owned())
    } else {
        None
    };

    let sanitized = clean_lines.join("\n");
    PrivateKey::from_ppk(&sanitized, pass_opt).map_err(|err| match err {
        ssh_key::Error::AlgorithmUnknown | ssh_key::Error::AlgorithmUnsupported { .. } => {
            SshKeyError::Unsupported
        }
        ssh_key::Error::Encrypted => SshKeyError::PassphraseRequired,
        ssh_key::Error::Crypto => SshKeyError::DecryptFailed,
        other => {
            let msg = other.to_string().to_ascii_lowercase();
            if msg.contains("encrypted") {
                SshKeyError::PassphraseRequired
            } else if is_encrypted && (msg.contains("mac") || msg.contains("decrypt")) {
                SshKeyError::DecryptFailed
            } else if msg.contains("unsupported") {
                SshKeyError::Unsupported
            } else {
                SshKeyError::Invalid
            }
        }
    })
}

fn allowed_ssh_algorithm(algorithm: &Algorithm) -> bool {
    matches!(
        algorithm,
        Algorithm::Ed25519
            | Algorithm::Ecdsa { .. }
            | Algorithm::Rsa { .. }
            | Algorithm::SkEd25519
            | Algorithm::SkEcdsaSha2NistP256
    )
}

fn validate_key_algorithm(key: &PrivateKey) -> Result<(), SshKeyError> {
    let algorithm = key.algorithm();
    if !allowed_ssh_algorithm(&algorithm) || !ALL_KEY_TYPES.contains(&algorithm) {
        return Err(SshKeyError::Unsupported);
    }
    Ok(())
}

fn decode_legacy_pem_key(key: &[u8], passphrase: &[u8]) -> Result<PrivateKey, SshKeyError> {
    let text = std::str::from_utf8(key).map_err(|_| SshKeyError::Invalid)?;
    let mut lines = text.lines().map(|line| line.trim_end_matches('\r'));
    let first = lines.next().ok_or(SshKeyError::Invalid)?;
    let label = first
        .strip_prefix("-----BEGIN ")
        .and_then(|rest| rest.strip_suffix("-----"))
        .filter(|label| !label.is_empty())
        .ok_or(SshKeyError::Invalid)?;
    if !matches!(
        label,
        "RSA PRIVATE KEY" | "PRIVATE KEY" | "ENCRYPTED PRIVATE KEY" | "EC PRIVATE KEY"
    ) {
        return Err(SshKeyError::Unsupported);
    }

    let expected_end = format!("-----END {label}-----");
    let mut proc_encrypted = false;
    let mut dek_info: Option<&str> = None;
    let mut in_headers = true;
    let mut b64 = String::new();
    let mut found_end = false;

    for line in lines {
        if found_end {
            if !line.trim().is_empty() {
                return Err(SshKeyError::Invalid);
            }
            continue;
        }
        if line == expected_end {
            found_end = true;
            continue;
        }
        if in_headers {
            if let Some(rest) = line.strip_prefix("Proc-Type:") {
                if rest.trim() != "4,ENCRYPTED" {
                    return Err(SshKeyError::Unsupported);
                }
                proc_encrypted = true;
                continue;
            }
            if let Some(rest) = line.strip_prefix("DEK-Info:") {
                dek_info = Some(rest.trim());
                continue;
            }
            if line.trim().is_empty() && (proc_encrypted || dek_info.is_some()) {
                in_headers = false;
                continue;
            }
            in_headers = false;
        }
        if line.is_empty() {
            continue;
        }
        b64.push_str(line.trim_ascii());
    }

    if !found_end || proc_encrypted != dek_info.is_some() {
        return Err(SshKeyError::Invalid);
    }
    let der = decode_base64_strict(&b64).ok_or(SshKeyError::Invalid)?;
    if der.is_empty() {
        return Err(SshKeyError::Invalid);
    }

    let map_russh_err = |err: russh::keys::Error, encrypted: bool| match err {
        russh::keys::Error::UnknownAlgorithm(_) | russh::keys::Error::UnsupportedKeyType { .. } => {
            SshKeyError::Unsupported
        }
        _ if encrypted => SshKeyError::DecryptFailed,
        _ => SshKeyError::Invalid,
    };

    match (label, dek_info) {
        ("ENCRYPTED PRIVATE KEY", None) => {
            if der[0] != 0x30 {
                return Err(SshKeyError::Invalid);
            }
            if passphrase.is_empty() {
                return Err(SshKeyError::PassphraseRequired);
            }
            russh::keys::pkcs8::decode_pkcs8(&der, Some(passphrase))
                .map_err(|e| map_russh_err(e, true))
        }
        ("PRIVATE KEY" | "EC PRIVATE KEY", None) => {
            if der[0] != 0x30 {
                return Err(SshKeyError::Invalid);
            }
            russh::keys::pkcs8::decode_pkcs8(&der, None).map_err(|e| map_russh_err(e, false))
        }
        ("RSA PRIVATE KEY", None) => {
            if der[0] != 0x30 {
                return Err(SshKeyError::Invalid);
            }
            russh::keys::decode_secret_key(text, None).map_err(|e| map_russh_err(e, false))
        }
        ("RSA PRIVATE KEY", Some(dek)) => {
            let Some(iv_hex) = dek.strip_prefix("AES-128-CBC,") else {
                return Err(SshKeyError::Unsupported);
            };
            let iv = decode_hex_16(iv_hex).ok_or(SshKeyError::Invalid)?;
            if der.len() % 16 != 0 {
                return Err(SshKeyError::Invalid);
            }
            if passphrase.is_empty() {
                return Err(SshKeyError::PassphraseRequired);
            }
            let pw = std::str::from_utf8(passphrase).map_err(|_| SshKeyError::DecryptFailed)?;
            russh::keys::decode_pkcs5(&der, Some(pw), russh::keys::Encryption::Aes128Cbc(iv))
                .map_err(|e| map_russh_err(e, true))
        }
        (_, Some(_)) => Err(SshKeyError::Unsupported),
        _ => Err(SshKeyError::Invalid),
    }
}

pub(super) fn encode_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0];
        let b1 = chunk.get(1).copied().unwrap_or(0);
        let b2 = chunk.get(2).copied().unwrap_or(0);
        out.push(TABLE[(b0 >> 2) as usize] as char);
        out.push(TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[(((b1 & 0x0f) << 2) | (b2 >> 6)) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(b2 & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

pub(super) fn decode_base64_strict(input: &str) -> Option<Vec<u8>> {
    if input.is_empty() || input.len() % 4 != 0 {
        return None;
    }
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    let chunks = bytes.len() / 4;
    for (idx, chunk) in bytes.chunks_exact(4).enumerate() {
        let is_last = idx + 1 == chunks;
        let a = val(chunk[0])?;
        let b = val(chunk[1])?;
        match (chunk[2], chunk[3]) {
            (b'=', b'=') if is_last => {
                if b & 0x0f != 0 {
                    return None;
                }
                out.push((a << 2) | (b >> 4));
            }
            (c_byte, b'=') if is_last => {
                let c = val(c_byte)?;
                if c & 0x03 != 0 {
                    return None;
                }
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
            }
            (b'=', _) | (_, b'=') => return None,
            (c_byte, d_byte) => {
                let c = val(c_byte)?;
                let d = val(d_byte)?;
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
                out.push((c << 6) | d);
            }
        }
    }
    Some(out)
}

fn decode_hex_16(hex: &str) -> Option<[u8; 16]> {
    if hex.len() != 32 {
        return None;
    }
    fn nibble(b: u8) -> Option<u8> {
        match b {
            b'0'..=b'9' => Some(b - b'0'),
            b'a'..=b'f' => Some(b - b'a' + 10),
            b'A'..=b'F' => Some(b - b'A' + 10),
            _ => None,
        }
    }
    let mut out = [0u8; 16];
    for (slot, pair) in out.iter_mut().zip(hex.as_bytes().chunks_exact(2)) {
        *slot = (nibble(pair[0])? << 4) | nibble(pair[1])?;
    }
    Some(out)
}

pub(super) async fn authenticate(
    core: &Core,
    session: SessionId,
    hop: u8,
    user: String,
    mode: SshAuth,
    mut handle: Handle,
) -> Result<Handle, Failure> {
    let mut used_keyboard = matches!(mode, SshAuth::KeyboardInteractive);
    let mut used_password = matches!(mode, SshAuth::Password);

    let mut auth = if matches!(mode, SshAuth::KeyboardInteractive) {
        timeout(
            KEYBOARD_LIMIT,
            keyboard_interactive(core, session, hop, user.clone(), &mut handle),
        )
        .await
        .map_err(|_| Failure::SshPromptExpired)??
    } else {
        let prompt = match mode {
            SshAuth::Password => SshPrompt::Password,
            SshAuth::PrivateKey => SshPrompt::PrivateKey,
            SshAuth::Agent => SshPrompt::Agent,
            SshAuth::KeyboardInteractive => unreachable!(),
        };
        let answer = tokio::select! {
            biased;
            _ = &mut handle => return Err(Failure::SshTransportLost),
            answer = ask(core, session, hop, prompt, Vec::new()) => answer?,
        };
        match answer {
            Answer::Password(password) => {
                net(
                    handle.authenticate_password(user.clone(), password),
                    Failure::SshAuthRejected,
                )
                .await?
            }
            Answer::PrivateKey { key, passphrase } => {
                // A slow local KDF must not occupy a transport worker or block other sessions.
                let decoded = tokio::select! {
                    biased;
                    _ = &mut handle => return Err(Failure::SshTransportLost),
                    decoded = tokio::task::spawn_blocking(move || decode_private_key(&key, &passphrase)) => {
                        decoded.map_err(|_| Failure::Internal)?.map_err(Failure::SshKey)?
                    }
                };
                authenticate_key(&mut handle, user.clone(), Arc::new(decoded)).await?
            }
            Answer::Agent(path) => {
                timeout(AGENT_LIMIT, authenticate_agent(&mut handle, &user, path))
                    .await
                    .map_err(|_| Failure::SshPromptExpired)??
            }
            Answer::Trust | Answer::Keyboard(_) => return Err(Failure::Internal),
        }
    };

    // Multi-factor / bastion combined authentication (e.g. `publickey,keyboard-interactive`
    // or `publickey,password`): when a factor succeeds with `partial_success == true`,
    // inspect `remaining_methods` on the same hop and challenge the host for 2FA.
    while let AuthResult::Failure {
        remaining_methods,
        partial_success: true,
    } = auth
    {
        if !used_keyboard && remaining_methods.contains(&MethodKind::KeyboardInteractive) {
            used_keyboard = true;
            auth = timeout(
                KEYBOARD_LIMIT,
                keyboard_interactive(core, session, hop, user.clone(), &mut handle),
            )
            .await
            .map_err(|_| Failure::SshPromptExpired)??;
        } else if !used_password && remaining_methods.contains(&MethodKind::Password) {
            used_password = true;
            let answer = tokio::select! {
                biased;
                _ = &mut handle => return Err(Failure::SshTransportLost),
                answer = ask(core, session, hop, SshPrompt::Password, Vec::new()) => answer?,
            };
            let Answer::Password(password) = answer else {
                return Err(Failure::Internal);
            };
            auth = net(
                handle.authenticate_password(user.clone(), password),
                Failure::SshAuthRejected,
            )
            .await?;
        } else {
            return Err(Failure::SshAuthRejected);
        }
    }

    if !auth.success() {
        return Err(Failure::SshAuthRejected);
    }
    Ok(handle)
}

async fn authenticate_key(
    handle: &mut Handle,
    user: String,
    key: Arc<PrivateKey>,
) -> Result<AuthResult, Failure> {
    let (hash, try_sha256) = if key.algorithm().is_rsa() {
        rsa_hashes(handle).await?.ok_or(Failure::SshAuthRejected)?
    } else {
        (None, false)
    };
    let result = net(
        handle.authenticate_publickey(user.as_str(), PrivateKeyWithHashAlg::new(key.clone(), hash)),
        Failure::SshAuthRejected,
    )
    .await?;
    if try_sha256 && can_retry_key(&result) {
        return net(
            handle.authenticate_publickey(
                user,
                PrivateKeyWithHashAlg::new(key, Some(HashAlg::Sha256)),
            ),
            Failure::SshAuthRejected,
        )
        .await;
    }
    Ok(result)
}

async fn rsa_hashes(handle: &Handle) -> Result<Option<(Option<HashAlg>, bool)>, Failure> {
    Ok(
        match net(handle.best_supported_rsa_hash(), Failure::SshAuthRejected).await? {
            Some(Some(HashAlg::Sha256)) => Some((Some(HashAlg::Sha256), false)),
            // Try only SHA-2 when the extension is absent; never offer ssh-rsa (SHA-1).
            Some(Some(HashAlg::Sha512)) | None => Some((Some(HashAlg::Sha512), true)),
            Some(_) => None,
        },
    )
}

fn can_retry_key(result: &AuthResult) -> bool {
    matches!(result, AuthResult::Failure { remaining_methods, partial_success: false }
        if remaining_methods.contains(&MethodKind::PublicKey))
}

async fn keyboard_interactive(
    core: &Core,
    session: SessionId,
    hop: u8,
    user: String,
    handle: &mut Handle,
) -> Result<AuthResult, Failure> {
    use KeyboardInteractiveAuthResponse::{Failure as Rejected, InfoRequest, Success};
    let mut reply = net(
        handle.authenticate_keyboard_interactive_start(user, None::<String>),
        Failure::SshAuthRejected,
    )
    .await?;
    for round in 0..=MAX_KEYBOARD_ROUNDS {
        match reply {
            Success => return Ok(AuthResult::Success),
            Rejected {
                remaining_methods,
                partial_success: true,
            } => {
                return Ok(AuthResult::Failure {
                    remaining_methods,
                    partial_success: true,
                });
            }
            Rejected { .. } => return Err(Failure::SshAuthRejected),
            InfoRequest {
                name,
                instructions,
                prompts,
            } if round < MAX_KEYBOARD_ROUNDS => {
                let payload = keyboard_payload(&name, &instructions, &prompts)?;
                let answer = tokio::select! {
                    biased;
                    _ = &mut *handle => return Err(Failure::SshTransportLost),
                    answer = ask_counted(core, session, hop, SshPrompt::KeyboardInteractive, payload, Some(prompts.len())) => answer?,
                };
                let Answer::Keyboard(mut responses) = answer else {
                    return Err(Failure::Internal);
                };
                reply = net(
                    handle
                        .authenticate_keyboard_interactive_respond(std::mem::take(&mut *responses)),
                    Failure::SshAuthRejected,
                )
                .await?;
            }
            _ => break,
        }
    }
    Err(Failure::SshAuthRejected)
}

fn keyboard_payload(
    name: &str,
    instructions: &str,
    prompts: &[Prompt],
) -> Result<Vec<u8>, Failure> {
    fn push_text(payload: &mut Vec<u8>, text: &str) -> Result<(), Failure> {
        if payload.len() + 2 + text.len() > MAX_SSH_AUTH_PAYLOAD {
            return Err(Failure::SshAuthRejected);
        }
        payload.extend_from_slice(&(text.len() as u16).to_be_bytes());
        payload.extend_from_slice(text.as_bytes());
        Ok(())
    }

    if prompts.len() > MAX_KEYBOARD_PROMPTS {
        return Err(Failure::SshAuthRejected);
    }
    let mut payload = vec![prompts.len() as u8];
    push_text(&mut payload, name)?;
    push_text(&mut payload, instructions)?;
    for prompt in prompts {
        payload.push(u8::from(prompt.echo));
        push_text(&mut payload, &prompt.prompt)?;
    }
    Ok(payload)
}

#[cfg(unix)]
pub(super) fn trusted_agent_path(path: String, uid: u32) -> Option<PathBuf> {
    let path = if path.is_empty() {
        PathBuf::from(std::env::var_os("SSH_AUTH_SOCK")?)
    } else {
        PathBuf::from(path)
    };
    if !path.is_absolute() {
        return None;
    }
    // 1Password commonly exposes a symlink. Check its real socket and the entire
    // containing path, allowing a sticky shared temp directory used by OpenSSH.
    let socket = path.canonicalize().ok()?;
    let metadata = socket.metadata().ok()?;
    if !metadata.file_type().is_socket() || metadata.uid() != uid {
        return None;
    }
    for directory in socket.parent()?.ancestors() {
        let metadata = directory.metadata().ok()?;
        if !metadata.is_dir()
            || ![0, uid].contains(&metadata.uid())
            || (metadata.mode() & 0o022 != 0 && metadata.mode() & 0o1000 == 0)
        {
            return None;
        }
    }
    Some(socket)
}

#[cfg(unix)]
async fn authenticate_agent(
    handle: &mut Handle,
    user: &str,
    path: String,
) -> Result<AuthResult, Failure> {
    let unavailable = Failure::SshAgentUnavailable;
    // SAFETY: geteuid has no arguments or memory preconditions.
    let uid = unsafe { libc::geteuid() };
    let socket = timeout(
        NETWORK_LIMIT,
        tokio::task::spawn_blocking(move || trusted_agent_path(path, uid)),
    )
    .await
    .map_err(|_| unavailable)?
    .map_err(|_| unavailable)?
    .ok_or(unavailable)?;
    let stream = timeout(NETWORK_LIMIT, UnixStream::connect(socket))
        .await
        .map_err(|_| unavailable)?
        .map_err(|_| unavailable)?;
    if !stream.peer_cred().is_ok_and(|peer| peer.uid() == uid) {
        return Err(unavailable);
    }
    authenticate_agent_stream(handle, user, stream).await
}

#[cfg(windows)]
async fn authenticate_agent(
    handle: &mut Handle,
    user: &str,
    path: String,
) -> Result<AuthResult, Failure> {
    let unavailable = Failure::SshAgentUnavailable;
    let pipe_name = if !path.is_empty() {
        path
    } else if let Some(sock) = std::env::var_os("SSH_AUTH_SOCK").and_then(|s| s.into_string().ok()) {
        if sock.is_empty() {
            r"\\.\pipe\openssh-ssh-agent".to_string()
        } else {
            sock
        }
    } else {
        r"\\.\pipe\openssh-ssh-agent".to_string()
    };
    if !pipe_name.starts_with(r"\\.\pipe\") || pipe_name.chars().any(char::is_control) {
        return Err(unavailable);
    }
    let stream = ClientOptions::new().open(&pipe_name).map_err(|_| unavailable)?;
    authenticate_agent_stream(handle, user, stream).await
}

async fn authenticate_agent_stream<S>(
    handle: &mut Handle,
    user: &str,
    stream: S,
) -> Result<AuthResult, Failure>
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    let unavailable = Failure::SshAgentUnavailable;
    // Only this host-verified transport can request signatures; there is no agent
    // channel or relay. Session binding is local and explicitly non-forwarded.
    let mut agent = AgentClient::connect(stream);
    if let Some(binding) = handle.agent_session_binding() {
        match timeout(NETWORK_LIMIT, agent.bind_session(binding, false)).await {
            Ok(Ok(()) | Err(russh::keys::Error::AgentFailure)) => (), // older/third-party agents may not implement it
            _ => return Err(unavailable),
        }
    }
    let identities = timeout(NETWORK_LIMIT, agent.request_identities())
        .await
        .map_err(|_| unavailable)?
        .map_err(|_| unavailable)?;
    let mut rsa = None;
    for identity in identities
        .into_iter()
        .filter(|identity| match identity {
            AgentIdentity::PublicKey { key, .. } => allowed_ssh_algorithm(&key.algorithm()),
            AgentIdentity::Certificate { certificate, .. } => {
                allowed_ssh_algorithm(&certificate.algorithm())
            }
        })
        .take(MAX_AGENT_IDENTITIES)
    {
        let is_rsa = match &identity {
            AgentIdentity::PublicKey { key, .. } => key.algorithm().is_rsa(),
            AgentIdentity::Certificate { certificate, .. } => certificate.algorithm().is_rsa(),
        };
        let (hash, try_sha256) = if is_rsa {
            let hashes = match rsa {
                Some(hashes) => hashes,
                None => {
                    let hashes = rsa_hashes(handle).await?;
                    rsa = Some(hashes);
                    hashes
                }
            };
            let Some(hashes) = hashes else {
                continue;
            };
            hashes
        } else {
            (None, false)
        };
        let result = agent_identity(handle, &mut agent, user, identity.clone(), hash).await?;
        let Some(mut result) = result else {
            continue;
        };
        if try_sha256 && can_retry_key(&result) {
            let Some(retry) =
                agent_identity(handle, &mut agent, user, identity, Some(HashAlg::Sha256)).await?
            else {
                continue;
            };
            result = retry;
        }
        if result.success()
            || matches!(
                result,
                AuthResult::Failure {
                    partial_success: true,
                    ..
                }
            )
        {
            return Ok(result);
        }
        if !can_retry_key(&result) {
            break;
        }
    }
    Err(Failure::SshAuthRejected)
}

async fn agent_identity<S>(
    handle: &mut Handle,
    agent: &mut AgentClient<S>,
    user: &str,
    identity: AgentIdentity,
    hash: Option<HashAlg>,
) -> Result<Option<AuthResult>, Failure>
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    match identity {
        AgentIdentity::PublicKey { key, .. } => agent_key(handle, agent, user, key, hash).await,
        AgentIdentity::Certificate { certificate, .. } => {
            agent_certificate(handle, agent, user, certificate, hash).await
        }
    }
}

async fn agent_key<S>(
    handle: &mut Handle,
    agent: &mut AgentClient<S>,
    user: &str,
    key: PublicKey,
    hash: Option<HashAlg>,
) -> Result<Option<AuthResult>, Failure>
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    match timeout(
        AGENT_SIGN_LIMIT,
        handle.authenticate_publickey_with(user, key, hash, agent),
    )
    .await
    {
        Ok(Ok(result)) => Ok(Some(result)),
        Ok(Err(AgentAuthError::Key(russh::keys::Error::AgentFailure))) => Ok(None),
        Ok(Err(AgentAuthError::Send(_))) => Err(Failure::SshTransportLost),
        Ok(Err(_)) => Err(Failure::SshAgentUnavailable),
        Err(_) => Err(Failure::SshPromptExpired),
    }
}

async fn agent_certificate<S>(
    handle: &mut Handle,
    agent: &mut AgentClient<S>,
    user: &str,
    certificate: Certificate,
    hash: Option<HashAlg>,
) -> Result<Option<AuthResult>, Failure>
where
    S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
{
    match timeout(
        AGENT_SIGN_LIMIT,
        handle.authenticate_certificate_with(user, certificate, hash, agent),
    )
    .await
    {
        Ok(Ok(result)) => Ok(Some(result)),
        Ok(Err(AgentAuthError::Key(russh::keys::Error::AgentFailure))) => Ok(None),
        Ok(Err(AgentAuthError::Send(_))) => Err(Failure::SshTransportLost),
        Ok(Err(_)) => Err(Failure::SshAgentUnavailable),
        Err(_) => Err(Failure::SshPromptExpired),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PPK_V3_ED25519_UNENCRYPTED: &[u8] = b"\
PuTTY-User-Key-File-3: ssh-ed25519\r\n\
Encryption: none\r\n\
Comment: user@example.com\r\n\
Public-Lines: 2\r\n\
AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XF\r\n\
Sqti\r\n\
Private-Lines: 1\r\n\
AAAAILYGwiLRDBba4WxwpNRRc0cuxhfgXGVpINJuVsCPtZHt\r\n\
Private-MAC: 94140d0344fad6aa1bf7b71e9c93db11ccac8a232f8a51e11c024869d608c82d\r\n";

    const PPK_V3_ED25519_ARGON2ID: &[u8] = b"\
PuTTY-User-Key-File-3: ssh-ed25519\n\
Encryption: aes256-cbc\n\
Comment: user@example.com\n\
Public-Lines: 2\n\
AAAAC3NzaC1lZDI1NTE5AAAAILM+rvN+ot98qgEN796jTiQfZfG1KaT0PtFDJ/XF\n\
Sqti\n\
Key-Derivation: Argon2id\n\
Argon2-Memory: 8192\n\
Argon2-Passes: 34\n\
Argon2-Parallelism: 1\n\
Argon2-Salt: 63d1d43f7bf7700720496646a2f5ec17\n\
Private-Lines: 1\n\
DyWtExZ3dxFutnb12tIwXBC6kWdozrvP+r6faHKBGDb4+qEar9XBiC0BmGySMHUi\n\
Private-MAC: 52fd00d4ef47ebc506e4e709486c0c6bc0606e24fe2c6cb1b3d168f4da238a66\n";

    #[test]
    fn putty_ppk_v3_argon2id_decodes_validates_and_converts_to_openssh_pem() {
        let plain = decode_private_key(PPK_V3_ED25519_UNENCRYPTED, b"").unwrap();
        assert_eq!(plain.algorithm(), Algorithm::Ed25519);

        // Missing passphrase on Argon2id PPK v3 -> PassphraseRequired
        assert_eq!(
            decode_private_key(PPK_V3_ED25519_ARGON2ID, b""),
            Err(SshKeyError::PassphraseRequired)
        );

        // Wrong passphrase -> DecryptFailed
        assert_eq!(
            decode_private_key(PPK_V3_ED25519_ARGON2ID, b"wrong-passphrase"),
            Err(SshKeyError::DecryptFailed)
        );

        // Correct passphrase ("123") -> decodes & matches unencrypted public key
        let decrypted = decode_private_key(PPK_V3_ED25519_ARGON2ID, b"123").unwrap();
        assert_eq!(decrypted.public_key().key_data(), plain.public_key().key_data());

        // Conversion to canonical unencrypted OpenSSH PEM round-trips cleanly
        let openssh_pem = convert_ppk_to_openssh(PPK_V3_ED25519_ARGON2ID, b"123").unwrap();
        assert!(openssh_pem.starts_with(b"-----BEGIN OPENSSH PRIVATE KEY-----\n"));
        let roundtrip = decode_private_key(&openssh_pem, b"").unwrap();
        assert_eq!(roundtrip.public_key().key_data(), plain.public_key().key_data());
    }
}

