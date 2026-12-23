//! File offers backed by open descriptors and private, connection-local downloads.

use super::{
    codec::{basename, bounded_sum, decode_file_list, MAX_FILES},
    Kind, ResultData, RESPONSE_TIMEOUT, TRANSFER_TIMEOUT,
};
use ironrdp::cliprdr::pdu::*;
use std::{
    collections::HashSet,
    ffi::CString,
    fs::{File, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    time::Instant,
};
#[cfg(unix)]
use std::{
    ffi::{CStr, OsStr},
    os::unix::{
        ffi::OsStrExt,
        fs::{FileExt, OpenOptionsExt},
    },
};
#[cfg(windows)]
use std::os::windows::fs::FileExt as WinFileExt;

const MAX_UPLOAD_RANGE: usize = 1024 * 1024;
const DOWNLOAD_RANGE: usize = 64 * 1024;
const FILES_FORMAT: ClipboardFormatId = ClipboardFormatId(0xc0fe);
const DROP_FORMAT: ClipboardFormatId = ClipboardFormatId(0xc0fd);

struct LocalFile {
    descriptor: FileDescriptor,
    data: File,
    size: u64,
}

pub(super) struct LocalFiles(Vec<LocalFile>);

impl LocalFiles {
    pub(super) fn open(paths: Vec<PathBuf>) -> Option<Self> {
        if paths.is_empty() || paths.len() > MAX_FILES {
            return None;
        }
        let mut names = HashSet::new();
        let mut total = 0;
        let files = paths
            .iter()
            .map(|path| {
                let name = path.file_name()?.to_str()?;
                if !basename(name) || !names.insert(name.to_lowercase()) {
                    return None;
                }
                #[cfg(unix)]
                let data = OpenOptions::new()
                    .read(true)
                    .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                    .open(path)
                    .ok()?;
                #[cfg(windows)]
                let data = {
                    if std::fs::symlink_metadata(path).ok()?.file_type().is_symlink() {
                        return None;
                    }
                    OpenOptions::new().read(true).open(path).ok()?
                };
                let metadata = data.metadata().ok()?;
                if !metadata.is_file() {
                    return None;
                }
                let size = metadata.len();
                total = bounded_sum(total, size)?;
                let descriptor = FileDescriptor::new(name)
                    .with_attributes(ClipboardFileAttributes::NORMAL)
                    .with_file_size(size);
                Some(LocalFile {
                    descriptor,
                    data,
                    size,
                })
            })
            .collect::<Option<Vec<_>>>()?;
        Some(Self(files))
    }

    pub(super) fn formats() -> Vec<ClipboardFormat> {
        vec![
            ClipboardFormat::new(FILES_FORMAT).with_name(ClipboardFormatName::FILE_LIST),
            ClipboardFormat::new(DROP_FORMAT).with_name(ClipboardFormatName::PREFERRED_DROP_EFFECT),
        ]
    }

    pub(super) fn format_data(&self, format: ClipboardFormatId) -> Option<OwnedFormatDataResponse> {
        match format {
            FILES_FORMAT => FormatDataResponse::new_file_list(&PackedFileList {
                files: self.0.iter().map(|file| file.descriptor.clone()).collect(),
            })
            .ok(),
            DROP_FORMAT => Some(FormatDataResponse::new_data(1u32.to_le_bytes().to_vec())),
            _ => None,
        }
    }

    pub(super) fn file_data(
        &self,
        request: &FileContentsRequest,
    ) -> Option<OwnedFileContentsResponse> {
        if request.data_id.is_some() {
            return None;
        } // No clipboard locking capability advertised.
        let file = self.0.get(usize::try_from(request.index).ok()?)?;
        let id = request.stream_id;
        if request.flags == FileContentsFlags::SIZE {
            return Some(FileContentsResponse::new_size_response(id, file.size));
        }
        let requested = request.requested_size as usize;
        if request.flags != FileContentsFlags::RANGE || !(1..=MAX_UPLOAD_RANGE).contains(&requested)
        {
            return None;
        }
        let count = requested.min(usize::try_from(file.size.checked_sub(request.position)?).ok()?);
        let mut bytes = vec![0; count];
        #[cfg(unix)]
        file.data.read_exact_at(&mut bytes, request.position).ok()?;
        #[cfg(windows)]
        {
            let mut slice = bytes.as_mut_slice();
            let mut pos = request.position;
            while !slice.is_empty() {
                let n = file.data.seek_read(slice, pos).ok()?;
                if n == 0 {
                    return None;
                }
                slice = &mut slice[n..];
                pos += n as u64;
            }
        }
        Some(FileContentsResponse::new_data_response(id, bytes))
    }
}

pub(super) struct PrivateDirectory(PathBuf);

impl PrivateDirectory {
    #[cfg(unix)]
    fn create() -> Option<Self> {
        let template = std::env::temp_dir().join("FastShell-RDP-XXXXXX");
        let mut bytes = CString::new(template.as_os_str().as_bytes())
            .ok()?
            .into_bytes_with_nul();
        let path = unsafe { libc::mkdtemp(bytes.as_mut_ptr().cast()) };
        if path.is_null() {
            return None;
        }
        Some(Self(PathBuf::from(OsStr::from_bytes(
            unsafe { CStr::from_ptr(path) }.to_bytes(),
        ))))
    }

    #[cfg(windows)]
    fn create() -> Option<Self> {
        #[link(name = "bcrypt")]
        extern "system" {
            fn BCryptGenRandom(
                h_algorithm: *mut core::ffi::c_void,
                pb_buffer: *mut u8,
                cb_buffer: u32,
                dw_flags: u32,
            ) -> i32;
        }
        let mut rnd = [0u8; 12];
        // SAFETY: generates 96 bits of cryptographic randomness for unique private directory name.
        if unsafe { BCryptGenRandom(core::ptr::null_mut(), rnd.as_mut_ptr(), 12, 2) } != 0 {
            return None;
        }
        let mut hex = String::with_capacity(24);
        for b in rnd {
            use core::fmt::Write as _;
            let _ = write!(&mut hex, "{b:02x}");
        }
        let dir = std::env::temp_dir().join(format!("FastShell-RDP-{hex}"));
        std::fs::create_dir(&dir).ok()?;
        Some(Self(dir))
    }
}

impl Drop for PrivateDirectory {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn downloaded_file(directory: &Path, name: &str) -> Option<(File, CString)> {
    let path = directory.join(name); // Name was validated before any filesystem access.
    #[cfg(unix)]
    let (file, c_path) = {
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .ok()?;
        let c_path = CString::new(path.as_os_str().as_bytes()).ok()?;
        (file, c_path)
    };
    #[cfg(windows)]
    let (file, c_path) = {
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .ok()?;
        let c_path = CString::new(path.to_str()?).ok()?;
        (file, c_path)
    };
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        // Keep Gatekeeper's normal handling when a remotely-supplied file is later opened.
        let quarantine = b"0081;0;FastShell;";
        if unsafe {
            libc::fsetxattr(
                file.as_raw_fd(),
                c"com.apple.quarantine".as_ptr(),
                quarantine.as_ptr().cast(),
                quarantine.len(),
                0,
                0,
            )
        } != 0
        {
            return None;
        }
    }
    Some((file, c_path))
}

pub(super) struct Download {
    directory: PrivateDirectory,
    descriptors: Vec<FileDescriptor>,
    paths: Vec<CString>,
    index: usize,
    file: Option<File>,
    size: u64,
    offset: u64,
    total: u64,
    started: Instant,
    requested: Instant,
    stream: u32,
    count: u32,
}

impl Download {
    pub(super) fn start(response: &FormatDataResponse<'_>) -> Option<Self> {
        let (count, descriptors) = decode_file_list(response)?;
        let directory = PrivateDirectory::create()?;
        let now = Instant::now();
        Some(Self {
            directory,
            descriptors,
            paths: Vec::with_capacity(count),
            index: 0,
            file: None,
            size: 0,
            offset: 0,
            total: 0,
            started: now,
            requested: now,
            stream: 0,
            count: 0,
        })
    }

    pub(super) fn expired(&self) -> bool {
        self.requested.elapsed() >= RESPONSE_TIMEOUT || self.started.elapsed() >= TRANSFER_TIMEOUT
    }

    pub(super) fn stream_id(&self) -> u32 {
        self.stream
    }

    pub(super) fn request(&mut self, stream: u32) -> ClipboardPdu<'static> {
        let (flags, position, count) = if self.file.is_none() {
            (FileContentsFlags::SIZE, 0, 8)
        } else {
            (
                FileContentsFlags::RANGE,
                self.offset,
                ((self.size - self.offset) as usize).min(DOWNLOAD_RANGE) as u32,
            )
        };
        self.stream = stream;
        self.count = count;
        self.requested = Instant::now();
        ClipboardPdu::FileContentsRequest(FileContentsRequest {
            stream_id: stream,
            index: self.index as i32,
            flags,
            position,
            requested_size: count,
            data_id: None,
        })
    }

    // Return whether the entire group is complete. No partial batch is published.
    pub(super) fn receive(&mut self, response: &FileContentsResponse<'_>) -> Option<bool> {
        if response.is_error() {
            return None;
        }
        if let Some(file) = &mut self.file {
            if response.data().len() != self.count as usize {
                return None;
            }
            file.write_all(response.data()).ok()?;
            self.offset += u64::from(self.count);
        } else {
            let size = response.data_as_size().ok()?;
            let descriptor = self.descriptors.get(self.index)?;
            if descriptor
                .file_size
                .is_some_and(|advertised| size != advertised)
            {
                return None;
            }
            self.total = bounded_sum(self.total, size)?;
            let (file, path) = downloaded_file(&self.directory.0, &descriptor.name)?;
            self.paths.push(path);
            self.file = Some(file);
            self.size = size;
            self.offset = 0;
        }
        if self.offset == self.size {
            self.file = None;
            self.index += 1;
        }
        Some(self.index == self.descriptors.len())
    }

    pub(super) fn result(self) -> ResultData {
        ResultData {
            paths: self.paths,
            _directory: Some(self.directory),
            ..ResultData::new(Kind::Files)
        }
    }
}
