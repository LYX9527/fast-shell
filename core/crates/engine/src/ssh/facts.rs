//! Low-frequency host facts from a fixed, read-only SSH exec probe.

use super::tools::{MALFORMED, UNAVAILABLE};
use std::fmt::Write as _;

pub(super) const MAX_OUTPUT: usize = 8 * 1024;
const MAX_TEXT: usize = 256;
const HEADER: &[u8] = b"fastshell-facts-v1\n";
const RELEASE_MARKER: &[u8] = b"os-release\n";
const MAX_RELEASE: usize = 4096;

// The only variable input to a command is a path chosen from two fixed files.
// os-release bytes go to Rust as data, never into the shell interpreter.
pub(super) const COMMAND: &str = r#"exec /bin/sh <<'FASTSHELL_FACTS'
LC_ALL=C
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL PATH
exec 2>/dev/null
first_line() { awk 'NR == 1 { if (length($0) <= 256) print; exit }'; }
probe() {
    key=$1
    shift
    value=$("$@" | first_line)
    [ -z "$value" ] || printf '%s\t%s\n' "$key" "$value"
}
printf 'fastshell-facts-v1\n'
sysname=$(uname -s | first_line)
[ -z "$sysname" ] || printf 'sysname\t%s\n' "$sysname"
if [ "$sysname" = Darwin ]; then
    product=$(sw_vers -productName | first_line)
    version=$(sw_vers -productVersion | first_line)
    [ -z "$product" ] || [ -z "$version" ] || printf 'product\t%s %s\n' "$product" "$version"
fi
probe kernel uname -sr
probe hostname uname -n
probe architecture uname -m
if command -v openssl >/dev/null 2>&1; then
    probe openssl env OPENSSL_CONF=/dev/null openssl version
fi
for source in getconf sysctl nproc; do
    case "$source" in
        getconf) cpus=$(getconf _NPROCESSORS_ONLN | first_line) ;;
        sysctl) cpus=$(sysctl -n hw.logicalcpu | first_line) ;;
        nproc) cpus=$(nproc | first_line) ;;
    esac
    case "$cpus" in ''|0|*[!0-9]*) continue ;; esac
    printf 'cpus\t%s\n' "$cpus"
    break
done
for release in /etc/os-release /usr/lib/os-release; do
    if [ -f "$release" ] && [ -r "$release" ]; then
        printf 'os-release\n'
        dd if="$release" bs=4096 count=1
        break
    fi
done
exit 0
FASTSHELL_FACTS
"#;

pub(super) fn parse(bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if bytes.len() > MAX_OUTPUT {
        return Err(MALFORMED);
    }
    let body = bytes.strip_prefix(HEADER).ok_or(MALFORMED)?;
    let keys = [
        "sysname",
        "product",
        "kernel",
        "hostname",
        "architecture",
        "openssl",
        "cpus",
    ];
    let mut fields = [None; 7];
    let mut release = None;
    let mut malformed = false;
    let mut consumed = 0;
    for row in body.split_inclusive(|&byte| byte == b'\n') {
        consumed += row.len();
        if row == RELEASE_MARKER {
            let data = &body[consumed..];
            if data.len() <= MAX_RELEASE {
                release = os_release(data);
            } else {
                malformed = true;
            }
            break;
        }
        let Some((key, value)) = row
            .strip_suffix(b"\n")
            .and_then(|r| std::str::from_utf8(r).ok())
            .and_then(|r| r.split_once('\t'))
        else {
            malformed = true;
            continue;
        };
        if let Some(idx) = keys.iter().position(|&known| known == key) {
            set_once(&mut fields[idx], text(value));
        } else {
            malformed = true;
        }
    }
    let [
        sysname,
        product,
        kernel,
        hostname,
        architecture,
        openssl,
        cpus,
    ] = fields;
    let os = release
        .as_deref()
        .or(product.flatten())
        .or(sysname.flatten());
    let mut wire = String::new();
    for (key, value) in [
        ("os", os),
        ("kernel", kernel.flatten()),
        ("openssl", openssl.flatten()),
        ("hostname", hostname.flatten()),
        ("architecture", architecture.flatten()),
    ] {
        if let Some(value) = value {
            writeln!(wire, "{key}\t{value}").unwrap();
        }
    }
    if let Some(count) = cpus.flatten().and_then(cpu_count) {
        writeln!(wire, "cpus\t{count}").unwrap();
    }
    if !wire.is_empty() {
        Ok(wire.into_bytes())
    } else if malformed || fields.iter().any(Option::is_some) {
        Err(MALFORMED)
    } else {
        Err(UNAVAILABLE)
    }
}

fn cpu_count(raw: &str) -> Option<u32> {
    if raw.len() > 10 || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    raw.parse::<u32>().ok().filter(|&n| n > 0)
}

fn text(raw: &str) -> Option<&str> {
    if raw.chars().any(|c| c.is_control() || matches!(c,
        '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
    )) { return None; }
    let trimmed = raw.trim();
    (!trimmed.is_empty() && trimmed.len() <= MAX_TEXT).then_some(trimmed)
}

fn set_once<T>(slot: &mut Option<Option<T>>, value: Option<T>) {
    // Duplicate records, even identical ones, are ambiguous.
    *slot = Some(if slot.is_none() { value } else { None });
}

fn os_release(bytes: &[u8]) -> Option<String> {
    let keys = ["PRETTY_NAME", "NAME", "VERSION", "VERSION_ID"];
    let mut fields = [None, None, None, None];
    for row in bytes.split_inclusive(|&byte| byte == b'\n') {
        // The portion read from disk is capped, so do not accept an incomplete last line.
        let Some((key, raw)) = row
            .strip_suffix(b"\n")
            .and_then(|r| std::str::from_utf8(r).ok())
            .and_then(|r| r.split_once('='))
        else {
            continue;
        };
        if let Some(idx) = keys.iter().position(|&known| known == key) {
            set_once(&mut fields[idx], release_value(raw));
        }
    }
    let [pretty, name, version, version_id] = fields.map(Option::flatten);
    if let Some(pretty) = pretty {
        return Some(pretty);
    }
    let name = name?;
    if let Some(version) = version.or(version_id) {
        let combined = format!("{name} {version}");
        if combined.len() <= MAX_TEXT {
            return Some(combined);
        }
    }
    Some(name)
}

fn release_value(raw: &str) -> Option<String> {
    let raw = raw.trim_matches([' ', '\t', '\r']);
    let (body, quote) = match raw.as_bytes().first()? {
        b'"' => (raw.strip_prefix('"')?.strip_suffix('"')?, Some('"')),
        b'\'' => (raw.strip_prefix('\'')?.strip_suffix('\'')?, Some('\'')),
        _ => (raw, None),
    };
    let mut value = String::new();
    let mut chars = body.chars();
    while let Some(c) = chars.next() {
        if c == '\\' && quote != Some('\'') {
            let escaped = chars.next()?;
            if quote == Some('"') && !matches!(escaped, '"' | '\\' | '$' | '`') {
                value.push(c);
            }
            value.push(escaped);
        } else if Some(c) == quote
            || (quote.is_none() && (c.is_whitespace() || matches!(c, '\'' | '"')))
        {
            return None;
        } else {
            value.push(c);
        }
    }
    text(&value).map(str::to_owned)
}
