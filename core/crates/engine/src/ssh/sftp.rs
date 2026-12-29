//! Minimal SFTP v3 client on an already-confirmed subsystem.
//! Single-file transfers may pipeline a fixed window of chunk requests. The parent
//! decides the deadline/cancellation. Paged browse retains an open directory handle.
//! Mutations return no payload; a lost mutation reply leaves its
//! outcome unknown. An interrupted upload, copy, or edit may leave a remote temporary name.

mod directory;
#[cfg(test)]
mod tests;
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
            Self::LocalIo
                | Self::Conflict
                | Self::EditConflict
                | Self::SourceChanged
                | Self::Refused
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
            "fresh-v1" => {
                client
                    .download_checked(&path, file, None, false, report)
                    .await?
            }
            mode => {
                let (kind, digest) = mode.split_once(':').ok_or(Error::Invalid)?;
                let resume = match kind {
                    "download-v1" => false,
                    "resume-v1" => true,
                    _ => return Err(Error::Invalid),
                };
                client
                    .download_checked(&path, file, Some(parse_digest(digest)?), resume, report)
                    .await?;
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
            || matches!(
                c,
                '\u{061c}'
                    | '\u{200e}'..='\u{200f}'
                    | '\u{2028}'..='\u{202e}'
                    | '\u{2066}'..='\u{2069}'
            )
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
