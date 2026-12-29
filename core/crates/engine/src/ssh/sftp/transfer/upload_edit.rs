use super::{
    file_read_at, file_read_exact_at, needs_serial, os_random_u128, Progress, Report,
    UploadOptions, CHUNK, RESUME_VERIFY_TAIL,
};
use crate::ssh::sftp::wire::{Attrs, FXF_CREAT, FXF_EXCL, FXF_READ, FXF_WRITE, WINDOW};
use crate::ssh::sftp::{
    checked_spelling, local, safe_edit_path, safe_file_path, Client, Error, Result, MAX_PATH,
};
use sha2::{Digest, Sha256};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt;
use std::{
    fs::{File, Metadata},
    io::ErrorKind,
    sync::Arc,
};
use tokio::io::{AsyncRead, AsyncWrite};

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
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

    pub(in crate::ssh::sftp) async fn upload_with_options(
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

    async fn upload(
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

    pub(in crate::ssh::sftp) async fn replace_edited(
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

    pub(in crate::ssh::sftp) async fn copy_file(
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
