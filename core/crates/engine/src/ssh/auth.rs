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
        ssh_key, Algorithm, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey,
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
const MAX_BCRYPT_ROUNDS: u32 = 128;

pub(crate) fn decode_private_key(key: &[u8], passphrase: &[u8]) -> Result<PrivateKey, SshKeyError> {
    let key = key.trim_ascii();
    if !key.starts_with(b"-----BEGIN OPENSSH PRIVATE KEY-----") {
        return Err(
            if key.starts_with(b"-----BEGIN ") || key.starts_with(b"PuTTY-User-Key-File-") {
                SshKeyError::Unsupported
            } else {
                SshKeyError::Invalid
            },
        );
    }
    let key = PrivateKey::from_openssh(key).map_err(|error| match error {
        ssh_key::Error::AlgorithmUnknown | ssh_key::Error::AlgorithmUnsupported { .. } => {
            SshKeyError::Unsupported
        }
        _ => SshKeyError::Invalid,
    })?;
    let algorithm = key.algorithm();
    if !matches!(
        algorithm,
        Algorithm::Ed25519 | Algorithm::Ecdsa { .. } | Algorithm::Rsa { .. }
    ) || !ALL_KEY_TYPES.contains(&algorithm)
    {
        return Err(SshKeyError::Unsupported);
    }
    let key = if key.is_encrypted() {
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
    };
    Ok(key)
}

pub(super) async fn authenticate(
    core: &Core,
    session: SessionId,
    hop: u8,
    user: String,
    mode: SshAuth,
    mut handle: Handle,
) -> Result<Handle, Failure> {
    let prompt = match mode {
        SshAuth::Password => SshPrompt::Password,
        SshAuth::PrivateKey => SshPrompt::PrivateKey,
        SshAuth::Agent => SshPrompt::Agent,
        SshAuth::KeyboardInteractive => {
            timeout(
                KEYBOARD_LIMIT,
                keyboard_interactive(core, session, hop, user, &mut handle),
            )
            .await
            .map_err(|_| Failure::SshPromptExpired)??;
            return Ok(handle);
        }
    };
    let answer = tokio::select! {
        biased;
        _ = &mut handle => return Err(Failure::SshTransportLost),
        answer = ask(core, session, hop, prompt, Vec::new()) => answer?,
    };
    let auth = match answer {
        Answer::Password(password) => {
            net(
                handle.authenticate_password(user, password),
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
            authenticate_key(&mut handle, user, Arc::new(decoded)).await?
        }
        Answer::Agent(path) => {
            timeout(AGENT_LIMIT, authenticate_agent(&mut handle, &user, path))
                .await
                .map_err(|_| Failure::SshPromptExpired)??;
            return Ok(handle);
        }
        Answer::Trust | Answer::Keyboard(_) => return Err(Failure::Internal),
    };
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
) -> Result<(), Failure> {
    use KeyboardInteractiveAuthResponse::{Failure as Rejected, InfoRequest, Success};
    let mut reply = net(
        handle.authenticate_keyboard_interactive_start(user, None::<String>),
        Failure::SshAuthRejected,
    )
    .await?;
    for round in 0..=MAX_KEYBOARD_ROUNDS {
        match reply {
            Success => return Ok(()),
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
fn trusted_agent_path(path: String, uid: u32) -> Option<PathBuf> {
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
async fn authenticate_agent(handle: &mut Handle, user: &str, path: String) -> Result<(), Failure> {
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
async fn authenticate_agent(handle: &mut Handle, user: &str, path: String) -> Result<(), Failure> {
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
) -> Result<(), Failure>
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
    for key in identities
        .into_iter()
        .filter_map(|identity| match identity {
            AgentIdentity::PublicKey { key, .. }
                if matches!(
                    key.algorithm(),
                    Algorithm::Ed25519 | Algorithm::Ecdsa { .. } | Algorithm::Rsa { .. }
                ) =>
            {
                Some(key)
            }
            _ => None,
        })
        .take(MAX_AGENT_IDENTITIES)
    {
        let (hash, try_sha256) = if key.algorithm().is_rsa() {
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
        let result = agent_key(handle, &mut agent, user, key.clone(), hash).await?;
        let Some(mut result) = result else {
            continue;
        };
        if try_sha256 && can_retry_key(&result) {
            let Some(retry) =
                agent_key(handle, &mut agent, user, key, Some(HashAlg::Sha256)).await?
            else {
                continue;
            };
            result = retry;
        }
        if result.success() {
            return Ok(());
        }
        if !can_retry_key(&result) {
            break;
        }
    }
    Err(Failure::SshAuthRejected)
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
