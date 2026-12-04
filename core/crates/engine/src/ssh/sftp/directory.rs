//! Directory path checks, listing serialization, and a bounded paged cursor.

use super::wire::{Attrs, Client, Reader, Reply, FX_EOF, NAME};
use super::{checked_spelling, safe_basename_content, safe_text, Error, Result, MAX_PATH};
use std::time::Duration;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    time::Instant,
};

const MAX_LIST_BYTES: usize = crate::MIN_BATCH;
const MAX_LIST_ENTRIES: usize = 512;
const MAX_LIST_REQUESTS: usize = 64;
const MAX_PAGE_REQUESTS: usize = 16;
const CLOSE_BUDGET: Duration = Duration::from_millis(200);

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
    pub(super) async fn browse(&mut self, path: &str) -> Result<Vec<u8>> {
        let (canonical, handle) = self.open_directory(path, false).await?;
        let result = self.list(&canonical, &handle).await;
        self.close_after(&handle, result).await
    }

    async fn open_directory(&mut self, path: &str, paged: bool) -> Result<(String, Vec<u8>)> {
        let start = if path.is_empty() {
            "."
        } else {
            checked_spelling(path)
        };
        if !path.is_empty() {
            self.lstat(start).await?.require(b'd')?;
        }
        let reply = self.realpath(start).await?;
        let mut names = reply.payload(NAME)?;
        if names.u32()? != 1 {
            return Err(Error::Invalid);
        }
        let (canonical, _) = names.entry()?;
        names.finish()?;
        let canonical = std::str::from_utf8(canonical).map_err(|_| Error::Invalid)?;
        if paged && canonical.len() > MAX_PATH {
            return Err(Error::Refused);
        }
        if !canonical.starts_with('/') || !safe_text(canonical) {
            return Err(Error::Invalid);
        }
        let handle = self.opendir(canonical).await?;
        Ok((canonical.to_owned(), handle))
    }

    async fn list(&mut self, canonical: &str, handle: &[u8]) -> Result<Vec<u8>> {
        let mut output = Vec::from(canonical.as_bytes());
        output.push(b'\n');
        let mut entries = 0;
        for _ in 0..MAX_LIST_REQUESTS {
            let reply = self.readdir(handle).await?;
            let mut names = match reply.payload(NAME) {
                Err(Error::Status(FX_EOF)) => return Ok(output),
                other => other?,
            };
            let count = names.u32()? as usize;
            // Two empty strings and empty attrs are the smallest possible entry.
            if count == 0 || count > names.remaining() / 12 {
                return Err(Error::Invalid);
            }
            for _ in 0..count {
                let (raw, attrs) = names.entry()?;
                if raw.len() > MAX_PATH {
                    continue;
                }
                let Some(row) = ListingRow::new(raw, attrs, false) else {
                    continue;
                };
                if entries == MAX_LIST_ENTRIES || output.len() + row.len() > MAX_LIST_BYTES {
                    return Err(Error::Refused);
                }
                row.append_to(&mut output);
                entries += 1;
            }
            names.finish()?;
        }
        Err(Error::Refused)
    }
}

/// An open directory and at most one unread NAME packet. Keep the packet on
/// the cursor instead of buffering or re-reading entries across page boundaries.
pub(in crate::ssh) struct Directory<S> {
    client: Client<S>,
    canonical: String,
    handle: Vec<u8>,
    pending: Option<PendingNames>,
    healthy: bool,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Directory<S> {
    pub(in crate::ssh) async fn open(stream: S, path: &str) -> std::result::Result<Self, i32> {
        if !safe_text(path) {
            return Err(Error::Invalid.code());
        }
        let mut client = Client::connect(stream).await.map_err(Error::code)?;
        let (canonical, handle) = client
            .open_directory(path, true)
            .await
            .map_err(Error::code)?;
        Ok(Self {
            client,
            canonical,
            handle,
            pending: None,
            healthy: true,
        })
    }

    pub(in crate::ssh) async fn page(
        &mut self,
        token: &str,
    ) -> std::result::Result<(Vec<u8>, bool), i32> {
        let result = self.read_page(token).await;
        if result.as_ref().is_err_and(|err| !err.can_continue()) {
            self.healthy = false;
        }
        result.map_err(Error::code)
    }

    async fn read_page(&mut self, token: &str) -> Result<(Vec<u8>, bool)> {
        let mut output = Vec::from(self.canonical.as_bytes());
        output.push(b'\n');
        let token_start = output.len();
        output.extend_from_slice(token.as_bytes());
        output.push(b'\n');
        let header = output.len();
        if header > MAX_LIST_BYTES {
            return Err(Error::Refused);
        }
        let (mut rows, mut requests) = (0, 0);
        while rows < MAX_LIST_ENTRIES {
            if let Some(names) = &mut self.pending {
                let mut reader = Reader::new(&names.packet[names.offset..]);
                let (raw, attrs) = reader.entry()?;
                if let Some(row) = ListingRow::new(raw, attrs, true) {
                    if raw.len() > MAX_PATH || header + row.len() > MAX_LIST_BYTES {
                        return Err(Error::Refused);
                    }
                    if output.len() + row.len() > MAX_LIST_BYTES {
                        break; // Leave this entry for the next page.
                    }
                    row.append_to(&mut output);
                    rows += 1;
                }
                names.offset = names.packet.len() - reader.remaining();
                names.remaining -= 1;
                if names.remaining == 0 {
                    self.pending = None;
                }
            } else {
                if requests == MAX_PAGE_REQUESTS {
                    break;
                }
                requests += 1;
                let reply = self.client.readdir(&self.handle).await?;
                match PendingNames::parse(reply)? {
                    Some(names) => self.pending = Some(names),
                    None => {
                        output[token_start] = b'-';
                        output.drain(token_start + 1..header - 1);
                        return Ok((output, true));
                    }
                }
            }
        }
        Ok((output, false))
    }

    // Only call between requests. Cancelling a page can interrupt a packet;
    // that path drops the channel, without sending another SFTP request.
    pub(in crate::ssh) async fn close(mut self, deadline: Instant) {
        if self.healthy && Instant::now() < deadline {
            let _ = tokio::time::timeout_at(
                deadline.min(Instant::now() + CLOSE_BUDGET),
                self.client.close(&self.handle),
            )
            .await;
        }
    }
}

struct PendingNames {
    packet: Vec<u8>,
    offset: usize,
    remaining: usize,
}

impl PendingNames {
    fn parse(reply: Reply) -> Result<Option<Self>> {
        let mut reader = match reply.payload(NAME) {
            Err(Error::Status(FX_EOF)) => return Ok(None),
            result => result?,
        };
        let remaining = reader.u32()? as usize;
        // Two string lengths and the attribute flags are the minimum entry.
        if remaining == 0 || remaining > reader.remaining() / 12 {
            return Err(Error::Invalid);
        }
        let offset = reply.len() - reader.remaining();
        // Validate the whole packet before publishing any part of it.
        for _ in 0..remaining {
            reader.entry()?;
        }
        reader.finish()?;
        Ok(Some(Self {
            packet: reply.into_bytes(),
            offset,
            remaining,
        }))
    }
}

struct ListingRow<'a> {
    kind: u8,
    size: String,
    modified: Option<String>,
    uid: Option<String>,
    name: &'a str,
}

impl<'a> ListingRow<'a> {
    fn new(raw: &'a [u8], attrs: Attrs, paged: bool) -> Option<Self> {
        let name = std::str::from_utf8(raw).ok()?;
        if !safe_basename_content(name) {
            return None;
        }
        Some(Self {
            kind: attrs.kind(),
            size: attrs
                .size
                .map_or_else(|| "-".to_owned(), |size| size.to_string()),
            modified: attrs
                .modified
                .map(|seconds| seconds.to_string())
                .or_else(|| paged.then(|| "-".to_owned())),
            // SFTP v3 reports a UID/GID pair, not an authenticated owner name.
            // Do not parse the server's free-form longname or issue per-row lookups.
            uid: paged.then(|| {
                attrs
                    .owner
                    .map_or_else(|| "-".to_owned(), |(uid, _)| uid.to_string())
            }),
            name,
        })
    }

    fn len(&self) -> usize {
        4 + self.size.len()
            + self.name.len()
            + self.modified.as_ref().map_or(0, |date| date.len() + 1)
            + self.uid.as_ref().map_or(0, |uid| uid.len() + 1)
    }

    fn append_to(self, output: &mut Vec<u8>) {
        output.extend_from_slice(&[self.kind, b'\t']);
        output.extend_from_slice(self.size.as_bytes());
        output.push(b'\t');
        for field in [self.modified, self.uid].into_iter().flatten() {
            output.extend_from_slice(field.as_bytes());
            output.push(b'\t');
        }
        output.extend_from_slice(self.name.as_bytes());
        output.push(b'\n');
    }
}
