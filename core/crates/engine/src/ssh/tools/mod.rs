mod exec;
mod sftp_lanes;

pub(super) use exec::serve;

use super::{agent_exec, docker, ops, sftp, Engine, Problem, SessionId};
use crate::{writable_job, SshTool};
#[cfg(unix)]
use std::os::unix::fs::MetadataExt;
use std::{
    sync::{atomic::AtomicBool, Arc, Mutex, MutexGuard},
    time::Duration,
};
use tokio::{
    sync::{Notify, Semaphore},
    time::Instant,
};

const PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const PAGE_TIMEOUT: Duration = Duration::from_secs(15);
const CURSOR_IDLE_TIMEOUT: Duration = Duration::from_secs(45);
const CURSOR_MISSING: i32 = 6;
pub(super) const REFUSED: i32 = 8;
pub(super) const UNAVAILABLE: i32 = 1;
pub(super) const TIMED_OUT: i32 = 2;
pub(super) const REJECTED: i32 = 3;
pub(super) const MALFORMED: i32 = 5;
const CANCELLED: i32 = 9;

#[derive(Clone, Copy)]
enum Lane {
    Metrics,
    Files,
    Facts,
    Docker,
    DownloadA,
    DownloadB,
    DownloadC,
    DownloadD,
    UploadA,
    UploadB,
    UploadC,
    UploadD,
    AgentExec,
    Ops,
    CwdProbe,
    FileSlice,
}

const DOWNLOAD_LANES: [Lane; 4] = [
    Lane::DownloadA,
    Lane::DownloadB,
    Lane::DownloadC,
    Lane::DownloadD,
];
const UPLOAD_LANES: [Lane; 4] = [
    Lane::UploadA,
    Lane::UploadB,
    Lane::UploadC,
    Lane::UploadD,
];
const LANE_COUNT: usize = Lane::FileSlice as usize + 1;
const TRANSFER_LIMIT: usize = 16;
const TRANSFER_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
const TRANSFER_MAX_TIMEOUT: Duration = Duration::from_secs(12 * 60 * 60);
const DOCKER_TIMEOUT: Duration = Duration::from_secs(25);

impl Lane {
    fn cooldown(self) -> Option<Duration> {
        match self {
            Self::Metrics => Some(Duration::from_secs(5)),
            Self::Facts => Some(Duration::from_secs(60)),
            Self::Files
            | Self::Docker
            | Self::DownloadA
            | Self::DownloadB
            | Self::DownloadC
            | Self::DownloadD
            | Self::UploadA
            | Self::UploadB
            | Self::UploadC
            | Self::UploadD
            | Self::AgentExec
            | Self::Ops
            | Self::CwdProbe
            | Self::FileSlice => None,
        }
    }
}

struct Slot {
    id: i32,
    transfer: bool,
    destination: Option<FileIdentity>,
    remote_path: Option<String>,
    secondary_remote_path: Option<String>,
    mutates_remote: bool,
    pending: Option<SshTool>,
    cancel: Arc<Notify>,
}

#[derive(Default)]
struct LaneWork {
    slot: Option<Slot>,
    last_submit: Option<Instant>,
    retained_page: Option<(i32, Arc<Notify>)>,
}

type FileIdentity = (u64, u64); // (device, inode), independent of descriptor or name

pub(crate) struct Slots {
    work: Mutex<[LaneWork; LANE_COUNT]>,
    ready: [Notify; LANE_COUNT],
    downloads: TransferChannels,
    uploads: TransferChannels,
}

impl Default for Slots {
    fn default() -> Self {
        Self {
            work: Mutex::new(std::array::from_fn(|_| LaneWork::default())),
            ready: std::array::from_fn(|_| Notify::new()),
            downloads: TransferChannels::new(DOWNLOAD_LANES.len()),
            uploads: TransferChannels::new(UPLOAD_LANES.len()),
        }
    }
}

struct TransferChannels {
    capacity: usize,
    permits: Semaphore,
    serial: AtomicBool,
}

impl TransferChannels {
    fn new(capacity: usize) -> Self {
        Self {
            capacity,
            permits: Semaphore::new(capacity),
            serial: AtomicBool::new(false),
        }
    }
}

fn is_transfer(operation: i32) -> bool {
    matches!(operation, 4 | 5 | 7 | 10 | 11)
}

fn mutates_existing_remote_file(operation: i32) -> bool {
    matches!(operation, 3 | 5 | 6 | 7 | 11)
}

fn canonical_remote_key(path: &str) -> Option<String> {
    let trimmed = path.trim_end_matches('/');
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

impl Slot {
    fn touches_remote(&self, key: &str) -> bool {
        self.remote_path.as_deref() == Some(key)
            || self.secondary_remote_path.as_deref() == Some(key)
    }

    fn mutates_remote_key(&self, key: &str) -> bool {
        self.mutates_remote && self.touches_remote(key)
    }
}

impl Slots {
    fn lock(&self) -> MutexGuard<'_, [LaneWork; LANE_COUNT]> {
        self.work.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(crate) fn release(&self, id: i32) {
        for lane in self.lock().iter_mut() {
            if lane.slot.as_ref().is_some_and(|slot| slot.id == id) {
                lane.slot = None;
                break;
            }
        }
    }

    fn transfer_count(&self) -> usize {
        self.lock()
            .iter()
            .filter_map(|lane| lane.slot.as_ref())
            .filter(|slot| slot.transfer)
            .count()
    }

    fn has_docker(&self) -> bool {
        self.lock()[Lane::Docker as usize].slot.is_some()
    }

    fn submit(&self, request: SshTool, destination: Option<FileIdentity>) -> Result<(), Problem> {
        let mut work = self.lock();
        if work
            .iter()
            .filter_map(|lane| lane.slot.as_ref())
            .any(|slot| slot.id == request.id)
        {
            return Err(Problem::Invalid);
        }
        // Never permit two concurrent local writers (e.g. download + sniff or two downloads)
        // targeting the same local (device, inode) in a session.
        if destination.is_some()
            && work
                .iter()
                .filter_map(|lane| lane.slot.as_ref())
                .any(|slot| slot.destination == destination)
        {
            return Err(Problem::Busy);
        }

        let occupied = |lane: Lane| work[lane as usize].slot.is_some();
        let remote_key = canonical_remote_key(&request.path);
        let secondary_key = if matches!(request.operation, 3 | 7) {
            canonical_remote_key(&request.other)
        } else {
            None
        };
        let mutates_remote = mutates_existing_remote_file(request.operation);

        let conflicts_with_active = |work: &[LaneWork; LANE_COUNT]| -> bool {
            let check_key = |key: &str, writing: bool| -> bool {
                work.iter()
                    .filter_map(|l| l.slot.as_ref())
                    .any(|slot| {
                        if writing {
                            slot.touches_remote(key)
                        } else {
                            slot.mutates_remote_key(key)
                        }
                    })
            };
            if let Some(ref key) = remote_key {
                let writing_primary = mutates_remote && request.operation != 7;
                if check_key(key, writing_primary) {
                    return true;
                }
            }
            if let Some(ref key2) = secondary_key {
                if check_key(key2, true) {
                    return true;
                }
            }
            false
        };

        let lane = match request.operation {
            0 => Lane::Metrics,
            8 => Lane::Facts,
            agent_exec::OPERATION => Lane::AgentExec,
            ops::CWD_PROBE => Lane::CwdProbe,
            ops::FILE_TAIL_SLICE => Lane::FileSlice,
            ops::DEPLOY_KEY
            | ops::SERVER_OPS
            | ops::SYSTEMD_OPS
            | ops::CRONTAB_OPS
            | ops::FIREWALL_MATRIX
            | ops::NET_DIAG => Lane::Ops,
            4 => {
                // Dedicated download data channels: never block directory browsing (op 1/9),
                // mkdir, chmod, sniff, or unrelated uploads/edits!
                if conflicts_with_active(&work) {
                    return Err(Problem::Busy);
                }
                DOWNLOAD_LANES
                    .into_iter()
                    .find(|&lane| !occupied(lane))
                    .ok_or(Problem::Busy)?
            }
            5 | 7 => {
                // Dedicated upload/copy data channels: decouple large uploads from Lane::Files
                // so directory browsing (`op = 1 / 9`) never stalls behind an active upload!
                if conflicts_with_active(&work) {
                    return Err(Problem::Busy);
                }
                UPLOAD_LANES
                    .into_iter()
                    .find(|&lane| !occupied(lane))
                    .ok_or(Problem::Busy)?
            }
            operation if docker::is_operation(operation) => Lane::Docker,
            _ => {
                if (mutates_remote || request.operation == 10) && conflicts_with_active(&work) {
                    return Err(Problem::Busy);
                }
                Lane::Files
            }
        };
        let target = &mut work[lane as usize];
        if target.slot.is_some()
            || lane.cooldown().is_some_and(|cooldown| {
                target
                    .last_submit
                    .is_some_and(|last| last.elapsed() < cooldown)
            })
        {
            return Err(Problem::Busy);
        }
        target.slot = Some(Slot {
            id: request.id,
            transfer: is_transfer(request.operation),
            destination,
            remote_path: remote_key,
            secondary_remote_path: secondary_key,
            mutates_remote,
            pending: Some(request),
            cancel: Arc::new(Notify::new()),
        });
        target.last_submit = Some(Instant::now());
        self.ready[lane as usize].notify_one();
        Ok(())
    }

    fn cancel(&self, id: i32) -> Result<(), Problem> {
        let work = self.lock();
        if let Some(slot) = work
            .iter()
            .filter_map(|lane| lane.slot.as_ref())
            .find(|slot| slot.id == id)
        {
            slot.cancel.notify_one();
        } else if let Some((_, cancel)) = work[Lane::Files as usize]
            .retained_page
            .as_ref()
            .filter(|(owner, _)| *owner == id)
        {
            cancel.notify_one();
        } else {
            return Err(Problem::NotFound);
        }
        Ok(())
    }

    fn set_retained_page(&self, page: Option<(i32, Arc<Notify>)>) {
        self.lock()[Lane::Files as usize].retained_page = page;
    }

    async fn next(&self, lane: Lane) -> (SshTool, Arc<Notify>) {
        let index = lane as usize;
        loop {
            if let Some(slot) = &mut self.lock()[index].slot {
                if let Some(task) = slot.pending.take() {
                    return (task, slot.cancel.clone());
                }
            }
            self.ready[index].notified().await;
        }
    }
}

impl Engine {
    pub fn ssh_tool(&self, session: SessionId, mut tool: SshTool) -> Result<(), Problem> {
        let docker_tool = docker::is_operation(tool.operation);
        if tool.id <= 0 {
            return Err(Problem::Invalid);
        }
        if tool.operation == agent_exec::OPERATION {
            if agent_exec::time_limit(&tool.other).is_none() || tool.file.is_some() {
                return Err(Problem::Invalid);
            }
            // The slot only sees the command derived here from validated literal argv.
            tool.path = agent_exec::command(&tool.path).ok_or(Problem::Invalid)?;
        } else if tool.operation == ops::DEPLOY_KEY {
            if tool.file.is_some() {
                return Err(Problem::Invalid);
            }
            let validated = ops::validated_public_key(&tool).ok_or(Problem::Invalid)?;
            tool.path.clear();
            tool.other = validated;
        } else if tool.operation == ops::SERVER_OPS {
            if tool.file.is_some() || ops::parse_ops_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::CWD_PROBE {
            if !ops::valid_cwd_probe(&tool) {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::FILE_TAIL_SLICE {
            if ops::parse_file_slice_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::SYSTEMD_OPS {
            if ops::parse_systemd_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::CRONTAB_OPS {
            if ops::parse_crontab_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::FIREWALL_MATRIX {
            if !ops::valid_firewall_request(&tool) {
                return Err(Problem::Invalid);
            }
        } else if tool.operation == ops::NET_DIAG {
            if ops::parse_net_diag_request(&tool).is_none() {
                return Err(Problem::Invalid);
            }
        } else if !(0..=docker::STATS).contains(&tool.operation)
            || matches!(tool.operation, 4 | 5 | 10 | 11) != tool.file.is_some()
            || tool.path.len() > 4096
            || tool.other.len() > 4096
            || tool.path.chars().chain(tool.other.chars()).any(char::is_control)
            || (docker_tool && docker::command(&tool).is_none())
            || (!docker_tool
                && matches!(tool.operation, 0 | 8)
                && (!tool.path.is_empty() || !tool.other.is_empty()))
            || (tool.operation == 1 && !matches!(tool.other.as_str(), "" | "perm-v1"))
            || (tool.operation == 9
                && !tool.path.is_empty()
                && !tool.other.is_empty()
                && tool.other != "perm-v1")
            || (tool.operation == 18
                && (tool.path.is_empty() || sftp::parse_chmod_mode(&tool.other).is_none()))
            || (!docker_tool
                && !matches!(tool.operation, 0 | 1 | 4 | 5 | 8 | 9 | 18)
                && matches!(tool.operation, 3 | 7 | 11) == tool.other.is_empty())
            || (matches!(tool.operation, 2..=7 | 10 | 11) && tool.path.is_empty())
        {
            return Err(Problem::Invalid);
        }
        let destination = if matches!(tool.operation, 4 | 10) {
            file_destination_identity(tool.file.as_ref())?
        } else {
            None
        };
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else {
            return Err(Problem::Unavailable);
        };
        if !job.accepting_input {
            return Err(Problem::Closed);
        }
        let wake = wake.clone();
        if docker_tool
            && state
                .jobs
                .values()
                .filter(|job| {
                    !job.retired
                        && !job.closing
                        && job
                            .wake
                            .ssh_tools()
                            .is_some_and(|wake| wake.tools.has_docker())
                })
                .count()
                >= 3
        {
            return Err(Problem::Limit);
        }
        // Count retained slots, not sessions. The core lock serializes admission
        // against result dequeue and removal of finished SSH sessions.
        if is_transfer(tool.operation)
            && state
                .jobs
                .values()
                .filter_map(|job| job.wake.ssh_tools())
                .map(|wake| wake.tools.transfer_count())
                .sum::<usize>()
                >= TRANSFER_LIMIT
        {
            return Err(Problem::Limit);
        }
        wake.tools.submit(tool, destination)
    }

    pub fn cancel_ssh_tool(&self, session: SessionId, id: i32) -> Result<(), Problem> {
        let mut state = self.core.lock();
        let job = writable_job(&mut state, session)?;
        let Some(wake) = job.wake.ssh_tools() else {
            return Err(Problem::Unavailable);
        };
        wake.tools.cancel(id)
    }
}

#[cfg(unix)]
fn file_destination_identity(
    file: Option<&std::fs::File>,
) -> Result<Option<FileIdentity>, Problem> {
    let metadata = file
        .and_then(|f| f.metadata().ok())
        .filter(|m| m.is_file())
        .ok_or(Problem::Invalid)?;
    Ok(Some((metadata.dev(), metadata.ino())))
}

#[cfg(windows)]
fn file_destination_identity(
    file: Option<&std::fs::File>,
) -> Result<Option<FileIdentity>, Problem> {
    use std::os::windows::io::AsRawHandle;

    #[repr(C)]
    #[derive(Default)]
    struct FILETIME {
        low: u32,
        high: u32,
    }
    #[repr(C)]
    #[derive(Default)]
    struct BY_HANDLE_FILE_INFORMATION {
        file_attributes: u32,
        creation_time: FILETIME,
        last_access_time: FILETIME,
        last_write_time: FILETIME,
        volume_serial_number: u32,
        file_size_high: u32,
        file_size_low: u32,
        number_of_links: u32,
        file_index_high: u32,
        file_index_low: u32,
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetFileInformationByHandle(
            h_file: *mut core::ffi::c_void,
            lp_file_information: *mut BY_HANDLE_FILE_INFORMATION,
        ) -> i32;
    }

    let f = file.ok_or(Problem::Invalid)?;
    if !f.metadata().is_ok_and(|m| m.is_file()) {
        return Err(Problem::Invalid);
    }
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: f owns a valid Windows file handle for the duration of the call.
    let ok = unsafe { GetFileInformationByHandle(f.as_raw_handle(), &mut info) };
    if ok == 0 {
        return Err(Problem::System);
    }
    let file_index = (u64::from(info.file_index_high) << 32) | u64::from(info.file_index_low);
    Ok(Some((u64::from(info.volume_serial_number), file_index)))
}

#[cfg(test)]
mod tests {
    use super::sftp_lanes::TransferActivity;
    use super::*;

    #[tokio::test]
    async fn agent_exec_has_its_own_cancelable_slot() {
        let slots = Slots::default();
        let tool = |id, operation| SshTool {
            id,
            operation,
            path: String::new(),
            other: String::new(),
            file: None,
        };
        slots.submit(tool(1, 4), None).unwrap();
        slots.submit(tool(2, agent_exec::OPERATION), None).unwrap();
        assert_eq!(
            slots.submit(tool(3, agent_exec::OPERATION), None),
            Err(Problem::Busy)
        );
        slots.cancel(2).unwrap();
        let (request, cancel) = slots.next(Lane::AgentExec).await;
        assert_eq!(request.id, 2);
        let pending_cancel = tokio::select! {
            biased;
            _ = cancel.notified() => true,
            _ = std::future::ready(()) => false,
        };
        assert!(pending_cancel);
        slots.release(2);
        slots.submit(tool(3, agent_exec::OPERATION), None).unwrap();
        assert_eq!(slots.transfer_count(), 1);
    }

    #[test]
    fn downloads_allow_concurrent_directory_browsing_sniffing_and_unrelated_ops() {
        let slots = Slots::default();
        let tool = |id, operation, path: &str| SshTool {
            id,
            operation,
            path: path.into(),
            other: String::new(),
            file: None,
        };
        // Start two concurrent downloads on DownloadA and DownloadB
        slots
            .submit(tool(1, 4, "/data/large-a.iso"), Some((1, 101)))
            .unwrap();
        slots
            .submit(tool(2, 4, "/data/large-b.iso"), Some((1, 102)))
            .unwrap();
        // Directory browse (op == 9) runs concurrently on Lane::Files!
        slots.submit(tool(3, 9, "/data"), None).unwrap();
        slots.release(3);
        // Sniffing another file (op == 10) into a distinct local file runs concurrently!
        slots
            .submit(tool(4, 10, "/etc/nginx/nginx.conf"), Some((1, 103)))
            .unwrap();
        slots.release(4);
        // Sniffing into the EXACT same local (dev, ino) destination is rejected as Busy.
        assert_eq!(
            slots.submit(tool(5, 10, "/etc/hosts"), Some((1, 101))),
            Err(Problem::Busy)
        );
        // Deleting the exact remote file currently being downloaded is rejected as Busy,
        // while deleting a different remote file is permitted.
        assert_eq!(
            slots.submit(tool(6, 6, "/data/large-a.iso"), None),
            Err(Problem::Busy)
        );
        slots.submit(tool(7, 6, "/tmp/other.log"), None).unwrap();
        slots.release(7);
        // Server ops (op == 20) run concurrently on Lane::Ops.
        slots.submit(tool(8, 20, "ps"), None).unwrap();
        // CWD probe (op == 23) and file tail/slice (op == 24) run concurrently in dedicated lanes
        // without blocking SFTP downloads, directory browsing, or Server Ops!
        slots.submit(tool(9, ops::CWD_PROBE, ""), None).unwrap();
        slots
            .submit(
                SshTool {
                    id: 10,
                    operation: ops::FILE_TAIL_SLICE,
                    path: "/var/log/syslog".into(),
                    other: "tail:4096".into(),
                    file: None,
                },
                None,
            )
            .unwrap();
    }

    #[tokio::test]
    async fn transfer_watchdog_renews_on_byte_progress_and_expires_when_stalled() {
        let activity = TransferActivity::new(Instant::now());
        let updater = activity.clone();
        let feeder = async move {
            for _ in 0..4 {
                tokio::time::sleep(Duration::from_millis(25)).await;
                updater.touch();
            }
        };
        let started = Instant::now();
        tokio::join!(
            feeder,
            activity.wait_stalled(Duration::from_millis(60), Duration::from_secs(5))
        );
        // Total runtime ~160ms (> single 60ms idle window), proving automatic renewal on progress.
        assert!(started.elapsed() >= Duration::from_millis(145));
    }

    #[test]
    fn uploads_run_on_dedicated_lanes_without_blocking_directory_browse_or_downloads() {
        let slots = Slots::default();
        let tool = |id, operation, path: &str| SshTool {
            id,
            operation,
            path: path.into(),
            other: String::new(),
            file: None,
        };
        // Fill all 4 dedicated upload lanes concurrently
        for (idx, name) in ["u1.bin", "u2.bin", "u3.bin", "u4.bin"].iter().enumerate() {
            slots
                .submit(tool((idx + 1) as i32, 5, &format!("/upload/{name}")), None)
                .unwrap();
        }
        // Directory browsing (`op == 9` and `op == 1`) on `Lane::Files` STILL runs immediately without blocking!
        slots.submit(tool(10, 9, "/upload"), None).unwrap();
        slots.release(10);
        slots.submit(tool(11, 2, "/upload/subdir"), None).unwrap();
        slots.release(11);

        // 4 concurrent downloads on `DownloadA..D` also run in parallel with the 4 uploads!
        for (idx, name) in ["d1.iso", "d2.iso", "d3.iso", "d3.iso"].iter().enumerate() {
            slots
                .submit(
                    tool((20 + idx) as i32, 4, &format!("/download/{name}")),
                    Some((1, (200 + idx) as u64)),
                )
                .unwrap();
        }
        assert_eq!(slots.transfer_count(), 8);

        // Mutating or downloading the EXACT same remote file currently being uploaded is rejected as Busy
        assert_eq!(
            slots.submit(tool(30, 6, "/upload/u1.bin"), None),
            Err(Problem::Busy)
        );
        assert_eq!(
            slots.submit(tool(31, 4, "/upload/u1.bin"), Some((1, 999))),
            Err(Problem::Busy)
        );
    }
}
