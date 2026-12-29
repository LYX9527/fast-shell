use super::exec::CloseChannelOnDrop;
use super::{
    is_transfer, sftp, Slots, TransferChannels, CANCELLED, CURSOR_IDLE_TIMEOUT, CURSOR_MISSING,
    PAGE_TIMEOUT, REFUSED, TIMED_OUT, TRANSFER_IDLE_TIMEOUT, TRANSFER_MAX_TIMEOUT, UNAVAILABLE,
};
use crate::SshTool;
use russh::{client, ChannelMsg};
use std::{
    future::Future,
    pin::Pin,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    task::{Context, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    sync::{Notify, SemaphorePermit},
    time::{sleep_until, timeout_at, Instant},
};

pub(super) struct RetainedCursor<S> {
    directory: sftp::Directory<S>,
    token: String,
    expires: Instant,
    cancel: Arc<Notify>,
}

fn take_retained<S>(
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
) -> Option<RetainedCursor<S>> {
    let retained = cursor.take()?;
    slots.set_retained_page(None);
    Some(retained)
}

pub(super) async fn close_retained<S: AsyncRead + AsyncWrite + Unpin>(
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
    deadline: Instant,
) {
    if let Some(retained) = take_retained(cursor, slots) {
        retained.directory.close(deadline).await;
    }
}

pub(super) async fn with_idle_cursor<T, S: AsyncRead + AsyncWrite + Unpin>(
    task: impl Future<Output = T>,
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
) -> T {
    let Some(retained) = cursor.as_ref() else {
        return task.await;
    };
    tokio::pin!(task);
    tokio::select! {
        biased;
        _ = retained.cancel.notified() => {},
        _ = sleep_until(retained.expires) => {},
        result = &mut task => return result,
    }
    // A separate Files operation may take minutes. Retire the idle cursor
    // without restarting or delaying that operation's deadline.
    tokio::join!(
        task,
        close_retained(cursor, slots, Instant::now() + PAGE_TIMEOUT)
    )
    .0
}

fn next_cursor_token() -> Result<String, i32> {
    // No token reuse even if a tool ID is reused or a different session starts.
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
        .map(|n| n.to_string())
        .map_err(|_| REFUSED)
}

pub(super) async fn run_page<S: AsyncRead + AsyncWrite + Unpin>(
    open: impl Future<Output = Result<S, i32>>,
    job: SshTool,
    cancel: &Arc<Notify>,
    cursor: &mut Option<RetainedCursor<S>>,
    slots: &Slots,
) -> Result<Vec<u8>, i32> {
    let deadline = Instant::now() + PAGE_TIMEOUT;
    let is_fresh_open = job.other.is_empty() || job.other == "perm-v1";
    let include_permissions = job.other == "perm-v1";
    if !is_fresh_open && !cursor.as_ref().is_some_and(|retained| retained.token == job.other) {
        return tokio::select! {
            biased;
            _ = cancel.notified() => Err(CANCELLED),
            result = std::future::ready(Err(CURSOR_MISSING)) => result,
        };
    }
    let mut directory = if is_fresh_open {
        close_retained(cursor, slots, deadline).await;
        None
    } else {
        let retained = take_retained(cursor, slots).unwrap();
        // cancel() for the previous page may have raced with taking the cursor.
        let expired = Instant::now() >= retained.expires
            || tokio::select! {
                biased;
                _ = retained.cancel.notified() => true,
                _ = std::future::ready(()) => false,
            };
        if expired {
            retained.directory.close(deadline).await;
            return Err(CURSOR_MISSING);
        }
        Some(retained.directory)
    };
    let token = next_cursor_token()?;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(deadline, async {
            if directory.is_none() {
                directory = Some(sftp::Directory::open(open.await?, &job.path, include_permissions).await?);
            }
            directory.as_mut().unwrap().page(&token).await
        }) => result.map_err(|_| TIMED_OUT)?,
    };
    if Instant::now() >= deadline {
        return Err(TIMED_OUT);
    }
    match result {
        Ok((bytes, false)) => {
            *cursor = Some(RetainedCursor {
                directory: directory.unwrap(),
                token,
                expires: Instant::now() + CURSOR_IDLE_TIMEOUT,
                cancel: cancel.clone(),
            });
            slots.set_retained_page(Some((job.id, cancel.clone())));
            Ok(bytes)
        }
        result => {
            if let Some(directory) = directory {
                tokio::select! {
                    biased;
                    _ = cancel.notified() => return Err(CANCELLED),
                    _ = directory.close(deadline) => {},
                }
            }
            result.map(|(bytes, _)| bytes)
        }
    }
}

type SftpStream = russh::ChannelStream<client::Msg>;

pub(super) enum OpenSftpError {
    Refused,
    Unavailable,
}

async fn request_sftp<H: client::Handler>(
    handle: &client::Handle<H>,
) -> Result<SftpStream, OpenSftpError> {
    let channel = handle.channel_open_session().await.map_err(|error| match error {
        russh::Error::ChannelOpenFailure(_) => OpenSftpError::Refused,
        _ => OpenSftpError::Unavailable,
    })?;
    let mut guard = CloseChannelOnDrop(Some(channel));
    let channel = guard.0.as_mut().unwrap();
    channel
        .request_subsystem(true, "sftp")
        .await
        .map_err(|_| OpenSftpError::Unavailable)?;
    loop {
        match channel.wait().await {
            Some(ChannelMsg::Success) => return Ok(guard.0.take().unwrap().into_stream()),
            Some(ChannelMsg::WindowAdjusted { .. }) => {}
            Some(ChannelMsg::Failure) => return Err(OpenSftpError::Refused),
            _ => return Err(OpenSftpError::Unavailable),
        }
    }
}

pub(super) async fn open_sftp<H: client::Handler>(
    handle: &client::Handle<H>,
) -> Result<SftpStream, i32> {
    request_sftp(handle).await.map_err(|_| UNAVAILABLE)
}

impl TransferChannels {
    async fn open<S, F: Future<Output = Result<S, OpenSftpError>>>(
        &self,
        request: impl Fn() -> F,
    ) -> Result<(S, SemaphorePermit<'_>), i32> {
        if !self.serial.load(Ordering::Relaxed) {
            let permit = self
                .permits
                .acquire()
                .await
                .expect("transfer permits never close");
            if !self.serial.load(Ordering::Relaxed) {
                let overlapping = self.permits.available_permits() < self.capacity - 1;
                match request().await {
                    Ok(stream) => return Ok((stream, permit)),
                    Err(OpenSftpError::Refused)
                        if overlapping || self.permits.available_permits() == 0 =>
                    {
                        // A server may allow only one data channel. Retry once after all
                        // permits are free; no SFTP request or local write has happened.
                        self.serial.store(true, Ordering::Relaxed);
                    }
                    Err(_) => return Err(UNAVAILABLE),
                }
            }
        }
        let permit = self
            .permits
            .acquire_many(self.capacity as u32)
            .await
            .expect("transfer permits never close");
        request()
            .await
            .map(|stream| (stream, permit))
            .map_err(|_| UNAVAILABLE)
    }
}

pub(super) struct TransferActivity {
    started: Instant,
    last_progress_ms: AtomicU64,
}

impl TransferActivity {
    pub(super) fn new(started: Instant) -> Arc<Self> {
        Arc::new(Self {
            started,
            last_progress_ms: AtomicU64::new(0),
        })
    }

    pub(super) fn touch(&self) {
        let elapsed_ms = self.started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64;
        self.last_progress_ms.store(elapsed_ms, Ordering::Relaxed);
    }

    pub(super) async fn wait_stalled(&self, idle_timeout: Duration, max_timeout: Duration) {
        let hard_deadline = self.started + max_timeout;
        loop {
            let observed_ms = self.last_progress_ms.load(Ordering::Relaxed);
            let idle_deadline = (self.started + Duration::from_millis(observed_ms) + idle_timeout)
                .min(hard_deadline);
            if Instant::now() >= idle_deadline {
                return;
            }
            sleep_until(idle_deadline).await;
            if Instant::now() >= hard_deadline {
                return;
            }
            if self.last_progress_ms.load(Ordering::Relaxed) == observed_ms {
                return;
            }
        }
    }
}

struct ProgressStream<S> {
    inner: S,
    activity: Arc<TransferActivity>,
}

impl<S: AsyncRead + Unpin> AsyncRead for ProgressStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let res = Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(res, Poll::Ready(Ok(()))) && buf.filled().len() > before {
            self.activity.touch();
        }
        res
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for ProgressStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let res = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(n)) = res {
            if n > 0 {
                self.activity.touch();
            }
        }
        res
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

pub(super) async fn run_channel_transfer<H: client::Handler>(
    handle: &client::Handle<H>,
    channels: &TransferChannels,
    job: SshTool,
    cancel: &Notify,
    report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let open_deadline = Instant::now() + TRANSFER_IDLE_TIMEOUT;
    let (stream, _permit) = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(open_deadline, channels.open(|| request_sftp(handle))) => result.map_err(|_| TIMED_OUT)??,
    };
    run_sftp_transfer(
        stream,
        job,
        cancel,
        TRANSFER_IDLE_TIMEOUT,
        TRANSFER_MAX_TIMEOUT,
        report,
    )
    .await
}

pub(super) async fn run_files<H: client::Handler>(
    handle: &client::Handle<H>,
    job: SshTool,
    cancel: &Notify,
    report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let transfer = is_transfer(job.operation);
    let open_deadline = Instant::now()
        + if transfer {
            TRANSFER_IDLE_TIMEOUT
        } else {
            PAGE_TIMEOUT
        };
    let stream = tokio::select! {
        biased;
        _ = cancel.notified() => return Err(CANCELLED),
        result = timeout_at(open_deadline, open_sftp(handle)) => result.map_err(|_| TIMED_OUT)??,
    };
    if transfer {
        run_sftp_transfer(
            stream,
            job,
            cancel,
            TRANSFER_IDLE_TIMEOUT,
            TRANSFER_MAX_TIMEOUT,
            report,
        )
        .await
    } else {
        run_sftp_bounded(stream, job, cancel, open_deadline, report).await
    }
}

async fn run_sftp_bounded<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    job: SshTool,
    cancel: &Notify,
    deadline: Instant,
    mut report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let mut published = false;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => Err(CANCELLED),
        result = timeout_at(deadline, sftp::run(
            stream, job.operation, job.path, job.other, job.file, &mut report, &mut published,
        )) => result.unwrap_or(Err(TIMED_OUT)),
    };
    if published {
        Ok(Vec::new())
    } else {
        result
    }
}

async fn run_sftp_transfer<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    job: SshTool,
    cancel: &Notify,
    idle_timeout: Duration,
    max_timeout: Duration,
    mut report: impl FnMut(u64, Option<u64>) + Send,
) -> Result<Vec<u8>, i32> {
    let activity = TransferActivity::new(Instant::now());
    let progress_activity = activity.clone();
    let mut last_copied = 0u64;
    let mut tracked_report = move |copied: u64, total: Option<u64>| {
        if copied > last_copied {
            last_copied = copied;
            progress_activity.touch();
        }
        report(copied, total);
    };
    let metered_stream = ProgressStream {
        inner: stream,
        activity: activity.clone(),
    };
    let mut published = false;
    let result = tokio::select! {
        biased;
        _ = cancel.notified() => Err(CANCELLED),
        _ = activity.wait_stalled(idle_timeout, max_timeout) => Err(TIMED_OUT),
        result = sftp::run(
            metered_stream,
            job.operation,
            job.path,
            job.other,
            job.file,
            &mut tracked_report,
            &mut published,
        ) => result,
    };
    // If the server acknowledged the atomic publish, cancellation/timeout of
    // temporary-name cleanup cannot turn that committed upload into a failure.
    if published {
        Ok(Vec::new())
    } else {
        result
    }
}
