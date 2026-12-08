//! Literal argv transport for a diagnostic already approved by the caller.
use super::tools::{MALFORMED, REFUSED, REJECTED, TIMED_OUT, UNAVAILABLE};
use crate::MIN_BATCH;
use russh::{client, Channel, ChannelMsg};
use std::{str::Chars, time::Duration};
use tokio::time::Instant;

pub(super) const OPERATION: i32 = 17;
pub(super) fn time_limit(selector: &str) -> Option<Duration> {
    match selector {
        "" | "user-approved" => Some(Duration::from_secs(180)),
        _ => None,
    }
}
const MAX_JSON: usize = 4096;
const MAX_ARGC: usize = 32;
const MAX_ARG_BYTES: usize = 1024;
const MAX_CHANNEL_BYTES: usize = 256 * 1024;
const HEADER_BYTES: usize = 7;
const OUTPUT_BYTES: usize = MIN_BATCH - HEADER_BYTES;

pub(super) fn command(json: &str) -> Option<String> {
    if json.len() > MAX_JSON {
        return None;
    }
    let mut input = json.chars();
    if next_token(&mut input)? != '[' {
        return None;
    }
    // The account's non-interactive shell parses the exec request. Use exec to run an
    // executable rather than a function/builtin and quote every argv word.
    let mut command = String::from("exec");
    for index in 0..MAX_ARGC {
        let arg = string(&mut input)?;
        if index == 0 && !valid_executable(&arg) {
            return None;
        }
        command.push_str(" '");
        command.push_str(&arg.replace('\'', "'\\''"));
        command.push('\'');
        match next_token(&mut input)? {
            ',' => continue,
            ']' if next_token(&mut input).is_none() => return Some(command),
            _ => return None,
        }
    }
    None
}

fn valid_executable(word: &str) -> bool {
    fn component(word: &str) -> bool {
        let mut bytes = word.bytes();
        bytes
            .next()
            .is_some_and(|first| first.is_ascii_alphanumeric() || first == b'_')
            && bytes.all(|byte| {
                byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-' | b'.' | b'+')
            })
    }
    if let Some(path) = word.strip_prefix('/') {
        path.split('/').all(component)
    } else {
        component(word)
    }
}

fn next_token(input: &mut Chars<'_>) -> Option<char> {
    input.find(|c| !matches!(c, ' ' | '\n' | '\r' | '\t'))
}

// Deliberately decode only JSON strings; the surrounding parser accepts only
// one flat array. Reject controls after decoding, regardless of escape form.
fn string(input: &mut Chars<'_>) -> Option<String> {
    if next_token(input)? != '"' {
        return None;
    }
    let mut value = String::new();
    loop {
        let c = match input.next()? {
            '"' => return Some(value),
            '\\' => match input.next()? {
                c @ ('"' | '\\' | '/') => c,
                'u' => unicode_escape(input)?,
                _ => return None, // includes escaped controls (e.g. \n)
            },
            c => c,
        };
        if c.is_control() || value.len() + c.len_utf8() > MAX_ARG_BYTES {
            return None;
        }
        value.push(c);
    }
}

fn unicode_escape(input: &mut Chars<'_>) -> Option<char> {
    fn hex_quad(input: &mut Chars<'_>) -> Option<u32> {
        (0..4).try_fold(0, |value, _| Some(value * 16 + input.next()?.to_digit(16)?))
    }
    let first = hex_quad(input)?;
    if (0xD800..=0xDBFF).contains(&first) {
        if input.next()? != '\\' || input.next()? != 'u' {
            return None;
        }
        let second = hex_quad(input)?;
        if !(0xDC00..=0xDFFF).contains(&second) {
            return None;
        }
        char::from_u32(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00))
    } else {
        char::from_u32(first)
    }
}

#[derive(Default)]
struct Output {
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    flags: u8,
    channel_bytes: usize,
}

impl Output {
    fn record(&mut self, data: &[u8], extension: Option<u32>) -> Result<(), i32> {
        if data.len() > MAX_CHANNEL_BYTES - self.channel_bytes {
            return Err(REFUSED);
        }
        self.channel_bytes += data.len();
        let (stream, flag) = match extension {
            None => (&mut self.stdout, 1),
            Some(1) => (&mut self.stderr, 2), // SSH_EXTENDED_DATA_STDERR
            Some(_) => return Ok(()), // Still count unknown extensions against the ceiling.
        };
        let keep = data.len().min(OUTPUT_BYTES - stream.len());
        stream.extend_from_slice(&data[..keep]);
        if keep < data.len() {
            self.flags |= flag;
        }
        Ok(())
    }

    fn frame(self, exit_status: u32) -> Vec<u8> {
        // Each stream gets up to half when both are busy; either can use the other's spare space.
        let reserved_stderr = self.stderr.len().min(OUTPUT_BYTES / 2);
        let stdout = self.stdout.len().min(OUTPUT_BYTES - reserved_stderr);
        let stderr = self.stderr.len().min(OUTPUT_BYTES - stdout);
        let flags = self.flags
            | u8::from(stdout < self.stdout.len())
            | (u8::from(stderr < self.stderr.len()) << 1);
        let mut bytes = Vec::with_capacity(HEADER_BYTES + stdout + stderr);
        bytes.extend_from_slice(&exit_status.to_be_bytes());
        bytes.push(flags);
        bytes.extend_from_slice(&(stdout as u16).to_be_bytes());
        bytes.extend_from_slice(&self.stdout[..stdout]);
        bytes.extend_from_slice(&self.stderr[..stderr]);
        bytes
    }
}

pub(super) async fn collect(
    channel: &mut Channel<client::Msg>,
    deadline: Instant,
) -> Result<Vec<u8>, i32> {
    let mut output = Output::default();
    let (mut accepted, mut eof, mut exit) = (false, false, None);
    loop {
        if Instant::now() >= deadline {
            return Err(TIMED_OUT);
        }
        match channel.wait().await {
            Some(ChannelMsg::Success) if !accepted => accepted = true,
            Some(ChannelMsg::Failure | ChannelMsg::OpenFailure(_)) => return Err(REJECTED),
            Some(ChannelMsg::Data { .. } | ChannelMsg::ExtendedData { .. }) if eof => {
                return Err(MALFORMED);
            }
            Some(ChannelMsg::Data { data }) => output.record(&data, None)?,
            Some(ChannelMsg::ExtendedData { data, ext }) => output.record(&data, Some(ext))?,
            Some(ChannelMsg::Eof) => eof = true,
            Some(ChannelMsg::ExitStatus { exit_status }) if exit.is_none() => {
                exit = Some(Ok(exit_status));
            }
            Some(ChannelMsg::ExitSignal { .. }) if exit.is_none() => {
                // No numeric exit status was provided; do not invent one.
                exit = Some(Err(UNAVAILABLE));
            }
            Some(
                ChannelMsg::Success | ChannelMsg::ExitStatus { .. } | ChannelMsg::ExitSignal { .. },
            ) => {
                return Err(MALFORMED);
            }
            Some(ChannelMsg::Close) if accepted => {
                return exit
                    .unwrap_or(Err(UNAVAILABLE))
                    .map(|status| output.frame(status));
            }
            Some(ChannelMsg::Close) | None => return Err(UNAVAILABLE),
            // SSH EOF only ends data; exit status and close can arrive later.
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_approval_paths_have_a_three_minute_deadline() {
        assert_eq!(time_limit(""), Some(Duration::from_secs(180)));
        assert_eq!(time_limit("user-approved"), Some(Duration::from_secs(180)));
        for invalid in ["0", "120", "user-approved ", "review-allow"] {
            assert_eq!(time_limit(invalid), None);
        }
    }

    #[test]
    fn quotes_every_word_without_expansion() {
        assert_eq!(
            command(r#"["/usr/bin/printf", "%s", "it's a literal", "", "$HOME; `id` | * < > &", "a\\b\"c"]"#).as_deref(),
            Some("exec '/usr/bin/printf' '%s' 'it'\\''s a literal' '' '$HOME; `id` | * < > &' 'a\\b\"c'")
        );
        assert_eq!(
            command(" \n[\"printf\", \r\t\"\\uD83D\\uDE00\\u00E9\\/\\u0027\"] \n").as_deref(),
            Some("exec 'printf' '😀é/'\\'''")
        );
    }

    #[test]
    fn rejects_bad_json_controls_and_executables() {
        for invalid in [
            "",
            "[]",
            "[\"\"]",
            "[\"ls\",]",
            "[\"ls\"] []",
            "[\"ls\" \"x\"]",
            "[\"ls\", 0]",
            r#""ls""#,
            r#"{"cmd":"ls"}"#,
            r#"[["ls"]]"#,
            r#"["ls", "\ud800"]"#,
            r#"["ls", "\ud800@"]"#,
            r#"["ls", "\udc00"]"#,
            r#"["ls", "\u0000"]"#,
            r#"["ls", "\u007f"]"#,
            r#"["ls", "\u0085"]"#,
            r#"["ls", "\n"]"#,
            r#"["ls", "\x61"]"#,
            r#"["ls", "\u0xyz"]"#,
            "[\"ls\", \"a\nb\"]",
            "[\"ls\", \"\0\"]",
            r#"["-ls"]"#,
            r#"["."]"#,
            r#"["./ls"]"#,
            r#"["bin/ls"]"#,
            r#"["/usr//ls"]"#,
            r#"["/"]"#,
            r#"["ls -l"]"#,
            r#"["X=1"]"#,
            r#"["$(id)"]"#,
            r#"["ls;pwd"]"#,
        ] {
            assert!(command(invalid).is_none(), "accepted {invalid:?}");
        }
    }

    #[test]
    fn enforces_byte_and_argument_bounds() {
        let args = format!("[\"ls\"{}]", ",\"\"".repeat(MAX_ARGC - 1));
        assert!(command(&args).is_some());
        assert!(command(&format!("[\"ls\"{}]", ",\"\"".repeat(MAX_ARGC))).is_none());
        let arg = format!("[\"ls\",\"{}\"]", "é".repeat(MAX_ARG_BYTES / 2));
        assert!(command(&arg).is_some());
        assert!(command(&arg.replace('é', "€")).is_none());
        let json = format!("[\"ls\"]{}", " ".repeat(MAX_JSON - 6));
        assert_eq!(json.len(), MAX_JSON);
        assert!(command(&json).is_some());
        assert!(command(&(json + " ")).is_none());
    }

    #[test]
    fn frames_raw_streams_and_preserves_exit_status() {
        let mut output = Output::default();
        output.record(b"err", Some(1)).unwrap();
        output.record(&[0, 255], None).unwrap();
        output.record(b"not stderr", Some(2)).unwrap();
        assert_eq!(
            output.frame(127),
            [0, 0, 0, 127, 0, 0, 2, 0, 255, b'e', b'r', b'r']
        );
        assert_eq!(
            Output::default().frame(0x89AB_CDEF),
            [0x89, 0xAB, 0xCD, 0xEF, 0, 0, 0]
        );
    }

    #[test]
    fn shares_capacity_and_marks_only_incomplete_streams() {
        for (stdout_len, stderr_len, expected_stdout, expected_stderr, flags) in [
            (7000, 100, 7000, 100, 0),
            (0, OUTPUT_BYTES, 0, OUTPUT_BYTES, 0),
            (OUTPUT_BYTES + 1, 0, OUTPUT_BYTES, 0, 1),
            (100, OUTPUT_BYTES, 100, OUTPUT_BYTES - 100, 2),
            (OUTPUT_BYTES, 100, OUTPUT_BYTES - 100, 100, 1),
            (7000, 7000, OUTPUT_BYTES.div_ceil(2), OUTPUT_BYTES / 2, 3),
        ] {
            let mut output = Output::default();
            output.record(&vec![b'e'; stderr_len], Some(1)).unwrap();
            output.record(&vec![b'o'; stdout_len], None).unwrap();
            let frame = output.frame(0);
            assert_eq!(frame.len(), HEADER_BYTES + expected_stdout + expected_stderr);
            assert!(frame.len() <= MIN_BATCH);
            assert_eq!(frame[4], flags);
            assert_eq!(u16::from_be_bytes([frame[5], frame[6]]) as usize, expected_stdout);
            let split = HEADER_BYTES + expected_stdout;
            assert!(frame[HEADER_BYTES..split].iter().all(|byte| *byte == b'o'));
            assert!(frame[split..].iter().all(|byte| *byte == b'e'));
        }
    }

    #[test]
    fn caps_combined_channel_bytes() {
        let mut output = Output::default();
        output.record(&vec![0; MAX_CHANNEL_BYTES], Some(2)).unwrap();
        assert_eq!(output.record(b"x", None), Err(REFUSED));
    }
}
