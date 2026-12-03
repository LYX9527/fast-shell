//! Minimal SFTP v3 client on an already-confirmed subsystem.
//! Requests are strictly serial; only the parent decides the deadline/cancellation.
//! Legacy browse refuses incomplete results; paged browse retains an open handle.
//! Mutations and transfers return no payload; a lost mutation reply leaves its
//! outcome unknown. An interrupted upload, copy, or edit may leave a remote temporary name.

use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::{ErrorKind, Read as _};
use std::os::unix::fs::FileExt;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::Instant;

type Report<'a> = &'a mut (dyn FnMut(u64, Option<u64>) + Send);

struct Progress<'a> {
    report: Report<'a>,
    total: Option<u64>,
    last: Instant,
}

impl<'a> Progress<'a> {
    fn new(report: Report<'a>, total: Option<u64>) -> Self {
        report(0, total);
        Self { report, total, last: Instant::now() }
    }

    fn copied(&mut self, bytes: u64) {
        // The size is a snapshot. Do not claim a percentage if the file grows.
        self.total = self.total.filter(|total| bytes <= *total);
        if self.last.elapsed() >= Duration::from_millis(100) {
            (self.report)(bytes, self.total);
            self.last = Instant::now();
        }
    }

    fn eof(&mut self, bytes: u64) {
        (self.report)(bytes, Some(bytes));
    }
}

const INIT: u8 = 1;
const VERSION: u8 = 2;
const OPEN: u8 = 3;
const CLOSE: u8 = 4;
const READ: u8 = 5;
const WRITE: u8 = 6;
const LSTAT: u8 = 7;
const FSTAT: u8 = 8;
const FSETSTAT: u8 = 10;
const OPENDIR: u8 = 11;
const READDIR: u8 = 12;
const REMOVE: u8 = 13;
const MKDIR: u8 = 14;
const REALPATH: u8 = 16;
const STATUS: u8 = 101;
const HANDLE: u8 = 102;
const DATA: u8 = 103;
const NAME: u8 = 104;
const ATTRS: u8 = 105;
const EXTENDED: u8 = 200;

const FX_OK: u32 = 0;
const FX_EOF: u32 = 1;
const FX_FAILURE: u32 = 4;
const FXF_READ: u32 = 1;
const FXF_WRITE: u32 = 2;
const FXF_CREAT: u32 = 8;
const FXF_EXCL: u32 = 32;
const HARDLINK: &[u8] = b"hardlink@openssh.com";
const POSIX_RENAME: &[u8] = b"posix-rename@openssh.com";
const SNIFF_PREFIX: u64 = 64 * 1024;

const MAX_PACKET: usize = 256 * 1024;
const MAX_PATH: usize = 4096;
const MAX_HANDLE: usize = 256;
const CHUNK: usize = 32 * 1024;
const MAX_LIST_BYTES: usize = crate::MIN_BATCH;
const MAX_LIST_ENTRIES: usize = 512;
const MAX_LIST_REQUESTS: usize = 64;
const MAX_PAGE_REQUESTS: usize = 16;
const CLOSE_BUDGET: Duration = Duration::from_millis(200);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Error {
    Unavailable,
    Conflict,
    EditConflict,
    Invalid,
    LocalIo,
    Refused,
    Status(u32),
}

type Result<T> = std::result::Result<T, Error>;

impl Error {
    fn code(self) -> i32 {
        match self {
            Self::Unavailable | Self::Status(6 | 7) => 1,
            Self::Status(3 | 12) => 3,
            Self::Conflict | Self::Status(11) => 4,
            Self::EditConflict => 10,
            Self::Invalid | Self::Status(FX_OK | FX_EOF | 5) => 5,
            Self::Status(2 | 10) => 6,
            Self::LocalIo => 7,
            Self::Refused | Self::Status(_) => 8,
        }
    }

    // Don't send cleanup requests on a broken stream or after an invalid reply.
    fn can_continue(self) -> bool {
        matches!(self, Self::LocalIo | Self::Conflict | Self::EditConflict | Self::Refused)
            || matches!(self, Self::Status(code) if !matches!(code, FX_OK | 5 | 6 | 7))
    }
}

pub(super) async fn run<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    op: i32,
    path: String,
    other: String,
    file: Option<File>,
    report: Report<'_>,
    published: &mut bool,
) -> std::result::Result<Vec<u8>, i32> {
    operation(stream, op, path, other, file, report, published)
        .await
        .map_err(Error::code)
}

async fn operation<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    op: i32,
    path: String,
    other: String,
    file: Option<File>,
    report: Report<'_>,
    published: &mut bool,
) -> Result<Vec<u8>> {
    if !matches!(op, 1..=7 | 10 | 11)
        || !safe_text(&path)
        || !safe_text(&other)
        || (op != 1 && path.is_empty())
        || (matches!(op, 3 | 7 | 11) == other.is_empty())
        || (matches!(op, 4 | 5 | 10 | 11) != file.is_some())
        || (matches!(op, 10 | 11) && !safe_edit_path(&path))
    {
        return Err(Error::Invalid);
    }
    let file = match file {
        Some(file) => Some(
            local(move || {
                if file.metadata()?.is_file() {
                    Ok(file)
                } else {
                    Err(std::io::Error::from(ErrorKind::InvalidInput))
                }
            })
            .await?,
        ),
        None => None,
    };

    let mut client = Client::connect(stream).await?;
    match (op, file) {
        (1, _) => return client.browse(&path).await,
        (2, _) => {
            let result = client
                .request(MKDIR, |p| {
                    string(p, path.as_bytes());
                    u32_field(p, 0); // no attributes: server's default mode/umask
                })
                .await?
                .ok();
            client.destination_status(result, &path).await?;
        }
        (3, _) => client.rename(&path, &other).await?,
        (4, Some(file)) => client.download(&path, file, report, None).await?,
        (10, Some(file)) => client.download(&path, file, report, Some(SNIFF_PREFIX)).await?,
        (11, Some(file)) => client.replace_edited(&path, parse_digest(&other)?, file, report, published).await?,
        (5, Some(file)) => client.upload(&path, file, report, published).await?,
        (6, _) => client.delete_file(&path).await?,
        (7, _) => client.copy_file(&path, &other, report, published).await?,
        _ => return Err(Error::Invalid),
    }
    Ok(Vec::new())
}

struct Client<S> {
    stream: S,
    id: u32,
    hardlink: bool,
    posix_rename: bool,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
    async fn connect(stream: S) -> Result<Self> {
        let mut client = Self {
            stream,
            id: 0,
            hardlink: false,
            posix_rename: false,
        };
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

    async fn send(&mut self, packet: &[u8]) -> Result<()> {
        if packet.len() > MAX_PACKET {
            return Err(Error::Invalid);
        }
        self.stream
            .write_all(&(packet.len() as u32).to_be_bytes())
            .await
            .map_err(|_| Error::Unavailable)?;
        self.stream
            .write_all(packet)
            .await
            .map_err(|_| Error::Unavailable)?;
        self.stream.flush().await.map_err(|_| Error::Unavailable)
    }

    async fn receive(&mut self) -> Result<Vec<u8>> {
        let len = self
            .stream
            .read_u32()
            .await
            .map_err(|_| Error::Unavailable)? as usize;
        if !(1..=MAX_PACKET).contains(&len) {
            return Err(Error::Invalid);
        }
        let mut buf = vec![0; len];
        self.stream
            .read_exact(&mut buf)
            .await
            .map_err(|_| Error::Unavailable)?;
        Ok(buf)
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

    async fn lstat(&mut self, path: &str) -> Result<Attrs> {
        let reply = self.request(LSTAT, |p| string(p, path.as_bytes())).await?;
        parse_attrs(reply.payload(ATTRS)?)
    }

    async fn destination_status(&mut self, result: Result<()>, dest: &str) -> Result<()> {
        // V3 has no EEXIST status. This post-failure probe only improves the
        // error label; it never authorizes a mutation or retry.
        if result == Err(Error::Status(FX_FAILURE)) && self.lstat(dest).await.is_ok() {
            return Err(Error::Conflict);
        }
        result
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

    async fn close_after<T>(&mut self, handle: &[u8], result: Result<T>) -> Result<T> {
        if !result.as_ref().is_err_and(|err| !err.can_continue()) {
            let close = self.status(CLOSE, |p| string(p, handle)).await;
            if result.is_ok() || close.as_ref().is_err_and(|err| !err.can_continue()) {
                close?;
            }
        }
        result
    }

    async fn browse(&mut self, path: &str) -> Result<Vec<u8>> {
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
        let reply = self
            .request(REALPATH, |p| string(p, start.as_bytes()))
            .await?;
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
        let handle = self
            .handle(OPENDIR, |p| string(p, canonical.as_bytes()))
            .await?;
        Ok((canonical.to_owned(), handle))
    }

    async fn list(&mut self, canonical: &str, handle: &[u8]) -> Result<Vec<u8>> {
        let mut output = Vec::from(canonical.as_bytes());
        output.push(b'\n');
        let mut entries = 0;
        for _ in 0..MAX_LIST_REQUESTS {
            let reply = self.request(READDIR, |p| string(p, handle)).await?;
            let mut names = match reply.payload(NAME) {
                Err(Error::Status(FX_EOF)) => return Ok(output),
                other => other?,
            };
            let count = names.u32()? as usize;
            // Two empty strings and empty attrs are the smallest possible entry.
            if count == 0 || count > names.0.len() / 12 {
                return Err(Error::Invalid);
            }
            for _ in 0..count {
                let (raw, attrs) = names.entry()?;
                if raw.len() > MAX_PATH {
                    continue;
                }
                let Some(row) = ListingRow::new(raw, attrs, false) else { continue };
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

    async fn hardlink(&mut self, source: &str, dest: &str) -> Result<()> {
        self.status(EXTENDED, |p| {
            string(p, HARDLINK);
            paths(p, source, dest);
        })
        .await
    }

    async fn remove(&mut self, path: &str) -> Result<()> {
        self.status(REMOVE, |p| string(p, path.as_bytes())).await
    }

    async fn delete_file(&mut self, path: &str) -> Result<()> {
        if !safe_file_path(path) {
            return Err(Error::Invalid);
        }
        self.lstat(path).await?.require(b'f')?;
        // V3 has no conditional unlink. A concurrent pathname replacement
        // cannot be excluded; REMOVE never recurses or follows a final link.
        self.remove(path).await
    }

    async fn rename(&mut self, source: &str, dest: &str) -> Result<()> {
        if !safe_file_path(source) || !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        // Some v3 RENAME implementations can overwrite, despite the spec. Only
        // offer a regular-file move when the server advertises atomic link(2).
        if !self.hardlink {
            return Err(Error::Refused);
        }
        self.lstat(source).await?.require(b'f')?;
        let linked = self.hardlink(source, dest).await;
        self.destination_status(linked, dest).await?;

        // This move is not atomic and assumes nobody concurrently replaces
        // the source pathname. If unlink fails or its response is lost, the
        // destination may remain alongside the source. Never roll back by
        // unlinking the destination, which could have since been replaced.
        self.remove(source).await.map_err(|_| Error::Unavailable)
    }

    async fn open_read(&mut self, path: &str) -> Result<Vec<u8>> {
        self.lstat(checked_spelling(path)).await?.require(b'f')?;
        self.handle(OPEN, |p| {
            string(p, path.as_bytes());
            u32_field(p, FXF_READ);
            u32_field(p, 0);
        })
        .await
    }

    async fn regular_attrs(&mut self, handle: &[u8]) -> Result<Attrs> {
        let reply = self.request(FSTAT, |p| string(p, handle)).await?;
        let attrs = parse_attrs(reply.payload(ATTRS)?)?;
        attrs.require(b'f')?;
        Ok(attrs)
    }

    async fn read_chunk(&mut self, handle: &[u8], offset: u64, count: usize) -> Result<Option<Vec<u8>>> {
        let reply = self
            .request(READ, |p| {
                string(p, handle);
                p.extend_from_slice(&offset.to_be_bytes());
                u32_field(p, count as u32);
            })
            .await?;
        let mut data = match reply.payload(DATA) {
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

    async fn write_chunk(&mut self, handle: &[u8], offset: u64, chunk: &[u8]) -> Result<()> {
        self.status(WRITE, |p| {
            string(p, handle);
            p.extend_from_slice(&offset.to_be_bytes());
            string(p, chunk);
        }).await
    }

    async fn download(&mut self, path: &str, file: File, report: Report<'_>, prefix: Option<u64>) -> Result<()> {
        let handle = self.open_read(path).await?;
        let result = self.download_body(&handle, file, report, prefix).await;
        let file = self.close_after(&handle, result).await?;
        local(move || file.sync_all()).await
    }

    async fn download_body(&mut self, handle: &[u8], mut file: File, report: Report<'_>, prefix: Option<u64>) -> Result<File> {
        let attrs = self.regular_attrs(handle).await?;
        let total = attrs.size.map(|size| size.min(prefix.unwrap_or(size)));
        let mut progress = Progress::new(report, total);
        let mut offset = 0u64;
        loop {
            let count = prefix.map_or(CHUNK, |end| (end - offset).min(CHUNK as u64) as usize);
            if count == 0 {
                break;
            }
            let Some(chunk) = self.read_chunk(handle, offset, count).await? else { break };
            let next = offset.checked_add(chunk.len() as u64).ok_or(Error::Invalid)?;
            file = local(move || {
                file.write_all_at(&chunk, offset)?;
                Ok(file)
            })
            .await?;
            offset = next;
            progress.copied(offset);
        }
        progress.eof(offset);
        Ok(file)
    }

    async fn open_staging(&mut self, dest: &str, label: &'static str) -> Result<(String, Vec<u8>)> {
        let split = dest.rfind('/').map_or(0, |i| i + 1);
        let (prefix, _) = dest.split_at(split);
        let random = local(move || {
            // A fixed local OS RNG, never a server- or user-supplied pathname.
            let mut random = [0u8; 16];
            File::open("/dev/urandom")?.read_exact(&mut random)?;
            Ok(u128::from_be_bytes(random))
        }).await?;
        let temp = format!("{prefix}.fastshell-{label}-{random:032x}");
        if temp.len() > MAX_PATH || temp == dest {
            return Err(Error::Invalid);
        }

        // Only unlink an acknowledged exclusively created name. Never clean up
        // an OPEN that failed or whose reply was lost, nor the final pathname.
        let handle = self
            .handle(OPEN, |p| {
                string(p, temp.as_bytes());
                u32_field(p, FXF_WRITE | FXF_CREAT | FXF_EXCL);
                u32_field(p, 4); // SSH_FILEXFER_ATTR_PERMISSIONS
                u32_field(p, 0o600);
            })
            .await?;
        Ok((temp, handle))
    }

    async fn finish_staging(
        &mut self, temp: &str, dest: &str, result: Result<()>, published: &mut bool,
    ) -> Result<()> {
        if let Err(err) = result {
            if err.can_continue() {
                let _ = self.remove(temp).await;
            }
            return Err(err);
        }
        // Publish only the new file, never a link to the copy's source. link(2)
        // atomically refuses existing destinations, unlike some v3 RENAMEs.
        let result = self.hardlink(temp, dest).await;
        *published = result.is_ok();
        if result.as_ref().is_err_and(|err| !err.can_continue()) {
            return result;
        }
        // After a successful publish, a cleanup failure is not a publish
        // failure. Dropping/canceling this future cannot guarantee cleanup.
        let cleanup = self.remove(temp).await;
        if cleanup.as_ref().is_err_and(|err| !err.can_continue()) {
            return result;
        }
        self.destination_status(result, dest).await
    }

    async fn upload(&mut self, dest: &str, file: File, report: Report<'_>, published: &mut bool) -> Result<()> {
        if !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        if !self.hardlink {
            return Err(Error::Refused);
        }
        let (temp, handle) = self.open_staging(dest, "upload").await?;
        let result = self.upload_body(&handle, file, report, None).await;
        let result = self.close_after(&handle, result).await.map(|_| ());
        self.finish_staging(&temp, dest, result, published).await
    }

    async fn replace_edited(
        &mut self, path: &str, expected: [u8; 32], file: File, report: Report<'_>, published: &mut bool,
    ) -> Result<()> {
        if !self.posix_rename {
            return Err(Error::Refused);
        }
        let original = self.lstat(path).await?;
        original.require(b'f')?;
        let size = original.size.ok_or(Error::Refused)?;
        let (uid, gid) = original.owner.ok_or(Error::Refused)?;
        let mode = original.mode & 0o7777;
        if mode & 0o7000 != 0 || original.modified.is_none() {
            return Err(Error::Refused);
        }
        if mode & 0o222 == 0 {
            return Err(Error::Status(3));
        }
        // A writable directory alone must not let editing bypass permissions on the file.
        // Open for writing without TRUNC or CREAT and never write to this descriptor.
        let target = self.handle(OPEN, |p| {
            string(p, path.as_bytes());
            u32_field(p, FXF_WRITE);
            u32_field(p, 0);
        }).await?;
        let verified = self.regular_attrs(&target).await.and_then(|attrs| {
            if attrs == original { Ok(()) } else { Err(Error::EditConflict) }
        });
        self.close_after(&target, verified).await?;

        let (temp, handle) = self.open_staging(path, "edit").await?;
        let mut digest = Sha256::new();
        let upload = async {
            let size = self.upload_body(&handle, file, report, Some(&mut digest)).await?;
            let staged = self.regular_attrs(&handle).await?;
            if staged.owner != original.owner {
                self.status(FSETSTAT, |p| {
                    string(p, &handle);
                    u32_field(p, 2); // UID/GID before applying the final permissions.
                    u32_field(p, uid);
                    u32_field(p, gid);
                }).await?;
            }
            self.status(FSETSTAT, |p| {
                string(p, &handle);
                u32_field(p, 4);
                u32_field(p, mode);
            }).await?;
            let staged = self.regular_attrs(&handle).await?;
            if staged.owner != original.owner || staged.mode != original.mode || staged.size != Some(size) {
                return Err(Error::Refused);
            }
            Ok(())
        }.await;
        let ready = self.close_after(&handle, upload).await;
        let commit = async {
            ready?;
            let current = self.hash_edit_target(path, &original, size).await?;
            let edited_digest: [u8; 32] = digest.finalize().into();
            if current == edited_digest {
                // A previous rename may have succeeded even though its reply was lost.
                *published = true;
                let _ = self.remove(&temp).await;
                return Ok(());
            }
            if current != expected {
                return Err(Error::EditConflict);
            }
            // SFTP v3 has no compare-and-swap rename. The bounded re-read and LSTAT
            // narrow, but cannot eliminate, the race with an independent writer.
            self.status(EXTENDED, |p| {
                string(p, POSIX_RENAME);
                paths(p, &temp, path);
            }).await?;
            *published = true;
            Ok(())
        }.await;
        if commit.as_ref().is_err_and(|err| err.can_continue()) {
            let _ = self.remove(&temp).await;
        }
        commit
    }

    async fn hash_edit_target(&mut self, path: &str, expected: &Attrs, size: u64) -> Result<[u8; 32]> {
        if &self.lstat(path).await? != expected {
            return Err(Error::EditConflict);
        }
        let handle = self.open_read(path).await?;
        let result = async {
            if &self.regular_attrs(&handle).await? != expected {
                return Err(Error::EditConflict);
            }
            let mut digest = Sha256::new();
            let mut offset = 0;
            while offset < size {
                let count = (size - offset).min(CHUNK as u64) as usize;
                let chunk = self.read_chunk(&handle, offset, count).await?.ok_or(Error::EditConflict)?;
                offset += chunk.len() as u64;
                digest.update(&chunk);
            }
            // A one-byte probe detects growth even when the reported size is stale.
            if self.read_chunk(&handle, size, 1).await?.is_some()
                || &self.regular_attrs(&handle).await? != expected
            {
                return Err(Error::EditConflict);
            }
            Ok(digest.finalize().into())
        }.await;
        let digest = self.close_after(&handle, result).await?;
        if &self.lstat(path).await? != expected { return Err(Error::EditConflict); }
        Ok(digest)
    }

    async fn copy_file(&mut self, source: &str, dest: &str, report: Report<'_>, published: &mut bool) -> Result<()> {
        if !safe_file_path(source) || !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        if source == dest {
            return Err(Error::Conflict);
        }
        if !self.hardlink {
            return Err(Error::Refused);
        }
        let input = self.open_read(source).await?;
        let target = async {
            let attrs = self.regular_attrs(&input).await?;
            let (temp, output) = self.open_staging(dest, "copy").await?;
            Ok((attrs, temp, output))
        }.await;
        let (attrs, temp, output) = match target {
            Ok(target) => target,
            Err(err) => return self.close_after(&input, Err(err)).await,
        };
        let result = self.copy_body(&input, &output, attrs.size, report).await;
        let result = self.close_after(&output, result).await;
        let result = self.close_after(&input, result).await;
        self.finish_staging(&temp, dest, result, published).await
    }

    async fn copy_body(&mut self, input: &[u8], output: &[u8], total: Option<u64>, report: Report<'_>) -> Result<()> {
        let mut progress = Progress::new(report, total);
        let mut offset = 0u64;
        while let Some(chunk) = self.read_chunk(input, offset, CHUNK).await? {
            let next = offset.checked_add(chunk.len() as u64).ok_or(Error::Invalid)?;
            self.write_chunk(output, offset, &chunk).await?;
            offset = next;
            progress.copied(offset);
        }
        progress.eof(offset);
        Ok(())
    }

    async fn upload_body(
        &mut self, handle: &[u8], file: File, report: Report<'_>, mut digest: Option<&mut Sha256>,
    ) -> Result<u64> {
        let (mut file, total) = local(move || {
            let total = file.metadata()?.len();
            Ok((file, total))
        }).await?;
        let mut progress = Progress::new(report, Some(total));
        let mut buf = vec![0; CHUNK];
        let mut offset = 0u64;
        loop {
            let count;
            (file, buf, count) = local(move || loop {
                match file.read_at(&mut buf, offset) {
                    Err(err) if err.kind() == ErrorKind::Interrupted => continue,
                    result => return Ok((file, buf, result?)),
                }
            })
            .await?;
            if count == 0 {
                progress.eof(offset);
                return Ok(offset);
            }
            let next = offset.checked_add(count as u64).ok_or(Error::Invalid)?;
            self.write_chunk(handle, offset, &buf[..count]).await?;
            if let Some(digest) = digest.as_deref_mut() {
                digest.update(&buf[..count]);
            }
            offset = next;
            progress.copied(offset);
        }
    }
}

/// An open directory and at most one unread NAME packet. Keep the packet on
/// the cursor instead of buffering or re-reading entries across page boundaries.
pub(super) struct Directory<S> {
    client: Client<S>,
    canonical: String,
    handle: Vec<u8>,
    pending: Option<PendingNames>,
    healthy: bool,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Directory<S> {
    pub(super) async fn open(stream: S, path: &str) -> std::result::Result<Self, i32> {
        if !safe_text(path) {
            return Err(Error::Invalid.code());
        }
        let mut client = Client::connect(stream).await.map_err(Error::code)?;
        let (canonical, handle) = client.open_directory(path, true).await.map_err(Error::code)?;
        Ok(Self { client, canonical, handle, pending: None, healthy: true })
    }

    pub(super) async fn page(&mut self, token: &str) -> std::result::Result<(Vec<u8>, bool), i32> {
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
                let mut reader = Reader(&names.packet[names.offset..]);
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
                names.offset = names.packet.len() - reader.0.len();
                names.remaining -= 1;
                if names.remaining == 0 {
                    self.pending = None;
                }
            } else {
                if requests == MAX_PAGE_REQUESTS {
                    break;
                }
                requests += 1;
                let reply = self.client.request(READDIR, |p| string(p, &self.handle)).await?;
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
    pub(super) async fn close(mut self, deadline: Instant) {
        if self.healthy && Instant::now() < deadline {
            let _ = tokio::time::timeout_at(
                deadline.min(Instant::now() + CLOSE_BUDGET),
                self.client.status(CLOSE, |p| string(p, &self.handle)),
            ).await;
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
        if remaining == 0 || remaining > reader.0.len() / 12 {
            return Err(Error::Invalid);
        }
        let offset = reply.0.len() - reader.0.len();
        // Validate the whole packet before publishing any part of it.
        for _ in 0..remaining {
            reader.entry()?;
        }
        reader.finish()?;
        Ok(Some(Self { packet: reply.0, offset, remaining }))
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
            size: attrs.size.map_or_else(|| "-".to_owned(), |size| size.to_string()),
            modified: attrs.modified.map(|seconds| seconds.to_string()).or_else(|| paged.then(|| "-".to_owned())),
            // SFTP v3 reports a UID/GID pair, not an authenticated owner name.
            // Do not parse the server's free-form longname or issue per-row lookups.
            uid: paged.then(|| attrs.owner.map_or_else(|| "-".to_owned(), |(uid, _)| uid.to_string())),
            name,
        })
    }

    fn len(&self) -> usize {
        4 + self.size.len() + self.name.len()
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

async fn local<T: Send + 'static>(
    job: impl FnOnce() -> std::io::Result<T> + Send + 'static,
) -> Result<T> {
    tokio::task::spawn_blocking(job)
        .await
        .map_err(|_| Error::LocalIo)?
        .map_err(|_| Error::LocalIo)
}

fn safe_text(text: &str) -> bool {
    text.len() <= MAX_PATH && safe_text_content(text)
}

fn safe_text_content(text: &str) -> bool {
    !text.chars().any(|c| {
        c.is_control()
            || matches!(c, '\u{061c}' | '\u{200e}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
    })
}

fn safe_basename(name: &str) -> bool {
    name.len() <= MAX_PATH && safe_basename_content(name)
}

fn safe_basename_content(name: &str) -> bool {
    !matches!(name, "" | "." | "..") && !name.contains(['/', '\\']) && safe_text_content(name)
}

fn safe_file_path(path: &str) -> bool {
    safe_basename(path.rsplit('/').next().unwrap_or_default())
}

fn safe_edit_path(path: &str) -> bool {
    path.starts_with('/') && !path.contains('\\') && safe_file_path(path)
        && path[1..].split('/').all(|part| !matches!(part, "" | "." | ".."))
}

fn parse_digest(hex: &str) -> Result<[u8; 32]> {
    fn digit(byte: u8) -> Result<u8> {
        match byte {
            b'0'..=b'9' => Ok(byte - b'0'),
            b'a'..=b'f' => Ok(byte - b'a' + 10),
            _ => Err(Error::Invalid),
        }
    }
    if hex.len() != 64 { return Err(Error::Invalid); }
    let mut result = [0; 32];
    for (index, pair) in hex.as_bytes().chunks_exact(2).enumerate() {
        result[index] = (digit(pair[0])? << 4) | digit(pair[1])?;
    }
    Ok(result)
}

// Trailing slashes or '/.' otherwise make Unix LSTAT follow a final directory
// link. V3 cannot guarantee NOFOLLOW for ancestors or concurrent changes.
fn checked_spelling(mut path: &str) -> &str {
    loop {
        let trimmed = path.trim_end_matches('/');
        if let Some(prefix) = trimmed.strip_suffix("/.") {
            path = prefix;
        } else {
            return if trimmed.is_empty() { "/" } else { trimmed };
        }
    }
}

fn paths(packet: &mut Vec<u8>, path: &str, other: &str) {
    string(packet, path.as_bytes());
    string(packet, other.as_bytes());
}

fn u32_field(packet: &mut Vec<u8>, value: u32) {
    packet.extend_from_slice(&value.to_be_bytes());
}

fn string(packet: &mut Vec<u8>, bytes: &[u8]) {
    u32_field(packet, bytes.len() as u32);
    packet.extend_from_slice(bytes);
}

struct Reply(Vec<u8>);

impl Reply {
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

    fn ok(&self) -> Result<()> {
        match self.status()? {
            FX_OK => Ok(()),
            code => Err(Error::Status(code)),
        }
    }

    fn payload(&self, kind: u8) -> Result<Reader<'_>> {
        if self.0[0] == kind {
            Ok(Reader(&self.0[5..]))
        } else {
            Err(Error::Status(self.status()?))
        }
    }
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, len: usize) -> Result<&'a [u8]> {
        let (part, rest) = self.0.split_at_checked(len).ok_or(Error::Invalid)?;
        self.0 = rest;
        Ok(part)
    }

    fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes(
            self.take(4)?.try_into().map_err(|_| Error::Invalid)?,
        ))
    }

    fn u64(&mut self) -> Result<u64> {
        Ok(u64::from_be_bytes(
            self.take(8)?.try_into().map_err(|_| Error::Invalid)?,
        ))
    }

    fn string(&mut self) -> Result<&'a [u8]> {
        let len = self.u32()? as usize;
        self.take(len)
    }

    fn entry(&mut self) -> Result<(&'a [u8], Attrs)> {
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
        let owner = if flags & 2 != 0 { Some((self.u32()?, self.u32()?)) } else { None };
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
        Ok(Attrs { size, owner, mode, modified })
    }

    fn finish(self) -> Result<()> {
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

#[derive(PartialEq, Eq)]
struct Attrs {
    size: Option<u64>,
    owner: Option<(u32, u32)>,
    mode: u32,
    modified: Option<u32>,
}

impl Attrs {
    fn kind(&self) -> u8 {
        match self.mode & 0o170000 {
            0o040000 => b'd',
            0o100000 => b'f',
            0o120000 => b'l',
            _ => b'?',
        }
    }

    fn require(&self, kind: u8) -> Result<()> {
        if self.kind() == kind {
            Ok(())
        } else {
            Err(Error::Refused)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edit_operations_require_an_absolute_file_path_and_canonical_digest() {
        assert!(safe_edit_path("/etc/example.conf"));
        for path in ["", "/", "example.conf", "/./config", "/../config", "/dir//config", "/config/"] {
            assert!(!safe_edit_path(path), "accepted {path:?}");
        }
        assert_eq!(parse_digest(&"ab".repeat(32)), Ok([0xab; 32]));
        assert_eq!(parse_digest(&"AB".repeat(32)), Err(Error::Invalid));
        assert_eq!(parse_digest(&"ab".repeat(31)), Err(Error::Invalid));
    }

    use std::os::unix::fs::OpenOptionsExt;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::DuplexStream;

    const TARGET: &str = "/etc/example.conf";
    const ORIGINAL: &[u8] = b"original";
    const STAGED: &[u8] = b"staged";
    const ORIGINAL_MODE: u32 = 0o100640;
    const STAGED_MODE: u32 = 0o100600;
    const ORIGINAL_OWNER: (u32, u32) = (1001, 1002);
    const STAGED_OWNER: (u32, u32) = (1003, 1004);

    fn private_file() -> File {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!(
            "fastshell-edit-test-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let file = std::fs::OpenOptions::new().read(true).write(true)
            .create_new(true).mode(0o600).open(&path).unwrap();
        std::fs::remove_file(path).unwrap();
        file
    }

    struct Fixture(Client<DuplexStream>);

    impl Fixture {
        async fn connect(stream: DuplexStream) -> Self {
            let mut server = Client { stream, id: 0, hardlink: false, posix_rename: false };
            assert_eq!(server.receive().await.unwrap(), [INIT, 0, 0, 0, 3]);
            let mut reply = vec![VERSION, 0, 0, 0, 3];
            string(&mut reply, POSIX_RENAME);
            string(&mut reply, b"1");
            server.send(&reply).await.unwrap();
            Self(server)
        }

        async fn exchange(&mut self, request_kind: u8, reply_kind: u8, encode: impl FnOnce(&mut Vec<u8>)) -> Vec<u8> {
            let request = self.0.receive().await.unwrap();
            assert_eq!(request[0], request_kind);
            let mut reply = vec![reply_kind];
            reply.extend_from_slice(&request[1..5]);
            encode(&mut reply);
            self.0.send(&reply).await.unwrap();
            request[5..].to_vec()
        }

        async fn status(&mut self, kind: u8, code: u32) -> Vec<u8> {
            self.exchange(kind, STATUS, |p| {
                u32_field(p, code);
                string(p, b"");
                string(p, b"");
            }).await
        }

        async fn attrs(&mut self, kind: u8, name: &[u8], size: Option<u64>, owner: (u32, u32), mode: u32) {
            let request = self.exchange(kind, ATTRS, |p| {
                u32_field(p, 0xe | u32::from(size.is_some()));
                if let Some(size) = size {
                    p.extend_from_slice(&size.to_be_bytes());
                }
                u32_field(p, owner.0);
                u32_field(p, owner.1);
                u32_field(p, mode);
                u32_field(p, 0);
                u32_field(p, 1);
            }).await;
            Self::assert_name(&request, name);
        }

        async fn open(&mut self, handle: &[u8], flags: u32) -> Vec<u8> {
            let request = self.exchange(OPEN, HANDLE, |p| string(p, handle)).await;
            let mut args = Reader(&request);
            let name = args.string().unwrap();
            assert_eq!(args.u32().unwrap(), flags);
            if flags & FXF_CREAT != 0 {
                assert_eq!(args.u32().unwrap(), 4);
                assert_eq!(args.u32().unwrap(), 0o600);
            } else {
                assert_eq!(args.u32().unwrap(), 0);
            }
            args.finish().unwrap();
            name.to_vec()
        }

        async fn read(&mut self, offset: usize, count: usize, data: &[u8]) {
            let request = if data.is_empty() {
                self.status(READ, FX_EOF).await
            } else {
                self.exchange(READ, DATA, |p| string(p, data)).await
            };
            let mut args = Reader(&request);
            assert_eq!(args.string().unwrap(), ORIGINAL);
            assert_eq!(args.u64().unwrap(), offset as u64);
            assert_eq!(args.u32().unwrap(), count as u32);
            args.finish().unwrap();
        }

        fn assert_name(request: &[u8], name: &[u8]) {
            let mut args = Reader(request);
            assert_eq!(args.string().unwrap(), name);
            args.finish().unwrap();
        }

        async fn close(&mut self, handle: &[u8]) {
            Self::assert_name(&self.status(CLOSE, FX_OK).await, handle);
        }
    }

    #[tokio::test]
    async fn sniff_copies_only_the_prefix_with_or_without_a_reported_size() {
        let prefix = SNIFF_PREFIX as usize;
        for (size, data_len) in [(Some(prefix + 23), prefix + 23), (None, prefix + 23), (Some(5), 5)] {
            let (stream, peer) = tokio::io::duplex(1024);
            let file = private_file();
            let mut progress = Vec::new();
            let mut report = |copied, total| progress.push((copied, total));
            let mut published = false;
            let data: Vec<_> = (0..data_len).map(|i| (i % 251) as u8).collect();
            let fixture = async {
                let mut server = Fixture::connect(peer).await;
                let size = size.map(|size| size as u64);
                server.attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
                assert_eq!(server.open(ORIGINAL, FXF_READ).await, TARGET.as_bytes());
                server.attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
                let first = data_len.min(CHUNK - 9); // A short DATA response must not advance by the request size.
                server.read(0, CHUNK, &data[..first]).await;
                if data_len > prefix {
                    server.read(first, CHUNK, &data[first..first + CHUNK]).await;
                    server.read(first + CHUNK, 9, &data[first + CHUNK..prefix]).await;
                } else {
                    server.read(first, CHUNK, b"").await;
                }
                server.close(ORIGINAL).await; // No further READ once the prefix is complete.
            };
            let (result, ()) = tokio::join!(run(
                stream, 10, TARGET.to_owned(), String::new(), Some(file.try_clone().unwrap()), &mut report, &mut published,
            ), fixture);
            assert_eq!(result, Ok(Vec::new()));
            let expected = &data[..data_len.min(prefix)];
            let mut actual = Vec::new();
            (&file).read_to_end(&mut actual).unwrap();
            assert_eq!(actual, expected);
            let copied = expected.len() as u64;
            assert_eq!(progress.last(), Some(&(copied, Some(copied))));
        }
    }

    #[derive(Clone, Copy)]
    enum EditCase { Publish, AlreadyApplied, Conflict, Grew }

    async fn check_edit(case: EditCase) {
        let (stream, peer) = tokio::io::duplex(1024);
        let draft = vec![b'd'; CHUNK * 80 + 17];
        let original = vec![b'o'; draft.len() - 10];
        let draft_file = private_file();
        draft_file.write_all_at(&draft, 0).unwrap();
        let digest = Sha256::digest(&original).iter().map(|byte| format!("{byte:02x}")).collect();
        let mut progress = |_, _| {};
        let mut published = false;
        let fixture = async {
            let mut server = Fixture::connect(peer).await;
            let mut conflict = original.clone();
            *conflict.last_mut().unwrap() = b'X';
            let current = match case {
                EditCase::Publish | EditCase::Grew => &original,
                EditCase::AlreadyApplied => &draft,
                EditCase::Conflict => &conflict,
            };
            let size = Some(current.len() as u64);
            let draft_size = Some(draft.len() as u64);
            server.attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            assert_eq!(server.open(ORIGINAL, FXF_WRITE).await, TARGET.as_bytes());
            server.attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            server.close(ORIGINAL).await;

            let temp = server.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
            assert!(temp.starts_with(b"/etc/.fastshell-edit-"));
            for (index, chunk) in draft.chunks(CHUNK).enumerate() {
                let request = server.status(WRITE, FX_OK).await;
                let mut args = Reader(&request);
                assert_eq!(args.string().unwrap(), STAGED);
                assert_eq!(args.u64().unwrap(), (index * CHUNK) as u64);
                assert_eq!(args.string().unwrap(), chunk);
                args.finish().unwrap();
            }
            server.attrs(FSTAT, STAGED, draft_size, STAGED_OWNER, STAGED_MODE).await;
            let mut fields = Vec::new();
            string(&mut fields, STAGED);
            let common = fields.len();
            u32_field(&mut fields, 2);
            u32_field(&mut fields, ORIGINAL_OWNER.0);
            u32_field(&mut fields, ORIGINAL_OWNER.1);
            assert_eq!(server.status(FSETSTAT, FX_OK).await, fields);
            fields.truncate(common);
            u32_field(&mut fields, 4);
            u32_field(&mut fields, ORIGINAL_MODE & 0o7777);
            assert_eq!(server.status(FSETSTAT, FX_OK).await, fields);
            server.attrs(FSTAT, STAGED, draft_size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            server.close(STAGED).await;

            server.attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            server.attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            assert_eq!(server.open(ORIGINAL, FXF_READ).await, TARGET.as_bytes());
            server.attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            for (index, chunk) in current.chunks(CHUNK).enumerate() {
                server.read(index * CHUNK, chunk.len(), chunk).await;
            }
            let grew = matches!(case, EditCase::Grew);
            server.read(current.len(), 1, if grew { b"X" } else { b"" }).await;
            if !grew {
                server.attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            }
            server.close(ORIGINAL).await;
            if !grew {
                server.attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            }
            if matches!(case, EditCase::Publish) {
                let request = server.status(EXTENDED, FX_OK).await;
                let mut args = Reader(&request);
                assert_eq!(args.string().unwrap(), POSIX_RENAME);
                assert_eq!(args.string().unwrap(), temp);
                assert_eq!(args.string().unwrap(), TARGET.as_bytes());
                args.finish().unwrap();
            } else {
                Fixture::assert_name(&server.status(REMOVE, FX_OK).await, &temp);
            }
        };
        let (result, ()) = tokio::join!(run(
            stream, 11, TARGET.to_owned(), digest, Some(draft_file), &mut progress, &mut published,
        ), fixture);
        let success = matches!(case, EditCase::Publish | EditCase::AlreadyApplied);
        assert_eq!(result, if success { Ok(Vec::new()) } else { Err(10) });
        assert_eq!(published, success);
    }

    #[tokio::test]
    async fn edit_streams_and_publishes_a_large_draft() {
        check_edit(EditCase::Publish).await;
    }

    #[tokio::test]
    async fn edit_succeeds_without_renaming_when_already_applied() {
        check_edit(EditCase::AlreadyApplied).await;
    }

    #[tokio::test]
    async fn edit_does_not_publish_if_target_content_differs_or_grows() {
        check_edit(EditCase::Conflict).await;
        check_edit(EditCase::Grew).await;
    }
}
