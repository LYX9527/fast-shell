//! One Linux resource snapshot over a dedicated, already-open SSH session channel.

use std::fmt::Write as _;

use super::tools::{MALFORMED, UNAVAILABLE};

pub(super) const MAX_OUTPUT: usize = 16 * 1024;
const MAX_INTERFACES: usize = 64;
const HEADER: &[u8] = b"fastshell-metrics-v1\n";

// Project the kernel/df fields, but keep their original decimal strings: awk
// arithmetic would lose precision on large counters. Each source can fail alone.
// The heredoc feeds a fixed POSIX script to /bin/sh, not SSH channel stdin.
pub(super) const COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_METRICS'
LC_ALL=C
PATH=/usr/bin:/bin
export LC_ALL PATH
exec 2>/dev/null
[ "$(uname -s)" = Linux ] || exit 1
printf 'fastshell-metrics-v1\n'
awk '$1 == "cpu" {
    printf "cpu\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2,$3,$4,$5,$6,$7,$8,$9
    exit
}' /proc/stat
awk '
    $1 == "MemTotal:" { t++; if (NF == 3 && $3 == "kB") total = $2 }
    $1 == "MemAvailable:" { a++; if (NF == 3 && $3 == "kB") available = $2 }
    END { if (t && a) {
        if (t == 1 && a == 1) printf "mem\t%s\t%s\n", total, available
        else print "mem"
    } }
' /proc/meminfo
df -Pk / | awk 'NR == 2 && NF >= 6 && $NF == "/" {
    printf "disk\t%s\t%s\n", $(NF-4), $(NF-3)
    exit
}'
awk 'NR == 1 { printf "uptime\t%s\n", $1; exit }' /proc/uptime
# OpenSSH supplies the server-side local address as field 3. Match it to
# an interface without transmitting the address or making a network request.
if [ -n "${SSH_CONNECTION:-}" ] && command -v ip >/dev/null 2>&1; then
    ip -o addr show up | awk '
        BEGIN { split(ENVIRON["SSH_CONNECTION"], ends, " ") }
        $3 == "inet" || $3 == "inet6" {
            split($4, address, "/")
            if (address[1] == ends[3] && $2 != "lo") {
                if (name != "" && name != $2) ambiguous = 1
                name = $2
            }
        }
        END { if (!ambiguous && name != "") printf "nic\t%s\n", name }
    '
fi
awk 'NR > 2 && (colon = index($0, ":")) {
    name = substr($0, 1, colon - 1)
    sub(/^ +/, "", name)
    if (name == "lo") next
    n = split(substr($0, colon + 1), counters)
    if (n == 16) printf "net\t%s\t%s\t%s\n", name, counters[1], counters[9]
    else print "net"
    if (++emitted == 64) exit
}' /proc/net/dev
exit 0
FASTSHELL_METRICS
"#;

pub(super) fn parse(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes.strip_prefix(HEADER).ok_or(MALFORMED)?;
    let (mut cpu, mut mem, mut disk, mut uptime, mut nic) = (None, None, None, None, None);
    let mut net = Vec::new();
    let mut malformed = false;
    for row in body.split_inclusive(|&byte| byte == b'\n') {
        let Some(line) = row
            .strip_suffix(b"\n")
            .and_then(|row| std::str::from_utf8(row).ok())
        else {
            malformed = true;
            continue;
        };
        let (tag, fields) = line.split_once('\t').unwrap_or((line, ""));
        match tag {
            "cpu" => set_once(&mut cpu, cpu_fields(fields)),
            "mem" => set_once(&mut mem, sizes(fields, true)),
            "disk" => set_once(&mut disk, sizes(fields, false)),
            "uptime" => set_once(&mut uptime, uptime_fields(fields)),
            "nic" => set_once(&mut nic, interface_name(fields)),
            "net" => match net_fields(fields) {
                Some((name, rx, tx)) => {
                    if name != "lo"
                        && net.len() < MAX_INTERFACES
                        && !net.iter().any(|(existing, _, _)| *existing == name)
                    {
                        net.push((name, rx, tx));
                    }
                }
                None => malformed = true,
            },
            _ => malformed = true,
        }
    }

    let mut wire = String::new();
    if let Some(counters) = cpu.flatten() {
        wire.push_str("cpu");
        for counter in counters {
            write!(wire, "\t{counter}").unwrap();
        }
        wire.push('\n');
    }
    if let Some((used, total)) = mem.flatten() {
        writeln!(wire, "mem\t{used}\t{total}").unwrap();
    }
    if let Some((used, total)) = disk.flatten() {
        writeln!(wire, "disk\t{used}\t{total}").unwrap();
    }
    if let Some((whole, fraction)) = uptime.flatten() {
        writeln!(wire, "uptime\t{whole}.{fraction}").unwrap();
    }
    if let Some(name) = nic.flatten() {
        if net.iter().any(|&(reported, _, _)| name == reported) {
            writeln!(wire, "nic\t{name}").unwrap();
        }
    }
    for (name, rx, tx) in net {
        writeln!(wire, "net\t{name}\t{rx}\t{tx}").unwrap();
    }
    if !wire.is_empty() {
        Ok(wire.into_bytes())
    } else if malformed || cpu.is_some() || mem.is_some() || disk.is_some() || uptime.is_some() {
        Err(MALFORMED)
    } else {
        Err(UNAVAILABLE)
    }
}

fn set_once<T>(slot: &mut Option<Option<T>>, value: Option<T>) {
    // A duplicate singleton is ambiguous, even when both values look valid.
    *slot = Some(if slot.is_none() { value } else { None });
}

fn fields<const N: usize>(line: &str) -> Option<[&str; N]> {
    let mut parts = line.split('\t');
    let mut values = [""; N];
    for value in &mut values {
        *value = parts.next()?;
    }
    parts.next().is_none().then_some(values)
}

fn number(field: &str) -> Option<u64> {
    if field.len() > 20 || !field.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    field.parse().ok()
}

fn cpu_fields(line: &str) -> Option<[u64; 8]> {
    let mut counters = [0; 8];
    for (counter, field) in counters.iter_mut().zip(fields::<8>(line)?) {
        *counter = number(field)?;
    }
    Some(counters)
}

fn sizes(line: &str, is_available: bool) -> Option<(u64, u64)> {
    let [total, quantity] = fields(line)?;
    let total = number(total)?;
    let quantity = number(quantity)?;
    if total == 0 || quantity > total {
        return None;
    }
    let used = if is_available {
        total - quantity
    } else {
        quantity
    };
    Some((used, total))
}

fn uptime_fields(line: &str) -> Option<(u64, &str)> {
    let (whole, fraction) = line.split_once('.')?;
    if !(1..=9).contains(&fraction.len()) || !fraction.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    Some((number(whole)?, fraction))
}

fn interface_name(name: &str) -> Option<&str> {
    // Linux IFNAMSIZ is 16 including NUL. Only emit unambiguous, printable
    // names without path separators, delimiters, or terminal control bytes.
    if !(1..=15).contains(&name.len())
        || matches!(name, "." | "..")
        || !name
            .bytes()
            .all(|byte| byte.is_ascii_graphic() && !matches!(byte, b'/' | b':'))
    {
        return None;
    }
    Some(name)
}

fn net_fields(line: &str) -> Option<(&str, u64, u64)> {
    let [name, rx, tx] = fields(line)?;
    Some((interface_name(name)?, number(rx)?, number(tx)?))
}
