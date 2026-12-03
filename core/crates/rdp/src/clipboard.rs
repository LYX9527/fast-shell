//! Explicit, connection-local MS-RDPECLIP clipboard. IronRDP supplies the codecs and SVC framing.
use ironrdp::{
    cliprdr::{is_windows_device_name, pdu::*},
    core::{decode, AsAny},
    pdu::{
        gcc::ChannelName,
        rdp::vc::{ChannelControlFlags, ChannelPduHeader},
        PduResult,
    },
    svc::{ChannelFlags, SvcClientProcessor, SvcMessage, SvcProcessor},
};
use std::{
    collections::HashSet,
    ffi::{CStr, CString, OsStr},
    fs::{File, OpenOptions},
    io::Write,
    os::unix::{
        ffi::OsStrExt,
        fs::{FileExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};
use ClipboardGeneralCapabilityFlags as Caps;

pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
pub const MAX_FILES: usize = 16;
const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_WIRE_BYTES: usize = 2 * MAX_TEXT_BYTES + 16;
const MAX_UPLOAD_RANGE: usize = 1024 * 1024;
const DOWNLOAD_RANGE: usize = 64 * 1024;
const RESPONSE_TIMEOUT: Duration = Duration::from_secs(15);
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(120);
const FILES_FORMAT: ClipboardFormatId = ClipboardFormatId(0xc0fe);
const DROP_FORMAT: ClipboardFormatId = ClipboardFormatId(0xc0fd);

pub enum Command {
    Text(String, bool),
    Files(Vec<PathBuf>, bool),
    Receive(Option<u64>),
}

#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Sent = 1,
    Paste = 2,
    Text = 3,
    Files = 4,
    Unavailable = 5,
    Invalid = 6,
    Rejected = 7,
    Timeout = 8,
}

pub struct ResultData {
    pub kind: Kind,
    pub text: Option<CString>,
    pub paths: Vec<CString>,
    _directory: Option<PrivateDirectory>,
}

impl ResultData {
    fn new(kind: Kind) -> Self {
        Self {
            kind,
            text: None,
            paths: Vec::new(),
            _directory: None,
        }
    }
}

#[derive(Default)]
struct State {
    focused: bool,
    generation: u64,
    receive_generation: u64,
    receiving: bool,
    receive_only: bool,
    revision: u64,
    capabilities: u8,
    busy: bool,
    command: Option<Command>,
    result: Option<ResultData>,
}

#[derive(Default)]
pub struct Bridge(Mutex<State>);

impl Bridge {
    fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn focus(&self, focused: bool) {
        self.scope(focused, false);
    }

    pub fn scope(&self, focused: bool, receive_only: bool) {
        let discarded = {
            let mut state = self.state();
            if state.focused == focused && state.receive_only == receive_only {
                return;
            }
            state.focused = focused;
            state.receive_only = receive_only;
            state.generation = state.generation.wrapping_add(1);
            if !focused && !receive_only {
                state.receive_generation = state.receive_generation.wrapping_add(1);
            }
            if state.receiving && (focused || receive_only) {
                return;
            }
            state.receiving = false;
            state.busy = false;
            state.command = None;
            state.result.take()
        };
        drop(discarded);
    }

    pub fn capabilities(&self) -> u8 {
        self.state().capabilities
    }

    pub fn revision(&self) -> u64 {
        self.state().revision
    }

    pub fn enqueue(&self, command: Command) -> bool {
        let mut state = self.state();
        let receiving = matches!(command, Command::Receive(_));
        let scoped_receive = match command {
            Command::Receive(Some(revision)) if revision == state.revision => true,
            Command::Receive(Some(_)) => return false,
            _ => false,
        };
        if !(state.focused || (state.receive_only && scoped_receive))
            || state.capabilities == 0
            || state.busy
        {
            return false;
        }
        state.busy = true;
        state.receiving = receiving;
        state.command = Some(command);
        true
    }

    pub fn take(&self) -> Option<ResultData> {
        let mut state = self.state();
        let result = state.result.take()?;
        state.busy = false;
        state.receiving = false;
        Some(result)
    }
}

// Guard the complete SVC reassembly before handing a chunk to IronRDP, whose generic
// channel collector does not check advertised length or cap an unfinished message.
#[derive(Default)]
pub struct ChunkLimit(Option<(usize, usize)>);
impl ChunkLimit {
    pub fn accept(&mut self, data: &[u8]) -> bool {
        let Some((header, payload)) = data.split_at_checked(8) else {
            return false;
        };
        let Ok(header) = decode::<ChannelPduHeader>(header) else {
            return false;
        };
        let total = header.length as usize;
        let first = header.flags.contains(ChannelControlFlags::FLAG_FIRST);
        let last = header.flags.contains(ChannelControlFlags::FLAG_LAST);
        if !(8..=MAX_WIRE_BYTES).contains(&total) || payload.is_empty() {
            return false;
        }
        let seen = match (first, self.0) {
            (true, None) => 0,
            (false, Some((length, seen))) if length == total => seen,
            _ => return false,
        } + payload.len();
        if seen > total || last != (seen == total) {
            return false;
        }
        self.0 = (!last).then_some((total, seen));
        true
    }
}

struct LocalFile {
    descriptor: FileDescriptor,
    data: File,
    size: u64,
}

enum LocalOffer {
    Text(Vec<u8>),
    Files(Vec<LocalFile>),
}

impl LocalOffer {
    fn text(text: String) -> Option<Self> {
        if text.len() > MAX_TEXT_BYTES || text.contains('\0') {
            return None;
        }
        let text = text
            .replace("\r\n", "\n")
            .replace('\r', "\n")
            .replace('\n', "\r\n");
        let response = FormatDataResponse::new_unicode_string(&text);
        (response.data().len() <= MAX_WIRE_BYTES - 8)
            .then(|| Self::Text(response.into_data().into_owned()))
    }

    fn files(paths: Vec<PathBuf>) -> Option<Self> {
        if paths.is_empty() || paths.len() > MAX_FILES {
            return None;
        }
        let mut names = HashSet::new();
        let mut total = 0;
        let files = paths
            .iter()
            .map(|path| {
                let name = path.file_name()?.to_str()?;
                if !basename(name) || !names.insert(name.to_lowercase()) {
                    return None;
                }
                // O_NONBLOCK avoids waiting on a FIFO even if it was swapped in; O_NOFOLLOW
                // excludes a leaf symlink. Keep the exact opened inode, not a path to reopen later.
                let data = OpenOptions::new()
                    .read(true)
                    .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                    .open(path)
                    .ok()?;
                let metadata = data.metadata().ok()?;
                if !metadata.is_file() {
                    return None;
                }
                let size = metadata.len();
                total = bounded_sum(total, size)?;
                let descriptor = FileDescriptor::new(name)
                    .with_attributes(ClipboardFileAttributes::NORMAL)
                    .with_file_size(size);
                Some(LocalFile {
                    descriptor,
                    data,
                    size,
                })
            })
            .collect::<Option<Vec<_>>>()?;
        Some(Self::Files(files))
    }

    fn formats(&self) -> Vec<ClipboardFormat> {
        match self {
            Self::Text(_) => vec![ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT)],
            Self::Files(_) => vec![
                ClipboardFormat::new(FILES_FORMAT).with_name(ClipboardFormatName::FILE_LIST),
                ClipboardFormat::new(DROP_FORMAT)
                    .with_name(ClipboardFormatName::PREFERRED_DROP_EFFECT),
            ],
        }
    }

    fn format_data(&self, format: ClipboardFormatId) -> Option<OwnedFormatDataResponse> {
        match self {
            Self::Text(data) if format == ClipboardFormatId::CF_UNICODETEXT => {
                Some(FormatDataResponse::new_data(data.clone()))
            }
            Self::Files(files) if format == FILES_FORMAT => {
                FormatDataResponse::new_file_list(&PackedFileList {
                    files: files.iter().map(|file| file.descriptor.clone()).collect(),
                })
                .ok()
            }
            Self::Files(_) if format == DROP_FORMAT => {
                Some(FormatDataResponse::new_data(1u32.to_le_bytes().to_vec()))
            }
            _ => None,
        }
    }

    fn file_data(&self, request: &FileContentsRequest) -> Option<OwnedFileContentsResponse> {
        let Self::Files(files) = self else {
            return None;
        };
        if request.data_id.is_some() {
            return None;
        } // No clipboard locking capability advertised.
        let file = files.get(usize::try_from(request.index).ok()?)?;
        let id = request.stream_id;
        if request.flags == FileContentsFlags::SIZE {
            return Some(FileContentsResponse::new_size_response(id, file.size));
        }
        let requested = request.requested_size as usize;
        if request.flags != FileContentsFlags::RANGE || !(1..=MAX_UPLOAD_RANGE).contains(&requested)
        {
            return None;
        }
        let count = requested.min(usize::try_from(file.size.checked_sub(request.position)?).ok()?);
        let mut bytes = vec![0; count];
        file.data.read_exact_at(&mut bytes, request.position).ok()?;
        Some(FileContentsResponse::new_data_response(id, bytes))
    }
}

fn basename(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && name.encode_utf16().count() <= 259
        && !name.starts_with('.')
        && !name.ends_with([' ', '.'])
        && !name
            .chars()
            .any(|c| c.is_control() || "\\/:*?\"<>|".contains(c))
        && !is_windows_device_name(name)
}

fn bounded_sum(total: u64, size: u64) -> Option<u64> {
    total
        .checked_add(size)
        .filter(|total| *total <= MAX_FILE_BYTES)
}

struct PrivateDirectory(PathBuf);

impl PrivateDirectory {
    fn create() -> Option<Self> {
        let template = std::env::temp_dir().join("FastShell-RDP-XXXXXX");
        let mut bytes = CString::new(template.as_os_str().as_bytes())
            .ok()?
            .into_bytes_with_nul();
        let path = unsafe { libc::mkdtemp(bytes.as_mut_ptr().cast()) };
        if path.is_null() {
            return None;
        }
        Some(Self(PathBuf::from(OsStr::from_bytes(
            unsafe { CStr::from_ptr(path) }.to_bytes(),
        ))))
    }
}

impl Drop for PrivateDirectory {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn downloaded_file(directory: &Path, name: &str) -> Option<(File, CString)> {
    let path = directory.join(name); // Name was validated before any filesystem access.
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .ok()?;
    let path = CString::new(path.as_os_str().as_bytes()).ok()?;
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        // Keep Gatekeeper's normal handling when a remotely-supplied file is later opened.
        let quarantine = b"0081;0;FastShell;";
        if unsafe {
            libc::fsetxattr(
                file.as_raw_fd(),
                c"com.apple.quarantine".as_ptr(),
                quarantine.as_ptr().cast(),
                quarantine.len(),
                0,
                0,
            )
        } != 0
        {
            return None;
        }
    }
    Some((file, path))
}

#[derive(Clone, Copy)]
enum RemoteFormat {
    Text,
    Files(ClipboardFormatId),
}
impl RemoteFormat {
    fn id(self) -> ClipboardFormatId {
        match self {
            Self::Text => ClipboardFormatId::CF_UNICODETEXT,
            Self::Files(id) => id,
        }
    }
}

struct Awaiting<T> {
    // A canceled untagged request remains a tombstone until the reply is drained; a
    // late reply must never be interpreted as belonging to a newer user operation.
    value: Option<T>,
    since: Instant,
}

impl<T> Awaiting<T> {
    fn new(value: T) -> Self {
        Self {
            value: Some(value),
            since: Instant::now(),
        }
    }
    fn expire(&mut self) -> bool {
        self.since.elapsed() >= RESPONSE_TIMEOUT && self.value.take().is_some()
    }
}

struct Download {
    directory: PrivateDirectory,
    descriptors: Vec<FileDescriptor>,
    paths: Vec<CString>,
    index: usize,
    file: Option<File>,
    size: u64,
    offset: u64,
    total: u64,
    started: Instant,
    requested: Instant,
    stream: u32,
    count: u32,
}

impl Download {
    fn start(response: &FormatDataResponse<'_>) -> Option<Self> {
        let data = response.data();
        if response.is_error() {
            return None;
        }
        let count = u32::from_le_bytes(data.get(..4)?.try_into().ok()?) as usize;
        if !(1..=MAX_FILES).contains(&count) || data.len() != 4 + count * 592 {
            return None;
        }
        let descriptors = response.to_file_list().ok()?.files;
        let mut names = HashSet::new();
        let mut total = 0;
        for file in &descriptors {
            // Reject the entire group on paths/traversal, aliases, directory or reparse attributes.
            if !basename(&file.name)
                || !names.insert(file.name.to_lowercase())
                || file
                    .attributes
                    .is_some_and(|attrs| attrs.bits() & (0x10 | 0x40 | 0x400) != 0)
            {
                return None;
            }
            total = bounded_sum(total, file.file_size.unwrap_or(0))?;
        }
        let directory = PrivateDirectory::create()?;
        let now = Instant::now();
        Some(Self {
            directory,
            descriptors,
            paths: Vec::with_capacity(count),
            index: 0,
            file: None,
            size: 0,
            offset: 0,
            total: 0,
            started: now,
            requested: now,
            stream: 0,
            count: 0,
        })
    }

    fn request(&mut self, stream: u32) -> ClipboardPdu<'static> {
        let (flags, position, count) = if self.file.is_none() {
            (FileContentsFlags::SIZE, 0, 8)
        } else {
            (
                FileContentsFlags::RANGE,
                self.offset,
                ((self.size - self.offset) as usize).min(DOWNLOAD_RANGE) as u32,
            )
        };
        self.stream = stream;
        self.count = count;
        self.requested = Instant::now();
        ClipboardPdu::FileContentsRequest(FileContentsRequest {
            stream_id: stream,
            index: self.index as i32,
            flags,
            position,
            requested_size: count,
            data_id: None,
        })
    }

    // Return whether the entire group is complete. No partial batch is published.
    fn receive(&mut self, response: &FileContentsResponse<'_>) -> Option<bool> {
        if response.is_error() {
            return None;
        }
        if let Some(file) = &mut self.file {
            if response.data().len() != self.count as usize {
                return None;
            }
            file.write_all(response.data()).ok()?;
            self.offset += u64::from(self.count);
        } else {
            let size = response.data_as_size().ok()?;
            let descriptor = self.descriptors.get(self.index)?;
            if descriptor
                .file_size
                .is_some_and(|advertised| size != advertised)
            {
                return None;
            }
            self.total = bounded_sum(self.total, size)?;
            let (file, path) = downloaded_file(&self.directory.0, &descriptor.name)?;
            self.paths.push(path);
            self.file = Some(file);
            self.size = size;
            self.offset = 0;
        }
        if self.offset == self.size {
            self.file = None;
            self.index += 1;
        }
        Some(self.index == self.descriptors.len())
    }

    fn result(self) -> ResultData {
        ResultData {
            paths: self.paths,
            _directory: Some(self.directory),
            ..ResultData::new(Kind::Files)
        }
    }
}

pub struct Channel {
    bridge: Arc<Bridge>,
    peer: Caps,
    negotiated: Caps,
    initialization: bool,
    ready: bool,
    disabled: bool,
    generation: u64,
    receive_generation: u64,
    offer: Option<LocalOffer>,
    acknowledge: Option<Awaiting<bool>>,
    remote: Option<RemoteFormat>,
    fetch: Option<Awaiting<RemoteFormat>>,
    download: Option<Download>,
    stream: u32,
}

impl std::fmt::Debug for Channel {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Never include clipboard data, filenames or paths in IronRDP diagnostics.
        formatter.write_str("FastShell CLIPRDR")
    }
}

impl Channel {
    pub fn new(bridge: Arc<Bridge>) -> Self {
        Self {
            bridge,
            peer: Caps::empty(),
            negotiated: Caps::empty(),
            initialization: false,
            ready: false,
            disabled: false,
            generation: 0,
            receive_generation: 0,
            offer: None,
            acknowledge: None,
            remote: None,
            fetch: None,
            download: None,
            stream: 0,
        }
    }

    fn sync_scope(&mut self) {
        let (generation, receive_generation) = {
            let state = self.bridge.state();
            (state.generation, state.receive_generation)
        };
        self.apply_scope(generation, receive_generation);
    }

    fn apply_scope(&mut self, generation: u64, receive_generation: u64) {
        if generation != self.generation {
            self.generation = generation;
            self.offer = None;
            if let Some(wait) = &mut self.acknowledge {
                wait.value = None;
            }
        }
        if receive_generation != self.receive_generation {
            self.receive_generation = receive_generation;
            if let Some(wait) = &mut self.fetch {
                wait.value = None;
            }
            self.download = None;
        }
    }

    fn complete(&self, result: ResultData) {
        let mut state = self.bridge.state();
        let permitted = if state.receiving {
            (state.focused || state.receive_only)
                && state.receive_generation == self.receive_generation
        } else {
            state.focused && state.generation == self.generation
        };
        if permitted && state.busy {
            state.result = Some(result);
        }
    }

    fn finish(&self, kind: Kind) {
        self.complete(ResultData::new(kind));
    }

    pub fn disable(&mut self) {
        self.disabled = true;
        self.ready = false;
        self.offer = None;
        self.acknowledge = None;
        self.fetch = None;
        self.download = None;
        self.bridge.state().capabilities = 0;
        self.finish(Kind::Unavailable);
    }

    fn streaming(&self) -> bool {
        self.negotiated
            .contains(Caps::STREAM_FILECLIP_ENABLED | Caps::USE_LONG_FORMAT_NAMES)
    }
    fn long_names(&self) -> bool {
        self.negotiated.contains(Caps::USE_LONG_FORMAT_NAMES)
    }

    fn format_list(&self, formats: &[ClipboardFormat]) -> Option<ClipboardPdu<'static>> {
        FormatList::new_unicode(formats, self.long_names())
            .ok()
            .map(ClipboardPdu::FormatList)
    }

    pub fn tick(&mut self) -> Vec<SvcMessage> {
        let (generation, receive_generation, revision, command) = {
            let mut state = self.bridge.state();
            (
                state.generation,
                state.receive_generation,
                state.revision,
                state.command.take(),
            )
        };
        self.apply_scope(generation, receive_generation);
        if self.acknowledge.as_mut().is_some_and(Awaiting::expire) {
            self.offer = None;
            self.finish(Kind::Timeout);
        }
        if self.fetch.as_mut().is_some_and(Awaiting::expire) {
            self.finish(Kind::Timeout);
        }
        if self.download.as_ref().is_some_and(|data| {
            data.requested.elapsed() >= RESPONSE_TIMEOUT
                || data.started.elapsed() >= TRANSFER_TIMEOUT
        }) {
            self.download = None;
            self.finish(Kind::Timeout);
        }
        let Some(command) = command else {
            return Vec::new();
        };
        if !self.ready || self.disabled {
            self.finish(Kind::Unavailable);
            return Vec::new();
        }
        let (offer, paste) = match command {
            Command::Receive(expected) => {
                let Some(format) = self.remote.filter(|_| {
                    expected.is_none_or(|expected| expected == revision)
                        && self.fetch.is_none()
                        && self.download.is_none()
                }) else {
                    self.finish(Kind::Unavailable);
                    return Vec::new();
                };
                self.fetch = Some(Awaiting::new(format));
                return vec![message(ClipboardPdu::FormatDataRequest(
                    FormatDataRequest {
                        format: format.id(),
                    },
                ))];
            }
            Command::Text(text, paste) => (LocalOffer::text(text), paste),
            Command::Files(paths, paste) if self.streaming() => (LocalOffer::files(paths), paste),
            Command::Files(..) => {
                self.finish(Kind::Unavailable);
                return Vec::new();
            }
        };
        if self.acknowledge.is_some() {
            self.finish(Kind::Unavailable);
            return Vec::new();
        }
        let Some((offer, list)) =
            offer.and_then(|offer| self.format_list(&offer.formats()).map(|list| (offer, list)))
        else {
            self.finish(Kind::Invalid);
            return Vec::new();
        };
        self.offer = Some(offer);
        self.remote = None;
        self.acknowledge = Some(Awaiting::new(paste));
        vec![message(list)]
    }

    fn next_file_request(&mut self) -> Option<ClipboardPdu<'static>> {
        self.stream = self.stream.wrapping_add(1);
        Some(self.download.as_mut()?.request(self.stream))
    }

    fn process_message(&mut self, payload: &[u8]) -> Option<Vec<SvcMessage>> {
        let pdu = decode::<ClipboardPdu<'_>>(payload).ok()?;
        Some(match pdu {
            ClipboardPdu::Capabilities(caps) if !self.initialization => {
                self.peer = caps.flags();
                Vec::new()
            }
            ClipboardPdu::MonitorReady if !self.initialization => {
                self.initialization = true;
                let ours = Caps::USE_LONG_FORMAT_NAMES
                    | Caps::STREAM_FILECLIP_ENABLED
                    | Caps::FILECLIP_NO_FILE_PATHS;
                self.negotiated = ours & self.peer;
                vec![
                    message(ClipboardPdu::Capabilities(Capabilities::new(
                        ClipboardProtocolVersion::V2,
                        ours,
                    ))),
                    message(self.format_list(&[])?),
                ]
            }
            ClipboardPdu::FormatListResponse(reply) if self.initialization && !self.ready => {
                if reply == FormatListResponse::Ok {
                    self.ready = true;
                    self.bridge.state().capabilities = 1 | (if self.streaming() { 2 } else { 0 });
                } else {
                    self.disable();
                }
                Vec::new()
            }
            ClipboardPdu::FormatListResponse(reply) => {
                if let Some(paste) = self.acknowledge.take().and_then(|pending| pending.value) {
                    if reply == FormatListResponse::Ok && self.offer.is_some() {
                        self.finish(if paste { Kind::Paste } else { Kind::Sent });
                    } else {
                        self.offer = None;
                        self.finish(Kind::Rejected);
                    }
                }
                Vec::new()
            }
            ClipboardPdu::FormatList(list) if self.initialization => {
                // The host may fetch this revision only as part of a locally observed copy gesture.
                self.remote = None;
                self.offer = None;
                if self
                    .fetch
                    .as_mut()
                    .and_then(|wait| wait.value.take())
                    .is_some()
                    || self.download.take().is_some()
                {
                    self.finish(Kind::Rejected);
                }
                let formats = (payload.len() <= 64 * 1024)
                    .then(|| list.get_formats(self.long_names()).ok())
                    .flatten();
                if let Some(formats) = formats {
                    if self.streaming() {
                        self.remote = formats
                            .iter()
                            .find(|f| f.name() == Some(&ClipboardFormatName::FILE_LIST))
                            .map(|f| RemoteFormat::Files(f.id()));
                    }
                    if self.remote.is_none()
                        && formats
                            .iter()
                            .any(|f| f.id() == ClipboardFormatId::CF_UNICODETEXT)
                    {
                        self.remote = Some(RemoteFormat::Text);
                    }
                    let mut state = self.bridge.state();
                    state.revision = state.revision.wrapping_add(1).max(1);
                    vec![message(ClipboardPdu::FormatListResponse(
                        FormatListResponse::Ok,
                    ))]
                } else {
                    vec![message(ClipboardPdu::FormatListResponse(
                        FormatListResponse::Fail,
                    ))]
                }
            }
            ClipboardPdu::FormatDataRequest(request) => {
                vec![message(ClipboardPdu::FormatDataResponse(
                    self.offer
                        .as_ref()
                        .and_then(|offer| offer.format_data(request.format))
                        .unwrap_or_else(FormatDataResponse::new_error),
                ))]
            }
            ClipboardPdu::FormatDataResponse(response) => {
                match self.fetch.take().and_then(|pending| pending.value) {
                    Some(RemoteFormat::Text) => {
                        if let Some(text) = decode_text(&response) {
                            self.complete(ResultData {
                                text: Some(text),
                                ..ResultData::new(Kind::Text)
                            });
                        } else {
                            self.finish(Kind::Rejected);
                        }
                    }
                    Some(RemoteFormat::Files(_)) => {
                        self.download = Download::start(&response);
                        if let Some(pdu) = self.next_file_request() {
                            return Some(vec![message(pdu)]);
                        }
                        self.finish(Kind::Rejected);
                    }
                    None => {}
                }
                Vec::new()
            }
            ClipboardPdu::FileContentsRequest(request) => {
                vec![message(ClipboardPdu::FileContentsResponse(
                    self.offer
                        .as_ref()
                        .and_then(|offer| offer.file_data(&request))
                        .unwrap_or_else(|| FileContentsResponse::new_error(request.stream_id)),
                ))]
            }
            ClipboardPdu::FileContentsResponse(response) => {
                if let Some(download) = self
                    .download
                    .as_mut()
                    .filter(|download| download.stream == response.stream_id())
                {
                    match download.receive(&response) {
                        Some(true) => {
                            let download = self.download.take()?;
                            self.complete(download.result());
                        }
                        Some(false) => return Some(vec![message(self.next_file_request()?)]),
                        None => {
                            self.download = None;
                            self.finish(Kind::Rejected);
                        }
                    }
                }
                Vec::new()
            }
            _ => Vec::new(),
        })
    }
}

fn decode_text(response: &FormatDataResponse<'_>) -> Option<CString> {
    let data = response.data();
    if response.is_error()
        || data.len() < 2
        || data.len() % 2 != 0
        || data.len() > 2 * MAX_TEXT_BYTES + 2
    {
        return None;
    }
    let mut units: Vec<u16> = data
        .chunks_exact(2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
        .collect();
    let end = units.iter().position(|&unit| unit == 0)?;
    if units[end..].iter().any(|&unit| unit != 0) {
        return None;
    }
    units.truncate(end);
    let text = String::from_utf16(&units)
        .ok()?
        .replace("\r\n", "\n")
        .replace('\r', "\n");
    (text.len() <= MAX_TEXT_BYTES)
        .then(|| CString::new(text).ok())
        .flatten()
}

fn message(pdu: ClipboardPdu<'static>) -> SvcMessage {
    SvcMessage::from(pdu).with_flags(ChannelFlags::SHOW_PROTOCOL)
}

impl AsAny for Channel {
    fn as_any(&self) -> &dyn std::any::Any {
        self
    }
    fn as_any_mut(&mut self) -> &mut dyn std::any::Any {
        self
    }
}
impl SvcClientProcessor for Channel {}
impl SvcProcessor for Channel {
    fn channel_name(&self) -> ChannelName {
        ChannelName::from_static(b"cliprdr\0")
    }
    fn process(&mut self, payload: &[u8]) -> PduResult<Vec<SvcMessage>> {
        // Scope even when a network PDU wins the event-loop race with a UI focus change.
        // Leave an enqueued command for the worker tick, which sends user-initiated PDUs.
        if self.bridge.state().generation != self.generation {
            self.sync_scope();
        }
        if self.disabled {
            return Ok(Vec::new());
        }
        Ok(self.process_message(payload).unwrap_or_else(|| {
            self.disable();
            Vec::new()
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::core::encode_vec;

    fn ready() -> (Arc<Bridge>, Channel) {
        let bridge = Arc::new(Bridge::default());
        bridge.focus(true);
        bridge.state().capabilities = 1;
        let mut channel = Channel::new(Arc::clone(&bridge));
        channel.initialization = true;
        channel.ready = true;
        (bridge, channel)
    }

    fn announce_text(channel: &mut Channel) {
        let list = channel
            .format_list(&[ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT)])
            .unwrap();
        channel.process(&encode_vec(&list).unwrap()).unwrap();
    }

    #[test]
    fn clipboard_scoped_receive_uses_current_offer_only() {
        let (bridge, mut channel) = ready();
        announce_text(&mut channel);
        let old = bridge.revision();
        announce_text(&mut channel);
        assert!(!bridge.enqueue(Command::Receive(Some(old))));
        let current = bridge.revision();
        assert!(bridge.enqueue(Command::Receive(Some(current))));
        announce_text(&mut channel);
        assert!(
            channel.tick().is_empty(),
            "the queued request must not fetch a newer revision"
        );
        assert!(bridge
            .take()
            .is_some_and(|result| result.kind == Kind::Unavailable));
    }

    #[test]
    fn clipboard_blur_revokes_local_offer_but_keeps_authorized_receive() {
        let (bridge, mut channel) = ready();
        assert!(bridge.enqueue(Command::Text("local".into(), true)));
        assert_eq!(channel.tick().len(), 1);
        assert!(channel.offer.is_some());
        bridge.scope(false, true);
        assert!(channel.tick().is_empty());
        assert!(channel.offer.is_none());
        assert!(!bridge.enqueue(Command::Text("blocked".into(), true)));
        assert!(!bridge.enqueue(Command::Receive(None)));
        announce_text(&mut channel);
        assert!(bridge.enqueue(Command::Receive(Some(bridge.revision()))));
        assert_eq!(channel.tick().len(), 1);
        let response =
            ClipboardPdu::FormatDataResponse(FormatDataResponse::new_unicode_string("remote"));
        channel.process(&encode_vec(&response).unwrap()).unwrap();
        assert_eq!(
            bridge
                .take()
                .and_then(|r| r.text)
                .as_ref()
                .and_then(|t| t.to_str().ok()),
            Some("remote")
        );
    }

    #[test]
    fn clipboard_revocation_drops_inflight_response_even_after_refocus() {
        let (bridge, mut channel) = ready();
        announce_text(&mut channel);
        assert!(bridge.enqueue(Command::Receive(Some(bridge.revision()))));
        assert_eq!(channel.tick().len(), 1);
        bridge.focus(false);
        bridge.focus(true);
        let response =
            ClipboardPdu::FormatDataResponse(FormatDataResponse::new_unicode_string("old"));
        channel.process(&encode_vec(&response).unwrap()).unwrap();
        assert!(bridge.take().is_none());
    }
}
