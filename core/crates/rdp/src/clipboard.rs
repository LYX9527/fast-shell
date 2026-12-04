//! Explicit, connection-local MS-RDPECLIP clipboard. IronRDP supplies the codecs and SVC framing.

mod codec;
mod files;

pub use codec::{ChunkLimit, MAX_FILES, MAX_TEXT_BYTES};

use codec::{decode_text, encode_text};
use files::{Download, LocalFiles, PrivateDirectory};
use ironrdp::{
    cliprdr::pdu::*,
    core::{decode, AsAny},
    pdu::{gcc::ChannelName, PduResult},
    svc::{ChannelFlags, SvcClientProcessor, SvcMessage, SvcProcessor},
};
use std::{
    ffi::CString,
    path::PathBuf,
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};
use ClipboardGeneralCapabilityFlags as Caps;

const RESPONSE_TIMEOUT: Duration = Duration::from_secs(15);
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(120);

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

enum LocalOffer {
    Text(Vec<u8>),
    Files(LocalFiles),
}

impl LocalOffer {
    fn formats(&self) -> Vec<ClipboardFormat> {
        match self {
            Self::Text(_) => vec![ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT)],
            Self::Files(_) => LocalFiles::formats(),
        }
    }

    fn format_data(&self, format: ClipboardFormatId) -> Option<OwnedFormatDataResponse> {
        match self {
            Self::Text(data) if format == ClipboardFormatId::CF_UNICODETEXT => {
                Some(FormatDataResponse::new_data(data.clone()))
            }
            Self::Files(files) => files.format_data(format),
            _ => None,
        }
    }

    fn file_data(&self, request: &FileContentsRequest) -> Option<OwnedFileContentsResponse> {
        match self {
            Self::Files(files) => files.file_data(request),
            Self::Text(_) => None,
        }
    }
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
        if self.download.as_ref().is_some_and(Download::expired) {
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
            Command::Text(text, paste) => (encode_text(text).map(LocalOffer::Text), paste),
            Command::Files(paths, paste) if self.streaming() => {
                (LocalFiles::open(paths).map(LocalOffer::Files), paste)
            }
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
                    .filter(|download| download.stream_id() == response.stream_id())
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
