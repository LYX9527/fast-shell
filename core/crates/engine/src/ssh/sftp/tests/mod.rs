mod resume_upload;

use super::transfer::CHUNK;
use super::wire::{
    string, u32_field, Reader, ATTRS, CLOSE, DATA, EXTENDED, FSETSTAT, FSTAT, FXF_CREAT, FXF_EXCL,
    FXF_WRITE, HANDLE, INIT, LSTAT, NAME, OPEN, POSIX_RENAME, READ, REALPATH, REMOVE, STAT, STATUS,
    VERSION, WRITE,
};
use super::*;
use sha2::{Digest, Sha256};
use std::os::unix::fs::OpenOptionsExt;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::{io::Read as _, os::unix::fs::FileExt};
use tokio::io::DuplexStream;

#[test]
fn edit_operations_require_an_absolute_file_path_and_canonical_digest() {
    assert!(safe_edit_path("/etc/example.conf"));
    for path in [
        "",
        "/",
        "example.conf",
        "/./config",
        "/../config",
        "/dir//config",
        "/config/",
    ] {
        assert!(!safe_edit_path(path), "accepted {path:?}");
    }
    assert_eq!(parse_digest(&"ab".repeat(32)), Ok([0xab; 32]));
    assert_eq!(parse_digest(&"AB".repeat(32)), Err(Error::Invalid));
    assert_eq!(parse_digest(&"ab".repeat(31)), Err(Error::Invalid));
}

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
        "fastshell-edit-test-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .unwrap();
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

    async fn exchange(
        &mut self,
        request_kind: u8,
        reply_kind: u8,
        encode: impl FnOnce(&mut Vec<u8>),
    ) -> Vec<u8> {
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
        })
        .await
    }

    async fn attrs(
        &mut self,
        kind: u8,
        name: &[u8],
        size: Option<u64>,
        owner: (u32, u32),
        mode: u32,
    ) {
        let request = self
            .exchange(kind, ATTRS, |p| {
                u32_field(p, 0xe | u32::from(size.is_some()));
                if let Some(size) = size {
                    p.extend_from_slice(&size.to_be_bytes());
                }
                u32_field(p, owner.0);
                u32_field(p, owner.1);
                u32_field(p, mode);
                u32_field(p, 0);
                u32_field(p, 1);
            })
            .await;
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
    for (size, data_len) in [
        (Some(prefix + 23), prefix + 23),
        (None, prefix + 23),
        (Some(5), 5),
    ] {
        let (stream, peer) = tokio::io::duplex(1024);
        let file = private_file();
        let mut progress = Vec::new();
        let mut report = |copied, total| progress.push((copied, total));
        let mut published = false;
        let data: Vec<_> = (0..data_len).map(|i| (i % 251) as u8).collect();
        let fixture = async {
            let mut server = Fixture::connect(peer).await;
            let size = size.map(|size| size as u64);
            server
                .attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
            assert_eq!(server.open(ORIGINAL, FXF_READ).await, TARGET.as_bytes());
            server
                .attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
            let first = data_len.min(CHUNK - 9); // A short DATA response must not advance by the request size.
            server.read(0, CHUNK, &data[..first]).await;
            if data_len > prefix {
                server
                    .read(first, CHUNK, &data[first..first + CHUNK])
                    .await;
                server
                    .read(first + CHUNK, 9, &data[first + CHUNK..prefix])
                    .await;
            } else {
                server.read(first, CHUNK, b"").await;
            }
            server.close(ORIGINAL).await; // No further READ once the prefix is complete.
        };
        let (result, ()) = tokio::join!(
            run(
                stream,
                10,
                TARGET.to_owned(),
                String::new(),
                Some(file.try_clone().unwrap()),
                &mut report,
                &mut published,
            ),
            fixture
        );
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
enum EditCase {
    Publish,
    AlreadyApplied,
    Conflict,
    Grew,
}

async fn check_edit(case: EditCase) {
    let (stream, peer) = tokio::io::duplex(1024);
    let draft = vec![b'd'; CHUNK * 80 + 17];
    let original = vec![b'o'; draft.len() - 10];
    let draft_file = private_file();
    draft_file.write_all_at(&draft, 0).unwrap();
    let digest = Sha256::digest(&original)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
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
        server
            .attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        assert_eq!(server.open(ORIGINAL, FXF_WRITE).await, TARGET.as_bytes());
        server
            .attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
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
        server
            .attrs(FSTAT, STAGED, draft_size, STAGED_OWNER, STAGED_MODE)
            .await;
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
        server
            .attrs(FSTAT, STAGED, draft_size, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        server.close(STAGED).await;

        server
            .attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        server
            .attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        assert_eq!(server.open(ORIGINAL, FXF_READ).await, TARGET.as_bytes());
        server
            .attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        for (index, chunk) in current.chunks(CHUNK).enumerate() {
            server.read(index * CHUNK, chunk.len(), chunk).await;
        }
        let grew = matches!(case, EditCase::Grew);
        server.read(current.len(), 1, if grew { b"X" } else { b"" }).await;
        if !grew {
            server
                .attrs(FSTAT, ORIGINAL, size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
        }
        server.close(ORIGINAL).await;
        if !grew {
            server
                .attrs(LSTAT, TARGET.as_bytes(), size, ORIGINAL_OWNER, ORIGINAL_MODE)
                .await;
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
    let (result, ()) = tokio::join!(
        run(
            stream,
            11,
            TARGET.to_owned(),
            digest,
            Some(draft_file),
            &mut progress,
            &mut published,
        ),
        fixture
    );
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
        fx.attrs(LSTAT, link.as_bytes(), Some(34), ORIGINAL_OWNER, 0o120777)
            .await;
        fx.attrs(
            STAT,
            link.as_bytes(),
            Some(4),
            ORIGINAL_OWNER,
            ORIGINAL_MODE,
        )
        .await;
        assert_eq!(fx.open(ORIGINAL, FXF_READ).await, link.as_bytes());
        fx.attrs(FSTAT, ORIGINAL, Some(4), ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.read(0, CHUNK, b"conf").await;
        fx.read(4, CHUNK, b"").await;
        fx.close(ORIGINAL).await;
    };
    let (res, ()) = tokio::join!(
        run(
            stream,
            10,
            link.into(),
            String::new(),
            Some(out),
            &mut report,
            &mut published
        ),
        server_task
    );
    assert_eq!(res, Ok(Vec::new()));

    // Edit (op == 11) resolves REALPATH and stages/posix-renames on the real file, keeping the symlink intact
    let (stream, peer) = tokio::io::duplex(1024);
    let draft = b"server { listen 443; }";
    let orig = b"server { listen 80; }";
    let draft_file = private_file();
    draft_file.write_all_at(draft, 0).unwrap();
    let digest: String = Sha256::digest(orig)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let mut published = false;
    let server_task = async {
        let mut fx = Fixture::connect(peer).await;
        let sz = Some(orig.len() as u64);
        let dsz = Some(draft.len() as u64);
        fx.attrs(LSTAT, link.as_bytes(), Some(34), ORIGINAL_OWNER, 0o120777)
            .await;
        fx.attrs(STAT, link.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        let req = fx
            .exchange(REALPATH, NAME, |p| {
                u32_field(p, 1);
                string(p, real.as_bytes());
                string(p, b"");
                u32_field(p, 0);
            })
            .await;
        Fixture::assert_name(&req, link.as_bytes());
        fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        assert_eq!(fx.open(ORIGINAL, FXF_WRITE).await, real.as_bytes());
        fx.attrs(FSTAT, ORIGINAL, sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.close(ORIGINAL).await;
        let temp = fx.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
        assert!(temp.starts_with(b"/etc/nginx/sites-available/.fastshell-edit-"));
        fx.status(WRITE, FX_OK).await;
        fx.attrs(FSTAT, STAGED, dsz, STAGED_OWNER, STAGED_MODE)
            .await;
        fx.status(FSETSTAT, FX_OK).await;
        fx.status(FSETSTAT, FX_OK).await;
        fx.attrs(FSTAT, STAGED, dsz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.close(STAGED).await;
        fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        assert_eq!(fx.open(ORIGINAL, FXF_READ).await, real.as_bytes());
        fx.attrs(FSTAT, ORIGINAL, sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.read(0, orig.len(), orig).await;
        fx.read(orig.len(), 1, b"").await;
        fx.attrs(FSTAT, ORIGINAL, sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.close(ORIGINAL).await;
        fx.attrs(LSTAT, real.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        fx.attrs(STAT, link.as_bytes(), sz, ORIGINAL_OWNER, ORIGINAL_MODE)
            .await;
        let req = fx.status(EXTENDED, FX_OK).await;
        let mut r = Reader::new(&req);
        assert_eq!(
            (r.string().unwrap(), r.string().unwrap(), r.string().unwrap()),
            (POSIX_RENAME, temp.as_slice(), real.as_bytes())
        );
    };
    let (res, ()) = tokio::join!(
        run(
            stream,
            11,
            link.into(),
            digest,
            Some(draft_file),
            &mut report,
            &mut published
        ),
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
            fx.attrs(
                LSTAT,
                expected_path.as_bytes(),
                Some(12),
                ORIGINAL_OWNER,
                initial_mode,
            )
            .await;
            let req = fx.status(SETSTAT, FX_OK).await;
            let mut r = Reader::new(&req);
            assert_eq!(r.string().unwrap(), expected_path.as_bytes());
            assert_eq!(r.u32().unwrap(), 0x0000_0004);
            assert_eq!(r.u32().unwrap(), expected_bits);
            r.finish().unwrap();
        };
        let (res, ()) = tokio::join!(
            run(
                stream,
                18,
                target.into(),
                octal.into(),
                None,
                &mut report,
                &mut published
            ),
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
        run(
            stream,
            18,
            "/tmp/sym-dir/".into(),
            "0755".into(),
            None,
            &mut report,
            &mut published
        ),
        server_task
    );
    assert_eq!(res, Err(8));

    // 3. Invalid octal strings fail immediately without touching SFTP
    for bad in ["", "75", "888", "17777", "-755"] {
        let (stream, _peer) = tokio::io::duplex(64);
        let mut report = |_, _| {};
        let mut published = false;
        assert_eq!(
            run(
                stream,
                18,
                "/tmp/a".into(),
                bad.into(),
                None,
                &mut report,
                &mut published
            )
            .await,
            Err(5)
        );
    }
}
