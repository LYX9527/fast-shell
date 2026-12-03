//! Typed Docker requests for an authenticated SSH session. Never run caller-provided shell text.
use crate::SshTool;

pub(super) const PROBE: i32 = 12;
pub(super) const LIST: i32 = 13;
pub(super) const INSPECT: i32 = 14;
pub(super) const START: i32 = 15;
pub(super) const STOP: i32 = 16;
const PAGE: usize = 20;
const LIMIT: usize = 500;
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

pub(super) fn is_operation(operation: i32) -> bool { (PROBE..=STOP).contains(&operation) }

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
            INSPECT | START | STOP => {
                if !valid_id(path) { return None; }
                match operation {
                    INSPECT => format!("run_docker container inspect --format '{DETAIL}' -- {path}"),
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
            _ => return None,
        }
    };
    let select = match other {
        "rootless" => "rootless || exit 1",
        "system" => "socket=/var/run/docker.sock",
        _ => return None,
    };
    Some(shell(&format!("{SETUP}\n{select}\n[ -S \"$socket\" ] || exit 1\n{body}")))
}

fn valid_id(id: &str) -> bool {
    id.len() == 64 && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn shell(script: &str) -> String {
    format!("/bin/sh -c '{}'", script.replace('\'', "'\\''"))
}
