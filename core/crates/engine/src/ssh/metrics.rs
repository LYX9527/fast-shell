//! One host resource snapshot over a dedicated, already-open SSH session channel.
//! Supports Linux (`/proc`, `df -PTk`) as well as Darwin/FreeBSD (`sysctl`, `vm_stat`, `df`, `netstat`).

use std::fmt::Write as _;

use super::tools::{MALFORMED, UNAVAILABLE};

pub(super) const MAX_OUTPUT: usize = 16 * 1024;
const MAX_INTERFACES: usize = 64;
const MAX_MOUNTS: usize = 12;
const HEADER: &[u8] = b"fastshell-metrics-v1\n";

// Project the kernel/df fields, keeping original decimal strings for large counters.
// Each source can fail independently. The heredoc feeds a fixed POSIX script to /bin/sh.
pub(super) const COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_METRICS'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
sysname=$(uname -s)
case "$sysname" in
Linux)
    printf 'fastshell-metrics-v1\n'
    awk '$1 == "cpu" {
        printf "cpu\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2,$3,$4,$5,$6,$7,$8,$9
        exit
    }' /proc/stat
    awk '
        $1 == "MemTotal:" { t++; if (NF == 3 && $3 == "kB") total = $2 }
        $1 == "MemAvailable:" { a++; if (NF == 3 && $3 == "kB") available = $2 }
        $1 == "SwapTotal:" { st++; if (NF == 3 && $3 == "kB") swap_total = $2 }
        $1 == "SwapFree:" { sf++; if (NF == 3 && $3 == "kB") swap_free = $2 }
        END {
            if (t && a) {
                if (t == 1 && a == 1) printf "mem\t%s\t%s\n", total, available
                else print "mem"
            }
            if (st == 1 && sf == 1) {
                used = swap_total - swap_free
                if (used < 0) used = 0
                printf "swap\t%.0f\t%s\n", used, swap_total
            }
        }
    ' /proc/meminfo
    df -Pk / | awk 'NR == 2 && NF >= 6 && $NF == "/" {
        printf "disk\t%s\t%s\n", $(NF-4), $(NF-3)
        exit
    }'
    awk 'NR == 1 { printf "uptime\t%s\n", $1; exit }' /proc/uptime
    awk 'NR == 1 && NF >= 3 { printf "load\t%s\t%s\t%s\n", $1, $2, $3; exit }' /proc/loadavg
    df -PTk | awk 'NR > 1 && NF >= 7 {
        fstype = $2
        total = $3
        used = $4
        if (fstype ~ /^(tmpfs|devtmpfs|squashfs|overlay|proc|sysfs|cgroup2?|devpts|mqueue|hugetlbfs|securityfs|debugfs|tracefs|pstore|autofs|efivarfs|bpf|fusectl|configfs|ramfs|nsfs|rpc_pipefs)$/) next
        if (total !~ /^[0-9]+$/ || total == "0" || used !~ /^[0-9]+$/) next
        mp = $7
        for (i = 8; i <= NF; i++) mp = mp " " $i
        if (substr(mp, 1, 1) != "/" || index(mp, "\t") > 0) next
        printf "mount\t%s\t%s\t%s\t%s\n", mp, used, total, fstype
        if (++emitted == 12) exit
    }'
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
    ;;
Darwin|FreeBSD)
    printf 'fastshell-metrics-v1\n'
    if [ "$sysname" = Darwin ]; then
        mem_bytes=$(sysctl -n hw.memsize)
        vm_stat | awk -v mem_bytes="$mem_bytes" '
            NR == 1 && match($0, /page size of [0-9]+ bytes/) {
                s = substr($0, RSTART, RLENGTH)
                gsub(/[^0-9]/, "", s)
                pg = s + 0
            }
            /^Pages free:/ { gsub(/[^0-9]/, "", $NF); free_p = $NF + 0 }
            /^Pages inactive:/ { gsub(/[^0-9]/, "", $NF); inact_p = $NF + 0 }
            /^Pages speculative:/ { gsub(/[^0-9]/, "", $NF); spec_p = $NF + 0 }
            END {
                if (pg > 0 && mem_bytes ~ /^[0-9]+$/) {
                    total_kb = int((mem_bytes + 0) / 1024)
                    avail_kb = int(((free_p + inact_p + spec_p) * pg) / 1024)
                    if (avail_kb > total_kb) avail_kb = total_kb
                    if (total_kb > 0) printf "mem\t%.0f\t%.0f\n", total_kb, avail_kb
                }
            }
        '
        sysctl -n vm.swapusage | awk '
            {
                for (i = 1; i <= NF; i++) {
                    if ($i == "total" && $(i+1) == "=") { t = $(i+2); sub(/M$/, "", t) }
                    if ($i == "used" && $(i+1) == "=") { u = $(i+2); sub(/M$/, "", u) }
                }
                if (t != "" && u != "") {
                    tk = int(t * 1024 + 0.5)
                    uk = int(u * 1024 + 0.5)
                    if (uk > tk) uk = tk
                    printf "swap\t%.0f\t%.0f\n", uk, tk
                }
            }
        '
    else
        phys=$(sysctl -n hw.physmem)
        pg=$(sysctl -n hw.pagesize)
        free_p=$(sysctl -n vm.stats.vm.v_free_count)
        inact_p=$(sysctl -n vm.stats.vm.v_inactive_count)
        awk -v phys="$phys" -v pg="$pg" -v f="$free_p" -v ia="$inact_p" 'BEGIN {
            if (phys ~ /^[0-9]+$/ && pg ~ /^[0-9]+$/ && pg + 0 > 0) {
                tk = int((phys + 0) / 1024)
                ak = int((((f + 0) + (ia + 0)) * (pg + 0)) / 1024)
                if (ak > tk) ak = tk
                if (tk > 0) printf "mem\t%.0f\t%.0f\n", tk, ak
            }
        }'
        if command -v swapinfo >/dev/null 2>&1; then
            swapinfo -k | awk 'NR > 1 && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
                tk += $2; uk += $3; ok = 1
            } END { if (ok) printf "swap\t%.0f\t%.0f\n", uk, tk }'
        fi
    fi
    df -Pk / | awk 'NR == 2 && NF >= 6 && $NF == "/" {
        printf "disk\t%s\t%s\n", $(NF-4), $(NF-3)
        exit
    }'
    now_s=$(date +%s)
    sysctl -n kern.boottime | awk -v now="$now_s" '
        match($0, /sec = [0-9]+/) {
            s = substr($0, RSTART + 6, RLENGTH - 6) + 0
            if (now ~ /^[0-9]+$/ && (now + 0) >= s && s > 0) {
                printf "uptime\t%.0f.0\n", (now + 0) - s
            }
            exit
        }
    '
    sysctl -n vm.loadavg | awk '{
        gsub(/[{}]/, "", $0)
        if (NF >= 3) printf "load\t%s\t%s\t%s\n", $1, $2, $3
    }'
    { mount; printf 'FASTSHELL_DF_SEP\n'; df -Pk; } | awk '
        $0 == "FASTSHELL_DF_SEP" { mode = 1; next }
        !mode {
            if ((p = index($0, " on /")) && (q = index($0, " ("))) {
                mp = substr($0, p + 4, q - (p + 4))
                rest = substr($0, q + 2)
                sub(/[,)].*$/, "", rest)
                fstypes[mp] = rest
            }
            next
        }
        mode && NR_DF++ > 0 && NF >= 6 {
            total = $2
            used = $3
            if (total !~ /^[0-9]+$/ || total == "0" || used !~ /^[0-9]+$/) next
            mp = $6
            for (i = 7; i <= NF; i++) mp = mp " " $i
            if (substr(mp, 1, 1) != "/" || index(mp, "\t") > 0) next
            if (mp ~ /^\/System\/Volumes\/(VM|Preboot|Update|xarts|iSCPreboot|Hardware)$/) next
            ft = (mp in fstypes) ? fstypes[mp] : "ufs"
            if (ft ~ /^(devfs|autofs|procfs|fdescfs|nullfs|linprocfs|linsysfs|tmpfs)$/) next
            printf "mount\t%s\t%s\t%s\t%s\n", mp, used, total, ft
            if (++emitted == 12) exit
        }
    '
    netstat -ibn | awk '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i == "Ibytes") ib_off = NF - i
                if ($i == "Obytes") ob_off = NF - i
            }
            next
        }
        ib_off > 0 && ob_off >= 0 && $3 ~ /^<Link#/ {
            name = $1
            sub(/\*$/, "", name)
            if (name == "lo" || name == "lo0" || (name in seen)) next
            rx = $(NF - ib_off)
            tx = $(NF - ob_off)
            if (rx ~ /^[0-9]+$/ && tx ~ /^[0-9]+$/) {
                seen[name] = 1
                printf "net\t%s\t%s\t%s\n", name, rx, tx
                if (++emitted == 64) exit
            }
        }
    '
    ;;
*)
    exit 1
    ;;
esac
exit 0
FASTSHELL_METRICS
"#;

pub(super) fn parse(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes.strip_prefix(HEADER).ok_or(MALFORMED)?;
    let (mut cpu, mut mem, mut disk, mut uptime, mut nic, mut load, mut swap) =
        (None, None, None, None, None, None, None);
    let mut mounts = Vec::new();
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
            "load" => set_once(&mut load, load_fields(fields)),
            "swap" => set_once(&mut swap, swap_fields(fields)),
            "mount" => match mount_fields(fields) {
                Some((mp, used, total, fstype)) => {
                    if mounts.len() < MAX_MOUNTS
                        && !mounts.iter().any(|(existing, _, _, _)| *existing == mp)
                    {
                        mounts.push((mp, used, total, fstype));
                    }
                }
                None => malformed = true,
            },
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
    if let Some([l1, l5, l15]) = load.flatten() {
        writeln!(wire, "load\t{l1}\t{l5}\t{l15}").unwrap();
    }
    if let Some((used, total)) = swap.flatten() {
        writeln!(wire, "swap\t{used}\t{total}").unwrap();
    }
    for (mp, used, total, fstype) in mounts {
        writeln!(wire, "mount\t{mp}\t{used}\t{total}\t{fstype}").unwrap();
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
    } else if malformed
        || cpu.is_some()
        || mem.is_some()
        || disk.is_some()
        || uptime.is_some()
        || load.is_some()
        || swap.is_some()
    {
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
    if field.is_empty() || field.len() > 20 || !field.bytes().all(|byte| byte.is_ascii_digit()) {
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

fn swap_fields(line: &str) -> Option<(u64, u64)> {
    let [used, total] = fields(line)?;
    let used = number(used)?;
    let total = number(total)?;
    (used <= total).then_some((used, total))
}

fn load_token(token: &str) -> Option<&str> {
    if token.is_empty() || token.len() > 16 {
        return None;
    }
    match token.split_once('.') {
        Some((whole, frac)) => {
            if whole.is_empty()
                || whole.len() > 10
                || !(1..=4).contains(&frac.len())
                || !whole.bytes().all(|b| b.is_ascii_digit())
                || !frac.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
        }
        None => {
            if token.len() > 10 || !token.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
        }
    }
    Some(token)
}

fn load_fields(line: &str) -> Option<[&str; 3]> {
    let [l1, l5, l15] = fields(line)?;
    Some([load_token(l1)?, load_token(l5)?, load_token(l15)?])
}

fn mount_fields(line: &str) -> Option<(&str, u64, u64, &str)> {
    let [mp, used, total, fstype] = fields(line)?;
    if !mp.starts_with('/')
        || mp.len() > 256
        || mp.chars().any(char::is_control)
        || !(1..=32).contains(&fstype.len())
        || !fstype.bytes().all(|b| b.is_ascii_graphic())
    {
        return None;
    }
    let total = number(total)?;
    if total == 0 {
        return None;
    }
    let used = number(used)?.min(total);
    Some((mp, used, total, fstype))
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
