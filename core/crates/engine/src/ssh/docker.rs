//! Typed Docker requests for an authenticated SSH session. Never run caller-provided shell text.
use super::{connection::net, terminal, trust::Handle, Wake};
use crate::{insert_job, writable_job, Core, Engine, EventKind, Failure, Problem, SessionId, Size, SshTool};
use russh::{client, Channel};
use std::{sync::{Arc, Mutex, Weak}, time::Duration};
use tokio::{sync::watch, time::timeout};

pub(super) const PROBE: i32 = 12;
pub(super) const LIST: i32 = 13;
pub(super) const INSPECT: i32 = 14;
pub(super) const START: i32 = 15;
pub(super) const STOP: i32 = 16;
pub(super) const RESTART: i32 = 21;
pub(super) const STATS: i32 = 22;
const PAGE: usize = 20;
const LIMIT: usize = 500;
const STATS_LIMIT: usize = 50;
const END: &str = "FASTSHELL_DOCKER_END";
// Ignore Docker contexts and DOCKER_HOST so that labels are only interpreted on the SSH host.
// Only fixed Unix sockets are used; rootless uses the authenticated user's numeric UID.
const SETUP: &str = r#"
unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH
rootless() {
    uid=$(id -u) || return 1
    case "$uid" in ''|*[!0-9]*) return 1 ;; esac
    socket="/run/user/$uid/docker.sock"
}
run_docker() { command docker --host "unix://$socket" "$@"; }
"#;
const ROW: &str = r#"[{{json .ID}},{{json .Names}},{{json .State}},{{json .RunningFor}},{{json .Status}}]"#;
const DETAIL: &str = r#"{"id":{{json .Id}},"state":{{json .State.Status}},"published":{{json .NetworkSettings.Ports}},"configured":{{json .HostConfig.PortBindings}},"workingDirectory":{{json (index .Config.Labels "com.docker.compose.project.working_dir")}},"files":{{json (index .Config.Labels "com.docker.compose.project.config_files")}}}"#;

pub(super) fn is_operation(operation: i32) -> bool {
    matches!(operation, PROBE..=STOP | RESTART | STATS)
}

pub(super) fn command(tool: &SshTool) -> Option<String> {
    let (operation, path, other) = (tool.operation, tool.path.as_str(), tool.other.as_str());
    let body = if operation == PROBE {
        if !path.is_empty() || !other.is_empty() { return None; }
        // A client binary alone isn't enough: the user must be able to list containers.
        return Some(shell(&format!(r#"{SETUP}
can_list() {{ run_docker container ls --all --last 1 --format '{{{{.ID}}}}' >/dev/null 2>&1; }}
if rootless && [ -S "$socket" ] && can_list; then printf 'rootless\n'; exit 0; fi
socket=/var/run/docker.sock
if [ -S "$socket" ] && can_list; then printf 'system\n'; exit 0; fi
exit 1
"#)));
    } else {
        match operation {
            LIST => {
                let offset: usize = path.parse().ok()?;
                if offset >= LIMIT || offset % PAGE != 0 || path != offset.to_string() { return None; }
                let last = offset + PAGE + 1;
                let first = offset.max(1);
                // One overlap row lets the app detect a moving list; one lookahead row indicates more pages.
                // The success marker distinguishes an empty list from an upstream Docker CLI error.
                format!("{{ run_docker container ls --all --last {last} --no-trunc --format '{ROW}' && printf '%s\\n' '{END}'; }} | awk 'NR >= {first} || $0 == \"{END}\"'")
            }
            INSPECT | START | STOP | RESTART => {
                if !valid_id(path) { return None; }
                match operation {
                    INSPECT => format!("run_docker container inspect --format '{DETAIL}' -- {path}"),
                    RESTART => format!("run_docker container restart -- {path} >/dev/null || exit 1\nprintf 'ok\\n'"),
                    START | STOP => {
                        let (allowed, action) = if operation == START { ("created|exited", "start") }
                            else { ("running|restarting", "stop") };
                        format!(r#"
state=$(run_docker container inspect --format '{{{{.State.Status}}}}' -- {path}) || exit 1
case "$state" in {allowed}) ;; *) printf 'stale\n'; exit 0 ;; esac
run_docker container {action} -- {path} >/dev/null || exit 1
printf 'ok\n'
"#)
                    }
                    _ => unreachable!(),
                }
            }
            STATS => {
                if !path.is_empty() { return None; }
                format!(r#"
ids=$(run_docker container ls --quiet | head -n {STATS_LIMIT}) || exit 1
[ -z "$ids" ] && exit 0
run_docker container stats --no-stream --format '{{{{json .}}}}' -- $ids
"#)
            }
            _ => return None,
        }
    };
    socket_command(other, &body)
}

pub(super) fn trim_stats_lines(bytes: Vec<u8>) -> Result<Vec<u8>, i32> {
    if bytes.len() <= crate::MIN_BATCH {
        return Ok(bytes);
    }
    let mut keep = 0;
    let mut rows = 0;
    for line in bytes.split_inclusive(|&b| b == b'\n') {
        if rows >= STATS_LIMIT || keep + line.len() > crate::MIN_BATCH {
            break;
        }
        keep += line.len();
        rows += 1;
    }
    Ok(bytes[..keep].to_vec())
}

fn socket_command(socket: &str, body: &str) -> Option<String> {
    let select = match socket {
        "rootless" => "rootless || exit 1",
        "system" => "socket=/var/run/docker.sock",
        _ => return None,
    };
    Some(shell(&format!("{SETUP}\n{select}\n[ -S \"$socket\" ] || exit 1\n{body}")))
}

fn stream_command(container: &str, socket: &str, interactive: bool) -> Option<String> {
    if !valid_id(container) {
        return None;
    }
    let body = if interactive {
        format!(
            "exec docker --host \"unix://$socket\" container exec -it -- {container} /bin/sh -c 'if [ -x /bin/bash ]; then exec /bin/bash -i; else exec /bin/sh -i; fi'"
        )
    } else {
        // With no PTY, an idle CLI can survive a channel close until it next
        // writes. Keep stdin open and stop the follower on EOF or hangup.
        format!(r#"
exec 3<&0
docker --host "unix://$socket" container logs --tail 100 --follow -- {container} </dev/null 3<&- &
logs=$!
trap 'kill "$logs" 2>/dev/null; wait "$logs"; exit 1' HUP TERM
( IFS= read -r unused || kill -TERM "$$" ) <&3 &
watcher=$!
wait "$logs"
status=$?
kill "$watcher" 2>/dev/null
wait "$watcher" 2>/dev/null
exit "$status"
"#)
    };
    socket_command(socket, &body)
}

/// The final SSH shell publishes a weak handle for its children, not a new
/// connection or credentials. Dropping the owner wakes every borrowed channel.
#[derive(Default)]
pub(super) struct Channels(Mutex<Option<(Weak<Handle>, watch::Sender<()>)>>);

pub(super) struct Owner<'a>(&'a Channels);

impl Channels {
    pub(super) fn enable(&self, handle: &Arc<Handle>) -> Owner<'_> {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((Arc::downgrade(handle), watch::channel(()).0));
        Owner(self)
    }

    fn borrow(&self) -> Result<(Weak<Handle>, watch::Receiver<()>), Problem> {
        let endpoint = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let (handle, lifetime) = endpoint.as_ref().ok_or(Problem::Closed)?;
        Ok((handle.clone(), lifetime.subscribe()))
    }
}

impl Drop for Owner<'_> {
    fn drop(&mut self) {
        self.0.0.lock().unwrap_or_else(|e| e.into_inner()).take();
    }
}

impl Engine {
    pub fn open_docker(&self, parent: SessionId, initial: Size, interactive: bool,
                       container: &str, socket: &str) -> Result<SessionId, Problem> {
        let command = stream_command(container, socket, interactive).ok_or(Problem::Invalid)?;
        if !initial.is_valid() { return Err(Problem::Invalid); }
        let runtime = self.ssh_runtime.lock().map_err(|_| Problem::System)?;
        let runtime = runtime.as_ref().ok_or(Problem::NotFound)?;
        let core = self.core.clone();
        let wake = Arc::new(Wake { docker_child: true, ..Wake::default() });
        let (session, handle, lifetime) = {
            let mut state = core.lock();
            let job = writable_job(&mut state, parent)?;
            let owner = job.wake.ssh_tools().ok_or(Problem::Unavailable)?;
            if !job.accepting_input { return Err(Problem::Closed); }
            let (handle, lifetime) = owner.docker.borrow()?;
            let session = insert_job(&mut state, crate::Wake::Ssh(wake.clone()), false)?;
            (session, handle, lifetime)
        };
        runtime.spawn(async move {
            let live_core = core.clone();
            let run = tokio::spawn(async move {
                run_stream(&live_core, session, &wake, handle, lifetime, initial, interactive, command).await
            });
            let event = match run.await {
                Ok(Ok(event)) => event,
                Ok(Err(failure)) => EventKind::Failed(failure),
                Err(_) => EventKind::Failed(Failure::Internal),
            };
            core.finish(session, event);
        });
        Ok(session)
    }
}

struct CloseStreamOnDrop(Option<Channel<client::Msg>>);

impl Drop for CloseStreamOnDrop {
    fn drop(&mut self) {
        if let Some(channel) = self.0.take() {
            // A bare russh Channel does not close on drop.
            drop(channel.into_stream());
        }
    }
}

async fn run_stream(
    core: &Core, session: SessionId, wake: &Wake, handle: Weak<Handle>,
    mut lifetime: watch::Receiver<()>, initial: Size, interactive: bool, command: String,
) -> Result<EventKind, Failure> {
    // Do not abandon a pending channel-open request during cancellation: russh
    // cannot close it until the peer acknowledges it. Opening is time-bounded.
    writable_job(&mut core.lock(), session).map_err(|_| Failure::SshTransportLost)?;
    let handle = handle.upgrade().ok_or(Failure::SshTransportLost)?;
    let channel = net(handle.channel_open_session(), Failure::SshShellRejected).await?;
    let mut guard = CloseStreamOnDrop(Some(channel));
    drop(handle);
    let channel = guard.0.as_mut().expect("channel guard owns the stream");
    let startup = tokio::select! {
        biased;
        _ = wake.cancel.notified() => Err(Failure::SshTransportLost),
        _ = lifetime.changed() => Err(Failure::SshTransportLost),
        result = async {
            let mut early_output = Vec::new();
            if interactive {
                terminal::request_pty(core, session, channel, initial, &mut early_output).await?;
            }
            net(channel.exec(true, command), Failure::SshShellRejected).await?;
            terminal::confirm_request(channel, &mut early_output).await?;
            Ok(early_output)
        } => result,
    };
    let (mut read, write) = guard.0.take().expect("channel guard owns the stream").split();
    let result = match startup {
        Err(failure) => Err(failure),
        Ok(early_output) => tokio::select! {
            biased;
            _ = wake.cancel.notified() => Ok(EventKind::Cancelled),
            _ = lifetime.changed() => Err(Failure::SshTransportLost),
            result = async {
                core.started_with_input(session, interactive);
                terminal::output(core, session, wake, &early_output).await?;
                tokio::select! {
                    result = terminal::read_output(core, session, wake, &mut read) => result,
                    result = terminal::write_input(core, session, wake, &write), if interactive => result,
                }
            } => result,
        },
    };
    // In particular, send EOF to the non-PTY wrapper so it kills `docker logs`
    // even when the container itself is quiet. Normal exit has already closed.
    if !matches!(result, Ok(EventKind::Exited { .. })) {
        let _ = timeout(Duration::from_secs(1), async {
            if !interactive { let _ = write.eof().await; }
            write.close().await
        }).await;
    }
    result
}

fn valid_id(id: &str) -> bool {
    id.len() == 64 && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn shell(script: &str) -> String {
    format!("/bin/sh -c '{}'", script.replace('\'', "'\\''"))
}
