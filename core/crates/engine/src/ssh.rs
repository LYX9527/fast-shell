//! Direct and multi-hop SSH transport for the opt-in SSH build.
mod auth;
mod challenge;
mod connection;
mod docker;
mod facts;
mod forward;
mod metrics;
mod sftp;
mod terminal;
mod tools;
mod trust;

pub(super) use auth::decode_private_key;
pub(super) use challenge::ChallengeSlot;
pub(super) use forward::Budget as ForwardBudget;

use super::{
    insert_job, valid_key_input, writable_job, Core, Engine, EventKind, Failure, Problem,
    SessionId, Size, SshAuth, SshEndpoint, MAX_SSH_AGENT_PATH,
};
use challenge::Answer;
use connection::{connect_route, valid_host, valid_route, NETWORK_LIMIT};
use std::{sync::Arc, time::Duration};
use tokio::{
    runtime::Builder,
    sync::{watch, Notify},
};
use trust::Handle;

const OUTPUT_LIMIT: Duration = Duration::from_secs(8);

#[derive(Default)]
pub(super) struct Wake {
    pub(super) input: Notify,
    pub(super) output: Notify,
    pub(super) cancel: Notify,
    pub(super) tools: tools::Slots,
    pub(super) forwards: forward::Slots,
}

impl Engine {
    pub fn open_ssh(
        &self,
        host: String,
        port: u16,
        user: String,
        initial: Size,
    ) -> Result<SessionId, Problem> {
        self.open_ssh_route(
            vec![SshEndpoint {
                host,
                port,
                user,
                auth: SshAuth::Password,
            }],
            initial,
        )
    }

    pub fn open_ssh_route(
        &self,
        route: Vec<SshEndpoint>,
        initial: Size,
    ) -> Result<SessionId, Problem> {
        if !initial.is_valid() || !valid_route(&route) {
            return Err(Problem::Invalid);
        }
        let mut runtime = self.ssh_runtime.lock().map_err(|_| Problem::System)?;
        if runtime.is_none() {
            *runtime = Some(
                Builder::new_multi_thread()
                    .worker_threads(2)
                    .max_blocking_threads(16)
                    .thread_name("fastshell-ssh")
                    .enable_all()
                    .build()
                    .map_err(|_| Problem::System)?,
            );
        }
        let runtime = runtime.as_ref().ok_or(Problem::System)?;
        let wake = Arc::new(Wake::default());
        let session = insert_job(&mut self.core.lock(), super::Wake::Ssh(wake.clone()), false)?;
        let core = self.core.clone();
        runtime.spawn(async move {
            let connection_core = core.clone();
            let connection_wake = wake.clone();
            let run = tokio::spawn(async move {
                let wake = connection_wake;
                let (changed, mut changes) = watch::channel(false);
                tokio::select! {
                    biased;
                    _ = wake.cancel.notified() => Ok(EventKind::Cancelled),
                    _ = changes.changed() => Err(Failure::SshHostChanged),
                    result = connect_route(&connection_core, session, &wake, route, initial, &changed) => {
                        // A transport can close concurrently with reporting a changed key.
                        if *changes.borrow() {
                            Err(Failure::SshHostChanged)
                        } else {
                            result
                        }
                    }
                }
            });
            let event = match run.await {
                Ok(Ok(event)) => event,
                Ok(Err(failure)) => EventKind::Failed(failure),
                Err(_) => EventKind::Failed(Failure::Internal),
            };
            wake.forwards.close();
            wake.forwards.drained().await;
            core.finish(session, event);
        });
        Ok(session)
    }

    pub fn approve_host(&self, session: SessionId, id: i32) -> Result<(), Problem> {
        self.reply_ssh(session, id, Answer::Trust)
    }

    pub fn ssh_password(
        &self,
        session: SessionId,
        id: i32,
        password: String,
    ) -> Result<(), Problem> {
        self.reply_ssh(session, id, Answer::Password(password))
    }

    pub fn ssh_private_key(
        &self,
        session: SessionId,
        id: i32,
        key: &[u8],
        passphrase: &[u8],
    ) -> Result<(), Problem> {
        if !valid_key_input(key, passphrase) {
            return Err(Problem::Invalid);
        }
        self.reply_ssh(session, id, Answer::private_key(key, passphrase))
    }

    pub fn ssh_keyboard_response(
        &self,
        session: SessionId,
        id: i32,
        responses: &[u8],
    ) -> Result<(), Problem> {
        self.reply_ssh(session, id, Answer::keyboard(responses)?)
    }

    pub fn ssh_agent(&self, session: SessionId, id: i32, path: String) -> Result<(), Problem> {
        if path.len() > MAX_SSH_AGENT_PATH
            || (!path.is_empty() && (!path.starts_with('/') || path.chars().any(char::is_control)))
        {
            return Err(Problem::Invalid);
        }
        self.reply_ssh(session, id, Answer::Agent(path))
    }

    fn reply_ssh(&self, session: SessionId, id: i32, answer: Answer) -> Result<(), Problem> {
        let mut state = self.core.lock();
        writable_job(&mut state, session)?
            .challenge
            .reply(id, answer)
    }
}
