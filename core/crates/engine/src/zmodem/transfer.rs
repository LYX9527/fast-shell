use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use super::framing::{encode_subpacket, ParsedEvent, StreamParser, ZmodemHeader};
use super::{
    ZmodemProgress, ZmodemStatus, ABORT_SEQUENCE, CANFC32, CANFDX, CANOVIO, SEND_WINDOW_CHUNKS,
    SUBPACKET_CHUNK, ZABORT, ZACK, ZCBIN, ZCRCE, ZCRCG, ZCRCQ, ZCRCW, ZDATA, ZEOF, ZFERR, ZFILE,
    ZFIN, ZNAK, ZRINIT, ZRPOS, ZRQINIT, ZSINIT, ZSKIP,
};

enum Role {
    Receive(ReceiverState),
    Send(SenderState),
}

struct ActiveReceiveFile {
    display_name: String,
    final_path: PathBuf,
    temp_path: PathBuf,
    file: File,
    written: u64,
    expected_size: u64,
}

impl ActiveReceiveFile {
    fn cleanup_temp(&mut self) {
        let _ = fs::remove_file(&self.temp_path);
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum PendingSubpacketKind {
    None,
    Zsinit,
    Zfile,
    Zdata,
}

struct ReceiverState {
    save_dir: PathBuf,
    overwrite: bool,
    pending_subpacket: PendingSubpacketKind,
    active: Option<ActiveReceiveFile>,
    completed_paths: Vec<PathBuf>,
}

struct SendSource {
    path: PathBuf,
    name: String,
    size: u64,
    mtime_secs: u64,
}

struct SenderState {
    sources: Vec<SendSource>,
    index: usize,
    current_file: Option<File>,
    sent_zfile: bool,
    awaiting_zfin: bool,
    use_crc32: bool,
    offset: u64,
}

pub struct ZmodemSession {
    parser: StreamParser,
    role: Role,
    outgoing: Vec<u8>,
    status: ZmodemStatus,
    progress: ZmodemProgress,
    error_message: Option<String>,
}

impl Drop for ZmodemSession {
    fn drop(&mut self) {
        if let Role::Receive(rx) = &mut self.role {
            if let Some(mut active) = rx.active.take() {
                active.cleanup_temp();
            }
        }
    }
}

fn sanitize_remote_filename(raw: &str) -> Option<String> {
    let base = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(raw)
        .trim_matches(|c: char| c.is_control() || c == ' ');
    let cleaned: String = base
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '/' | '\\' | '\0'))
        .take(240)
        .collect();
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        None
    } else {
        Some(cleaned)
    }
}

fn parse_zfile_metadata(payload: &[u8]) -> Option<(String, u64, u32)> {
    let nul = payload.iter().position(|&b| b == 0)?;
    let raw_name = std::str::from_utf8(&payload[..nul]).ok()?;
    let name = sanitize_remote_filename(raw_name)?;
    let meta_bytes = payload.get(nul + 1..).unwrap_or_default();
    let meta_end = meta_bytes
        .iter()
        .position(|&b| b == 0)
        .unwrap_or(meta_bytes.len());
    let meta_str = std::str::from_utf8(&meta_bytes[..meta_end]).unwrap_or("");
    let mut fields = meta_str.split_whitespace();
    let size = fields
        .next()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);
    let _mtime = fields.next();
    let _mode = fields.next();
    let _serial = fields.next();
    let files_remaining = fields
        .next()
        .and_then(|s| s.parse::<u32>().ok())
        .unwrap_or(1);
    Some((name, size, files_remaining))
}

fn unique_destination(dir: &Path, name: &str, overwrite: bool) -> PathBuf {
    let direct = dir.join(name);
    if overwrite || !direct.exists() {
        return direct;
    }
    let (stem, ext) = match name.rfind('.') {
        Some(dot) if dot > 0 && dot + 1 < name.len() => (&name[..dot], &name[dot..]),
        _ => (name, ""),
    };
    for idx in 1..=10_000u32 {
        let candidate = dir.join(format!("{stem} ({idx}){ext}"));
        if !candidate.exists() {
            return candidate;
        }
    }
    direct
}

impl ZmodemSession {
    /// Starts a ZMODEM receive (`rz`) session writing incoming files from remote `sz` into `save_dir`.
    /// Immediately queues the initial `ZRINIT` handshake frame in `take_outgoing()`.
    pub fn new_receive(save_dir: PathBuf, overwrite: bool) -> Result<Self, String> {
        if !save_dir.is_dir() {
            return Err(format!(
                "Destination directory '{}' does not exist",
                save_dir.display()
            ));
        }
        let mut outgoing = Vec::with_capacity(32);
        Self::queue_zrinit(&mut outgoing);
        Ok(Self {
            parser: StreamParser::default(),
            role: Role::Receive(ReceiverState {
                save_dir,
                overwrite,
                pending_subpacket: PendingSubpacketKind::None,
                active: None,
                completed_paths: Vec::new(),
            }),
            outgoing,
            status: ZmodemStatus::Running,
            progress: ZmodemProgress::default(),
            error_message: None,
        })
    }

    /// Starts a ZMODEM send (`sz`) session uploading `files` to a remote `rz`.
    /// `initial_receiver_zf0` is the `ZF0` capability byte from the detected `ZRINIT` frame
    /// (pass `CANFDX | CANOVIO | CANFC32` if already received, or `0` to probe with `ZRQINIT`).
    pub fn new_send(files: Vec<PathBuf>, initial_receiver_zf0: u8) -> Result<Self, String> {
        if files.is_empty() {
            return Err("At least one file is required for ZMODEM upload".into());
        }
        let mut sources = Vec::with_capacity(files.len());
        for path in files {
            let meta = fs::metadata(&path)
                .map_err(|e| format!("Cannot read '{}': {e}", path.display()))?;
            if !meta.is_file() {
                return Err(format!("'{}' is not a regular file", path.display()));
            }
            let raw_name = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| "upload.bin".into());
            let name = sanitize_remote_filename(&raw_name).unwrap_or_else(|| "upload.bin".into());
            let mtime_secs = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            sources.push(SendSource {
                path,
                name,
                size: meta.len(),
                mtime_secs,
            });
        }

        let files_total = sources.len() as u32;
        let first_name = sources[0].name.clone();
        let first_size = sources[0].size;
        let use_crc32 = (initial_receiver_zf0 & CANFC32) != 0;

        let mut session = Self {
            parser: StreamParser::default(),
            role: Role::Send(SenderState {
                sources,
                index: 0,
                current_file: None,
                sent_zfile: false,
                awaiting_zfin: false,
                use_crc32,
                offset: 0,
            }),
            outgoing: Vec::with_capacity(256),
            status: ZmodemStatus::Running,
            progress: ZmodemProgress {
                current_file: first_name,
                file_bytes_done: 0,
                file_bytes_total: first_size,
                files_completed: 0,
                files_total,
            },
            error_message: None,
        };

        if initial_receiver_zf0 != 0 {
            session.send_current_zfile()?;
        } else {
            ZmodemHeader::new(ZRQINIT, [0; 4]).encode_hex(&mut session.outgoing);
        }
        Ok(session)
    }

    fn queue_zrinit(out: &mut Vec<u8>) {
        ZmodemHeader::new(ZRINIT, [0, 0, 0, CANFDX | CANOVIO | CANFC32]).encode_hex(out);
    }

    pub fn status(&self) -> ZmodemStatus {
        self.status
    }

    pub fn progress(&self) -> &ZmodemProgress {
        &self.progress
    }

    pub fn error_message(&self) -> Option<&str> {
        self.error_message.as_deref()
    }

    pub fn completed_files(&self) -> &[PathBuf] {
        match &self.role {
            Role::Receive(rx) => &rx.completed_paths,
            Role::Send(_) => &[],
        }
    }

    pub fn peek_outgoing(&self) -> &[u8] {
        &self.outgoing
    }

    /// Drains any queued outgoing ZMODEM wire bytes to write back to the PTY / SSH channel.
    pub fn take_outgoing(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.outgoing)
    }

    /// Feeds incoming PTY / SSH output bytes into the ZMODEM state machine.
    pub fn feed(&mut self, bytes: &[u8]) -> ZmodemStatus {
        if self.status != ZmodemStatus::Running {
            return self.status;
        }
        for &byte in bytes {
            if let Some(event) = self.parser.feed_byte(byte) {
                self.handle_event(event);
                if self.status != ZmodemStatus::Running {
                    break;
                }
            }
        }
        self.status
    }

    fn fail(&mut self, reason: impl Into<String>) {
        self.error_message = Some(reason.into());
        self.outgoing.extend_from_slice(ABORT_SEQUENCE);
        if let Role::Receive(rx) = &mut self.role {
            if let Some(mut active) = rx.active.take() {
                active.cleanup_temp();
            }
        }
        self.status = ZmodemStatus::Failed;
    }

    fn handle_event(&mut self, event: ParsedEvent) {
        match event {
            ParsedEvent::Abort => {
                if let Role::Receive(rx) = &mut self.role {
                    if let Some(mut active) = rx.active.take() {
                        active.cleanup_temp();
                    }
                }
                self.status = ZmodemStatus::Aborted;
            }
            ParsedEvent::OverAndOut => {
                if matches!(&self.role, Role::Receive(rx) if rx.active.is_none()) {
                    self.status = ZmodemStatus::Completed;
                }
            }
            ParsedEvent::Header { header, use_crc32 } => match &self.role {
                Role::Receive(_) => self.handle_receive_header(header, use_crc32),
                Role::Send(_) => self.handle_send_header(header),
            },
            ParsedEvent::Subpacket {
                data,
                frame_end,
                crc_valid,
            } => {
                if matches!(&self.role, Role::Receive(_)) {
                    self.handle_receive_subpacket(data, frame_end, crc_valid);
                }
            }
        }
    }

    fn handle_receive_header(&mut self, header: ZmodemHeader, use_crc32: bool) {
        let Role::Receive(rx) = &mut self.role else {
            return;
        };
        rx.pending_subpacket = PendingSubpacketKind::None;
        match header.frame_type {
            ZRQINIT => {
                Self::queue_zrinit(&mut self.outgoing);
            }
            ZSINIT => {
                rx.pending_subpacket = PendingSubpacketKind::Zsinit;
                self.parser.expect_subpacket(use_crc32);
            }
            ZFILE => {
                rx.pending_subpacket = PendingSubpacketKind::Zfile;
                self.parser.expect_subpacket(use_crc32);
            }
            ZDATA => {
                let Some(active) = rx.active.as_ref() else {
                    ZmodemHeader::new(ZSKIP, [0; 4]).encode_hex(&mut self.outgoing);
                    return;
                };
                let offset = u64::from(header.offset());
                if offset != active.written {
                    if let Ok(pos) = u32::try_from(active.written) {
                        ZmodemHeader::with_offset(ZRPOS, pos).encode_hex(&mut self.outgoing);
                    }
                    return;
                }
                rx.pending_subpacket = PendingSubpacketKind::Zdata;
                self.parser.expect_subpacket(use_crc32);
            }
            ZEOF => {
                let Some(mut active) = rx.active.take() else {
                    Self::queue_zrinit(&mut self.outgoing);
                    return;
                };
                let offset = u64::from(header.offset());
                if offset != active.written {
                    let written = active.written;
                    rx.active = Some(active);
                    if let Ok(pos) = u32::try_from(written) {
                        ZmodemHeader::with_offset(ZRPOS, pos).encode_hex(&mut self.outgoing);
                    }
                    return;
                }
                if let Err(e) = active.file.flush().and_then(|()| active.file.sync_all()) {
                    active.cleanup_temp();
                    self.fail(format!("Failed to flush downloaded file: {e}"));
                    return;
                }
                drop(active.file);
                if let Err(e) = fs::rename(&active.temp_path, &active.final_path) {
                    let _ = fs::remove_file(&active.temp_path);
                    self.fail(format!("Failed to publish downloaded file: {e}"));
                    return;
                }
                rx.completed_paths.push(active.final_path);
                self.progress.files_completed += 1;
                if self.progress.files_total < self.progress.files_completed {
                    self.progress.files_total = self.progress.files_completed;
                }
                Self::queue_zrinit(&mut self.outgoing);
            }
            ZFIN => {
                if let Some(mut active) = rx.active.take() {
                    active.cleanup_temp();
                }
                ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut self.outgoing);
                self.parser.watch_over_and_out = true;
                self.status = ZmodemStatus::Completed;
            }
            ZABORT | ZFERR => {
                if let Some(mut active) = rx.active.take() {
                    active.cleanup_temp();
                }
                self.status = ZmodemStatus::Aborted;
            }
            _ => {}
        }
    }

    fn handle_receive_subpacket(&mut self, data: Vec<u8>, frame_end: u8, crc_valid: bool) {
        let Role::Receive(rx) = &mut self.role else {
            return;
        };
        match rx.pending_subpacket {
            PendingSubpacketKind::None => {}
            PendingSubpacketKind::Zsinit => {
                rx.pending_subpacket = PendingSubpacketKind::None;
                if crc_valid {
                    ZmodemHeader::new(ZACK, [0; 4]).encode_hex(&mut self.outgoing);
                } else {
                    ZmodemHeader::new(ZNAK, [0; 4]).encode_hex(&mut self.outgoing);
                }
            }
            PendingSubpacketKind::Zfile => {
                rx.pending_subpacket = PendingSubpacketKind::None;
                if !crc_valid {
                    ZmodemHeader::new(ZNAK, [0; 4]).encode_hex(&mut self.outgoing);
                    return;
                }
                let Some((name, size, files_remaining)) = parse_zfile_metadata(&data) else {
                    ZmodemHeader::new(ZSKIP, [0; 4]).encode_hex(&mut self.outgoing);
                    return;
                };
                if let Some(mut prev) = rx.active.take() {
                    prev.cleanup_temp();
                }
                let final_path = unique_destination(&rx.save_dir, &name, rx.overwrite);
                let nonce = std::time::SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                let temp_path = rx
                    .save_dir
                    .join(format!(".fastshell-zmodem-{nonce:x}-{name}.part"));
                let file = match OpenOptions::new()
                    .create(true)
                    .truncate(true)
                    .write(true)
                    .open(&temp_path)
                {
                    Ok(f) => f,
                    Err(e) => {
                        self.fail(format!("Cannot create local staging file: {e}"));
                        return;
                    }
                };
                let estimated_total = self.progress.files_completed + files_remaining.max(1);
                if estimated_total > self.progress.files_total {
                    self.progress.files_total = estimated_total;
                }
                self.progress.current_file = final_path
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or(name.clone());
                self.progress.file_bytes_done = 0;
                self.progress.file_bytes_total = size;

                rx.active = Some(ActiveReceiveFile {
                    display_name: name,
                    final_path,
                    temp_path,
                    file,
                    written: 0,
                    expected_size: size,
                });
                ZmodemHeader::with_offset(ZRPOS, 0).encode_hex(&mut self.outgoing);
            }
            PendingSubpacketKind::Zdata => {
                let Some(active) = rx.active.as_mut() else {
                    rx.pending_subpacket = PendingSubpacketKind::None;
                    return;
                };
                if !crc_valid {
                    rx.pending_subpacket = PendingSubpacketKind::None;
                    if let Ok(pos) = u32::try_from(active.written) {
                        ZmodemHeader::with_offset(ZRPOS, pos).encode_hex(&mut self.outgoing);
                    }
                    return;
                }
                if !data.is_empty() {
                    if let Err(e) = active.file.write_all(&data) {
                        let _ = &active.display_name;
                        self.fail(format!("Local disk write error: {e}"));
                        return;
                    }
                    active.written += data.len() as u64;
                    self.progress.file_bytes_done = active.written;
                    if active.written > self.progress.file_bytes_total && active.expected_size == 0
                    {
                        self.progress.file_bytes_total = active.written;
                    }
                }
                let written = active.written;
                if matches!(frame_end, ZCRCQ | ZCRCW) {
                    if let Ok(pos) = u32::try_from(written) {
                        ZmodemHeader::with_offset(ZACK, pos).encode_hex(&mut self.outgoing);
                    }
                }
                if matches!(frame_end, ZCRCE | ZCRCW) {
                    rx.pending_subpacket = PendingSubpacketKind::None;
                }
            }
        }
    }

    fn send_current_zfile(&mut self) -> Result<(), String> {
        let Role::Send(tx) = &mut self.role else {
            return Ok(());
        };
        if tx.index >= tx.sources.len() {
            tx.awaiting_zfin = true;
            ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut self.outgoing);
            return Ok(());
        }
        let files_left = tx.sources.len() - tx.index;
        let bytes_left: u64 = tx.sources[tx.index..].iter().map(|s| s.size).sum();
        let src = &tx.sources[tx.index];
        let file = File::open(&src.path)
            .map_err(|e| format!("Cannot open '{}': {e}", src.path.display()))?;
        tx.current_file = Some(file);
        tx.offset = 0;
        tx.sent_zfile = true;

        self.progress.current_file = src.name.clone();
        self.progress.file_bytes_done = 0;
        self.progress.file_bytes_total = src.size;

        // ZFILE header: ZF0 = ZCBIN (binary transfer)
        ZmodemHeader::new(ZFILE, [0, 0, 0, ZCBIN]).encode_binary(tx.use_crc32, &mut self.outgoing);
        let meta = format!(
            "{}\0{} {:o} 100644 0 {} {}\0",
            src.name, src.size, src.mtime_secs, files_left, bytes_left
        );
        encode_subpacket(meta.as_bytes(), ZCRCW, tx.use_crc32, &mut self.outgoing);
        Ok(())
    }

    fn send_data_burst(&mut self, include_zdata_header: bool) {
        let Role::Send(tx) = &mut self.role else {
            return;
        };
        if tx.index >= tx.sources.len() {
            return;
        }
        let file_size = tx.sources[tx.index].size;
        let use_crc32 = tx.use_crc32;
        let Ok(start_pos32) = u32::try_from(tx.offset) else {
            self.fail(
                "ZMODEM protocol supports 32-bit file offsets up to 4 GiB; use SFTP for >4 GiB files",
            );
            return;
        };
        let Some(file) = tx.current_file.as_mut() else {
            self.fail("Internal ZMODEM sender error: file handle closed");
            return;
        };
        if let Err(e) = file.seek(SeekFrom::Start(tx.offset)) {
            self.fail(format!("Local file seek error: {e}"));
            return;
        }

        if include_zdata_header {
            ZmodemHeader::with_offset(ZDATA, start_pos32)
                .encode_binary(use_crc32, &mut self.outgoing);
        }

        if tx.offset == file_size {
            encode_subpacket(&[], ZCRCE, use_crc32, &mut self.outgoing);
            ZmodemHeader::with_offset(ZEOF, start_pos32)
                .encode_binary(use_crc32, &mut self.outgoing);
            self.progress.file_bytes_done = file_size;
            return;
        }

        let mut buf = [0u8; SUBPACKET_CHUNK];
        for chunk_idx in 0..SEND_WINDOW_CHUNKS {
            let remaining_before = file_size.saturating_sub(tx.offset);
            let to_read = remaining_before.min(SUBPACKET_CHUNK as u64) as usize;
            let mut filled = 0usize;
            while filled < to_read {
                match file.read(&mut buf[filled..to_read]) {
                    Ok(0) => break,
                    Ok(n) => filled += n,
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(e) => {
                        self.fail(format!("Local file read error: {e}"));
                        return;
                    }
                }
            }
            tx.offset += filled as u64;
            self.progress.file_bytes_done = tx.offset;
            let at_eof = tx.offset >= file_size || filled == 0;
            let is_window_end = chunk_idx + 1 == SEND_WINDOW_CHUNKS;

            if at_eof {
                encode_subpacket(&buf[..filled], ZCRCE, use_crc32, &mut self.outgoing);
                if let Ok(eof32) = u32::try_from(tx.offset) {
                    ZmodemHeader::with_offset(ZEOF, eof32)
                        .encode_binary(use_crc32, &mut self.outgoing);
                }
                break;
            } else if is_window_end {
                // Request ZACK after 16 KiB window before sending the next burst.
                encode_subpacket(&buf[..filled], ZCRCW, use_crc32, &mut self.outgoing);
                break;
            } else {
                encode_subpacket(&buf[..filled], ZCRCG, use_crc32, &mut self.outgoing);
            }
        }
    }

    fn handle_send_header(&mut self, header: ZmodemHeader) {
        let mut advance_next = false;
        let mut trigger_burst: Option<bool> = None;

        {
            let Role::Send(tx) = &mut self.role else {
                return;
            };
            match header.frame_type {
                ZRINIT => {
                    tx.use_crc32 = (header.zf0() & CANFC32) != 0;
                    if tx.awaiting_zfin {
                        ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut self.outgoing);
                    } else if !tx.sent_zfile {
                        advance_next = true;
                    } else if tx.index < tx.sources.len() && tx.offset >= tx.sources[tx.index].size
                    {
                        // Previous file ZEOF was acknowledged by receiver's new ZRINIT!
                        tx.current_file = None;
                        tx.index += 1;
                        tx.sent_zfile = false;
                        self.progress.files_completed += 1;
                        advance_next = true;
                    } else {
                        // Receiver re-sent initial ZRINIT before seeing our ZFILE; re-emit ZFILE.
                        advance_next = true;
                    }
                }
                ZRPOS => {
                    let requested = u64::from(header.offset());
                    if tx.index < tx.sources.len() && requested <= tx.sources[tx.index].size {
                        tx.offset = requested;
                        trigger_burst = Some(true);
                    }
                }
                ZACK => {
                    if tx.index < tx.sources.len() && tx.offset < tx.sources[tx.index].size {
                        // ZCRCW ended the previous data frame, so start the next 16 KiB burst with ZDATA(offset).
                        trigger_burst = Some(true);
                    }
                }
                ZSKIP => {
                    if tx.index < tx.sources.len() {
                        tx.current_file = None;
                        tx.index += 1;
                        tx.sent_zfile = false;
                        self.progress.files_completed += 1;
                        advance_next = true;
                    }
                }
                ZNAK => {
                    if !tx.sent_zfile {
                        advance_next = true;
                    } else {
                        trigger_burst = Some(true);
                    }
                }
                ZFIN => {
                    self.outgoing.extend_from_slice(b"OO");
                    self.status = ZmodemStatus::Completed;
                }
                ZABORT | ZFERR => {
                    self.status = ZmodemStatus::Aborted;
                }
                _ => {}
            }
        }

        if advance_next {
            if let Err(e) = self.send_current_zfile() {
                self.fail(e);
            }
        } else if let Some(include_zdata) = trigger_burst {
            self.send_data_burst(include_zdata);
        }
    }
}
