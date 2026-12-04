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
use transfer::{parse_digest, Report, SNIFF_PREFIX};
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
        || (!matches!(op, 4 | 5) && (matches!(op, 3 | 7 | 11) == other.is_empty()))
        || (op == 5 && !matches!(other.as_str(), "" | "pipeline-v1"))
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
        (1, _) => return client.browse(&path).await,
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
        (5, Some(file)) => client.upload(&path, file, report, published, !other.is_empty()).await?,
        (6, _) => client.delete_file(&path).await?,
        (7, _) => client.copy_file(&path, &other, report, published).await?,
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
        if !self.supports_hardlink() {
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

fn safe_edit_path(path: &str) -> bool {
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
        FXF_WRITE, HANDLE, INIT, LSTAT, OPEN, POSIX_RENAME, READ, REMOVE, STATUS, VERSION, WRITE,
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
}
