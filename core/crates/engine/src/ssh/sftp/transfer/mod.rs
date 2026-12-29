//! Streaming downloads and staged upload, copy, and edit transactions.

mod upload_edit;

use super::wire::{Attrs, FXF_READ, FX_UNSUPPORTED, WINDOW};
use super::{local, Client, Error, Result};
use sha2::{Digest, Sha256};
#[cfg(windows)]
use std::io::ErrorKind;
#[cfg(unix)]
use std::io::Read as _;
#[cfg(unix)]
use std::os::unix::fs::FileExt;
#[cfg(windows)]
use std::os::windows::fs::FileExt as WinFileExt;
use std::{fs::File, io, sync::Arc, time::Duration};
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
                    Some(size) => self.read_window(&handle, copied, size, &mut parallel).await?,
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
