use super::{
    private_file, run, string, CHUNK, Client, EXTENDED, FSTAT, FXF_CREAT, FXF_EXCL, FXF_READ,
    FXF_WRITE, FX_FAILURE, FX_OK, Fixture, INIT, LSTAT, ORIGINAL, ORIGINAL_MODE, ORIGINAL_OWNER,
    POSIX_RENAME, REMOVE, Reader, STAGED, STAGED_MODE, STAGED_OWNER, VERSION, WRITE,
};
use crate::ssh::sftp::wire::{HARDLINK, RENAME};
use std::{io::Read as _, os::unix::fs::FileExt};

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
        run(
            stream,
            5,
            "/upload/app.bin".into(),
            String::new(),
            Some(file.try_clone().unwrap()),
            &mut report,
            &mut published
        ),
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
        for ext in [HARDLINK, POSIX_RENAME] {
            string(&mut ver, ext);
            string(&mut ver, b"1");
        }
        srv.send(&ver).await.unwrap();
        let mut fx = Fixture(srv);
        let temp = fx.open(STAGED, FXF_WRITE | FXF_CREAT | FXF_EXCL).await;
        fx.status(WRITE, FX_OK).await;
        fx.attrs(
            FSTAT,
            STAGED,
            Some(payload.len() as u64),
            STAGED_OWNER,
            STAGED_MODE,
        )
        .await;
        fx.close(STAGED).await;
        fx.attrs(
            LSTAT,
            &temp,
            Some(payload.len() as u64),
            STAGED_OWNER,
            STAGED_MODE,
        )
        .await;
        assert_eq!(
            Reader::new(&fx.status(EXTENDED, FX_FAILURE).await)
                .string()
                .unwrap(),
            HARDLINK
        );
        Fixture::assert_name(&fx.status(LSTAT, 2).await, b"/mnt/fat/app.bin");
        let req = fx.status(EXTENDED, FX_OK).await;
        let mut r = Reader::new(&req);
        assert_eq!(
            (r.string().unwrap(), r.string().unwrap(), r.string().unwrap()),
            (POSIX_RENAME, temp.as_slice(), b"/mnt/fat/app.bin".as_slice())
        );
    };
    let (res, ()) = tokio::join!(
        run(
            stream,
            5,
            "/mnt/fat/app.bin".into(),
            "pipeline-v1".into(),
            Some(file.try_clone().unwrap()),
            &mut report,
            &mut published
        ),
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
        fx.attrs(
            LSTAT,
            b"/upload/app.bin",
            Some(3),
            ORIGINAL_OWNER,
            ORIGINAL_MODE,
        )
        .await;
        Fixture::assert_name(&fx.status(REMOVE, FX_OK).await, b"/upload/app.bin");
        let req = fx.status(RENAME, FX_OK).await;
        let mut r = Reader::new(&req);
        assert_eq!(
            (r.string().unwrap(), r.string().unwrap()),
            (temp.as_slice(), b"/upload/app.bin".as_slice())
        );
    };
    let (res, ()) = tokio::join!(
        run(
            stream,
            5,
            "/upload/app.bin".into(),
            "overwrite-v1".into(),
            Some(file),
            &mut report,
            &mut published
        ),
        server_task
    );
    assert!(res.is_ok() && published);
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
        fx.attrs(
            LSTAT,
            target.as_bytes(),
            Some(total_len as u64),
            ORIGINAL_OWNER,
            ORIGINAL_MODE,
        )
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
    assert_eq!(
        progress.first(),
        Some(&(resumed_offset as u64, Some(total_len as u64)))
    );
    assert_eq!(
        progress.last(),
        Some(&(total_len as u64, Some(total_len as u64)))
    );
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

        fx.attrs(
            FSTAT,
            ORIGINAL,
            Some(total_len as u64),
            STAGED_OWNER,
            STAGED_MODE,
        )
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
    assert_eq!(
        progress.first(),
        Some(&(staged_offset as u64, Some(total_len as u64)))
    );
    assert_eq!(
        progress.last(),
        Some(&(total_len as u64, Some(total_len as u64)))
    );
}
