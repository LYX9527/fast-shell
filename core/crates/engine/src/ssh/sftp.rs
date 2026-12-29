//! Minimal SFTP v3 client on an already-confirmed subsystem.
//! Single-file transfers may pipeline a fixed window of chunk requests. The parent
//! decides the deadline/cancellation. Paged browse retains an open directory handle.
//! Mutations return no payload; a lost mutation reply leaves its
//! outcome unknown. An interrupted upload, copy, or edit may leave a remote temporary name.

mod directory;
mod transfer;
mod wire;

pub(super) use directory::Directory;

use std::{fs::File, io::ErrorKind};
use tokio::io::{AsyncRead, AsyncWrite};
use transfer::{parse_digest, parse_upload_options, Report, SNIFF_PREFIX};
use wire::{Attrs, Client, FXF_READ, FX_EOF, FX_FAILURE, FX_OK};

const MAX_PATH: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Error {
    Unavailable,
    Conflict,
    EditConflict,
    SourceChanged,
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
            Self::SourceChanged => 11,
            Self::Invalid | Self::Status(FX_OK | FX_EOF | 5) => 5,
            Self::Status(2 | 10) => 6,
            Self::LocalIo => 7,
            Self::Refused | Self::Status(_) => 8,
        }
    }

    // Don't send cleanup requests on a broken stream or after an invalid reply.
    fn can_continue(self) -> bool {
        matches!(
            self,
            Self::LocalIo | Self::Conflict | Self::EditConflict | Self::SourceChanged | Self::Refused
        ) || matches!(self, Self::Status(code) if !matches!(code, FX_OK | 5 | 6 | 7))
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

pub(in crate::ssh) fn parse_chmod_mode(other: &str) -> Option<u32> {
    if !(3..=4).contains(&other.len()) || !other.bytes().all(|b| matches!(b, b'0'..=b'7')) {
        return None;
    }
    u32::from_str_radix(other, 8)
        .ok()
        .filter(|&mode| mode <= 0o7777)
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
    if !matches!(op, 1..=7 | 10 | 11 | 18)
        || !safe_text(&path)
        || !safe_text(&other)
        || (op != 1 && path.is_empty())
        || (op == 1 && !matches!(other.as_str(), "" | "perm-v1"))
        || (!matches!(op, 1 | 4 | 5) && (matches!(op, 3 | 7 | 11 | 18) == other.is_empty()))
        || (op == 18 && parse_chmod_mode(&other).is_none())
        || (op == 5 && parse_upload_options(&other).is_none())
        || (op == 4 && !other.is_empty() && !safe_edit_path(&path))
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
        (1, _) => return client.browse(&path, other == "perm-v1").await,
        (2, _) => {
            let result = client.mkdir(&path).await?;
            client.destination_status(result, &path).await?;
        }
        (3, _) => client.rename(&path, &other).await?,
        (4, Some(file)) => match other.as_str() {
            "" => client.download(&path, file, report, None).await?,
            "snapshot-v1" => return client.download_snapshot(&path).await,
            "fresh-v1" => client.download_checked(&path, file, None, false, report).await?,
            mode => {
                let (kind, digest) = mode.split_once(':').ok_or(Error::Invalid)?;
                let resume = match kind {
                    "download-v1" => false,
                    "resume-v1" => true,
                    _ => return Err(Error::Invalid),
                };
                client.download_checked(&path, file, Some(parse_digest(digest)?), resume, report).await?;
            }
        },
        (10, Some(file)) => {
            client
                .download(&path, file, report, Some(SNIFF_PREFIX))
                .await?
        }
        (11, Some(file)) => {
            client
                .replace_edited(&path, parse_digest(&other)?, file, report, published)
                .await?
        }
        (5, Some(file)) => {
            let opts = parse_upload_options(&other).ok_or(Error::Invalid)?;
            client
                .upload_with_options(&path, file, report, published, opts)
                .await?;
        }
        (6, _) => client.delete_file(&path).await?,
        (7, _) => client.copy_file(&path, &other, report, published).await?,
        (18, None) => {
            let mode = parse_chmod_mode(&other).ok_or(Error::Invalid)?;
            client.chmod(&path, mode).await?;
        }
        _ => return Err(Error::Invalid),
    }
    Ok(Vec::new())
}

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
    async fn destination_status(&mut self, result: Result<()>, dest: &str) -> Result<()> {
        // V3 has no EEXIST status. This post-failure probe only improves the
        // error label; it never authorizes a mutation or retry.
        if result == Err(Error::Status(FX_FAILURE)) && self.lstat(dest).await.is_ok() {
            return Err(Error::Conflict);
        }
        result
    }

    async fn close_after<T>(&mut self, handle: &[u8], result: Result<T>) -> Result<T> {
        if !result.as_ref().is_err_and(|err| !err.can_continue()) {
            let close = self.close(handle).await;
            if result.is_ok() || close.as_ref().is_err_and(|err| !err.can_continue()) {
                close?;
            }
        }
        result
    }

    async fn ensure_absent(&mut self, dest: &str) -> Result<()> {
        match self.lstat(dest).await {
            Ok(_) => Err(Error::Conflict),
            Err(Error::Status(2 | 10)) => Ok(()),
            Err(err) => Err(err),
        }
    }

    async fn move_non_overwriting(&mut self, source: &str, dest: &str) -> Result<()> {
        let renamed = if self.supports_posix_rename() {
            self.posix_rename(source, dest).await
        } else {
            self.standard_rename(source, dest).await
        };
        self.destination_status(renamed, dest).await
    }

    pub(super) async fn publish_staged(
        &mut self,
        temp: &str,
        dest: &str,
        published: &mut bool,
        overwrite: bool,
    ) -> Result<()> {
        if overwrite {
            let res = if self.supports_posix_rename() {
                self.posix_rename(temp, dest).await
            } else {
                match self.lstat(dest).await {
                    Ok(attrs) if attrs.kind() == b'd' => {
                        let _ = self.remove(temp).await;
                        return Err(Error::Refused);
                    }
                    Ok(_) => {
                        if let Err(err) = self.remove(dest).await {
                            if err.can_continue() {
                                let _ = self.remove(temp).await;
                            }
                            return Err(err);
                        }
                    }
                    Err(Error::Status(2 | 10)) => {}
                    Err(err) => {
                        if err.can_continue() {
                            let _ = self.remove(temp).await;
                        }
                        return Err(err);
                    }
                }
                self.standard_rename(temp, dest).await
            };
            if res.is_ok() {
                *published = true;
            } else if res.as_ref().is_err_and(|err| err.can_continue()) {
                let _ = self.remove(temp).await;
            }
            return res;
        }

        if self.supports_hardlink() {
            match self.hardlink(temp, dest).await {
                Ok(()) => {
                    *published = true;
                    let _ = self.remove(temp).await;
                    return Ok(());
                }
                Err(err) if !err.can_continue() => return Err(err),
                Err(Error::Conflict | Error::Status(11)) => {
                    let _ = self.remove(temp).await;
                    return Err(Error::Conflict);
                }
                Err(_) => {}
            }
        }

        if let Err(err) = self.ensure_absent(dest).await {
            if err.can_continue() {
                let _ = self.remove(temp).await;
            }
            return Err(err);
        }
        let res = self.move_non_overwriting(temp, dest).await;
        if res.is_ok() {
            *published = true;
        } else if res.as_ref().is_err_and(|err| err.can_continue()) {
            let _ = self.remove(temp).await;
        }
        res
    }

    async fn delete_file(&mut self, path: &str) -> Result<()> {
        if !safe_file_path(path) {
            return Err(Error::Invalid);
        }
        match self.lstat(path).await?.kind() {
            b'f' | b'l' => self.remove(path).await,
            b'd' => self.rmdir(path).await,
            _ => Err(Error::Refused),
        }
    }

    async fn chmod(&mut self, path: &str, mode: u32) -> Result<()> {
        let target = checked_spelling(path);
        if !safe_file_path(target) {
            return Err(Error::Invalid);
        }
        match self.lstat(target).await?.kind() {
            b'l' => Err(Error::Refused),
            b'f' | b'd' => self.set_path_mode(target, mode & 0o7777).await,
            _ => Err(Error::Refused),
        }
    }

    async fn rename(&mut self, source: &str, dest: &str) -> Result<()> {
        if !safe_file_path(source) || !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        let kind = self.lstat(source).await?.kind();
        if !matches!(kind, b'f' | b'd' | b'l') {
            return Err(Error::Refused);
        }
        self.ensure_absent(dest).await?;
        if kind == b'f' && self.supports_hardlink() {
            match self.hardlink(source, dest).await {
                Ok(()) => return self.remove(source).await.map_err(|_| Error::Unavailable),
                Err(err) if !err.can_continue() => return Err(err),
                Err(Error::Conflict | Error::Status(11)) => return Err(Error::Conflict),
                Err(_) => self.ensure_absent(dest).await?,
            }
        }
        self.move_non_overwriting(source, dest).await
    }

    pub(super) async fn stat_regular(&mut self, path: &str) -> Result<Attrs> {
        let checked = checked_spelling(path);
        let attrs = self.lstat(checked).await?;
        match attrs.kind() {
            b'f' => Ok(attrs),
            b'l' => {
                let target = self.stat(checked).await?;
                target.require(b'f')?;
                Ok(target)
            }
            _ => Err(Error::Refused),
        }
    }

    async fn open_read(&mut self, path: &str) -> Result<Vec<u8>> {
        self.stat_regular(path).await?;
        self.open(path, FXF_READ, None).await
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

pub(super) fn safe_edit_path(path: &str) -> bool {
    path.starts_with('/')
        && !path.contains('\\')
        && safe_file_path(path)
        && path[1..]
            .split('/')
            .all(|part| !matches!(part, "" | "." | ".."))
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
    use super::transfer::CHUNK;
    use super::wire::{
        string, u32_field, Reader, ATTRS, CLOSE, DATA, EXTENDED, FSETSTAT, FSTAT, FXF_CREAT, FXF_EXCL,
        FXF_WRITE, HANDLE, HARDLINK, INIT, LSTAT, NAME, OPEN, POSIX_RENAME, READ, REALPATH, REMOVE,
        RENAME, STAT, STATUS, VERSION, WRITE,
    };
    use sha2::{Digest, Sha256};
    use std::{io::Read as _, os::unix::fs::FileExt};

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
            let mut server = Client::new(stream);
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
            let mut args = Reader::new(&request);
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
            let mut args = Reader::new(&request);
            assert_eq!(args.string().unwrap(), ORIGINAL);
            assert_eq!(args.u64().unwrap(), offset as u64);
            assert_eq!(args.u32().unwrap(), count as u32);
            args.finish().unwrap();
        }

        fn assert_name(request: &[u8], name: &[u8]) {
            let mut args = Reader::new(request);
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
                let mut args = Reader::new(&request);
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
                let mut args = Reader::new(&request);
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

    #[tokio::test]
    async fn upload_supports_no_hardlink_fat_fallback_and_overwrite_modes() {
        let payload = b"hello-sftp";
        // 1. Plain v3 server (no hardlink, no posix-rename): non-overwrite upload checks LSTAT(ENOENT) -> RENAME
        let (stream, peer) = tokio::io::duplex(1024);
        let file = private_file();
        file.write_all_at(payload, 0).unwrap();
        let mut report = |_, _| {};
        let mut published = false;
        let server_task = async {
            let mut srv = Client::new(peer);
            assert_eq!(srv.receive().await.unwrap(), [INIT, 0, 0, 0, 3]);
            srv.send(&[VERSION, 0, 0, 0, 3]).await.unwrap();
            let mut fx = Fixture(srv);
            let temp = fx.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
            fx.status(WRITE, FX_OK).await;
            fx.close(STAGED).await;
            Fixture::assert_name(&fx.status(LSTAT, 2).await, b"/upload/app.bin");
            let req = fx.status(RENAME, FX_OK).await;
            let mut r = Reader::new(&req);
            assert_eq!(r.string().unwrap(), temp);
            assert_eq!(r.string().unwrap(), b"/upload/app.bin");
            r.finish().unwrap();
        };
        let (res, ()) = tokio::join!(
            run(stream, 5, "/upload/app.bin".into(), String::new(), Some(file.try_clone().unwrap()), &mut report, &mut published),
            server_task
        );
        assert!(res.is_ok() && published);

        // 2. Server advertises hardlink+posix-rename, hardlink fails (FAT/FUSE) -> LSTAT(ENOENT) -> POSIX_RENAME
        let (stream, peer) = tokio::io::duplex(1024);
        let mut published = false;
        let server_task = async {
            let mut srv = Client::new(peer);
            assert_eq!(srv.receive().await.unwrap(), [INIT, 0, 0, 0, 3]);
            let mut ver = vec![VERSION, 0, 0, 0, 3];
            for ext in [HARDLINK, POSIX_RENAME] { string(&mut ver, ext); string(&mut ver, b"1"); }
            srv.send(&ver).await.unwrap();
            let mut fx = Fixture(srv);
            let temp = fx.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
            fx.status(WRITE, FX_OK).await;
            fx.attrs(FSTAT, STAGED, Some(payload.len() as u64), STAGED_OWNER, STAGED_MODE).await;
            fx.close(STAGED).await;
            fx.attrs(LSTAT, &temp, Some(payload.len() as u64), STAGED_OWNER, STAGED_MODE).await;
            assert_eq!(Reader::new(&fx.status(EXTENDED, FX_FAILURE).await).string().unwrap(), HARDLINK);
            Fixture::assert_name(&fx.status(LSTAT, 2).await, b"/mnt/fat/app.bin");
            let req = fx.status(EXTENDED, FX_OK).await;
            let mut r = Reader::new(&req);
            assert_eq!((r.string().unwrap(), r.string().unwrap(), r.string().unwrap()),
                       (POSIX_RENAME, temp.as_slice(), b"/mnt/fat/app.bin".as_slice()));
        };
        let (res, ()) = tokio::join!(
            run(stream, 5, "/mnt/fat/app.bin".into(), "pipeline-v1".into(), Some(file.try_clone().unwrap()), &mut report, &mut published),
            server_task
        );
        assert!(res.is_ok() && published);

        // 3. Overwrite mode without posix-rename: existing target -> REMOVE(dest) -> RENAME(temp, dest)
        let (stream, peer) = tokio::io::duplex(1024);
        let mut published = false;
        let server_task = async {
            let mut srv = Client::new(peer);
            assert_eq!(srv.receive().await.unwrap(), [INIT, 0, 0, 0, 3]);
            srv.send(&[VERSION, 0, 0, 0, 3]).await.unwrap();
            let mut fx = Fixture(srv);
            let temp = fx.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
            fx.status(WRITE, FX_OK).await;
            fx.close(STAGED).await;
            fx.attrs(LSTAT, b"/upload/app.bin", Some(3), ORIGINAL_OWNER, ORIGINAL_MODE).await;
            Fixture::assert_name(&fx.status(REMOVE, FX_OK).await, b"/upload/app.bin");
            let req = fx.status(RENAME, FX_OK).await;
            let mut r = Reader::new(&req);
            assert_eq!((r.string().unwrap(), r.string().unwrap()), (temp.as_slice(), b"/upload/app.bin".as_slice()));
        };
        let (res, ()) = tokio::join!(
            run(stream, 5, "/upload/app.bin".into(), "overwrite-v1".into(), Some(file), &mut report, &mut published),
            server_task
        );
        assert!(res.is_ok() && published);
    }

    #[tokio::test]
    async fn symlink_sniff_and_edit_follow_regular_target_and_preserve_symlink() {
        let link = "/etc/nginx/sites-enabled/app.conf";
        let real = "/etc/nginx/sites-available/app.conf";
        // Sniff (op == 10) follows symlink-to-regular-file via LSTAT(b'l') -> STAT(b'f')
        let (stream, peer) = tokio::io::duplex(1024);
        let out = private_file();
        let mut report = |_, _| {};
        let mut published = false;
        let server_task = async {
            let mut fx = Fixture::connect(peer).await;
            fx.attrs(LSTAT, link.as_bytes(), Some(34), ORIGINAL_OWNER, 0o120777).await;
            fx.attrs(STAT, link.as_bytes(), Some(4), ORIGINAL_OWNER, ORIGINAL_MODE).await;
            assert_eq!(fx.open(ORIGINAL, FXF_READ).await, link.as_bytes());
            fx.attrs(FSTAT, ORIGINAL, Some(4), ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.read(0, CHUNK, b"conf").await;
            fx.read(4, CHUNK, b"").await;
            fx.close(ORIGINAL).await;
        };
        let (res, ()) = tokio::join!(
            run(stream, 10, link.into(), String::new(), Some(out), &mut report, &mut published),
            server_task
        );
        assert_eq!(res, Ok(Vec::new()));

        // Edit (op == 11) resolves REALPATH and stages/posix-renames on the real file, keeping the symlink intact
        let (stream, peer) = tokio::io::duplex(1024);
        let draft = b"server { listen 443; }";
        let orig = b"server { listen 80; }";
        let draft_file = private_file();
        draft_file.write_all_at(draft, 0).unwrap();
        let digest: String = Sha256::digest(orig).iter().map(|b| format!("{b:02x}")).collect();
        let mut published = false;
        let server_task = async {
            let mut fx = Fixture::connect(peer).await;
            let sz = Some(orig.len() as u64);
            let dsz = Some(draft.len() as u64);
            fx.attrs(LSTAT, link.as_bytes(), Some(34), ORIGINAL_OWNER, 0o120777).await;
            fx.attrs(STAT, link.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            let req = fx.exchange(REALPATH, NAME, |p| {
                u32_field(p, 1); string(p, real.as_bytes()); string(p, b""); u32_field(p, 0);
            }).await;
            Fixture::assert_name(&req, link.as_bytes());
            fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            assert_eq!(fx.open(ORIGINAL, FXF_WRITE).await, real.as_bytes());
            fx.attrs(FSTAT, ORIGINAL, sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.close(ORIGINAL).await;
            let temp = fx.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
            assert!(temp.starts_with(b"/etc/nginx/sites-available/.fastshell-edit-"));
            fx.status(WRITE, FX_OK).await;
            fx.attrs(FSTAT, STAGED, dsz, STAGED_OWNER, STAGED_MODE).await;
            fx.status(FSETSTAT, FX_OK).await;
            fx.status(FSETSTAT, FX_OK).await;
            fx.attrs(FSTAT, STAGED, dsz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.close(STAGED).await;
            fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            assert_eq!(fx.open(ORIGINAL, FXF_READ).await, real.as_bytes());
            fx.attrs(FSTAT, ORIGINAL, sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.read(0, orig.len(), orig).await;
            fx.read(orig.len(), 1, b"").await;
            fx.attrs(FSTAT, ORIGINAL, sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.close(ORIGINAL).await;
            fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            fx.attrs(STAT, link.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE).await;
            let req = fx.status(EXTENDED, FX_OK).await;
            let mut r = Reader::new(&req);
            assert_eq!((r.string().unwrap(), r.string().unwrap(), r.string().unwrap()),
                       (POSIX_RENAME, temp.as_slice(), real.as_bytes()));
        };
        let (res, ()) = tokio::join!(
            run(stream, 11, link.into(), digest, Some(draft_file), &mut report, &mut published),
            server_task
        );
        assert!(res.is_ok() && published);
    }

    #[tokio::test]
    async fn chmod_sets_permissions_on_files_and_dirs_but_refuses_symlinks() {
        use super::wire::SETSTAT;

        // 1. Regular file with "0755" and directory with "750"
        for (target, initial_mode, octal, expected_bits) in [
            ("/opt/deploy.sh", 0o100644, "0755", 0o755u32),
            ("/var/www/app/", 0o040755, "750", 0o750u32),
        ] {
            let (stream, peer) = tokio::io::duplex(1024);
            let mut report = |_, _| {};
            let mut published = false;
            let expected_path = target.trim_end_matches('/');
            let server_task = async {
                let mut fx = Fixture::connect(peer).await;
                fx.attrs(LSTAT, expected_path.as_bytes(), Some(12), ORIGINAL_OWNER, initial_mode)
                    .await;
                let req = fx.status(SETSTAT, FX_OK).await;
                let mut r = Reader::new(&req);
                assert_eq!(r.string().unwrap(), expected_path.as_bytes());
                assert_eq!(r.u32().unwrap(), 0x0000_0004);
                assert_eq!(r.u32().unwrap(), expected_bits);
                r.finish().unwrap();
            };
            let (res, ()) = tokio::join!(
                run(stream, 18, target.into(), octal.into(), None, &mut report, &mut published),
                server_task
            );
            assert_eq!(res, Ok(Vec::new()));
        }

        // 2. Symlink (even with trailing slash!) is refused without sending SETSTAT
        let (stream, peer) = tokio::io::duplex(1024);
        let mut report = |_, _| {};
        let mut published = false;
        let server_task = async {
            let mut fx = Fixture::connect(peer).await;
            fx.attrs(LSTAT, b"/tmp/sym-dir", Some(10), ORIGINAL_OWNER, 0o120777)
                .await;
        };
        let (res, ()) = tokio::join!(
            run(stream, 18, "/tmp/sym-dir/".into(), "0755".into(), None, &mut report, &mut published),
            server_task
        );
        assert_eq!(res, Err(8));

        // 3. Invalid octal strings fail immediately without touching SFTP
        for bad in ["", "75", "888", "17777", "-755"] {
            let (stream, _peer) = tokio::io::duplex(64);
            let mut report = |_, _| {};
            let mut published = false;
            assert_eq!(
                run(stream, 18, "/tmp/a".into(), bad.into(), None, &mut report, &mut published).await,
                Err(5)
            );
        }
    }

    #[tokio::test]
    async fn download_resume_verifies_only_trailing_64kb_window_in_o1() {
        // 5 * 32 KiB = 160 KiB total; local partial file already holds 128 KiB (4 chunks).
        // O(1) resume MUST verify only `[64 KiB .. 128 KiB]` (chunks 2 and 3) and NEVER read offset 0 or 32 KiB!
        let total_len = CHUNK * 5;
        let resumed_offset = CHUNK * 4;
        let data: Vec<u8> = (0..total_len).map(|i| ((i * 13 + 7) % 251) as u8).collect();
        let target = "/var/backups/big-archive.tar.zst";

        // Step 1: Capture snapshot digest via `snapshot-v1`
        let (snap_stream, snap_peer) = tokio::io::duplex(1024);
        let dummy = private_file();
        let mut noop_report = |_, _| {};
        let mut published = false;
        let snap_srv = async {
            let mut fx = Fixture::connect(snap_peer).await;
            fx.attrs(LSTAT, target.as_bytes(), Some(total_len as u64), ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
        };
        let (snap_res, ()) = tokio::join!(
            run(
                snap_stream,
                4,
                target.into(),
                "snapshot-v1".into(),
                Some(dummy),
                &mut noop_report,
                &mut published
            ),
            snap_srv
        );
        let snap_bytes = snap_res.unwrap();
        let digest_hex: String = snap_bytes.iter().map(|b| format!("{b:02x}")).collect();

        // Step 2: Pre-populate local partial file with first 128 KiB (`0..resumed_offset`)
        let local_file = private_file();
        local_file.write_all_at(&data[..resumed_offset], 0).unwrap();

        let (dl_stream, dl_peer) = tokio::io::duplex(4096);
        let mut progress = Vec::new();
        let mut report = |copied, total| progress.push((copied, total));
        let mut published = false;
        let dl_srv = async {
            let mut fx = Fixture::connect(dl_peer).await;
            let size = Some(total_len as u64);
            fx.attrs(LSTAT, target.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
            assert_eq!(fx.open(ORIGINAL, FXF_READ).await, target.as_bytes());
            fx.attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;

            // Pipelined O(1) tail check MUST start at `resumed_offset - 64 KiB` (`CHUNK * 2`), NEVER `0`!
            fx.read(CHUNK * 2, CHUNK, &data[CHUNK * 2..CHUNK * 3]).await;
            fx.read(CHUNK * 3, CHUNK, &data[CHUNK * 3..CHUNK * 4]).await;

            // Then resume downloading from `CHUNK * 4` (`128 KiB .. 160 KiB`)!
            fx.read(CHUNK * 4, CHUNK, &data[CHUNK * 4..CHUNK * 5]).await;

            // End-of-file growth check + FSTAT + CLOSE + LSTAT
            fx.read(total_len, 1, b"").await;
            fx.attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
            fx.close(ORIGINAL).await;
            fx.attrs(LSTAT, target.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
        };

        let (res, ()) = tokio::join!(
            run(
                dl_stream,
                4,
                target.into(),
                format!("resume-v1:{digest_hex}"),
                Some(local_file.try_clone().unwrap()),
                &mut report,
                &mut published
            ),
            dl_srv
        );
        assert_eq!(res, Ok(Vec::new()));
        let mut actual = Vec::new();
        (&local_file).read_to_end(&mut actual).unwrap();
        assert_eq!(actual, data);
        assert_eq!(progress.first(), Some(&(resumed_offset as u64, Some(total_len as u64))));
        assert_eq!(progress.last(), Some(&(total_len as u64, Some(total_len as u64))));
    }

    #[tokio::test]
    async fn upload_resume_verifies_only_trailing_64kb_and_appends_remaining_bytes() {
        let total_len = CHUNK * 5;
        let staged_offset = CHUNK * 4;
        let data: Vec<u8> = (0..total_len).map(|i| ((i * 17 + 3) % 253) as u8).collect();
        let dest = "/upload/release.tar.gz";
        let token = "0123456789abcdef0123456789abcdef";
        let expected_temp = format!("/upload/.fastshell-upload-{token}");

        let local_file = private_file();
        local_file.write_all_at(&data, 0).unwrap();

        let (up_stream, up_peer) = tokio::io::duplex(4096);
        let mut progress = Vec::new();
        let mut report = |copied, total| progress.push((copied, total));
        let mut published = false;
        let up_srv = async {
            let mut fx = Fixture::connect(up_peer).await;
            // Remote staged file already has 128 KiB (`staged_offset`)
            fx.attrs(
                LSTAT,
                expected_temp.as_bytes(),
                Some(staged_offset as u64),
                STAGED_OWNER,
                STAGED_MODE,
            )
            .await;
            assert_eq!(
                fx.open(ORIGINAL, FXF_READ | FXF_WRITE).await,
                expected_temp.as_bytes()
            );
            fx.attrs(
                FSTAT,
                ORIGINAL,
                Some(staged_offset as u64),
                STAGED_OWNER,
                STAGED_MODE,
            )
            .await;

            // O(1) tail check reads ONLY `[64 KiB .. 128 KiB]`, NEVER `[0 .. 64 KiB]`!
            fx.read(CHUNK * 2, CHUNK, &data[CHUNK * 2..CHUNK * 3]).await;
            fx.read(CHUNK * 3, CHUNK, &data[CHUNK * 3..CHUNK * 4]).await;

            // Client writes ONLY the remaining `[128 KiB .. 160 KiB]` chunk!
            let write_req = fx.status(WRITE, FX_OK).await;
            let mut r = Reader::new(&write_req);
            assert_eq!(r.string().unwrap(), ORIGINAL);
            assert_eq!(r.u64().unwrap(), staged_offset as u64);
            assert_eq!(r.string().unwrap(), &data[staged_offset..]);
            r.finish().unwrap();

            fx.attrs(FSTAT, ORIGINAL, Some(total_len as u64), STAGED_OWNER, STAGED_MODE)
                .await;
            fx.close(ORIGINAL).await;
            fx.attrs(
                LSTAT,
                expected_temp.as_bytes(),
                Some(total_len as u64),
                STAGED_OWNER,
                STAGED_MODE,
            )
            .await;

            // Non-overwrite publish checks dest ENOENT -> POSIX_RENAME
            Fixture::assert_name(&fx.status(LSTAT, 2).await, dest.as_bytes());
            let ren = fx.status(EXTENDED, FX_OK).await;
            let mut rr = Reader::new(&ren);
            assert_eq!(rr.string().unwrap(), POSIX_RENAME);
            assert_eq!(rr.string().unwrap(), expected_temp.as_bytes());
            assert_eq!(rr.string().unwrap(), dest.as_bytes());
            rr.finish().unwrap();
        };

        let (res, ()) = tokio::join!(
            run(
                up_stream,
                5,
                dest.into(),
                format!("pipeline-resume-v1:{token}"),
                Some(local_file),
                &mut report,
                &mut published
            ),
            up_srv
        );
        assert_eq!(res, Ok(Vec::new()));
        assert!(published);
        assert_eq!(progress.first(), Some(&(staged_offset as u64, Some(total_len as u64))));
        assert_eq!(progress.last(), Some(&(total_len as u64, Some(total_len as u64))));
    }
}
