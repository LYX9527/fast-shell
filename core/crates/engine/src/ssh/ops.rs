//! SSH public-key installation (`op = 19`), remote server operations (`op = 20`),
//! active PTY foreground/shell CWD probe (`op = 23`), listening-socket firewall matrix (`op = 27`),
//! and shared TSV/port parsers. Deep host & network operations (`op = 24, 25, 26, 28`) live in
//! `ops_deep` and are re-exported here.

pub(super) use super::ops_deep::*;

use super::auth::decode_base64_strict;
use super::tools::{MALFORMED, REJECTED, UNAVAILABLE};
use crate::{SshTool, MIN_BATCH};
use std::collections::HashSet;
use std::fmt::Write as _;

pub(super) const DEPLOY_KEY: i32 = 19;
pub(super) const SERVER_OPS: i32 = 20;
pub(super) const CWD_PROBE: i32 = 23;
pub(super) const FIREWALL_MATRIX: i32 = 27;

/// Channel read ceiling for ops `20` and `23..=28` before structured wire truncation.
pub(super) const MAX_RAW_OUTPUT: usize = 48 * 1024;
/// Maximum wire payload for an `FS_EVENT_SSH_TOOL_RESULT` so every event fits a single 32 KiB batch.
pub(super) const MAX_TOOL_RESULT: usize = 32 * 1024;

const MAX_PS_ROWS: usize = 60;
const MAX_PORT_ROWS: usize = 200;

pub(super) const DEPLOY_KEY_COMMAND: &str = r#"exec /bin/sh -c '
LC_ALL=C
PATH=/usr/bin:/bin
export LC_ALL PATH
exec 2>/dev/null
[ -n "${HOME:-}" ] || exit 1
IFS= read -r key || [ -n "$key" ] || exit 1
[ -n "$key" ] || exit 1
umask 077 && mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" && touch "$HOME/.ssh/authorized_keys" && chmod 600 "$HOME/.ssh/authorized_keys" || exit 1
if grep -qxF -e "$key" "$HOME/.ssh/authorized_keys"; then
    printf "already_installed\n"
else
    if [ -s "$HOME/.ssh/authorized_keys" ] && [ -n "$(tail -c 1 "$HOME/.ssh/authorized_keys")" ]; then
        printf "\n" >> "$HOME/.ssh/authorized_keys" || exit 1
    fi
    printf "%s\n" "$key" >> "$HOME/.ssh/authorized_keys" || exit 1
    printf "installed\n"
fi
'"#;

const PS_CPU_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_OPS_PS'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-ps-v1\n'
if [ "$(uname -s)" = Linux ]; then
    ps -ww -eo pid=,user=,pcpu=,pmem=,rss=,comm=,args= --sort=-pcpu | head -n 60
else
    ps -axo pid=,user=,pcpu=,pmem=,rss=,comm=,args= -ww -r | head -n 60
fi
exit 0
FASTSHELL_OPS_PS
"#;

const PS_MEM_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_OPS_PS_MEM'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-ps-v1\n'
if [ "$(uname -s)" = Linux ]; then
    ps -ww -eo pid=,user=,pcpu=,pmem=,rss=,comm=,args= --sort=-rss | head -n 60
else
    ps -axo pid=,user=,pcpu=,pmem=,rss=,comm=,args= -ww -m | head -n 60
fi
exit 0
FASTSHELL_OPS_PS_MEM
"#;

const PORTS_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_OPS_PORTS'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
if command -v ss >/dev/null 2>&1; then
    printf 'fastshell-ports-ss\n'
    ss -tulpnH | head -n 220
    exit 0
fi
if [ "$(uname -s)" = Linux ] && command -v netstat >/dev/null 2>&1; then
    printf 'fastshell-ports-netstat\n'
    netstat -tulnp | head -n 220
    exit 0
fi
if command -v lsof >/dev/null 2>&1; then
    printf 'fastshell-ports-lsof\n'
    lsof -iTCP -sTCP:LISTEN -P -n | head -n 220
    exit 0
fi
if command -v netstat >/dev/null 2>&1; then
    printf 'fastshell-ports-netstat\n'
    netstat -tulnp | head -n 220
    exit 0
fi
exit 1
FASTSHELL_OPS_PORTS
"#;

pub(super) const CWD_PROBE_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_CWD_PROBE'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
uid=$(id -u 2>/dev/null || printf '')
sshd_pid="${PPID:-0}"
cwd=''
if [ "$(uname -s)" = Linux ] && [ -d /proc ] && [ -n "$uid" ]; then
    ps_rows=$(ps -u "$uid" -o pid=,ppid=,tty=,stat=,comm= 2>/dev/null)
    target_tty=''
    session_sh=0
    if [ "$sshd_pid" -gt 1 ] 2>/dev/null; then
        while read -r pid ppid tty stat comm; do
            [ -n "$pid" ] || continue
            [ "$pid" = "$$" ] && continue
            [ "$ppid" = "$sshd_pid" ] || continue
            case "$tty" in
                pts/*|tty[0-9]*)
                    target_tty="$tty"
                    session_sh="$pid"
                    break
                    ;;
            esac
        done <<EOF
$ps_rows
EOF
    fi
    best_fg=0
    best_sh="$session_sh"
    while read -r pid ppid tty stat comm; do
        [ -n "$pid" ] || continue
        [ "$pid" = "$$" ] && continue
        case "$tty" in
            pts/*|tty[0-9]*) ;;
            *) continue ;;
        esac
        if [ -n "$target_tty" ] && [ "$tty" != "$target_tty" ]; then
            continue
        fi
        case "$stat" in
            *+*)
                if [ "$pid" -gt "$best_fg" ] 2>/dev/null; then best_fg="$pid"; fi
                ;;
        esac
        case "$comm" in
            bash|-bash|zsh|-zsh|fish|-fish|sh|-sh|ash|-ash|ksh|-ksh|dash|-dash)
                if [ "$pid" -gt "$best_sh" ] 2>/dev/null; then best_sh="$pid"; fi
                ;;
        esac
    done <<EOF
$ps_rows
EOF
    for candidate in "$best_fg" "$best_sh" "$session_sh"; do
        [ "$candidate" -gt 0 ] 2>/dev/null || continue
        if [ -r "/proc/$candidate/cwd" ]; then
            cwd=$(readlink "/proc/$candidate/cwd" 2>/dev/null || (cd -P "/proc/$candidate/cwd" 2>/dev/null && pwd -P))
            case "$cwd" in /*) break ;; *) cwd='' ;; esac
        fi
    done
elif [ -n "$uid" ] && command -v lsof >/dev/null 2>&1; then
    ps_rows=$(ps -u "$uid" -o pid=,ppid=,tty=,stat=,comm= 2>/dev/null)
    target_tty=''
    session_sh=0
    if [ "$sshd_pid" -gt 1 ] 2>/dev/null; then
        while read -r pid ppid tty stat comm; do
            [ -n "$pid" ] || continue
            [ "$pid" = "$$" ] && continue
            [ "$ppid" = "$sshd_pid" ] || continue
            case "$tty" in
                ''|'?'|'??'|'-') continue ;;
                *)
                    target_tty="$tty"
                    session_sh="$pid"
                    break
                    ;;
            esac
        done <<EOF
$ps_rows
EOF
    fi
    best_fg=0
    best_sh="$session_sh"
    while read -r pid ppid tty stat comm; do
        [ -n "$pid" ] || continue
        [ "$pid" = "$$" ] && continue
        case "$tty" in
            ''|'?'|'??'|'-') continue ;;
        esac
        if [ -n "$target_tty" ] && [ "$tty" != "$target_tty" ]; then
            continue
        fi
        case "$stat" in
            *+*)
                if [ "$pid" -gt "$best_fg" ] 2>/dev/null; then best_fg="$pid"; fi
                ;;
        esac
        case "$comm" in
            *zsh|*bash|*fish|sh|-sh|ksh|-ksh|dash|-dash)
                if [ "$pid" -gt "$best_sh" ] 2>/dev/null; then best_sh="$pid"; fi
                ;;
        esac
    done <<EOF
$ps_rows
EOF
    for candidate in "$best_fg" "$best_sh" "$session_sh"; do
        [ "$candidate" -gt 0 ] 2>/dev/null || continue
        cwd=$(lsof -a -p "$candidate" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
        case "$cwd" in /*) break ;; *) cwd='' ;; esac
    done
fi
case "$cwd" in
    /*) ;;
    *) cwd=$(pwd -P 2>/dev/null || printf '/') ;;
esac
case "$cwd" in
    /*) ;;
    *) cwd='/' ;;
esac
printf 'fastshell-cwd-v1\n%s\n' "$cwd"
exit 0
FASTSHELL_CWD_PROBE
"#;

const FIREWALL_MATRIX_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_FW_MATRIX'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-fw-raw-v1\n'
engine='none	inactive'
rules=''
if command -v ufw >/dev/null 2>&1; then
    ufw_out=$(ufw status 2>/dev/null || sudo -n ufw status 2>/dev/null || true)
    case "$ufw_out" in
        *'Status: active'*)
            engine='ufw	active'
            rules="$ufw_out"
            ;;
        *'Status: inactive'*)
            engine='ufw	inactive'
            ;;
    esac
fi
if [ "$engine" = 'none	inactive' ] || [ "$engine" = 'ufw	inactive' ]; then
    if command -v firewall-cmd >/dev/null 2>&1; then
        fw_state=$(firewall-cmd --state 2>/dev/null || sudo -n firewall-cmd --state 2>/dev/null || true)
        if [ "$fw_state" = 'running' ]; then
            engine='firewalld	active'
            fw_ports=$(firewall-cmd --list-ports 2>/dev/null || sudo -n firewall-cmd --list-ports 2>/dev/null || true)
            fw_svcs=$(firewall-cmd --list-services 2>/dev/null || sudo -n firewall-cmd --list-services 2>/dev/null || true)
            rules=$(printf 'ports: %s\nservices: %s\n' "$fw_ports" "$fw_svcs")
        elif [ "$engine" = 'none	inactive' ] && [ -n "$fw_state" ]; then
            engine='firewalld	inactive'
        fi
    fi
fi
case "$engine" in
    *active) ;;
    *)
        if command -v iptables >/dev/null 2>&1; then
            ipt_out=$(iptables -S INPUT 2>/dev/null || sudo -n iptables -S INPUT 2>/dev/null || true)
            if [ -n "$ipt_out" ]; then
                line_cnt=$(printf '%s\n' "$ipt_out" | wc -l | tr -d ' ')
                if [ "${line_cnt:-0}" -gt 1 ] || printf '%s\n' "$ipt_out" | grep -qE '^-P INPUT (DROP|REJECT)'; then
                    engine='iptables	active'
                else
                    engine='iptables	accept-all'
                fi
                rules="$ipt_out"
            fi
        fi
        ;;
esac
printf '# ENGINE\n%s\n# RULES\n' "$engine"
if [ -n "$rules" ]; then
    printf '%s\n' "$rules" | head -n 140
fi
if command -v ss >/dev/null 2>&1; then
    printf '# PORTS:ss\n'
    ss -tulpnH | head -n 220
elif [ "$(uname -s)" = Linux ] && command -v netstat >/dev/null 2>&1; then
    printf '# PORTS:netstat\n'
    netstat -tulnp | head -n 220
elif command -v lsof >/dev/null 2>&1; then
    printf '# PORTS:lsof\n'
    lsof -iTCP -sTCP:LISTEN -P -n | head -n 220
elif command -v netstat >/dev/null 2>&1; then
    printf '# PORTS:netstat\n'
    netstat -tulnp | head -n 220
else
    printf '# PORTS:none\n'
fi
exit 0
FASTSHELL_FW_MATRIX
"#;

/// Validates an OpenSSH single-line public key or certificate from `tool.other` (or `tool.path`).
/// Returns the sanitized single-line public key without a trailing newline.
pub(super) fn validated_public_key(tool: &SshTool) -> Option<String> {
    let raw = match (tool.path.is_empty(), tool.other.is_empty()) {
        (true, false) => tool.other.as_str(),
        (false, true) => tool.path.as_str(),
        _ => return None,
    };
    validate_public_key_str(raw)
}

fn validate_public_key_str(raw: &str) -> Option<String> {
    if raw.is_empty()
        || raw.len() > 16 * 1024
        || raw.bytes().any(|b| matches!(b, b'\n' | b'\r' | b'\0'))
        || raw.chars().any(char::is_control)
    {
        return None;
    }
    let trimmed = raw.trim_matches(' ');
    let (algo, rest) = trimmed.split_once(' ')?;
    if !valid_key_algo(algo) {
        return None;
    }
    let rest = rest.trim_start_matches(' ');
    let (b64, comment) = match rest.split_once(' ') {
        Some((b, c)) => (b, c.trim()),
        None => (rest, ""),
    };
    if b64.len() < 16 {
        return None;
    }
    let decoded = decode_base64_strict(b64)?;
    // Every OpenSSH public-key / certificate wire blob begins with a uint32-prefixed algorithm identifier.
    if decoded.len() <= 4 {
        return None;
    }
    let algo_len = u32::from_be_bytes([decoded[0], decoded[1], decoded[2], decoded[3]]) as usize;
    if decoded.len() <= 4 + algo_len {
        return None;
    }
    let blob_algo = &decoded[4..4 + algo_len];
    let header_matches = blob_algo == algo.as_bytes()
        || (matches!(
            algo,
            "rsa-sha2-256-cert-v01@openssh.com" | "rsa-sha2-512-cert-v01@openssh.com"
        ) && blob_algo == b"ssh-rsa-cert-v01@openssh.com");
    if !header_matches {
        return None;
    }
    Some(if comment.is_empty() {
        format!("{algo} {b64}")
    } else {
        format!("{algo} {b64} {comment}")
    })
}

fn valid_key_algo(algo: &str) -> bool {
    let valid_chars = algo
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'-' | b'.' | b'@'));
    valid_chars
        && matches!(
            algo,
            "ssh-ed25519"
                | "ssh-rsa"
                | "ecdsa-sha2-nistp256"
                | "ecdsa-sha2-nistp384"
                | "ecdsa-sha2-nistp521"
                | "sk-ssh-ed25519@openssh.com"
                | "sk-ecdsa-sha2-nistp256@openssh.com"
                | "ssh-ed25519-cert-v01@openssh.com"
                | "ssh-rsa-cert-v01@openssh.com"
                | "rsa-sha2-256-cert-v01@openssh.com"
                | "rsa-sha2-512-cert-v01@openssh.com"
                | "ecdsa-sha2-nistp256-cert-v01@openssh.com"
                | "ecdsa-sha2-nistp384-cert-v01@openssh.com"
                | "ecdsa-sha2-nistp521-cert-v01@openssh.com"
                | "sk-ssh-ed25519-cert-v01@openssh.com"
                | "sk-ecdsa-sha2-nistp256-cert-v01@openssh.com"
        )
}

pub(super) fn parse_deploy_key_output(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    match std::str::from_utf8(bytes).ok().map(str::trim) {
        Some("already_installed") => Ok(b"already_installed".to_vec()),
        Some("installed") => Ok(b"installed".to_vec()),
        _ => Err(MALFORMED),
    }
}

pub(super) enum OpsAction {
    Ps { by_mem: bool },
    Ports,
    Kill { signal: &'static str, pid: u32 },
}

pub(super) fn parse_ops_request(tool: &SshTool) -> Option<OpsAction> {
    match tool.path.as_str() {
        "ps" => match tool.other.as_str() {
            "" | "cpu" => Some(OpsAction::Ps { by_mem: false }),
            "mem" => Some(OpsAction::Ps { by_mem: true }),
            _ => None,
        },
        "ports" if tool.other.is_empty() => Some(OpsAction::Ports),
        "kill" => {
            let (sig, raw_pid) = tool.other.split_once(':')?;
            let signal = match sig {
                "TERM" => "TERM",
                "KILL" => "KILL",
                _ => return None,
            };
            if raw_pid.is_empty()
                || raw_pid.starts_with('0')
                || !raw_pid.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            let pid = raw_pid.parse::<u32>().ok()?;
            // Reject PID <= 1 (never signal init / process group 0 / negative groups).
            if pid <= 1 || i32::try_from(pid).is_err() {
                return None;
            }
            Some(OpsAction::Kill { signal, pid })
        }
        _ => None,
    }
}

impl OpsAction {
    pub(super) fn command(&self) -> String {
        match *self {
            Self::Ps { by_mem: false } => PS_CPU_COMMAND.to_owned(),
            Self::Ps { by_mem: true } => PS_MEM_COMMAND.to_owned(),
            Self::Ports => PORTS_COMMAND.to_owned(),
            Self::Kill { signal, pid } => {
                format!("exec /bin/sh -c 'kill -{signal} {pid} && printf \"ok\\n\"'")
            }
        }
    }

    pub(super) fn parse_output(&self, bytes: &[u8]) -> Result<Vec<u8>, i32> {
        match self {
            Self::Ps { .. } => parse_ps(bytes),
            Self::Ports => parse_ports(bytes),
            Self::Kill { .. } => match std::str::from_utf8(bytes).ok().map(str::trim) {
                Some("ok") => Ok(b"ok".to_vec()),
                _ => Err(REJECTED),
            },
        }
    }
}

// op = 23: FS_SSH_CWD_PROBE

pub(super) fn valid_cwd_probe(tool: &SshTool) -> bool {
    tool.file.is_none() && tool.path.is_empty() && tool.other.is_empty()
}

pub(super) fn parse_cwd_output(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes
        .strip_prefix(b"fastshell-cwd-v1\n")
        .ok_or(MALFORMED)?;
    let text = std::str::from_utf8(body).map_err(|_| MALFORMED)?;
    let line = text
        .lines()
        .next()
        .map(|l| l.trim_end_matches('\r'))
        .ok_or(MALFORMED)?;
    if line.is_empty()
        || line.len() > 4096
        || !line.starts_with('/')
        || line.chars().any(char::is_control)
    {
        return Err(MALFORMED);
    }
    Ok(format!("fastshell-cwd-v1\n{line}\n").into_bytes())
}

// op = 27: FS_SSH_FIREWALL_MATRIX

pub(super) fn valid_firewall_request(tool: &SshTool) -> bool {
    tool.file.is_none()
        && tool.path.is_empty()
        && matches!(tool.other.as_str(), "" | "list" | "matrix")
}

pub(super) fn firewall_command() -> &'static str {
    FIREWALL_MATRIX_COMMAND
}

pub(super) fn parse_firewall_output(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes
        .strip_prefix(b"fastshell-fw-raw-v1\n")
        .ok_or(MALFORMED)?;
    let text = std::str::from_utf8(body).map_err(|_| MALFORMED)?;

    let (before_ports, ports_kind, ports_body) =
        if let Some((pre, rest)) = text.split_once("\n# PORTS:") {
            let (kind, pbody) = rest.split_once('\n').unwrap_or((rest, ""));
            (pre, kind.trim(), pbody)
        } else {
            return Err(MALFORMED);
        };

    let after_engine = before_ports
        .strip_prefix("# ENGINE\n")
        .ok_or(MALFORMED)?;
    let (engine_line, rules_body) = after_engine
        .split_once("\n# RULES\n")
        .or_else(|| {
            after_engine
                .strip_suffix("\n# RULES")
                .map(|eng| (eng, ""))
        })
        .ok_or(MALFORMED)?;

    let entries = match ports_kind {
        "ss" => parse_ss_ports(ports_body),
        "netstat" => parse_netstat_ports(ports_body),
        "lsof" => parse_lsof_ports(ports_body),
        "none" => Vec::new(),
        _ => return Err(MALFORMED),
    };

    let mut out = String::from("fastshell-fw-v1\n# ENGINE\n");
    out.push_str(engine_line.trim());
    out.push_str("\n# RULES\n");
    for line in rules_body.lines().take(140) {
        let trimmed = line.trim_end_matches('\r');
        if out.len() + trimmed.len() + 16 > MAX_TOOL_RESULT / 2 {
            break;
        }
        out.push_str(trimmed);
        out.push('\n');
    }
    out.push_str("# PORTS\n");
    let mut seen = HashSet::new();
    let mut count = 0;
    for (proto, addr, port, pid, proc_name) in entries {
        if count >= MAX_PORT_ROWS {
            break;
        }
        if !seen.insert((proto.clone(), addr.clone(), port, pid.clone())) {
            continue;
        }
        let mut row = String::new();
        let _ = writeln!(row, "{proto}\t{addr}\t{port}\t{pid}\t{proc_name}");
        if out.len() + row.len() > MAX_TOOL_RESULT {
            break;
        }
        out.push_str(&row);
        count += 1;
    }
    Ok(out.into_bytes())
}

// Shared TSV and listening-port helpers

pub(super) fn clean_field(raw: &str, max_chars: usize) -> String {
    let mut out = String::new();
    for ch in raw.chars() {
        if ch.is_control() || ch == '\t' {
            out.push(' ');
        } else {
            out.push(ch);
        }
        if out.len() >= max_chars {
            break;
        }
    }
    let trimmed = out.trim();
    if trimmed.is_empty() {
        "-".to_owned()
    } else {
        trimmed.to_owned()
    }
}

pub(super) fn skip_n_tokens(mut s: &str, count: usize) -> &str {
    for _ in 0..count {
        s = s.trim_start();
        let end = s.find(char::is_whitespace).unwrap_or(s.len());
        s = &s[end..];
    }
    s
}

fn parse_ps(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes
        .strip_prefix(b"fastshell-ps-v1\n")
        .ok_or(MALFORMED)?;
    let text = std::str::from_utf8(body).map_err(|_| MALFORMED)?;
    let mut wire = String::new();
    let mut count = 0;

    for line in text.lines() {
        if count >= MAX_PS_ROWS {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut iter = trimmed.split_whitespace();
        let (Some(pid), Some(user), Some(pcpu), Some(pmem), Some(rss)) = (
            iter.next(),
            iter.next(),
            iter.next(),
            iter.next(),
            iter.next(),
        ) else {
            continue;
        };
        if !pid.bytes().all(|b| b.is_ascii_digit()) || !rss.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let rest = skip_n_tokens(trimmed, 5).trim_start();
        if rest.is_empty() {
            continue;
        }
        let (raw_comm, raw_args) = split_comm_and_args(rest);
        let comm = clean_field(raw_comm, 32);
        let args = clean_field(raw_args, 512);
        let mut row = String::new();
        let _ = writeln!(
            row,
            "{}\t{}\t{}\t{}\t{}\t{}\t{}",
            pid,
            clean_field(user, 32),
            clean_field(pcpu, 12),
            clean_field(pmem, 12),
            rss,
            comm,
            args
        );
        if wire.len() + row.len() > MAX_TOOL_RESULT {
            break;
        }
        wire.push_str(&row);
        count += 1;
    }

    if wire.is_empty() && !text.trim().is_empty() {
        return Err(UNAVAILABLE);
    }
    Ok(wire.into_bytes())
}

fn split_comm_and_args(rest: &str) -> (&str, &str) {
    // On macOS `comm=,args=` truncates `comm` to 16 chars (e.g. `/System/Library/ /System/Library/.../daemon`).
    // On Linux `comm=` is <= 15 chars (`TASK_COMM_LEN - 1`), followed by whitespace and `args`.
    let (first, tail) = match rest.split_once(char::is_whitespace) {
        Some((c, a)) => (c, a.trim_start()),
        None => (rest, rest),
    };
    let args = if tail.is_empty() { first } else { tail };
    if first.starts_with('/') && args.starts_with(first) {
        let exe = args.split_whitespace().next().unwrap_or(first);
        let base = exe.rsplit('/').next().filter(|b| !b.is_empty()).unwrap_or(first);
        (base, args)
    } else {
        (first, args)
    }
}

fn parse_ports(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let text = std::str::from_utf8(bytes).map_err(|_| MALFORMED)?;
    let (header, body) = text.split_once('\n').ok_or(MALFORMED)?;
    let entries = match header {
        "fastshell-ports-ss" => parse_ss_ports(body),
        "fastshell-ports-netstat" => parse_netstat_ports(body),
        "fastshell-ports-lsof" => parse_lsof_ports(body),
        _ => return Err(MALFORMED),
    };

    let mut wire = String::new();
    let mut seen = HashSet::new();
    let mut count = 0;
    for (proto, addr, port, pid, proc_name) in entries {
        if count >= MAX_PORT_ROWS {
            break;
        }
        if !seen.insert((proto.clone(), addr.clone(), port, pid.clone())) {
            continue;
        }
        let mut row = String::new();
        let _ = writeln!(row, "{proto}\t{addr}\t{port}\t{pid}\t{proc_name}");
        if wire.len() + row.len() > MIN_BATCH {
            break;
        }
        wire.push_str(&row);
        count += 1;
    }
    Ok(wire.into_bytes())
}

fn split_host_port(endpoint: &str) -> Option<(String, u16)> {
    let (raw_host, raw_port) = endpoint.rsplit_once(':')?;
    let port: u16 = raw_port.parse().ok().filter(|&p| p > 0)?;
    let host = raw_host
        .strip_prefix('[')
        .and_then(|h| h.strip_suffix(']'))
        .unwrap_or(raw_host);
    // Normalize Linux `:::` (`:::80` -> `raw_host == "::"`) and interface zone suffixes (`127.0.0.53%lo`).
    let host = host.split('%').next().unwrap_or(host);
    let normalized = if host.is_empty() { "*" } else { host };
    Some((clean_field(normalized, 64), port))
}

fn parse_ss_ports(body: &str) -> Vec<(String, String, u16, String, String)> {
    let mut out = Vec::new();
    for line in body.lines() {
        let mut cols = line.split_whitespace();
        let (Some(proto), Some(state), Some(_recv), Some(_send), Some(local), Some(_peer)) = (
            cols.next(),
            cols.next(),
            cols.next(),
            cols.next(),
            cols.next(),
            cols.next(),
        ) else {
            continue;
        };
        let proto_lc = proto.to_ascii_lowercase();
        if !matches!(proto_lc.as_str(), "tcp" | "tcp6" | "udp" | "udp6") {
            continue;
        }
        if proto_lc.starts_with("tcp") && state != "LISTEN" {
            continue;
        }
        let Some((addr, port)) = split_host_port(local) else {
            continue;
        };
        let rest: String = cols.collect::<Vec<_>>().join(" ");
        let (pid, proc_name) = extract_ss_users(&rest);
        out.push((proto_lc, addr, port, pid, proc_name));
    }
    out
}

fn extract_ss_users(users: &str) -> (String, String) {
    let proc_name = users
        .split('"')
        .nth(1)
        .map(|s| clean_field(s, 48))
        .unwrap_or_else(|| "-".to_owned());
    let pid = users
        .split("pid=")
        .nth(1)
        .and_then(|s| {
            let digits: String = s.chars().take_while(char::is_ascii_digit).collect();
            (!digits.is_empty()).then_some(digits)
        })
        .unwrap_or_else(|| "-".to_owned());
    (pid, proc_name)
}

fn parse_netstat_ports(body: &str) -> Vec<(String, String, u16, String, String)> {
    let mut out = Vec::new();
    for line in body.lines() {
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() < 6 {
            continue;
        }
        let proto = cols[0].to_ascii_lowercase();
        if !matches!(proto.as_str(), "tcp" | "tcp6" | "udp" | "udp6") {
            continue;
        }
        let is_tcp = proto.starts_with("tcp");
        if is_tcp && cols[5] != "LISTEN" {
            continue;
        }
        let Some((addr, port)) = split_host_port(cols[3]) else {
            continue;
        };
        let prog_col = if is_tcp {
            cols.get(6).copied().unwrap_or("-")
        } else {
            cols.get(5).copied().unwrap_or("-")
        };
        let (pid, proc_name) = if let Some((p, name)) = prog_col.split_once('/') {
            if p.bytes().all(|b| b.is_ascii_digit()) && !p.is_empty() {
                (p.to_owned(), clean_field(name.trim_end_matches(':'), 48))
            } else {
                ("-".to_owned(), "-".to_owned())
            }
        } else {
            ("-".to_owned(), "-".to_owned())
        };
        out.push((proto, addr, port, pid, proc_name));
    }
    out
}

fn parse_lsof_ports(body: &str) -> Vec<(String, String, u16, String, String)> {
    let mut out = Vec::new();
    for line in body.lines() {
        let cols: Vec<&str> = line.split_whitespace().collect();
        if cols.len() < 9 || cols[0] == "COMMAND" {
            continue;
        }
        let proc_raw = cols[0].replace("\\x20", " ");
        let pid = cols[1];
        if !pid.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let family = cols[4];
        let proto = if family == "IPv6" { "tcp6" } else { "tcp" };
        let endpoint = if cols.last() == Some(&"(LISTEN)") {
            cols[cols.len() - 2]
        } else {
            cols[cols.len() - 1]
        };
        let Some((addr, port)) = split_host_port(endpoint) else {
            continue;
        };
        out.push((
            proto.to_owned(),
            addr,
            port,
            pid.to_owned(),
            clean_field(&proc_raw, 48),
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cwd_probe_script_scopes_selection_to_current_sshd_session_tty() {
        // Verify CWD_PROBE_COMMAND inspects `$PPID` (`sshd_pid`) and `ppid=` to bind to `target_tty`
        // rather than blindly picking the highest PID across unrelated SSH tabs of the same UID.
        assert!(CWD_PROBE_COMMAND.contains("sshd_pid=\"${PPID:-0}\""));
        assert!(CWD_PROBE_COMMAND.contains("-o pid=,ppid=,tty=,stat=,comm="));
        assert!(CWD_PROBE_COMMAND.contains("[ \"$tty\" != \"$target_tty\" ]"));
        assert_eq!(
            parse_cwd_output(b"fastshell-cwd-v1\n/var/www/app\n"),
            Ok(b"fastshell-cwd-v1\n/var/www/app\n".to_vec())
        );
    }
}
