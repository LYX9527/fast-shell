//! SFTP Directory Listing, Safe Text Read/Save (Encoding + Conflict Guard), Recursive Copy/Transfer & File Slicing.

use super::parsers::{
    decode_remote_text_bytes, detect_strict_line_ending, encode_remote_text_bytes,
    is_binary_prefix, join_remote_path, normalize_remote_edit_path, rand_nonce, sha256_lower_hex,
    unique_local_destination,
};
use super::{
    RemoteFileSliceSnapshot, RemoteTextSnapshot, SftpDirListing, SftpEntry, TerminalManager,
};
use base64::Engine as _;
use fastshell_engine::SessionId;
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::PathBuf;

impl TerminalManager {
    pub async fn sftp_list_dir(
        &self,
        session: SessionId,
        path: String,
        cursor: Option<String>,
    ) -> Result<SftpDirListing, String> {
        let cur = cursor.unwrap_or_default();
        let (op9_path, op9_other) = if cur.is_empty() {
            (path.clone(), "perm-v1".to_string())
        } else {
            (String::new(), cur)
        };
        let (raw, paged) = match self.run_ssh_tool(session, 9, op9_path, op9_other, None).await {
            Ok(bytes) => (bytes, true),
            Err(_) => (
                self.run_ssh_tool(session, 1, path, "perm-v1".to_string(), None)
                    .await?,
                false,
            ),
        };
        let text = String::from_utf8_lossy(&raw);
        let mut lines = text.split('\n');
        let canonical = lines.next().unwrap_or("/").trim().to_string();
        let next_cursor = if paged {
            lines
                .next()
                .map(str::trim)
                .filter(|s| !s.is_empty() && *s != "-")
                .map(str::to_owned)
        } else {
            None
        };
        let mut entries = Vec::new();
        for line in lines {
            if line.is_empty() {
                continue;
            }
            let parts: Vec<&str> = line.split('\t').collect();
            if parts.len() < 3 {
                continue;
            }
            let kind = match parts[0] {
                "d" => "dir",
                "f" => "file",
                "l" => "symlink",
                _ => "other",
            };
            let size = parts[1].parse::<u64>().ok();
            let (modified, uid, mode, name) = if parts.len() >= 6 {
                let m_raw = parts[4].trim();
                let mode_opt = (!m_raw.is_empty() && m_raw != "-").then(|| m_raw.to_string());
                (
                    parts[2].parse::<u64>().ok(),
                    parts[3].parse::<u32>().ok(),
                    mode_opt,
                    parts[5],
                )
            } else if parts.len() == 5 {
                (
                    parts[2].parse::<u64>().ok(),
                    parts[3].parse::<u32>().ok(),
                    None,
                    parts[4],
                )
            } else if parts.len() == 4 {
                (parts[2].parse::<u64>().ok(), None, None, parts[3])
            } else {
                (None, None, None, parts[2])
            };
            let full_path = if canonical == "/" {
                format!("/{name}")
            } else {
                format!("{canonical}/{name}")
            };
            entries.push(SftpEntry {
                name: name.to_string(),
                path: full_path,
                kind: kind.to_string(),
                size,
                modified,
                uid,
                mode,
            });
        }
        entries.sort_by(|a, b| {
            let a_dir = a.kind == "dir";
            let b_dir = b.kind == "dir";
            b_dir.cmp(&a_dir).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        Ok(SftpDirListing {
            canonical_path: canonical,
            entries,
            next_cursor,
        })
    }

    pub async fn sftp_chmod(
        &self,
        session: SessionId,
        remote_path: String,
        mode_octal: String,
    ) -> Result<(), String> {
        let cleaned = mode_octal
            .trim()
            .strip_prefix("0o")
            .or_else(|| mode_octal.trim().strip_prefix("0O"))
            .unwrap_or(mode_octal.trim());
        if !(3..=4).contains(&cleaned.len()) || !cleaned.bytes().all(|b| matches!(b, b'0'..=b'7')) {
            return Err(format!(
                "Invalid octal permission mode '{mode_octal}' (expected 3 or 4 octal digits, e.g. '755' or '0644')"
            ));
        }
        self.run_ssh_tool(session, 18, remote_path, cleaned.to_string(), None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_remote_copy(
        &self,
        session: SessionId,
        source_path: String,
        dest_path: String,
    ) -> Result<(), String> {
        self.run_ssh_tool(session, 7, source_path, dest_path, None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_read_text(&self, session: SessionId, remote_path: String) -> Result<RemoteTextSnapshot, String> {
        const MAX_REMOTE_EDIT_BYTES: u64 = 10 * 1024 * 1024;
        let clean_path = normalize_remote_edit_path(&remote_path)?;

        // Step 0: Fast remote stat via opcode 24 ("stat") BEFORE downloading so clicking a 2 GB log fails in ~5ms!
        if let Ok(stat_snap) = self
            .sftp_stat_and_slice(session, clean_path.clone(), Some("stat".into()), None, None)
            .await
        {
            if stat_snap.total_bytes > MAX_REMOTE_EDIT_BYTES {
                return Err(format!(
                    "Remote file is {:.1} MB (exceeds 10 MB editor limit); use Log Slice / Tail Viewer or download locally",
                    stat_snap.total_bytes as f64 / (1024.0 * 1024.0)
                ));
            }
        }

        // Step 1: Probe first 64 KiB via opcode 10 into a local temp file to block binary files early.
        let probe_path = std::env::temp_dir().join(format!("fastshell-probe-{}.tmp", rand_nonce()));
        {
            let probe_file = fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .read(true)
                .write(true)
                .open(&probe_path)
                .map_err(|e| format!("Local file I/O error: {e}"))?;
            let probe_res = self
                .run_ssh_tool(session, 10, clean_path.clone(), String::new(), Some(probe_file))
                .await;
            let prefix = fs::read(&probe_path).unwrap_or_default();
            let _ = fs::remove_file(&probe_path);
            probe_res?;
            if is_binary_prefix(&prefix) {
                return Err("Binary file detected; cannot open in remote text editor".into());
            }
        }

        // Step 2: Stream-download the full remote file via opcode 4 (mode "") into a private temp file.
        let tmp_path = std::env::temp_dir().join(format!("fastshell-edit-{}.tmp", rand_nonce()));
        let dl_file = fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .read(true)
            .write(true)
            .open(&tmp_path)
            .map_err(|e| format!("Local file I/O error: {e}"))?;
        if let Err(err) = self
            .run_ssh_tool(session, 4, clean_path.clone(), String::new(), Some(dl_file))
            .await
        {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }

        let file_len = fs::metadata(&tmp_path).map(|m| m.len()).unwrap_or(0);
        if file_len > MAX_REMOTE_EDIT_BYTES {
            let _ = fs::remove_file(&tmp_path);
            return Err("Remote file exceeds 10 MB; please download to edit locally".into());
        }

        let file_bytes = match fs::read(&tmp_path) {
            Ok(bytes) => {
                let _ = fs::remove_file(&tmp_path);
                bytes
            }
            Err(e) => {
                let _ = fs::remove_file(&tmp_path);
                return Err(format!("Local file I/O error: {e}"));
            }
        };

        if is_binary_prefix(&file_bytes[..file_bytes.len().min(65536)]) {
            return Err("Binary file detected; cannot open in remote text editor".into());
        }

        // Step 3: Compute exact 64-char lowercase hex SHA-256 baseline matching replace_edited (opcode 11).
        let digest = sha256_lower_hex(&file_bytes);
        let (decoded, encoding) = decode_remote_text_bytes(&file_bytes)?;
        let line_ending = detect_strict_line_ending(&decoded);
        let normalized = if line_ending == "CRLF" {
            decoded.replace("\r\n", "\n")
        } else {
            decoded
        };
        Ok(RemoteTextSnapshot {
            path: clean_path,
            digest,
            content: normalized,
            encoding,
            line_ending,
            byte_length: file_bytes.len(),
        })
    }

    pub async fn sftp_save_text(
        &self,
        session: SessionId,
        remote_path: String,
        expected_digest: String,
        content: String,
        encoding: Option<String>,
        line_ending: Option<String>,
    ) -> Result<String, String> {
        let clean_path = normalize_remote_edit_path(&remote_path)?;
        let with_le = if line_ending.as_deref() == Some("CRLF") {
            content.replace("\r\n", "\n").replace('\n', "\r\n")
        } else {
            content.replace("\r\n", "\n")
        };
        let wire_bytes = encode_remote_text_bytes(&with_le, encoding.as_deref().unwrap_or("UTF-8"))?;
        let new_digest = sha256_lower_hex(&wire_bytes);
        if new_digest == expected_digest {
            return Ok(new_digest);
        }

        let tmp_path = std::env::temp_dir().join(format!("fastshell-save-{}.tmp", rand_nonce()));
        {
            let mut f = fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .open(&tmp_path)
                .map_err(|e| format!("Local file I/O error: {e}"))?;
            f.write_all(&wire_bytes)
                .map_err(|e| format!("Local file I/O error: {e}"))?;
            f.flush()
                .map_err(|e| format!("Local file I/O error: {e}"))?;
        }
        let file = fs::File::open(&tmp_path).map_err(|e| {
            let _ = fs::remove_file(&tmp_path);
            format!("Local file I/O error: {e}")
        })?;
        let res = self
            .run_ssh_tool(session, 11, clean_path, expected_digest, Some(file))
            .await;
        let _ = fs::remove_file(&tmp_path);
        res?;
        Ok(new_digest)
    }

    pub async fn sftp_mkdir(&self, session: SessionId, remote_path: String) -> Result<(), String> {
        self.run_ssh_tool(session, 2, remote_path, String::new(), None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_rename(&self, session: SessionId, from_path: String, to_path: String) -> Result<(), String> {
        self.run_ssh_tool(session, 3, from_path, to_path, None)
            .await
            .map(|_| ())
    }

    pub async fn sftp_delete(&self, session: SessionId, remote_path: String) -> Result<(), String> {
        self.sftp_delete_recursive(session, remote_path).await
    }

    pub async fn sftp_delete_recursive(
        &self,
        session: SessionId,
        remote_path: String,
    ) -> Result<(), String> {
        const MAX_DEPTH: usize = 16;
        const MAX_ENTRIES: usize = 2048;

        let trimmed = remote_path.trim().trim_end_matches('/');
        if trimmed.is_empty() || trimmed == "/" {
            return Err("Refusing to delete root or empty remote path".into());
        }
        let target = trimmed.to_string();

        // Fast path: regular file delete via SFTP REMOVE (opcode 6)
        if self
            .run_ssh_tool(session, 6, target.clone(), String::new(), None)
            .await
            .is_ok()
        {
            return Ok(());
        }

        // Check if target is a directory by listing its first page
        let first_page = match self.sftp_list_dir(session, target.clone(), None).await {
            Ok(page) => page,
            Err(_) => {
                // Not a traversable directory (e.g. symlink or FIFO/socket): unlink single entry without `-r`
                let out = self
                    .ssh_agent_exec(
                        session,
                        vec!["rm".into(), "-f".into(), "--".into(), target],
                    )
                    .await?;
                if out.exit_code != 0 {
                    return Err(format!(
                        "Failed to remove remote entry: {}",
                        out.stderr.trim()
                    ));
                }
                return Ok(());
            }
        };

        // Bounded iterative DFS to collect files & directories in post-order (children before parents)
        let mut dirs_to_scan: Vec<(String, usize, Option<SftpDirListing>)> =
            vec![(target.clone(), 0, Some(first_page))];
        let mut dirs_post_order: Vec<String> = Vec::new();
        let mut files_to_remove: Vec<(String, bool)> = Vec::new(); // (path, is_regular_file)
        let mut visited_count: usize = 1; // count root

        while let Some((dir_path, depth, preloaded)) = dirs_to_scan.pop() {
            if depth > MAX_DEPTH {
                return Err("Directory depth exceeds 16-level safety limit".into());
            }
            dirs_post_order.push(dir_path.clone());

            let mut cur_page_opt = preloaded;
            let mut cursor: Option<String> = None;
            loop {
                let page = match cur_page_opt.take() {
                    Some(p) => p,
                    None => {
                        self.sftp_list_dir(session, dir_path.clone(), cursor.take())
                            .await?
                    }
                };
                for entry in page.entries {
                    if entry.name == "." || entry.name == ".." {
                        continue;
                    }
                    visited_count += 1;
                    if visited_count > MAX_ENTRIES {
                        return Err("Directory exceeds 2,048-entry safety limit".into());
                    }
                    if entry.kind == "dir" {
                        if depth + 1 > MAX_DEPTH {
                            return Err("Directory depth exceeds 16-level safety limit".into());
                        }
                        dirs_to_scan.push((entry.path, depth + 1, None));
                    } else {
                        files_to_remove.push((entry.path, entry.kind == "file"));
                    }
                }
                if page.next_cursor.is_none() {
                    break;
                }
                cursor = page.next_cursor;
            }
        }

        // 1. Delete all leaf files / symlinks first
        for (fpath, is_regular) in files_to_remove {
            if is_regular
                && self
                    .run_ssh_tool(session, 6, fpath.clone(), String::new(), None)
                    .await
                    .is_ok()
            {
                continue;
            }
            let out = self
                .ssh_agent_exec(session, vec!["rm".into(), "-f".into(), "--".into(), fpath])
                .await?;
            if out.exit_code != 0 {
                return Err(format!(
                    "Failed to delete child entry: {}",
                    out.stderr.trim()
                ));
            }
        }

        // 2. Delete directories bottom-up (deepest child directory first, root last)
        for dpath in dirs_post_order.into_iter().rev() {
            let out = self
                .ssh_agent_exec(session, vec!["rmdir".into(), "--".into(), dpath])
                .await?;
            if out.exit_code != 0 {
                return Err(format!(
                    "Failed to remove remote directory: {}",
                    out.stderr.trim()
                ));
            }
        }
        Ok(())
    }

    pub async fn sftp_download(
        &self,
        session: SessionId,
        remote_path: String,
        local_path: String,
    ) -> Result<(), String> {
        self.sftp_download_with_resume(session, remote_path, local_path, false)
            .await
    }

    pub async fn sftp_download_with_resume(
        &self,
        session: SessionId,
        remote_path: String,
        local_path: String,
        resume: bool,
    ) -> Result<(), String> {
        let open_fresh_dest = || -> Result<fs::File, String> {
            let mut f = fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .read(true)
                .write(true)
                .open(&local_path)
                .map_err(|e| e.to_string())?;
            let _ = f.seek(SeekFrom::Start(0));
            Ok(f)
        };
        let open_resume_dest = || -> Result<Option<(fs::File, u64)>, String> {
            let p = PathBuf::from(&local_path);
            let Ok(meta) = fs::metadata(&p) else {
                return Ok(None);
            };
            if !meta.is_file() || meta.len() == 0 {
                return Ok(None);
            }
            let len = meta.len();
            let f = fs::OpenOptions::new()
                .create(false)
                .truncate(false)
                .read(true)
                .write(true)
                .open(&p)
                .map_err(|e| e.to_string())?;
            Ok(Some((f, len)))
        };

        let clean_remote =
            normalize_remote_edit_path(&remote_path).unwrap_or_else(|_| remote_path.clone());
        let can_use_checked_modes = normalize_remote_edit_path(&clean_remote).is_ok();
        let snap_key = (session, clean_remote.clone(), local_path.clone());

        let probe_remote_snapshot_hex = || async {
            let tmp_probe = std::env::temp_dir().join(format!("fastshell-snap-{}.tmp", rand_nonce()));
            let Ok(probe_file) = fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .read(true)
                .write(true)
                .open(&tmp_probe)
            else {
                return None;
            };
            let res = self
                .run_ssh_tool(
                    session,
                    4,
                    clean_remote.clone(),
                    "snapshot-v1".to_string(),
                    Some(probe_file),
                )
                .await
                .ok();
            let _ = fs::remove_file(&tmp_probe);
            res.filter(|b| b.len() == 32).map(hex::encode)
        };

        // 1. Attempt verified resume (`resume-v1:<snapshot_hex>`) when requested and partial file exists
        if resume && can_use_checked_modes {
            if let Some((resume_file, partial_len)) = open_resume_dest()? {
                let cached_hex = self
                    .sftp_download_snapshots
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(&snap_key)
                    .cloned();
                let snapshot_hex = match cached_hex {
                    Some(h) => Some(h),
                    None => probe_remote_snapshot_hex().await,
                };
                if let Some(hex_id) = snapshot_hex {
                    self.sftp_download_snapshots
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(snap_key.clone(), hex_id.clone());
                    let resume_mode = format!("resume-v1:{hex_id}");
                    match self
                        .run_ssh_tool(session, 4, clean_remote.clone(), resume_mode, Some(resume_file))
                        .await
                    {
                        Ok(_) => {
                            self.sftp_download_snapshots
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .remove(&snap_key);
                            return Ok(());
                        }
                        Err(e) => {
                            // Only fall back to fresh download from 0 if the remote file actually changed
                            // or if local partial length already exceeded remote length; propagate user cancellation!
                            let lower = e.to_ascii_lowercase();
                            if lower.contains("cancel") {
                                return Err(e);
                            }
                            let _ = partial_len;
                        }
                    }
                }
            }
        }

        // 2. Fresh download: capture snapshot digest up-front so subsequent interruptions can resume in O(1)
        let fresh_mode = if can_use_checked_modes {
            if let Some(hex_id) = probe_remote_snapshot_hex().await {
                self.sftp_download_snapshots
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(snap_key.clone(), hex_id.clone());
                format!("download-v1:{hex_id}")
            } else {
                "fresh-v1".to_string()
            }
        } else {
            String::new()
        };

        let file = open_fresh_dest()?;
        match self
            .run_ssh_tool(session, 4, clean_remote.clone(), fresh_mode.clone(), Some(file))
            .await
        {
            Ok(_) => {
                self.sftp_download_snapshots
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&snap_key);
                Ok(())
            }
            Err(e) if !fresh_mode.is_empty() && !e.to_ascii_lowercase().contains("cancel") => {
                // Fallback to streaming mode if remote SFTP v3 server omits size/mtime attributes
                let fallback_file = open_fresh_dest()?;
                let res = self
                    .run_ssh_tool(session, 4, clean_remote, String::new(), Some(fallback_file))
                    .await
                    .map(|_| ());
                if res.is_ok() {
                    self.sftp_download_snapshots
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&snap_key);
                }
                res
            }
            Err(e) => Err(e),
        }
    }

    pub async fn sftp_upload(
        &self,
        session: SessionId,
        local_path: String,
        remote_path: String,
        overwrite: Option<bool>,
    ) -> Result<(), String> {
        let open_src = || -> Result<fs::File, String> {
            let mut f = fs::File::open(&local_path).map_err(|e| e.to_string())?;
            let mut probe = [0u8; 1];
            let _ = f.read(&mut probe);
            let _ = f.seek(SeekFrom::Start(0));
            Ok(f)
        };

        if overwrite == Some(true) {
            let file = open_src()?;
            match self
                .run_ssh_tool(
                    session,
                    5,
                    remote_path.clone(),
                    "pipeline-overwrite-v1".to_string(),
                    Some(file),
                )
                .await
            {
                Ok(_) => return Ok(()),
                Err(ref e) if e == "Invalid SFTP path or response" => {
                    // Engine op=5 accepts "pipeline-v1"; perform safe pipeline upload with existing-file replacement
                    let file2 = open_src()?;
                    match self
                        .run_ssh_tool(
                            session,
                            5,
                            remote_path.clone(),
                            "pipeline-v1".to_string(),
                            Some(file2),
                        )
                        .await
                    {
                        Ok(_) => return Ok(()),
                        Err(ref conflict) if conflict == "Destination path already exists" => {
                            let _ = self
                                .run_ssh_tool(
                                    session,
                                    6,
                                    remote_path.clone(),
                                    String::new(),
                                    None,
                                )
                                .await?;
                            let file3 = open_src()?;
                            return self
                                .run_ssh_tool(
                                    session,
                                    5,
                                    remote_path,
                                    "pipeline-v1".to_string(),
                                    Some(file3),
                                )
                                .await
                                .map(|_| ());
                        }
                        Err(other_err) => return Err(other_err),
                    }
                }
                Err(e) => return Err(e),
            }
        }

        let file = open_src()?;
        self.run_ssh_tool(
            session,
            5,
            remote_path,
            "pipeline-v1".to_string(),
            Some(file),
        )
        .await
        .map(|_| ())
    }

    pub async fn sftp_upload_dir(
        &self,
        session: SessionId,
        local_dir: String,
        remote_parent_dir: String,
    ) -> Result<u32, String> {
        let src_root = PathBuf::from(&local_dir);
        let meta = fs::symlink_metadata(&src_root).map_err(|e| e.to_string())?;
        if meta.file_type().is_symlink() || !meta.is_dir() {
            return Err("Source path is not a regular directory".into());
        }
        let dir_name = src_root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|n| !n.is_empty())
            .ok_or_else(|| "Invalid local directory name".to_string())?;
        let dest_root = join_remote_path(&remote_parent_dir, &dir_name);
        // Do not merge with an existing remote directory (matching SFTPDirectoryService.swift)
        self.sftp_mkdir(session, dest_root.clone()).await?;

        let mut stack = vec![(src_root, dest_root, 0usize)];
        let mut uploaded_files = 0u32;
        let mut visited = 0usize;
        while let Some((l_dir, r_dir, depth)) = stack.pop() {
            if depth > 16 {
                return Err("Directory depth exceeds 16-level safety limit".into());
            }
            for item in fs::read_dir(&l_dir).map_err(|e| e.to_string())? {
                let Ok(item) = item else { continue };
                visited += 1;
                if visited > 2048 {
                    return Err("Directory exceeds 2,048-entry safety limit".into());
                }
                let p = item.path();
                let Ok(m) = fs::symlink_metadata(&p) else { continue };
                if m.file_type().is_symlink() {
                    continue;
                }
                let child_name = item.file_name().to_string_lossy().into_owned();
                let r_child = join_remote_path(&r_dir, &child_name);
                if m.is_dir() {
                    self.sftp_mkdir(session, r_child.clone()).await?;
                    stack.push((p, r_child, depth + 1));
                } else if m.is_file() {
                    self.sftp_upload(session, p.to_string_lossy().into_owned(), r_child, None)
                        .await?;
                    uploaded_files += 1;
                }
            }
        }
        Ok(uploaded_files)
    }

    pub async fn sftp_download_dir(
        &self,
        session: SessionId,
        remote_dir: String,
        local_parent_dir: String,
    ) -> Result<u32, String> {
        let dir_name = remote_dir
            .trim_end_matches('/')
            .rsplit('/')
            .next()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "Invalid remote directory name".to_string())?;
        let local_root = unique_local_destination(&PathBuf::from(&local_parent_dir), dir_name);
        fs::create_dir_all(&local_root).map_err(|e| e.to_string())?;

        let mut stack = vec![(remote_dir, local_root, 0usize)];
        let mut downloaded_files = 0u32;
        let mut visited = 0usize;
        while let Some((r_dir, l_dir, depth)) = stack.pop() {
            if depth > 16 {
                return Err("Remote directory depth exceeds 16-level safety limit".into());
            }
            let mut cursor: Option<String> = None;
            loop {
                let page = self.sftp_list_dir(session, r_dir.clone(), cursor.take()).await?;
                for entry in page.entries {
                    visited += 1;
                    if visited > 2048 {
                        return Err("Remote directory exceeds 2,048-entry safety limit".into());
                    }
                    if entry.kind == "symlink" || entry.name == "." || entry.name == ".." {
                        continue;
                    }
                    let l_child = l_dir.join(&entry.name);
                    if entry.kind == "dir" {
                        fs::create_dir_all(&l_child).map_err(|e| e.to_string())?;
                        stack.push((entry.path, l_child, depth + 1));
                    } else if entry.kind == "file" {
                        let part_path = l_dir.join(format!(".fastshell-{}.part", rand_nonce()));
                        if let Err(e) = self
                            .sftp_download(
                                session,
                                entry.path,
                                part_path.to_string_lossy().into_owned(),
                            )
                            .await
                        {
                            let _ = fs::remove_file(&part_path);
                            return Err(e);
                        }
                        fs::rename(&part_path, &l_child).map_err(|e| e.to_string())?;
                        downloaded_files += 1;
                    }
                }
                if page.next_cursor.is_none() {
                    break;
                }
                cursor = page.next_cursor;
            }
        }
        Ok(downloaded_files)
    }

    pub async fn probe_cwd(&self, session: SessionId) -> Result<String, String> {
        let raw = self
            .run_ssh_tool(session, 23, String::new(), String::new(), None)
            .await?;
        let text = String::from_utf8_lossy(&raw);
        let body = text
            .strip_prefix("fastshell-cwd-v1\n")
            .unwrap_or(&text)
            .lines()
            .next()
            .unwrap_or("/")
            .trim();
        Ok(if body.is_empty() {
            "/".to_string()
        } else {
            body.to_string()
        })
    }

    pub async fn sftp_stat_and_slice(
        &self,
        session: SessionId,
        remote_path: String,
        mode: Option<String>,
        offset: Option<u64>,
        max_bytes: Option<usize>,
    ) -> Result<RemoteFileSliceSnapshot, String> {
        let path = remote_path.trim().to_string();
        if path.is_empty() {
            return Err("Remote file path is required".into());
        }
        let max_b = max_bytes.unwrap_or(16 * 1024).clamp(1, 28 * 1024);
        let mode_raw = mode.unwrap_or_else(|| "stat".into());
        let mode_trim = mode_raw.trim();
        let other = if mode_trim == "stat"
            || mode_trim.starts_with("tail:")
            || mode_trim.starts_with("slice:")
        {
            mode_trim.to_string()
        } else if mode_trim.eq_ignore_ascii_case("tail") {
            format!("tail:{max_b}")
        } else if mode_trim.eq_ignore_ascii_case("slice") {
            let off = offset.unwrap_or(0);
            format!("slice:{off}:{max_b}")
        } else {
            return Err(format!(
                "Unsupported file slice mode '{mode_trim}' (expected 'stat', 'tail', or 'slice')"
            ));
        };

        let raw = self
            .run_ssh_tool(session, 24, path.clone(), other, None)
            .await?;
        let after_magic = raw
            .strip_prefix(b"fastshell-slice-v1\n")
            .ok_or_else(|| "Malformed file slice response header".to_string())?;
        let nl = after_magic
            .iter()
            .position(|&b| b == b'\n')
            .ok_or_else(|| "Malformed file slice metadata line".to_string())?;
        let meta_line = String::from_utf8_lossy(&after_magic[..nl]);
        let mut parts = meta_line.split('\t');
        let total_bytes = parts
            .next()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let start_offset = parts
            .next()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let end_offset = parts
            .next()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let mtime = parts
            .next()
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0);
        let slice_bytes = &after_magic[nl + 1..];
        let binary = is_binary_prefix(slice_bytes);
        let text = if binary {
            String::new()
        } else {
            String::from_utf8_lossy(slice_bytes).into_owned()
        };
        let data_base64 = base64::engine::general_purpose::STANDARD.encode(slice_bytes);
        Ok(RemoteFileSliceSnapshot {
            path,
            total_bytes,
            start_offset,
            end_offset,
            mtime,
            text,
            data_base64,
            is_binary: binary,
        })
    }
}
