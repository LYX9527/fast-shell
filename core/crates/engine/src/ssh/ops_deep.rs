//! Deep zero-agent remote host & network operations:
//! - `op = 24` (`FS_SSH_FILE_TAIL_SLICE`): remote file stat & byte-range / tail slice reader
//! - `op = 25` (`FS_SSH_SYSTEMD_OPS`): systemd service list, journalctl, and unit control
//! - `op = 26` (`FS_SSH_CRONTAB_OPS`): user + system crontab reader and atomic user crontab update
//! - `op = 28` (`FS_SSH_NET_DIAG`): bastion-vantage TCP latency, traceroute, DNS, and TLS PEM chain

use super::auth::decode_base64_strict;
use super::ops::{clean_field, skip_n_tokens, MAX_RAW_OUTPUT, MAX_TOOL_RESULT};
use super::tools::MALFORMED;
use crate::SshTool;
use std::fmt::Write as _;
use std::net::{IpAddr, Ipv6Addr};

pub(super) const FILE_TAIL_SLICE: i32 = 24;
pub(super) const SYSTEMD_OPS: i32 = 25;
pub(super) const CRONTAB_OPS: i32 = 26;
pub(super) const NET_DIAG: i32 = 28;

const MAX_SYSTEMD_ROWS: usize = 250;
const MAX_SLICE_REQUEST_BYTES: usize = 32 * 1024;
const MAX_SLICE_WIRE_BYTES: usize = 28 * 1024;
const MAX_CRONTAB_DECODED_BYTES: usize = 16 * 1024;
const MAX_CRONTAB_OTHER_BYTES: usize = 24 * 1024;

const SYSTEMD_LIST_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_SYSTEMD_LIST'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
command -v systemctl >/dev/null 2>&1 || exit 1
printf 'fastshell-systemd-v1\n'
systemctl list-units --type=service --all --no-pager --no-legend --plain | head -n 260
exit 0
FASTSHELL_SYSTEMD_LIST
"#;

const CRON_LIST_COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_CRON_LIST'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-cron-v1\n# USER_CRONTAB\n'
crontab -l 2>/dev/null || true
printf '\n# SYSTEM_CRONTAB\n'
head -n 80 /etc/crontab 2>/dev/null || true
printf '\n'
exit 0
FASTSHELL_CRON_LIST
"#;

pub(super) const CRON_SET_COMMAND: &str = r#"exec /bin/sh -c '
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
command -v crontab >/dev/null 2>&1 || exit 1
crontab - >/dev/null 2>&1 || exit 1
printf "fastshell-cron-set-v1\nok\n"
'"#;

fn posix_quote(arg: &str) -> String {
    format!("'{}'", arg.replace('\'', "'\\''"))
}

fn parse_prefixed_utf8_lines(bytes: &[u8], prefix: &str) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes.strip_prefix(prefix.as_bytes()).ok_or(MALFORMED)?;
    let text = std::str::from_utf8(body).map_err(|_| MALFORMED)?;
    let mut out = String::from(prefix);
    for line in text.lines() {
        let cleaned = line.trim_end_matches('\r');
        if out.len() + cleaned.len() + 1 > MAX_TOOL_RESULT {
            break;
        }
        out.push_str(cleaned);
        out.push('\n');
    }
    Ok(out.into_bytes())
}

// op = 24: FS_SSH_FILE_TAIL_SLICE

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) enum FileSliceMode {
    Stat,
    Tail { max_bytes: usize },
    Slice { offset: u64, max_bytes: usize },
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct FileSliceAction {
    pub(super) path: String,
    pub(super) mode: FileSliceMode,
}

fn parse_positive_usize_bounded(raw: &str, max: usize) -> Option<usize> {
    if raw.is_empty() || raw.starts_with('0') || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let val: usize = raw.parse().ok()?;
    (1..=max).contains(&val).then_some(val)
}

fn parse_u64_strict(raw: &str) -> Option<u64> {
    if raw.is_empty()
        || (raw.len() > 1 && raw.starts_with('0'))
        || !raw.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let val: u64 = raw.parse().ok()?;
    // Keep within signed 64-bit POSIX shell `$((start + 1))` arithmetic bounds.
    (val <= (i64::MAX as u64) - 65536).then_some(val)
}

pub(super) fn parse_file_slice_request(tool: &SshTool) -> Option<FileSliceAction> {
    if tool.file.is_some()
        || tool.path.is_empty()
        || tool.path.len() > 4096
        || tool.path.bytes().any(|b| matches!(b, 0 | b'\r' | b'\n'))
        || tool.path.chars().any(char::is_control)
    {
        return None;
    }
    let mode = if tool.other == "stat" {
        FileSliceMode::Stat
    } else if let Some(raw_max) = tool.other.strip_prefix("tail:") {
        let requested = parse_positive_usize_bounded(raw_max, MAX_SLICE_REQUEST_BYTES)?;
        FileSliceMode::Tail {
            max_bytes: requested.min(MAX_SLICE_WIRE_BYTES),
        }
    } else if let Some(rest) = tool.other.strip_prefix("slice:") {
        let (raw_off, raw_max) = rest.split_once(':')?;
        let offset = parse_u64_strict(raw_off)?;
        let requested = parse_positive_usize_bounded(raw_max, MAX_SLICE_REQUEST_BYTES)?;
        FileSliceMode::Slice {
            offset,
            max_bytes: requested.min(MAX_SLICE_WIRE_BYTES),
        }
    } else {
        return None;
    };
    Some(FileSliceAction {
        path: tool.path.clone(),
        mode,
    })
}

impl FileSliceAction {
    pub(super) fn command(&self) -> String {
        let calc_body = match self.mode {
            FileSliceMode::Stat => "start=0; len=0; end=0".to_owned(),
            FileSliceMode::Tail { max_bytes } => format!(
                "if [ \"$size\" -le {max_bytes} ]; then start=0; len=\"$size\"; else start=$((size - {max_bytes})); len={max_bytes}; fi; end=$((start + len))"
            ),
            FileSliceMode::Slice { offset, max_bytes } => format!(
                "if [ \"$size\" -le {offset} ]; then start=\"$size\"; len=0; else start={offset}; rem=$((size - start)); if [ \"$rem\" -gt {max_bytes} ]; then len={max_bytes}; else len=\"$rem\"; fi; fi; end=$((start + len))"
            ),
        };
        let script = format!(
            r#"LC_ALL=C
PATH=/usr/bin:/bin
export LC_ALL PATH
exec 2>/dev/null
[ -f "$1" ] && [ -r "$1" ] || exit 1
meta=$(stat -L -c "%s %Y" -- "$1" 2>/dev/null || stat -L -f "%z %m" -- "$1" 2>/dev/null || true)
set -- "$1" $meta
file="$1"
size="${{2:-}}"
mtime="${{3:-}}"
case "$size" in ''|*[!0-9]*) size=$(wc -c < "$file" | tr -d ' \t\r\n') ;; esac
case "$mtime" in ''|*[!0-9-]*) mtime=0 ;; esac
case "$size" in ''|*[!0-9]*) exit 1 ;; esac
{calc_body}
printf "fastshell-slice-v1\n%s\t%s\t%s\t%s\n" "$size" "$start" "$end" "$mtime"
if [ "$len" -gt 0 ]; then
    skip1=$((start + 1))
    tail -c +"$skip1" < "$file" | head -c "$len"
fi
exit 0"#
        );
        format!(
            "exec /bin/sh -c {} sh {}",
            posix_quote(&script),
            posix_quote(&self.path)
        )
    }

    pub(super) fn parse_output(&self, bytes: &[u8]) -> Result<Vec<u8>, i32> {
        if bytes.len() > MAX_RAW_OUTPUT {
            return Err(MALFORMED);
        }
        let after_magic = bytes
            .strip_prefix(b"fastshell-slice-v1\n")
            .ok_or(MALFORMED)?;
        let nl_pos = after_magic.iter().position(|&b| b == b'\n').ok_or(MALFORMED)?;
        let meta_str = std::str::from_utf8(&after_magic[..nl_pos]).map_err(|_| MALFORMED)?;
        let mut fields = meta_str.split('\t');
        let (Some(raw_total), Some(raw_start), Some(raw_end), Some(raw_mtime), None) = (
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
        ) else {
            return Err(MALFORMED);
        };
        let total: u64 = raw_total.parse().map_err(|_| MALFORMED)?;
        let start: u64 = raw_start.parse().map_err(|_| MALFORMED)?;
        let _reported_end: u64 = raw_end.parse().map_err(|_| MALFORMED)?;
        let mtime: i64 = raw_mtime.parse().map_err(|_| MALFORMED)?;
        let raw_slice = &after_magic[nl_pos + 1..];
        if matches!(self.mode, FileSliceMode::Stat) && !raw_slice.is_empty() {
            return Err(MALFORMED);
        }
        let kept_len = raw_slice.len().min(MAX_SLICE_WIRE_BYTES);
        let kept_slice = &raw_slice[..kept_len];
        let actual_end = start.checked_add(kept_len as u64).ok_or(MALFORMED)?;
        let actual_total = total.max(actual_end);
        let header = format!("fastshell-slice-v1\n{actual_total}\t{start}\t{actual_end}\t{mtime}\n");
        if header.len() + kept_slice.len() > MAX_TOOL_RESULT {
            return Err(MALFORMED);
        }
        let mut out = Vec::with_capacity(header.len() + kept_slice.len());
        out.extend_from_slice(header.as_bytes());
        out.extend_from_slice(kept_slice);
        Ok(out)
    }
}

// op = 25: FS_SSH_SYSTEMD_OPS

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) enum SystemdAction {
    List,
    Journal { unit: String },
    Ctl { action: &'static str, unit: String },
}

fn valid_systemd_unit(unit: &str) -> bool {
    (1..=128).contains(&unit.len())
        && !unit.starts_with('-')
        && !matches!(unit, "." | "..")
        && unit
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'@' | b'-'))
}

pub(super) fn parse_systemd_request(tool: &SshTool) -> Option<SystemdAction> {
    if tool.file.is_some() || !tool.path.is_empty() {
        return None;
    }
    if tool.other == "list" {
        return Some(SystemdAction::List);
    }
    if let Some(unit) = tool.other.strip_prefix("journal:") {
        if !valid_systemd_unit(unit) {
            return None;
        }
        return Some(SystemdAction::Journal {
            unit: unit.to_owned(),
        });
    }
    if let Some(rest) = tool.other.strip_prefix("ctl:") {
        let (act, unit) = rest.split_once(':')?;
        let action = match act {
            "start" => "start",
            "stop" => "stop",
            "restart" => "restart",
            "reload" => "reload",
            "enable" => "enable",
            "disable" => "disable",
            _ => return None,
        };
        if !valid_systemd_unit(unit) {
            return None;
        }
        return Some(SystemdAction::Ctl {
            action,
            unit: unit.to_owned(),
        });
    }
    None
}

impl SystemdAction {
    pub(super) fn command(&self) -> String {
        match self {
            Self::List => SYSTEMD_LIST_COMMAND.to_owned(),
            Self::Journal { unit } => {
                let script = r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
command -v journalctl >/dev/null 2>&1 || exit 1
out=$(journalctl -u "$1" -n 120 --no-pager -o short-iso 2>/dev/null || true)
if [ -z "$out" ] || [ "$out" = "-- No entries --" ]; then
    sudo_out=$(sudo -n journalctl -u "$1" -n 120 --no-pager -o short-iso 2>/dev/null || true)
    if [ -n "$sudo_out" ]; then out="$sudo_out"; fi
fi
printf 'fastshell-journal-v1\n'
if [ -n "$out" ]; then
    printf '%s\n' "$out"
fi
exit 0"#;
                format!("exec /bin/sh -c {} sh {}", posix_quote(script), posix_quote(unit))
            }
            Self::Ctl { action, unit } => {
                let script = r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
command -v systemctl >/dev/null 2>&1 || exit 1
printf 'fastshell-systemd-ctl-v1\n'
if err=$(systemctl "$1" "$2" 2>&1); then
    printf 'ok\n'
elif err2=$(sudo -n systemctl "$1" "$2" 2>&1); then
    printf 'ok\n'
else
    msg="${err2:-$err}"
    [ -n "$msg" ] || msg="systemctl $1 $2 failed"
    printf '%s\n' "$msg"
fi
exit 0"#;
                format!(
                    "exec /bin/sh -c {} sh {} {}",
                    posix_quote(script),
                    posix_quote(action),
                    posix_quote(unit)
                )
            }
        }
    }

    pub(super) fn parse_output(&self, bytes: &[u8]) -> Result<Vec<u8>, i32> {
        match self {
            Self::List => parse_systemd_list(bytes),
            Self::Journal { .. } => parse_prefixed_utf8_lines(bytes, "fastshell-journal-v1\n"),
            Self::Ctl { .. } => parse_prefixed_utf8_lines(bytes, "fastshell-systemd-ctl-v1\n"),
        }
    }
}

fn parse_systemd_list(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes
        .strip_prefix(b"fastshell-systemd-v1\n")
        .ok_or(MALFORMED)?;
    let text = std::str::from_utf8(body).map_err(|_| MALFORMED)?;
    let mut wire = String::from("fastshell-systemd-v1\n");
    let mut count = 0;
    for line in text.lines() {
        if count >= MAX_SYSTEMD_ROWS {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut cols = trimmed.split_whitespace();
        let (Some(unit), Some(load), Some(active), Some(sub)) =
            (cols.next(), cols.next(), cols.next(), cols.next())
        else {
            continue;
        };
        let desc = skip_n_tokens(trimmed, 4).trim_start();
        let mut row = String::new();
        let _ = writeln!(
            row,
            "{}\t{}\t{}\t{}\t{}",
            clean_field(unit, 128),
            clean_field(load, 24),
            clean_field(active, 24),
            clean_field(sub, 32),
            clean_field(desc, 160)
        );
        if wire.len() + row.len() > MAX_TOOL_RESULT {
            break;
        }
        wire.push_str(&row);
        count += 1;
    }
    Ok(wire.into_bytes())
}

// op = 26: FS_SSH_CRONTAB_OPS

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) enum CrontabAction {
    List,
    Set { content: Vec<u8> },
}

fn decode_base64_crontab(raw: &str) -> Option<Vec<u8>> {
    let filtered: String = raw
        .chars()
        .filter(|c| !matches!(c, ' ' | '\t' | '\r' | '\n'))
        .collect();
    if filtered.is_empty() {
        return Some(Vec::new());
    }
    let normalized: String = filtered
        .chars()
        .map(|c| match c {
            '-' => '+',
            '_' => '/',
            other => other,
        })
        .collect();
    let padded = match normalized.len() % 4 {
        0 => normalized,
        2 => format!("{normalized}=="),
        3 => format!("{normalized}="),
        _ => return None,
    };
    decode_base64_strict(&padded)
}

pub(super) fn parse_crontab_request(tool: &SshTool) -> Option<CrontabAction> {
    if tool.file.is_some() || !tool.path.is_empty() || tool.other.len() > MAX_CRONTAB_OTHER_BYTES {
        return None;
    }
    if tool.other == "list" {
        return Some(CrontabAction::List);
    }
    let raw_b64 = tool.other.strip_prefix("set:")?;
    let decoded = decode_base64_crontab(raw_b64)?;
    if decoded.len() > MAX_CRONTAB_DECODED_BYTES || decoded.contains(&0) {
        return None;
    }
    let mut text = String::from_utf8(decoded).ok()?;
    if !text.is_empty() && !text.ends_with('\n') {
        text.push('\n');
    }
    Some(CrontabAction::Set {
        content: text.into_bytes(),
    })
}

impl CrontabAction {
    pub(super) fn list_command() -> &'static str {
        CRON_LIST_COMMAND
    }

    pub(super) fn parse_list_output(bytes: &[u8]) -> Result<Vec<u8>, i32> {
        parse_prefixed_utf8_lines(bytes, "fastshell-cron-v1\n")
    }

    pub(super) fn parse_set_output(bytes: &[u8]) -> Result<Vec<u8>, i32> {
        let body = bytes
            .strip_prefix(b"fastshell-cron-set-v1\n")
            .ok_or(MALFORMED)?;
        if std::str::from_utf8(body).ok().map(str::trim) == Some("ok") {
            Ok(b"fastshell-cron-set-v1\nok\n".to_vec())
        } else {
            Err(MALFORMED)
        }
    }
}

// op = 28: FS_SSH_NET_DIAG

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) enum NetDiagAction {
    Tcp { host: String, port: u16 },
    Trace { host: String },
    Dns { host: String },
    Tls { host: String, port: u16, sni: String },
}

fn valid_diag_host(host: &str) -> bool {
    if !(1..=253).contains(&host.len()) || host.starts_with('-') {
        return false;
    }
    if !host
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-'))
    {
        return false;
    }
    if host.contains(':') {
        return host.parse::<Ipv6Addr>().is_ok();
    }
    true
}

fn parse_diag_port(raw: &str) -> Option<u16> {
    if raw.is_empty() || raw.starts_with('0') || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    raw.parse::<u16>().ok().filter(|&p| p > 0)
}

fn strip_ipv6_brackets(raw: &str) -> Option<&str> {
    if let Some(inner) = raw.strip_prefix('[') {
        let addr = inner.strip_suffix(']')?;
        addr.parse::<Ipv6Addr>().ok()?;
        Some(addr)
    } else {
        Some(raw)
    }
}

pub(super) fn parse_net_diag_request(tool: &SshTool) -> Option<NetDiagAction> {
    if tool.file.is_some() || !tool.path.is_empty() {
        return None;
    }
    if let Some(rest) = tool.other.strip_prefix("tcp:") {
        let (host, port) = if let Some(bracketed) = rest.strip_prefix('[') {
            let (ipv6, raw_port) = bracketed.split_once("]:")?;
            ipv6.parse::<Ipv6Addr>().ok()?;
            if !valid_diag_host(ipv6) {
                return None;
            }
            (ipv6.to_owned(), parse_diag_port(raw_port)?)
        } else {
            let (raw_host, raw_port) = rest.rsplit_once(':')?;
            if !valid_diag_host(raw_host) {
                return None;
            }
            (raw_host.to_owned(), parse_diag_port(raw_port)?)
        };
        return Some(NetDiagAction::Tcp { host, port });
    }
    if let Some(raw_host) = tool.other.strip_prefix("trace:") {
        let host = strip_ipv6_brackets(raw_host)?;
        if !valid_diag_host(host) {
            return None;
        }
        return Some(NetDiagAction::Trace {
            host: host.to_owned(),
        });
    }
    if let Some(raw_host) = tool.other.strip_prefix("dns:") {
        let host = strip_ipv6_brackets(raw_host)?;
        if !valid_diag_host(host) {
            return None;
        }
        return Some(NetDiagAction::Dns {
            host: host.to_owned(),
        });
    }
    if let Some(rest) = tool.other.strip_prefix("tls:") {
        let (host, port, sni) = if let Some(bracketed) = rest.strip_prefix('[') {
            let (ipv6, tail) = bracketed.split_once("]:")?;
            ipv6.parse::<Ipv6Addr>().ok()?;
            if !valid_diag_host(ipv6) {
                return None;
            }
            match tail.split_once(':') {
                Some((raw_port, raw_sni)) => {
                    if !valid_diag_host(raw_sni) || raw_sni.contains(':') {
                        return None;
                    }
                    (ipv6.to_owned(), parse_diag_port(raw_port)?, raw_sni.to_owned())
                }
                None => (ipv6.to_owned(), parse_diag_port(tail)?, ipv6.to_owned()),
            }
        } else {
            let (prefix, last) = rest.rsplit_once(':')?;
            if let Some(port) = parse_diag_port(last) {
                if !valid_diag_host(prefix) {
                    return None;
                }
                (prefix.to_owned(), port, prefix.to_owned())
            } else {
                if !valid_diag_host(last) || last.contains(':') {
                    return None;
                }
                let (raw_host, raw_port) = prefix.rsplit_once(':')?;
                if !valid_diag_host(raw_host) {
                    return None;
                }
                (raw_host.to_owned(), parse_diag_port(raw_port)?, last.to_owned())
            }
        };
        return Some(NetDiagAction::Tls { host, port, sni });
    }
    None
}

impl NetDiagAction {
    pub(super) fn command(&self) -> String {
        match self {
            Self::Tcp { host, port } => {
                let script = r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-net-tcp-v1\n'
if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
t0 = time.monotonic()
try:
    with socket.create_connection((host, port), timeout=5.0) as s:
        ms = (time.monotonic() - t0) * 1000.0
        peer = s.getpeername()[0]
        print(f"ok\t{ms:.2f}\t{peer}")
except Exception as e:
    ms = (time.monotonic() - t0) * 1000.0
    msg = str(e).replace("\t", " ").replace("\n", " ")
    print(f"error\t{ms:.2f}\t{msg}")
' "$1" "$2"
    exit 0
fi
if command -v perl >/dev/null 2>&1; then
    perl -MIO::Socket::INET -MTime::HiRes=time -e '
my ($h, $p) = @ARGV;
my $t0 = time();
my $sock = IO::Socket::INET->new(PeerAddr => $h, PeerPort => $p, Proto => "tcp", Timeout => 5);
my $ms = sprintf("%.2f", (time() - $t0) * 1000.0);
if ($sock) {
    my $peer = $sock->peerhost() // $h;
    print "ok\t$ms\t$peer\n";
} else {
    my $err = "$!";
    $err =~ s/[\t\r\n]/ /g;
    print "error\t$ms\t$err\n";
}
' "$1" "$2"
    exit 0
fi
now_ms() {
    ms=$(date +%s%3N 2>/dev/null || true)
    case "$ms" in *[!0-9]*|'') date +%s | awk '{print $1 * 1000}' ;; *) printf '%s' "$ms" ;; esac
}
t0=$(now_ms)
if command -v nc >/dev/null 2>&1; then
    if nc -z -w 5 "$1" "$2" >/dev/null 2>&1; then
        t1=$(now_ms)
        printf 'ok\t%s\t%s:%s\n' "$((t1 - t0))" "$1" "$2"
    else
        t1=$(now_ms)
        printf 'error\t%s\tconnection failed\n' "$((t1 - t0))"
    fi
    exit 0
fi
if command -v bash >/dev/null 2>&1; then
    if bash -c 'exec 3<>"/dev/tcp/$1/$2"' bash "$1" "$2" >/dev/null 2>&1; then
        t1=$(now_ms)
        printf 'ok\t%s\t%s:%s\n' "$((t1 - t0))" "$1" "$2"
    else
        t1=$(now_ms)
        printf 'error\t%s\tconnection failed\n' "$((t1 - t0))"
    fi
    exit 0
fi
exit 1"#;
                format!(
                    "exec /bin/sh -c {} sh {} '{}'",
                    posix_quote(script),
                    posix_quote(host),
                    port
                )
            }
            Self::Trace { host } => {
                let script = r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-net-trace-v1\n'
if command -v mtr >/dev/null 2>&1; then
    out=$(mtr --report --report-cycles 2 -n "$1" 2>/dev/null || true)
    if [ -n "$out" ]; then
        printf '%s\n' "$out"
        exit 0
    fi
fi
if command -v traceroute >/dev/null 2>&1; then
    traceroute -n -m 15 -w 1 "$1" 2>&1 | head -n 40 || true
    exit 0
fi
if command -v tracepath >/dev/null 2>&1; then
    tracepath -n -m 15 "$1" 2>&1 | head -n 40 || true
    exit 0
fi
printf 'unavailable: mtr/traceroute/tracepath not installed\n'
exit 0"#;
                format!("exec /bin/sh -c {} sh {}", posix_quote(script), posix_quote(host))
            }
            Self::Dns { host } => {
                let script = r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
printf 'fastshell-net-dns-v1\n'
if command -v dig >/dev/null 2>&1; then
    dig +time=3 +tries=1 +noall +answer "$1" A "$1" AAAA "$1" CNAME 2>/dev/null | head -n 60 || true
    exit 0
fi
if command -v nslookup >/dev/null 2>&1; then
    nslookup "$1" 2>/dev/null | head -n 60 || true
    exit 0
fi
if command -v getent >/dev/null 2>&1; then
    (getent ahosts "$1" 2>/dev/null || getent hosts "$1" 2>/dev/null) | head -n 60 || true
    exit 0
fi
exit 1"#;
                format!("exec /bin/sh -c {} sh {}", posix_quote(script), posix_quote(host))
            }
            Self::Tls { host, port, sni } => {
                let connect_target = if host.contains(':') {
                    format!("[{host}]:{port}")
                } else {
                    format!("{host}:{port}")
                };
                let use_sni = sni.parse::<IpAddr>().is_err();
                let script = if use_sni {
                    r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
command -v openssl >/dev/null 2>&1 || exit 1
printf 'fastshell-net-tls-v1\n'
if command -v timeout >/dev/null 2>&1; then
    timeout 10 openssl s_client -showcerts -servername "$2" -connect "$1" </dev/null 2>/dev/null || true
else
    openssl s_client -showcerts -servername "$2" -connect "$1" </dev/null 2>/dev/null || true
fi
exit 0"#
                } else {
                    r#"LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
command -v openssl >/dev/null 2>&1 || exit 1
printf 'fastshell-net-tls-v1\n'
if command -v timeout >/dev/null 2>&1; then
    timeout 10 openssl s_client -showcerts -connect "$1" </dev/null 2>/dev/null || true
else
    openssl s_client -showcerts -connect "$1" </dev/null 2>/dev/null || true
fi
exit 0"#
                };
                format!(
                    "exec /bin/sh -c {} sh {} {}",
                    posix_quote(script),
                    posix_quote(&connect_target),
                    posix_quote(sni)
                )
            }
        }
    }

    pub(super) fn parse_output(&self, bytes: &[u8]) -> Result<Vec<u8>, i32> {
        match self {
            Self::Tcp { .. } => parse_prefixed_utf8_lines(bytes, "fastshell-net-tcp-v1\n"),
            Self::Trace { .. } => parse_prefixed_utf8_lines(bytes, "fastshell-net-trace-v1\n"),
            Self::Dns { .. } => parse_prefixed_utf8_lines(bytes, "fastshell-net-dns-v1\n"),
            Self::Tls { .. } => parse_tls_chain_output(bytes),
        }
    }
}

fn parse_tls_chain_output(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_RAW_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes
        .strip_prefix(b"fastshell-net-tls-v1\n")
        .ok_or(MALFORMED)?;
    let text = std::str::from_utf8(body).map_err(|_| MALFORMED)?;
    let mut out = String::from("fastshell-net-tls-v1\n");
    let mut in_pem = false;
    let mut current_pem = String::new();
    let mut verify_line: Option<String> = None;

    for raw_line in text.lines() {
        let line = raw_line.trim_end_matches('\r');
        let trimmed = line.trim();
        if trimmed.starts_with("Verify return code:") {
            verify_line = Some(trimmed.to_owned());
        }
        if trimmed == "-----BEGIN CERTIFICATE-----" {
            in_pem = true;
            current_pem.clear();
            current_pem.push_str(trimmed);
            current_pem.push('\n');
            continue;
        }
        if in_pem {
            current_pem.push_str(trimmed);
            current_pem.push('\n');
            if trimmed == "-----END CERTIFICATE-----" {
                in_pem = false;
                if out.len() + current_pem.len() + 256 <= MAX_TOOL_RESULT {
                    out.push_str(&current_pem);
                }
                current_pem.clear();
            }
            continue;
        }
        if trimmed.starts_with("subject=")
            || trimmed.starts_with("issuer=")
            || trimmed.starts_with("Server Temp Key:")
            || trimmed.starts_with("Peer signing digest:")
            || trimmed.starts_with("Protocol")
            || trimmed.starts_with("Cipher")
            || trimmed.starts_with("New, ")
        {
            if out.len() + trimmed.len() + 256 <= MAX_TOOL_RESULT {
                out.push_str(trimmed);
                out.push('\n');
            }
        }
    }
    if let Some(verify) = verify_line {
        if out.len() + verify.len() + 1 <= MAX_TOOL_RESULT {
            out.push_str(&verify);
            out.push('\n');
        }
    }
    Ok(out.into_bytes())
}
