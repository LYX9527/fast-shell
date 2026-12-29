//! Streaming downloads and staged upload, copy, and edit transactions.

use super::wire::{Attrs, FXF_CREAT, FXF_EXCL, FXF_READ, FXF_WRITE, FX_UNSUPPORTED, WINDOW};
use super::{checked_spelling, local, safe_edit_path, safe_file_path, Client, Error, Result, MAX_PATH};
use sha2::{Digest, Sha256};
#[cfg(unix)]
use std::os::unix::fs::{FileExt, MetadataExt};
#[cfg(windows)]
use std::os::windows::fs::FileExt as WinFileExt;
use std::{
    fs::{File, Metadata},
    io::{self, ErrorKind},
    sync::Arc,
    time::Duration,
};
#[cfg(unix)]
use std::io::Read as _;
use tokio::{
    io::{AsyncRead, AsyncWrite},
    time::Instant,
};

pub(super) const SNIFF_PREFIX: u64 = 64 * 1024;
pub(super) const RESUME_VERIFY_TAIL: u64 = 64 * 1024;
pub(super) const CHUNK: usize = 32 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct UploadOptions {
    pub(super) parallel: bool,
    pub(super) overwrite: bool,
    pub(super) resume: bool,
    pub(super) stage_token: Option<String>,
}

fn valid_stage_token(token: &str) -> bool {
    token.len() == 32
        && token
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

pub(super) fn parse_upload_options(other: &str) -> Option<UploadOptions> {
    let (mode, token) = match other.split_once(':') {
        Some((m, t)) => {
            if !valid_stage_token(t) {
                return None;
            }
            (m, Some(t.to_owned()))
        }
        None => (other, None),
    };
    let (parallel, overwrite, resume, allows_token) = match mode {
        "" => (false, false, false, false),
        "pipeline-v1" => (true, false, false, false),
        "overwrite-v1" => (false, true, false, false),
        "pipeline-overwrite-v1" => (true, true, false, false),
        "stage-v1" => (false, false, false, true),
        "pipeline-stage-v1" => (true, false, false, true),
        "stage-overwrite-v1" => (false, true, false, true),
        "pipeline-stage-overwrite-v1" => (true, true, false, true),
        "resume-v1" => (false, false, true, true),
        "pipeline-resume-v1" => (true, false, true, true),
        "resume-overwrite-v1" => (false, true, true, true),
        "pipeline-resume-overwrite-v1" => (true, true, true, true),
        _ => return None,
    };
    if token.is_some() && !allows_token {
        return None;
    }
    if matches!(
        mode,
        "stage-v1" | "pipeline-stage-v1" | "stage-overwrite-v1" | "pipeline-stage-overwrite-v1"
    ) && token.is_none()
    {
        return None;
    }
    Some(UploadOptions {
        parallel,
        overwrite,
        resume,
        stage_token: token,
    })
}

pub(super) type Report<'a> = &'a mut (dyn FnMut(u64, Option<u64>) + Send);

#[cfg(unix)]
fn file_read_at(file: &File, buf: &mut [u8], offset: u64) -> io::Result<usize> {
    file.read_at(buf, offset)
}

#[cfg(windows)]
fn file_read_at(file: &File, buf: &mut [u8], offset: u64) -> io::Result<usize> {
    file.seek_read(buf, offset)
}

#[cfg(unix)]
fn file_read_exact_at(file: &File, buf: &mut [u8], offset: u64) -> io::Result<()> {
    file.read_exact_at(buf, offset)
}

#[cfg(windows)]
fn file_read_exact_at(file: &File, mut buf: &mut [u8], mut offset: u64) -> io::Result<()> {
    while !buf.is_empty() {
        match file.seek_read(buf, offset) {
            Ok(0) => return Err(io::Error::from(ErrorKind::UnexpectedEof)),
            Ok(n) => {
                buf = &mut buf[n..];
                offset += n as u64;
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(unix)]
fn file_write_all_at(file: &File, buf: &[u8], offset: u64) -> io::Result<()> {
    file.write_all_at(buf, offset)
}

#[cfg(windows)]
fn file_write_all_at(file: &File, mut buf: &[u8], mut offset: u64) -> io::Result<()> {
    while !buf.is_empty() {
        match file.seek_write(buf, offset) {
            Ok(0) => return Err(io::Error::from(ErrorKind::WriteZero)),
            Ok(n) => {
                buf = &buf[n..];
                offset += n as u64;
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(unix)]
fn os_random_u128() -> io::Result<u128> {
    let mut random = [0u8; 16];
    File::open("/dev/urandom")?.read_exact(&mut random)?;
    Ok(u128::from_be_bytes(random))
}

#[cfg(windows)]
fn os_random_u128() -> io::Result<u128> {
    #[link(name = "bcrypt")]
    extern "system" {
        fn BCryptGenRandom(
            h_algorithm: *mut core::ffi::c_void,
            pb_buffer: *mut u8,
            cb_buffer: u32,
            dw_flags: u32,
        ) -> i32;
    }
    const BCRYPT_USE_SYSTEM_PREFERRED_RNG: u32 = 0x0000_0002;
    let mut random = [0u8; 16];
    // SAFETY: fills stack buffer using Windows system CSPRNG.
    let status = unsafe {
        BCryptGenRandom(
            core::ptr::null_mut(),
            random.as_mut_ptr(),
            random.len() as u32,
            BCRYPT_USE_SYSTEM_PREFERRED_RNG,
        )
    };
    if status != 0 {
        return Err(io::Error::other("BCryptGenRandom failed"));
    }
    Ok(u128::from_be_bytes(random))
}

struct Progress<'a> {
    report: Report<'a>,
    total: Option<u64>,
    last: Instant,
}

impl<'a> Progress<'a> {
    fn new(report: Report<'a>, total: Option<u64>) -> Self {
        Self::starting_at(report, 0, total)
    }

    fn starting_at(report: Report<'a>, offset: u64, total: Option<u64>) -> Self {
        report(offset, total);
        Self {
            report,
            total,
            last: Instant::now(),
        }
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

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
    async fn regular_attrs(&mut self, handle: &[u8]) -> Result<Attrs> {
        let attrs = self.fstat(handle).await?;
        attrs.require(b'f')?;
        Ok(attrs)
    }

    pub(super) async fn download(
        &mut self,
        path: &str,
        file: File,
        report: Report<'_>,
        prefix: Option<u64>,
    ) -> Result<()> {
        let handle = self.open_read(path).await?;
        let result = self.download_body(&handle, file, report, prefix).await;
        let file = self.close_after(&handle, result).await?;
        local(move || file.sync_all()).await
    }

    async fn download_body(
        &mut self,
        handle: &[u8],
        mut file: File,
        report: Report<'_>,
        prefix: Option<u64>,
    ) -> Result<File> {
        let attrs = self.regular_attrs(handle).await?;
        let total = attrs.size.map(|size| size.min(prefix.unwrap_or(size)));
        let mut progress = Progress::new(report, total);
        let mut offset = 0u64;
        loop {
            let count = prefix.map_or(CHUNK, |end| (end - offset).min(CHUNK as u64) as usize);
            if count == 0 {
                break;
            }
            let Some(chunk) = self.read_chunk(handle, offset, count).await? else {
                break;
            };
            let next = offset
                .checked_add(chunk.len() as u64)
                .ok_or(Error::Invalid)?;
            file = local(move || {
                file_write_all_at(&file, &chunk, offset)?;
                Ok(file)
            })
            .await?;
            offset = next;
            progress.copied(offset);
        }
        progress.eof(offset);
        Ok(file)
    }

    pub(super) async fn download_snapshot(&mut self, path: &str) -> Result<Vec<u8>> {
        let attrs = self.stat_regular(path).await?;
        // Empty response permits only a fresh transfer. Never resume a source
        // whose identity cannot be reconstructed from complete v3 attributes.
        Ok(snapshot(path, &attrs).map_or_else(Vec::new, |id| id.to_vec()))
    }

    pub(super) async fn download_checked(
        &mut self,
        path: &str,
        file: File,
        expected: Option<[u8; 32]>,
        resume: bool,
        report: Report<'_>,
    ) -> Result<()> {
        let original = self.stat_regular(path).await?;
        if let Some(expected) = expected {
            if snapshot(path, &original) != Some(expected) {
                return Err(Error::SourceChanged);
            }
        }
        let size = original.size;
        if size.is_some_and(|size| i64::try_from(size).is_err()) {
            return Err(Error::Refused);
        }
        let file = Arc::new(file);
        let offset = local({
            let file = file.clone();
            move || Ok(file.metadata()?.len())
        })
        .await?;
        if resume != (offset > 0)
            || (resume && (expected.is_none() || size.is_none_or(|size| offset > size)))
        {
            return Err(Error::SourceChanged);
        }
        let handle = self.open(path, FXF_READ, None).await?;
        let result = async {
            if self.fstat(&handle).await? != original {
                return Err(Error::SourceChanged);
            }
            let mut parallel = true;
            // O(1) tail verification: verify only the trailing min(offset, 64 KiB) window
            // against local storage rather than re-pulling 0..offset across the network.
            let mut verified = offset.saturating_sub(RESUME_VERIFY_TAIL);
            while verified < offset {
                let data = self
                    .read_window(&handle, verified, offset, &mut parallel)
                    .await?;
                let file = file.clone();
                let length = data.len() as u64;
                let matches = local(move || {
                    let mut retained = vec![0; data.len()];
                    file_read_exact_at(&file, &mut retained, verified)?;
                    Ok(data == retained)
                })
                .await?;
                if !matches {
                    return Err(Error::SourceChanged);
                }
                verified += length;
            }
            let mut progress = Progress::starting_at(report, offset, size);
            let mut copied = offset;
            loop {
                let data = match size {
                    Some(size) if copied == size => break,
                    Some(size) => {
                        self.read_window(&handle, copied, size, &mut parallel)
                            .await?
                    }
                    None => match self.read_chunk(&handle, copied, CHUNK).await? {
                        Some(data) => data,
                        None => break,
                    },
                };
                let next = copied
                    .checked_add(data.len() as u64)
                    .filter(|&end| i64::try_from(end).is_ok())
                    .ok_or(Error::Refused)?;
                // Write only contiguous windows. This bounded positional write must
                // finish before cancellation can release the lane or hand off the FD.
                // spawn_blocking jobs can outlive their cancelled caller.
                let write = || file_write_all_at(&file, &data, copied);
                let result = match tokio::runtime::Handle::current().runtime_flavor() {
                    tokio::runtime::RuntimeFlavor::MultiThread => {
                        tokio::task::block_in_place(write)
                    }
                    _ => write(),
                };
                result.map_err(|_| Error::LocalIo)?;
                copied = next;
                progress.copied(copied);
            }
            if (size.is_some() && self.read_chunk(&handle, copied, 1).await?.is_some())
                || self.fstat(&handle).await? != original
            {
                return Err(Error::SourceChanged);
            }
            Ok((progress, copied))
        }
        .await;
        let (mut progress, copied) = self.close_after(&handle, result).await?;
        if self.stat_regular(path).await? != original {
            return Err(Error::SourceChanged);
        }
        let actual = local(move || {
            file.sync_all()?;
            Ok(file.metadata()?.len())
        })
        .await?;
        if actual != copied {
            return Err(Error::SourceChanged);
        }
        progress.eof(copied);
        Ok(())
    }

    async fn read_window(
        &mut self,
        handle: &[u8],
        start: u64,
        end: u64,
        parallel: &mut bool,
    ) -> Result<Vec<u8>> {
        let mut ranges = Vec::with_capacity(WINDOW);
        let mut offset = start;
        for _ in 0..if *parallel { WINDOW } else { 1 } {
            if offset == end {
                break;
            }
            let count = (end - offset).min(CHUNK as u64) as usize;
            ranges.push((offset, count));
            offset += count as u64;
        }
        let chunks = if ranges.len() > 1 {
            let replies = self.read_batch(handle, &ranges).await?;
            let fallback = needs_serial(&replies)?;
            if replies.iter().any(|reply| matches!(reply, Ok(None))) {
                return Err(Error::SourceChanged);
            }
            if fallback {
                *parallel = false;
                ranges.truncate(1);
                vec![None]
            } else {
                replies.into_iter().collect::<Result<Vec<_>>>()?
            }
        } else {
            vec![None]
        };
        let mut result = Vec::with_capacity(ranges.iter().map(|&(_, count)| count).sum());
        for ((offset, count), chunk) in ranges.into_iter().zip(chunks) {
            let start = result.len();
            result.extend(chunk.unwrap_or_default());
            while result.len() - start < count {
                let done = result.len() - start;
                let data = self
                    .read_chunk(handle, offset + done as u64, count - done)
                    .await?
                    .ok_or(Error::SourceChanged)?;
                result.extend(data);
            }
        }
        Ok(result)
    }

    async fn open_staging(&mut self, dest: &str, label: &'static str) -> Result<(String, Vec<u8>)> {
        let split = dest.rfind('/').map_or(0, |i| i + 1);
        let (prefix, _) = dest.split_at(split);
        let random = local(os_random_u128).await?;
        let temp = format!("{prefix}.fastshell-{label}-{random:032x}");
        if temp.len() > MAX_PATH || temp == dest {
            return Err(Error::Invalid);
        }

        // Only unlink an acknowledged exclusively created name. Never clean up
        // an OPEN that failed or whose reply was lost, nor the final pathname.
        let handle = self
            .open(&temp, FXF_WRITE | FXF_CREAT | FXF_EXCL, Some(0o600))
            .await?;
        Ok((temp, handle))
    }

    async fn finish_staging(
        &mut self,
        temp: &str,
        dest: &str,
        result: Result<()>,
        published: &mut bool,
        overwrite: bool,
    ) -> Result<()> {
        if let Err(err) = result {
            if err.can_continue() {
                let _ = self.remove(temp).await;
            }
            return Err(err);
        }
        self.publish_staged(temp, dest, published, overwrite).await
    }

    pub(super) async fn upload_with_options(
        &mut self,
        dest: &str,
        file: File,
        report: Report<'_>,
        published: &mut bool,
        opts: UploadOptions,
    ) -> Result<()> {
        if !opts.resume && opts.stage_token.is_none() {
            return self
                .upload(dest, file, report, published, opts.parallel, opts.overwrite)
                .await;
        }
        if !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        let (original, file) = local(move || Ok((file.metadata()?, file))).await?;
        let local_size = original.len();
        let split = dest.rfind('/').map_or(0, |i| i + 1);
        let (prefix, _) = dest.split_at(split);
        let temp = if let Some(tok) = &opts.stage_token {
            format!("{prefix}.fastshell-upload-{tok}")
        } else {
            let det = deterministic_upload_token(dest, &original);
            format!("{prefix}.fastshell-upres-{det}")
        };
        if temp.len() > MAX_PATH || temp == dest {
            return Err(Error::Invalid);
        }

        let (handle, resume_offset) = if opts.resume {
            match self.lstat(&temp).await {
                Ok(attrs) if attrs.kind() == b'f' => {
                    let remote_size = attrs.size.ok_or(Error::SourceChanged)?;
                    if remote_size > local_size {
                        let _ = self.remove(&temp).await;
                        return Err(Error::SourceChanged);
                    }
                    let handle = self.open(&temp, FXF_READ | FXF_WRITE, None).await?;
                    let verify_res = async {
                        if self.fstat(&handle).await? != attrs {
                            return Err(Error::SourceChanged);
                        }
                        if remote_size > 0 {
                            let mut parallel_read = true;
                            let mut verified = remote_size.saturating_sub(RESUME_VERIFY_TAIL);
                            let file_arc = Arc::new(file.try_clone().map_err(|_| Error::LocalIo)?);
                            while verified < remote_size {
                                let data = self
                                    .read_window(&handle, verified, remote_size, &mut parallel_read)
                                    .await?;
                                let length = data.len() as u64;
                                let f = file_arc.clone();
                                let matches = local(move || {
                                    let mut local_slice = vec![0; data.len()];
                                    file_read_exact_at(&f, &mut local_slice, verified)?;
                                    Ok(data == local_slice)
                                })
                                .await?;
                                if !matches {
                                    return Err(Error::SourceChanged);
                                }
                                verified += length;
                            }
                        }
                        Ok(())
                    }
                    .await;
                    if let Err(err) = verify_res {
                        let _ = self.close_after(&handle, Err::<(), _>(err)).await;
                        if err.can_continue() {
                            let _ = self.remove(&temp).await;
                        }
                        return Err(err);
                    }
                    (handle, remote_size)
                }
                Ok(_) => return Err(Error::Refused),
                Err(Error::Status(2 | 10)) => {
                    let handle = self
                        .open(&temp, FXF_WRITE | FXF_CREAT | FXF_EXCL, Some(0o600))
                        .await?;
                    (handle, 0)
                }
                Err(err) => return Err(err),
            }
        } else {
            let _ = self.remove(&temp).await;
            let handle = self
                .open(&temp, FXF_WRITE | FXF_CREAT | FXF_EXCL, Some(0o600))
                .await?;
            (handle, 0)
        };

        let result = if opts.parallel {
            self.upload_pipelined_from(&handle, file, resume_offset, report)
                .await
                .map(Some)
        } else {
            self.upload_body_from(&handle, file, resume_offset, report, None)
                .await
                .map(|_| None)
        };
        let result = match self.close_after(&handle, result).await {
            Ok(Some(staged)) => match self.lstat(&temp).await {
                Ok(current) if current == staged => Ok(()),
                Ok(_) => Err(Error::SourceChanged),
                Err(err) => Err(err),
            },
            Ok(None) => Ok(()),
            Err(err) => Err(err),
        };
        if let Err(err) = result {
            // Preserve staged partial bytes on transient transport errors so a later resume
            // call can continue from the last flushed chunk; clean up only on terminal source
            // mismatch or server refusal.
            if matches!(err, Error::SourceChanged | Error::Refused | Error::Conflict) {
                let _ = self.remove(&temp).await;
            }
            return Err(err);
        }
        self.publish_staged(&temp, dest, published, opts.overwrite)
            .await
    }

    pub(super) async fn upload(
        &mut self,
        dest: &str,
        file: File,
        report: Report<'_>,
        published: &mut bool,
        parallel: bool,
        overwrite: bool,
    ) -> Result<()> {
        if !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        let (temp, handle) = self.open_staging(dest, "upload").await?;
        let result = if parallel {
            self.upload_pipelined(&handle, file, report).await.map(Some)
        } else {
            self.upload_body(&handle, file, report, None)
                .await
                .map(|_| None)
        };
        let result = match self.close_after(&handle, result).await {
            Ok(Some(staged)) => match self.lstat(&temp).await {
                Ok(current) if current == staged => Ok(()),
                Ok(_) => Err(Error::SourceChanged),
                Err(err) => Err(err),
            },
            Ok(None) => Ok(()),
            Err(err) => Err(err),
        };
        self.finish_staging(&temp, dest, result, published, overwrite)
            .await
    }

    async fn upload_pipelined(
        &mut self,
        handle: &[u8],
        file: File,
        report: Report<'_>,
    ) -> Result<Attrs> {
        self.upload_pipelined_from(handle, file, 0, report).await
    }

    async fn upload_pipelined_from(
        &mut self,
        handle: &[u8],
        file: File,
        start_offset: u64,
        report: Report<'_>,
    ) -> Result<Attrs> {
        let (original, mut file) = local(move || Ok((file.metadata()?, file))).await?;
        let size = original.len();
        if start_offset > size {
            return Err(Error::SourceChanged);
        }
        let mut progress = Progress::starting_at(report, start_offset, Some(size));
        let mut parallel = true;
        let mut offset = start_offset;
        let mut data = Vec::new();
        while offset < size {
            let count =
                (size - offset).min((CHUNK * if parallel { WINDOW } else { 1 }) as u64) as usize;
            let read;
            (file, data, read) = local(move || {
                data.resize(count, 0);
                let result = file_read_exact_at(&file, &mut data, offset);
                Ok((file, data, result))
            })
            .await?;
            match read {
                Ok(()) => {}
                Err(err) if err.kind() == ErrorKind::UnexpectedEof => {
                    return Err(Error::SourceChanged)
                }
                Err(_) => return Err(Error::LocalIo),
            }
            if parallel && data.len() > CHUNK {
                let replies = self.write_batch(handle, offset, &data, CHUNK).await?;
                parallel = !needs_serial(&replies)?;
                // Only explicit unsupported statuses qualify. Drain every reply,
                // then rewrite the same offsets/bytes into the unpublished stage.
                if parallel {
                    offset += data.len() as u64;
                    progress.copied(offset);
                    continue;
                }
            }
            for chunk in data.chunks(CHUNK) {
                self.write_chunk(handle, offset, chunk).await?;
                offset += chunk.len() as u64;
                progress.copied(offset);
            }
        }
        let staged = self.regular_attrs(handle).await?;
        let current = local(move || file.metadata()).await?;
        if !same_local_source(&original, &current) {
            return Err(Error::SourceChanged);
        }
        if staged.size != Some(size) {
            return Err(Error::Refused);
        }
        progress.eof(size);
        Ok(staged)
    }

    pub(super) async fn replace_edited(
        &mut self,
        path: &str,
        expected: [u8; 32],
        file: File,
        report: Report<'_>,
        published: &mut bool,
    ) -> Result<()> {
        if !self.supports_posix_rename() {
            return Err(Error::Refused);
        }
        let initial = self.lstat(path).await?;
        let resolved_buf;
        let (target_path, original) = match initial.kind() {
            b'f' => (path, initial),
            b'l' => {
                let stat_attrs = self.stat(path).await?;
                stat_attrs.require(b'f')?;
                resolved_buf = self.canonical_path(path).await?;
                if !safe_edit_path(&resolved_buf) {
                    return Err(Error::Refused);
                }
                let real_attrs = self.lstat(&resolved_buf).await?;
                real_attrs.require(b'f')?;
                if real_attrs != stat_attrs {
                    return Err(Error::EditConflict);
                }
                (resolved_buf.as_str(), real_attrs)
            }
            _ => return Err(Error::Refused),
        };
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
        let target = self.open(target_path, FXF_WRITE, None).await?;
        let verified = self.regular_attrs(&target).await.and_then(|attrs| {
            if attrs == original {
                Ok(())
            } else {
                Err(Error::EditConflict)
            }
        });
        self.close_after(&target, verified).await?;

        let (temp, handle) = self.open_staging(target_path, "edit").await?;
        let mut digest = Sha256::new();
        let upload = async {
            let size = self
                .upload_body(&handle, file, report, Some(&mut digest))
                .await?;
            let staged = self.regular_attrs(&handle).await?;
            if staged.owner != original.owner {
                // Set UID/GID before applying the final permissions.
                self.set_owner(&handle, uid, gid).await?;
            }
            self.set_mode(&handle, mode).await?;
            let staged = self.regular_attrs(&handle).await?;
            if staged.owner != original.owner
                || staged.mode != original.mode
                || staged.size != Some(size)
            {
                return Err(Error::Refused);
            }
            Ok(())
        }
        .await;
        let ready = self.close_after(&handle, upload).await;
        let commit = async {
            ready?;
            let current = self.hash_edit_target(target_path, &original, size).await?;
            if target_path != path && self.stat(path).await? != original {
                return Err(Error::EditConflict);
            }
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
            self.posix_rename(&temp, target_path).await?;
            *published = true;
            Ok(())
        }
        .await;
        if commit.as_ref().is_err_and(|err| err.can_continue()) {
            let _ = self.remove(&temp).await;
        }
        commit
    }

    async fn hash_edit_target(
        &mut self,
        path: &str,
        expected: &Attrs,
        size: u64,
    ) -> Result<[u8; 32]> {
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
                let chunk = self
                    .read_chunk(&handle, offset, count)
                    .await?
                    .ok_or(Error::EditConflict)?;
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
        }
        .await;
        let digest = self.close_after(&handle, result).await?;
        if &self.lstat(path).await? != expected {
            return Err(Error::EditConflict);
        }
        Ok(digest)
    }

    pub(super) async fn copy_file(
        &mut self,
        source: &str,
        dest: &str,
        report: Report<'_>,
        published: &mut bool,
    ) -> Result<()> {
        if !safe_file_path(source) || !safe_file_path(dest) {
            return Err(Error::Invalid);
        }
        if source == dest {
            return Err(Error::Conflict);
        }
        self.lstat(checked_spelling(source)).await?.require(b'f')?;
        let input = self.open(source, FXF_READ, None).await?;
        let target = async {
            let attrs = self.regular_attrs(&input).await?;
            let (temp, output) = self.open_staging(dest, "copy").await?;
            Ok((attrs, temp, output))
        }
        .await;
        let (attrs, temp, output) = match target {
            Ok(target) => target,
            Err(err) => return self.close_after(&input, Err(err)).await,
        };
        let result = self.copy_body(&input, &output, attrs.size, report).await;
        let result = self.close_after(&output, result).await;
        let result = self.close_after(&input, result).await;
        self.finish_staging(&temp, dest, result, published, false)
            .await
    }

    async fn copy_body(
        &mut self,
        input: &[u8],
        output: &[u8],
        total: Option<u64>,
        report: Report<'_>,
    ) -> Result<()> {
        let mut progress = Progress::new(report, total);
        let mut offset = 0u64;
        while let Some(chunk) = self.read_chunk(input, offset, CHUNK).await? {
            let next = offset
                .checked_add(chunk.len() as u64)
                .ok_or(Error::Invalid)?;
            self.write_chunk(output, offset, &chunk).await?;
            offset = next;
            progress.copied(offset);
        }
        progress.eof(offset);
        Ok(())
    }

    async fn upload_body(
        &mut self,
        handle: &[u8],
        file: File,
        report: Report<'_>,
        digest: Option<&mut Sha256>,
    ) -> Result<u64> {
        self.upload_body_from(handle, file, 0, report, digest).await
    }

    async fn upload_body_from(
        &mut self,
        handle: &[u8],
        file: File,
        start_offset: u64,
        report: Report<'_>,
        mut digest: Option<&mut Sha256>,
    ) -> Result<u64> {
        let (mut file, total) = local(move || {
            let total = file.metadata()?.len();
            Ok((file, total))
        })
        .await?;
        if start_offset > total {
            return Err(Error::SourceChanged);
        }
        let mut progress = Progress::starting_at(report, start_offset, Some(total));
        let mut buf = vec![0; CHUNK];
        let mut offset = start_offset;
        loop {
            let count;
            (file, buf, count) = local(move || loop {
                match file_read_at(&file, &mut buf, offset) {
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

fn deterministic_upload_token(dest: &str, meta: &Metadata) -> String {
    let mut hash = Sha256::new();
    hash.update(b"fastshell-upload-resume-v1\0");
    hash.update(dest.as_bytes());
    hash.update(meta.len().to_be_bytes());
    #[cfg(unix)]
    {
        hash.update(meta.mtime().to_be_bytes());
        hash.update(meta.mtime_nsec().to_be_bytes());
    }
    #[cfg(windows)]
    if let Ok(modified) = meta.modified() {
        if let Ok(dur) = modified.duration_since(std::time::UNIX_EPOCH) {
            hash.update(dur.as_secs().to_be_bytes());
            hash.update(dur.subsec_nanos().to_be_bytes());
        }
    }
    let digest = hash.finalize();
    let mut out = String::with_capacity(32);
    for byte in &digest[..16] {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

// A v3 identity describes what the server actually exposes; v3 has no inode
// or subsecond mtime. A resumed transfer additionally verifies its entire
// retained prefix rather than blindly trusting size or the pathname.
fn snapshot(path: &str, attrs: &Attrs) -> Option<[u8; 32]> {
    if attrs.kind() != b'f' {
        return None;
    }
    let size = attrs.size.filter(|&size| i64::try_from(size).is_ok())?;
    let modified = attrs.modified?;
    let (uid, gid) = attrs.owner?;
    let mut hash = Sha256::new();
    hash.update(b"fastshell-sftp-v1\0");
    hash.update(path.as_bytes());
    hash.update(size.to_be_bytes());
    hash.update(modified.to_be_bytes());
    hash.update(uid.to_be_bytes());
    hash.update(gid.to_be_bytes());
    hash.update(attrs.mode.to_be_bytes());
    Some(hash.finalize().into())
}

#[cfg(unix)]
fn same_local_source(a: &Metadata, b: &Metadata) -> bool {
    a.dev() == b.dev()
        && a.ino() == b.ino()
        && a.len() == b.len()
        && a.mode() == b.mode()
        && a.mtime() == b.mtime()
        && a.mtime_nsec() == b.mtime_nsec()
        && a.ctime() == b.ctime()
        && a.ctime_nsec() == b.ctime_nsec()
}

#[cfg(windows)]
fn same_local_source(a: &Metadata, b: &Metadata) -> bool {
    a.len() == b.len()
        && a.modified().ok() == b.modified().ok()
        && a.created().ok() == b.created().ok()
        && a.permissions().readonly() == b.permissions().readonly()
}

fn needs_serial<T>(replies: &[Result<T>]) -> Result<bool> {
    let mut unsupported = false;
    let mut error = None;
    for reply in replies {
        if let Err(err) = *reply {
            if !err.can_continue() {
                return Err(err);
            }
            if err == Error::Status(FX_UNSUPPORTED) {
                unsupported = true;
            } else {
                error.get_or_insert(err);
            }
        }
    }
    error.map_or(Ok(unsupported), Err)
}

pub(super) fn parse_digest(hex: &str) -> Result<[u8; 32]> {
    fn digit(byte: u8) -> Result<u8> {
        match byte {
            b'0'..=b'9' => Ok(byte - b'0'),
            b'a'..=b'f' => Ok(byte - b'a' + 10),
            _ => Err(Error::Invalid),
        }
    }
    if hex.len() != 64 {
        return Err(Error::Invalid);
    }
    let mut result = [0; 32];
    for (index, pair) in hex.as_bytes().chunks_exact(2).enumerate() {
        result[index] = (digit(pair[0])? << 4) | digit(pair[1])?;
    }
    Ok(result)
}
