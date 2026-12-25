//! SFTP v3 framing, request/reply codecs, and OpenSSH extension negotiation.

use super::{Error, Result};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub(super) const INIT: u8 = 1;
pub(super) const VERSION: u8 = 2;
pub(super) const OPEN: u8 = 3;
pub(super) const CLOSE: u8 = 4;
pub(super) const READ: u8 = 5;
pub(super) const WRITE: u8 = 6;
pub(super) const LSTAT: u8 = 7;
pub(super) const FSTAT: u8 = 8;
pub(super) const SETSTAT: u8 = 9;
pub(super) const FSETSTAT: u8 = 10;
pub(super) const OPENDIR: u8 = 11;
pub(super) const READDIR: u8 = 12;
pub(super) const REMOVE: u8 = 13;
const MKDIR: u8 = 14;
pub(super) const RMDIR: u8 = 15;
pub(super) const REALPATH: u8 = 16;
pub(super) const STAT: u8 = 17;
pub(super) const RENAME: u8 = 18;
pub(super) const STATUS: u8 = 101;
pub(super) const HANDLE: u8 = 102;
pub(super) const DATA: u8 = 103;
pub(super) const NAME: u8 = 104;
pub(super) const ATTRS: u8 = 105;
pub(super) const EXTENDED: u8 = 200;

pub(super) const FX_OK: u32 = 0;
pub(super) const FX_EOF: u32 = 1;
pub(super) const FX_FAILURE: u32 = 4;
pub(super) const FX_UNSUPPORTED: u32 = 8; // SSH_FX_OP_UNSUPPORTED
pub(super) const FXF_READ: u32 = 1;
pub(super) const FXF_WRITE: u32 = 2;
pub(super) const FXF_CREAT: u32 = 8;
pub(super) const FXF_EXCL: u32 = 32;
pub(super) const HARDLINK: &[u8] = b"hardlink@openssh.com";
pub(super) const POSIX_RENAME: &[u8] = b"posix-rename@openssh.com";

const MAX_PACKET: usize = 256 * 1024;
const MAX_HANDLE: usize = 256;
pub(super) const WINDOW: usize = 4;

async fn send_frame(stream: &mut (impl AsyncWrite + Unpin), packet: &[u8]) -> Result<()> {
    if packet.len() > MAX_PACKET {
        return Err(Error::Invalid);
    }
    stream
        .write_all(&(packet.len() as u32).to_be_bytes())
        .await
        .map_err(|_| Error::Unavailable)?;
    stream
        .write_all(packet)
        .await
        .map_err(|_| Error::Unavailable)?;
    stream.flush().await.map_err(|_| Error::Unavailable)
}

async fn receive_frame(stream: &mut (impl AsyncRead + Unpin)) -> Result<Vec<u8>> {
    let len = stream.read_u32().await.map_err(|_| Error::Unavailable)? as usize;
    if !(1..=MAX_PACKET).contains(&len) {
        return Err(Error::Invalid);
    }
    let mut buf = vec![0; len];
    stream
        .read_exact(&mut buf)
        .await
        .map_err(|_| Error::Unavailable)?;
    Ok(buf)
}

pub(super) struct Client<S> {
    stream: S,
    id: u32,
    hardlink: bool,
    posix_rename: bool,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
    pub(super) fn new(stream: S) -> Self {
        Self {
            stream,
            id: 0,
            hardlink: false,
            posix_rename: false,
        }
    }

    pub(super) async fn connect(stream: S) -> Result<Self> {
        let mut client = Self::new(stream);
        client.send(&[INIT, 0, 0, 0, 3]).await?;
        let packet = client.receive().await?;
        let mut reader = Reader(&packet);
        if reader.byte()? != VERSION {
            return Err(Error::Invalid);
        }
        if reader.u32()? != 3 {
            return Err(Error::Refused);
        }
        let mut seen_hardlink = false;
        let mut seen_posix_rename = false;
        while !reader.0.is_empty() {
            let name = reader.string()?;
            let version = reader.string()?;
            if name == HARDLINK {
                if seen_hardlink {
                    return Err(Error::Invalid);
                }
                seen_hardlink = true;
                client.hardlink = version == b"1";
            } else if name == POSIX_RENAME {
                if seen_posix_rename {
                    return Err(Error::Invalid);
                }
                seen_posix_rename = true;
                client.posix_rename = version == b"1";
            }
        }
        Ok(client)
    }

    pub(super) async fn send(&mut self, packet: &[u8]) -> Result<()> {
        send_frame(&mut self.stream, packet).await
    }

    pub(super) async fn receive(&mut self) -> Result<Vec<u8>> {
        receive_frame(&mut self.stream).await
    }

    async fn batch(
        &mut self,
        kind: u8,
        count: usize,
        encode: impl Fn(usize, &mut Vec<u8>),
    ) -> Result<Vec<Reply>> {
        if !(1..=WINDOW).contains(&count) {
            return Err(Error::Invalid);
        }
        let first = self.id.wrapping_add(1);
        self.id = self.id.wrapping_add(count as u32);
        let (mut input, mut output) = tokio::io::split(&mut self.stream);
        let (_, replies) = tokio::try_join!(
            async {
                for index in 0..count {
                    let mut packet = vec![kind];
                    u32_field(&mut packet, first.wrapping_add(index as u32));
                    encode(index, &mut packet);
                    send_frame(&mut output, &packet).await?;
                }
                Ok(())
            },
            async {
                let mut replies: Vec<Option<Reply>> = (0..count).map(|_| None).collect();
                for _ in 0..count {
                    let packet = receive_frame(&mut input).await?;
                    let mut reader = Reader::new(&packet);
                    reader.byte()?;
                    let index = reader.u32()?.wrapping_sub(first) as usize;
                    let slot = replies.get_mut(index).ok_or(Error::Invalid)?;
                    if slot.replace(Reply(packet)).is_some() {
                        return Err(Error::Invalid);
                    }
                }
                replies
                    .into_iter()
                    .map(|reply| reply.ok_or(Error::Invalid))
                    .collect::<Result<Vec<_>>>()
            }
        )?;
        Ok(replies)
    }

    async fn request(&mut self, kind: u8, encode: impl FnOnce(&mut Vec<u8>)) -> Result<Reply> {
        self.id = self.id.wrapping_add(1);
        let mut packet = vec![kind];
        u32_field(&mut packet, self.id);
        encode(&mut packet);
        self.send(&packet).await?;
        let reply = self.receive().await?;
        let mut reader = Reader(&reply);
        reader.byte()?;
        if reader.u32()? != self.id {
            return Err(Error::Invalid);
        }
        Ok(Reply(reply))
    }

    pub(super) async fn lstat(&mut self, path: &str) -> Result<Attrs> {
        let reply = self.request(LSTAT, |p| string(p, path.as_bytes())).await?;
        parse_attrs(reply.payload(ATTRS)?)
    }

    pub(super) async fn stat(&mut self, path: &str) -> Result<Attrs> {
        let reply = self.request(STAT, |p| string(p, path.as_bytes())).await?;
        parse_attrs(reply.payload(ATTRS)?)
    }

    async fn handle(&mut self, kind: u8, encode: impl FnOnce(&mut Vec<u8>)) -> Result<Vec<u8>> {
        let reply = self.request(kind, encode).await?;
        let mut reader = reply.payload(HANDLE)?;
        let handle = reader.string()?;
        reader.finish()?;
        if handle.len() > MAX_HANDLE {
            return Err(Error::Invalid);
        }
        Ok(handle.to_vec())
    }

    async fn status(&mut self, kind: u8, encode: impl FnOnce(&mut Vec<u8>)) -> Result<()> {
        self.request(kind, encode).await?.ok()
    }

    pub(super) async fn hardlink(&mut self, source: &str, dest: &str) -> Result<()> {
        self.status(EXTENDED, |p| {
            string(p, HARDLINK);
            paths(p, source, dest);
        })
        .await
    }

    pub(super) async fn remove(&mut self, path: &str) -> Result<()> {
        self.status(REMOVE, |p| string(p, path.as_bytes())).await
    }

    pub(super) async fn rmdir(&mut self, path: &str) -> Result<()> {
        self.status(RMDIR, |p| string(p, path.as_bytes())).await
    }

    pub(super) async fn standard_rename(&mut self, source: &str, dest: &str) -> Result<()> {
        self.status(RENAME, |p| paths(p, source, dest)).await
    }

    pub(super) fn supports_hardlink(&self) -> bool {
        self.hardlink
    }

    pub(super) fn supports_posix_rename(&self) -> bool {
        self.posix_rename
    }

    pub(super) async fn posix_rename(&mut self, source: &str, dest: &str) -> Result<()> {
        self.status(EXTENDED, |p| {
            string(p, POSIX_RENAME);
            paths(p, source, dest);
        })
        .await
    }

    pub(super) async fn mkdir(&mut self, path: &str) -> Result<Result<()>> {
        // Keep receipt of a reply distinct from its status for conflict probes.
        Ok(self
            .request(MKDIR, |p| {
                string(p, path.as_bytes());
                u32_field(p, 0); // no attributes: server's default mode/umask
            })
            .await?
            .ok())
    }

    pub(super) async fn realpath(&mut self, path: &str) -> Result<Reply> {
        self.request(REALPATH, |p| string(p, path.as_bytes())).await
    }

    pub(super) async fn canonical_path(&mut self, path: &str) -> Result<String> {
        let reply = self.realpath(path).await?;
        let mut names = reply.payload(NAME)?;
        if names.u32()? != 1 {
            return Err(Error::Invalid);
        }
        let (canonical, _) = names.entry()?;
        names.finish()?;
        std::str::from_utf8(canonical)
            .map(str::to_owned)
            .map_err(|_| Error::Invalid)
    }

    pub(super) async fn opendir(&mut self, path: &str) -> Result<Vec<u8>> {
        self.handle(OPENDIR, |p| string(p, path.as_bytes())).await
    }

    pub(super) async fn readdir(&mut self, handle: &[u8]) -> Result<Reply> {
        self.request(READDIR, |p| string(p, handle)).await
    }

    pub(super) async fn open(
        &mut self,
        path: &str,
        flags: u32,
        mode: Option<u32>,
    ) -> Result<Vec<u8>> {
        self.handle(OPEN, |p| {
            string(p, path.as_bytes());
            u32_field(p, flags);
            match mode {
                Some(mode) => {
                    u32_field(p, 4); // SSH_FILEXFER_ATTR_PERMISSIONS
                    u32_field(p, mode);
                }
                None => u32_field(p, 0),
            }
        })
        .await
    }

    pub(super) async fn close(&mut self, handle: &[u8]) -> Result<()> {
        self.status(CLOSE, |p| string(p, handle)).await
    }

    pub(super) async fn fstat(&mut self, handle: &[u8]) -> Result<Attrs> {
        let reply = self.request(FSTAT, |p| string(p, handle)).await?;
        parse_attrs(reply.payload(ATTRS)?)
    }

    pub(super) async fn set_owner(&mut self, handle: &[u8], uid: u32, gid: u32) -> Result<()> {
        self.status(FSETSTAT, |p| {
            string(p, handle);
            u32_field(p, 2);
            u32_field(p, uid);
            u32_field(p, gid);
        })
        .await
    }

    pub(super) async fn set_mode(&mut self, handle: &[u8], mode: u32) -> Result<()> {
        self.status(FSETSTAT, |p| {
            string(p, handle);
            u32_field(p, 4);
            u32_field(p, mode);
        })
        .await
    }

    pub(super) async fn set_path_mode(&mut self, path: &str, mode: u32) -> Result<()> {
        self.status(SETSTAT, |p| {
            string(p, path.as_bytes());
            u32_field(p, 4); // SSH_FILEXFER_ATTR_PERMISSIONS = 0x00000004
            u32_field(p, mode & 0o7777);
        })
        .await
    }

    pub(super) async fn read_chunk(
        &mut self,
        handle: &[u8],
        offset: u64,
        count: usize,
    ) -> Result<Option<Vec<u8>>> {
        self.request(READ, |p| read_args(p, handle, offset, count))
            .await?
            .data(count)
    }

    pub(super) async fn read_batch(
        &mut self,
        handle: &[u8],
        ranges: &[(u64, usize)],
    ) -> Result<Vec<Result<Option<Vec<u8>>>>> {
        let replies = self
            .batch(READ, ranges.len(), |i, p| {
                let (offset, count) = ranges[i];
                read_args(p, handle, offset, count);
            })
            .await?;
        Ok(replies
            .into_iter()
            .zip(ranges)
            .map(|(reply, &(_, count))| reply.data(count))
            .collect())
    }

    pub(super) async fn write_batch(
        &mut self,
        handle: &[u8],
        offset: u64,
        bytes: &[u8],
        chunk: usize,
    ) -> Result<Vec<Result<()>>> {
        let replies = self
            .batch(WRITE, bytes.len().div_ceil(chunk), |i, p| {
                let start = i * chunk;
                write_args(
                    p,
                    handle,
                    offset + start as u64,
                    &bytes[start..(start + chunk).min(bytes.len())],
                );
            })
            .await?;
        Ok(replies.into_iter().map(|reply| reply.ok()).collect())
    }

    pub(super) async fn write_chunk(
        &mut self,
        handle: &[u8],
        offset: u64,
        chunk: &[u8],
    ) -> Result<()> {
        self.status(WRITE, |p| write_args(p, handle, offset, chunk))
            .await
    }
}

fn read_args(packet: &mut Vec<u8>, handle: &[u8], offset: u64, count: usize) {
    string(packet, handle);
    packet.extend_from_slice(&offset.to_be_bytes());
    u32_field(packet, count as u32);
}

fn write_args(packet: &mut Vec<u8>, handle: &[u8], offset: u64, chunk: &[u8]) {
    string(packet, handle);
    packet.extend_from_slice(&offset.to_be_bytes());
    string(packet, chunk);
}

fn paths(packet: &mut Vec<u8>, path: &str, other: &str) {
    string(packet, path.as_bytes());
    string(packet, other.as_bytes());
}

pub(super) fn u32_field(packet: &mut Vec<u8>, value: u32) {
    packet.extend_from_slice(&value.to_be_bytes());
}

pub(super) fn string(packet: &mut Vec<u8>, bytes: &[u8]) {
    u32_field(packet, bytes.len() as u32);
    packet.extend_from_slice(bytes);
}

pub(super) struct Reply(Vec<u8>);

impl Reply {
    pub(super) fn len(&self) -> usize {
        self.0.len()
    }

    pub(super) fn into_bytes(self) -> Vec<u8> {
        self.0
    }

    fn status(&self) -> Result<u32> {
        if self.0[0] != STATUS {
            return Err(Error::Invalid);
        }
        let mut reader = Reader(&self.0[5..]);
        let code = reader.u32()?;
        reader.string()?; // message: never display or interpret remote text
        reader.string()?; // language
        reader.finish()?;
        Ok(code)
    }

    fn data(&self, count: usize) -> Result<Option<Vec<u8>>> {
        let mut data = match self.payload(DATA) {
            Err(Error::Status(FX_EOF)) => return Ok(None),
            other => other?,
        };
        let chunk = data.string()?;
        data.finish()?;
        if chunk.is_empty() || chunk.len() > count {
            return Err(Error::Invalid);
        }
        Ok(Some(chunk.to_vec()))
    }

    fn ok(&self) -> Result<()> {
        match self.status()? {
            FX_OK => Ok(()),
            code => Err(Error::Status(code)),
        }
    }

    pub(super) fn payload(&self, kind: u8) -> Result<Reader<'_>> {
        if self.0[0] == kind {
            Ok(Reader(&self.0[5..]))
        } else {
            Err(Error::Status(self.status()?))
        }
    }
}

pub(super) struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    pub(super) fn new(data: &'a [u8]) -> Self {
        Self(data)
    }

    pub(super) fn remaining(&self) -> usize {
        self.0.len()
    }

    fn take(&mut self, len: usize) -> Result<&'a [u8]> {
        let (part, rest) = self.0.split_at_checked(len).ok_or(Error::Invalid)?;
        self.0 = rest;
        Ok(part)
    }

    fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }

    pub(super) fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes(
            self.take(4)?.try_into().map_err(|_| Error::Invalid)?,
        ))
    }

    pub(super) fn u64(&mut self) -> Result<u64> {
        Ok(u64::from_be_bytes(
            self.take(8)?.try_into().map_err(|_| Error::Invalid)?,
        ))
    }

    pub(super) fn string(&mut self) -> Result<&'a [u8]> {
        let len = self.u32()? as usize;
        self.take(len)
    }

    pub(super) fn entry(&mut self) -> Result<(&'a [u8], Attrs)> {
        let name = self.string()?;
        self.string()?; // longname is human-formatted and untrusted
        Ok((name, self.attrs()?))
    }

    fn attrs(&mut self) -> Result<Attrs> {
        let flags = self.u32()?;
        if flags & !0x8000_000f != 0 {
            return Err(Error::Invalid);
        }
        let size = if flags & 1 != 0 {
            Some(self.u64()?)
        } else {
            None
        };
        let owner = if flags & 2 != 0 {
            Some((self.u32()?, self.u32()?))
        } else {
            None
        };
        let mode = if flags & 4 != 0 { self.u32()? } else { 0 };
        let modified = if flags & 8 != 0 {
            self.u32()?; // atime
            Some(self.u32()?)
        } else {
            None
        };
        if flags & 0x8000_0000 != 0 {
            let count = self.u32()? as usize;
            if count > self.0.len() / 8 {
                return Err(Error::Invalid);
            }
            for _ in 0..count {
                self.string()?;
                self.string()?;
            }
        }
        Ok(Attrs {
            size,
            owner,
            mode,
            modified,
        })
    }

    pub(super) fn finish(self) -> Result<()> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(Error::Invalid)
        }
    }
}

fn parse_attrs(mut reader: Reader<'_>) -> Result<Attrs> {
    let attrs = reader.attrs()?;
    reader.finish()?;
    Ok(attrs)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Attrs {
    pub(super) size: Option<u64>,
    pub(super) owner: Option<(u32, u32)>,
    pub(super) mode: u32,
    pub(super) modified: Option<u32>,
}
