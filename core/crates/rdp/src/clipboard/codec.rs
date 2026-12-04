//! Clipboard payload conversions and validation before any file is staged.

use ironrdp::{
    cliprdr::{
        is_windows_device_name,
        pdu::{FileDescriptor, FormatDataResponse},
    },
    core::decode,
    pdu::rdp::vc::{ChannelControlFlags, ChannelPduHeader},
};
use std::{collections::HashSet, ffi::CString};

pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
pub const MAX_FILES: usize = 16;
const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_WIRE_BYTES: usize = 2 * MAX_TEXT_BYTES + 16;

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

pub(super) fn encode_text(text: String) -> Option<Vec<u8>> {
    if text.len() > MAX_TEXT_BYTES || text.contains('\0') {
        return None;
    }
    let text = text
        .replace("\r\n", "\n")
        .replace('\r', "\n")
        .replace('\n', "\r\n");
    let response = FormatDataResponse::new_unicode_string(&text);
    (response.data().len() <= MAX_WIRE_BYTES - 8).then(|| response.into_data().into_owned())
}

pub(super) fn decode_text(response: &FormatDataResponse<'_>) -> Option<CString> {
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

pub(super) fn basename(name: &str) -> bool {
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

pub(super) fn bounded_sum(total: u64, size: u64) -> Option<u64> {
    total
        .checked_add(size)
        .filter(|total| *total <= MAX_FILE_BYTES)
}

pub(super) fn decode_file_list(
    response: &FormatDataResponse<'_>,
) -> Option<(usize, Vec<FileDescriptor>)> {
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
    Some((count, descriptors))
}
