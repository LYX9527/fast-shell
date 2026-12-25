//! Direct and multi-hop SSH transport for the opt-in SSH build.
mod agent_exec;
mod auth;
mod challenge;
mod connection;
mod docker;
mod facts;
mod forward;
mod metrics;
mod mosh;
mod ops;
mod ops_deep;
mod sftp;
mod terminal;
mod tools;
mod trust;

pub(super) use auth::decode_private_key;
pub(super) use challenge::ChallengeSlot;
pub(super) use forward::Budget as ForwardBudget;

use super::{
    insert_job, pty, valid_key_input, writable_job, Core, Engine, EventKind, Failure, Problem,
    SessionId, Size, SshAuth, SshEndpoint, SshProxyConfig, SshRouteOptions, MAX_SESSIONS,
    MAX_SSH_AGENT_PATH,
};
use challenge::Answer;
use connection::{connect_mosh, connect_route, valid_host, valid_route, NETWORK_LIMIT};
use std::{net::IpAddr, sync::Arc, time::Duration};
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
    #[cfg(unix)]
    agent_forward: trust::AgentForwardSlot,
    docker: docker::Channels,
    mosh_bootstrap: bool,
    docker_child: bool,
}

impl super::Wake {
    fn ssh_tools(&self) -> Option<&Arc<Wake>> {
        match self {
            Self::Ssh(wake) if !wake.mosh_bootstrap && !wake.docker_child => Some(wake),
            _ => None,
        }
    }
}

enum Target {
    Shell {
        route: Vec<SshEndpoint>,
        proxy: Option<SshProxyConfig>,
        agent_forwarding: bool,
    },
    Mosh {
        route: Vec<SshEndpoint>,
        client: String,
    },
}

enum Startup {
    Finished(EventKind),
    Mosh {
        peer: IpAddr,
        bootstrap: mosh::Bootstrap,
        client: String,
    },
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
        self.open_ssh_route_with_options(route, initial, SshRouteOptions::default())
    }

    pub fn open_ssh_route_with_options(
        &self,
        route: Vec<SshEndpoint>,
        initial: Size,
        options: SshRouteOptions,
    ) -> Result<SessionId, Problem> {
        if !initial.is_valid() || !valid_route(&route) {
            return Err(Problem::Invalid);
        }
        let proxy = match options.proxy_url.as_deref() {
            None => None,
            Some(raw) => Some(SshProxyConfig::parse(raw).ok_or(Problem::Invalid)?),
        };
        self.open_ssh_target(
            Target::Shell {
                route,
                proxy,
                agent_forwarding: options.agent_forwarding,
            },
            initial,
        )
    }

    pub fn open_mosh(
        &self,
        endpoint: SshEndpoint,
        client: String,
        initial: Size,
    ) -> Result<SessionId, Problem> {
        self.open_mosh_route(vec![endpoint], client, initial)
    }

    pub fn open_mosh_route(
        &self,
        route: Vec<SshEndpoint>,
        client: String,
        initial: Size,
    ) -> Result<SessionId, Problem> {
        if !initial.is_valid()
            || !valid_route(&route)
            || route.last().is_some_and(|endpoint| matches!(endpoint.auth, SshAuth::PrivateKey))
            || !pty::valid_mosh_client(&client)
        {
            return Err(Problem::Invalid);
        }
        self.open_ssh_target(Target::Mosh { route, client }, initial)
    }

    fn open_ssh_target(&self, target: Target, initial: Size) -> Result<SessionId, Problem> {
        let mut runtime = self.ssh_runtime.lock().map_err(|_| Problem::System)?;
        if runtime.is_none() {
            let mut builder = Builder::new_multi_thread();
            // Unoptimized joined SSH lane futures need more worker stack than Tokio's default.
            #[cfg(debug_assertions)]
            builder.thread_stack_size(8 * 1024 * 1024);
            *runtime = Some(
                builder.worker_threads(2)
                    .max_blocking_threads(MAX_SESSIONS)
                    .thread_name("fastshell-ssh")
                    .enable_all()
                    .build()
                    .map_err(|_| Problem::System)?,
            );
        }
        let runtime = runtime.as_ref().ok_or(Problem::System)?;
        let wake = Arc::new(Wake {
            mosh_bootstrap: matches!(&target, Target::Mosh { .. }),
            ..Wake::default()
        });
        let session = insert_job(&mut self.core.lock(), super::Wake::Ssh(wake.clone()), false)?;
        let core = self.core.clone();
        runtime.spawn(async move {
            let connection_core = core.clone();
            let connection_wake = wake.clone();
            let run = tokio::spawn(async move {
                let wake = connection_wake;
                let (changed, mut changes) = watch::channel(false);
                let connect = async {
                    match target {
                        Target::Shell {
                            route,
                            proxy,
                            agent_forwarding,
                        } => connect_route(
                            &connection_core,
                            session,
                            &wake,
                            route,
                            proxy,
                            agent_forwarding,
                            initial,
                            &changed,
                        )
                        .await
                        .map(Startup::Finished),
                        Target::Mosh { route, client } => {
                            let (peer, bootstrap) =
                                connect_mosh(&connection_core, session, route, &changed).await?;
                            Ok(Startup::Mosh { peer, bootstrap, client })
                        }
                    }
                };
                tokio::select! {
                    biased;
                    _ = wake.cancel.notified() => Ok(Startup::Finished(EventKind::Cancelled)),
                    _ = changes.changed() => Err(Failure::SshHostChanged),
                    _ = wake.forwards.unsafe_remote_state.notified() => Err(Failure::SshTransportLost),
                    result = connect => {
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
                Ok(Ok(Startup::Finished(event))) => event,
                Ok(Ok(Startup::Mosh { peer, bootstrap, client })) => {
                    match mosh::handoff(&core, session, &wake, initial, client, peer, bootstrap).await {
                        Ok(()) => return, // The PTY worker has delivered the final event.
                        Err(event) => event,
                    }
                }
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
        #[cfg(unix)]
        let valid_agent_path = path.starts_with('/');
        #[cfg(windows)]
        let valid_agent_path = path.starts_with(r"\\.\pipe\") || std::path::Path::new(&path).is_absolute();
        if path.len() > MAX_SSH_AGENT_PATH
            || (!path.is_empty() && (!valid_agent_path || path.chars().any(char::is_control)))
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
