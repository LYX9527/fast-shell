//! Route-scoped interactive prompts shared by host verification and authentication.

use crate::{
    writable_job, Core, EventKind, Failure, Problem, SessionId, SshPrompt, MAX_SSH_AUTH_PAYLOAD,
};
use std::time::{Duration, Instant};
use tokio::{sync::oneshot, time::timeout};
use zeroize::Zeroizing;

pub(super) const PROMPT_LIMIT: Duration = Duration::from_secs(120);
pub(super) const MAX_KEYBOARD_PROMPTS: usize = 16;
const MAX_KEYBOARD_RESPONSE: usize = 4096;

pub(super) enum Answer {
    Trust,
    Password(String),
    PrivateKey {
        key: Zeroizing<Vec<u8>>,
        passphrase: Zeroizing<Vec<u8>>,
    },
    Keyboard(Zeroizing<Vec<String>>),
    Agent(String),
}

impl Answer {
    pub(super) fn private_key(key: &[u8], passphrase: &[u8]) -> Self {
        Self::PrivateKey {
            key: Zeroizing::new(key.to_vec()),
            passphrase: Zeroizing::new(passphrase.to_vec()),
        }
    }

    pub(super) fn keyboard(mut bytes: &[u8]) -> Result<Self, Problem> {
        if bytes.len() > MAX_SSH_AUTH_PAYLOAD {
            return Err(Problem::Invalid);
        }
        let mut responses = Zeroizing::new(Vec::new());
        while !bytes.is_empty() {
            if responses.len() == MAX_KEYBOARD_PROMPTS {
                return Err(Problem::Invalid);
            }
            let (len, rest) = bytes.split_first_chunk::<2>().ok_or(Problem::Invalid)?;
            let len = usize::from(u16::from_be_bytes(*len));
            if len > MAX_KEYBOARD_RESPONSE {
                return Err(Problem::Invalid);
            }
            let (response, rest) = rest.split_at_checked(len).ok_or(Problem::Invalid)?;
            responses.push(
                std::str::from_utf8(response)
                    .map_err(|_| Problem::Invalid)?
                    .to_owned(),
            );
            bytes = rest;
        }
        Ok(Self::Keyboard(responses))
    }

    fn prompt(&self) -> SshPrompt {
        match self {
            Self::Trust => SshPrompt::HostKey,
            Self::Password(_) => SshPrompt::Password,
            Self::PrivateKey { .. } => SshPrompt::PrivateKey,
            Self::Keyboard(_) => SshPrompt::KeyboardInteractive,
            Self::Agent(_) => SshPrompt::Agent,
        }
    }
}

#[derive(Clone, Copy)]
struct ChallengeKey {
    id: i32,
    hop: u8,
}

struct Pending {
    key: ChallengeKey,
    prompt: SshPrompt,
    response_count: Option<usize>,
    expires: Instant,
    reply: oneshot::Sender<Answer>,
}

#[derive(Default)]
pub(crate) struct ChallengeSlot {
    last_id: i32,
    pending: Option<Pending>,
}

impl ChallengeSlot {
    pub(crate) fn clear(&mut self) {
        self.pending = None;
    }

    fn issue(
        &mut self,
        hop: u8,
        prompt: SshPrompt,
        response_count: Option<usize>,
    ) -> Option<(ChallengeKey, oneshot::Receiver<Answer>)> {
        if self.pending.is_some() {
            return None;
        }
        let id = self.last_id.checked_add(1)?;
        let key = ChallengeKey { id, hop };
        let (reply, answer) = oneshot::channel();
        self.last_id = id;
        self.pending = Some(Pending {
            key,
            prompt,
            response_count,
            expires: Instant::now() + PROMPT_LIMIT,
            reply,
        });
        Some((key, answer))
    }

    pub(super) fn reply(&mut self, id: i32, answer: Answer) -> Result<(), Problem> {
        let slot = self.pending.as_ref().ok_or(Problem::NotFound)?;
        // IDs are never reused within this session, so a reply ID selects the hop too.
        if slot.key.id != id || slot.prompt != answer.prompt() {
            return Err(Problem::NotFound);
        }
        if Instant::now() >= slot.expires || slot.reply.is_closed() {
            return Err(Problem::Closed);
        }
        if let Answer::Keyboard(responses) = &answer {
            if slot.response_count != Some(responses.len()) {
                return Err(Problem::Invalid);
            }
        }
        let slot = self.pending.take().ok_or(Problem::NotFound)?;
        slot.reply.send(answer).map_err(|_| Problem::Closed)
    }
}

pub(super) async fn ask(
    core: &Core,
    session: SessionId,
    hop: u8,
    prompt: SshPrompt,
    bytes: Vec<u8>,
) -> Result<Answer, Failure> {
    ask_counted(core, session, hop, prompt, bytes, None).await
}

pub(super) async fn ask_counted(
    core: &Core,
    session: SessionId,
    hop: u8,
    prompt: SshPrompt,
    bytes: Vec<u8>,
    response_count: Option<usize>,
) -> Result<Answer, Failure> {
    let answer = {
        let mut state = core.lock();
        let job = writable_job(&mut state, session).map_err(|_| Failure::SshTransportLost)?;
        let (ChallengeKey { id, hop }, answer) = job
            .challenge
            .issue(hop, prompt, response_count)
            .ok_or(Failure::Internal)?;
        core.push(
            &mut state,
            session,
            EventKind::SshChallenge {
                id,
                hop,
                prompt,
                bytes,
            },
        );
        answer
    };
    timeout(PROMPT_LIMIT, answer)
        .await
        .map_err(|_| Failure::SshPromptExpired)?
        .map_err(|_| Failure::SshTransportLost)
}
