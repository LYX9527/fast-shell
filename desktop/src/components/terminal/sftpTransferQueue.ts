import { Backend, callBackend } from "../../api";
import type { SftpEntry, TransferJobItem } from "../../types";

/* ============================================================================
   Shared SFTP Transfer Queue, Live Progress Tracker & Remote Clipboard Store
   Synchronizes compact SFTP, Dual-Pane SFTP Manager, App.tsx & TransferCenter
   ============================================================================ */

export interface EnqueueTransferRequest {
  sessionId: number;
  profileId: string;
  hostName: string;
  name: string;
  remotePath: string;
  localPath: string;
  isDirectory: boolean;
  direction: "upload" | "download";
  sizeBytes?: number;
  initialCopiedBytes?: number;
  overwrite?: boolean;
  resume?: boolean;
  onComplete?: () => void;
}

export interface RemoteClipboardItem {
  path: string;
  name: string;
  kind: SftpEntry["kind"];
}

export interface RemoteClipboardState {
  sessionId: number;
  sourceDir: string;
  items: RemoteClipboardItem[];
}

export function joinRemotePath(parentDir: string, childName: string): string {
  const cleanChild = childName.replace(/^\/+/, "");
  if (!parentDir || parentDir === "/") return `/${cleanChild}`;
  return `${parentDir.replace(/\/+$/, "")}/${cleanChild}`;
}

export function joinLocalPath(parentDir: string, childName: string): string {
  if (!parentDir) return childName;
  const sep = parentDir.includes("\\") ? "\\" : "/";
  const trimmed = parentDir.replace(/[\\/]+$/, "");
  if (/^[A-Za-z]:$/.test(trimmed)) {
    return `${trimmed}${sep}${childName}`;
  }
  return `${trimmed}${sep}${childName}`;
}

export function parentOfRemotePath(p: string): string | null {
  if (!p || p === "/") return null;
  const trimmed = p.replace(/\/+$/, "");
  if (!trimmed) return null;
  const idx = trimmed.lastIndexOf("/");
  return idx <= 0 ? "/" : trimmed.slice(0, idx);
}

export function parentOfLocalPath(p: string): string | null {
  if (!p) return null;
  const isWin = p.includes("\\") || /^[A-Za-z]:/.test(p);
  if (isWin) {
    const trimmed = p.replace(/\\+$/, "");
    if (/^[A-Za-z]:$/.test(trimmed)) return null;
    const idx = trimmed.lastIndexOf("\\");
    if (idx < 0) return null;
    const parent = trimmed.slice(0, idx);
    return /^[A-Za-z]:$/.test(parent) ? `${parent}\\` : parent;
  }
  return parentOfRemotePath(p);
}

export function buildUniqueRemoteCopyDest(
  targetDir: string,
  originalName: string,
  kind: SftpEntry["kind"],
  existingNames: Set<string>,
  sameDir: boolean
): string {
  if (!sameDir && !existingNames.has(originalName)) {
    return joinRemotePath(targetDir, originalName);
  }
  const dotIdx = kind === "file" ? originalName.lastIndexOf(".") : -1;
  const stem =
    dotIdx > 0 ? originalName.slice(0, dotIdx) : originalName;
  const ext = dotIdx > 0 ? originalName.slice(dotIdx) : "";
  const firstCandidate = `${stem}-copy${ext}`;
  if (!existingNames.has(firstCandidate)) {
    return joinRemotePath(targetDir, firstCandidate);
  }
  for (let i = 2; i < 1000; i++) {
    const candidate = `${stem}-copy-${i}${ext}`;
    if (!existingNames.has(candidate)) {
      return joinRemotePath(targetDir, candidate);
    }
  }
  return joinRemotePath(targetDir, `${stem}-copy-${Date.now()}${ext}`);
}

export function formatBytesHuman(b?: number | null): string {
  if (b == null || b <= 0) return "0 B";
  if (b >= 1024 * 1024 * 1024) {
    return `${(b / (1024 * 1024 * 1024)).toFixed(1)} GiB`;
  }
  if (b >= 1024 * 1024) {
    return `${(b / (1024 * 1024)).toFixed(1)} MiB`;
  }
  if (b >= 1024) {
    return `${(b / 1024).toFixed(1)} KiB`;
  }
  return `${Math.round(b)} B`;
}

export function formatRateHuman(bytesPerSec?: number | null): string {
  if (!bytesPerSec || bytesPerSec <= 0 || !Number.isFinite(bytesPerSec)) {
    return "0 B/s";
  }
  if (bytesPerSec >= 1024 * 1024) {
    return `${(bytesPerSec / (1024 * 1024)).toFixed(1)} MiB/s`;
  }
  if (bytesPerSec >= 1024) {
    return `${(bytesPerSec / 1024).toFixed(1)} KiB/s`;
  }
  return `${Math.round(bytesPerSec)} B/s`;
}

interface InternalTask {
  job: TransferJobItem;
  overwrite?: boolean;
  resume?: boolean;
  onComplete?: () => void;
  lastSampleMs: number;
  lastSampleBytes: number;
  ewmaRate: number;
  cancelledByUser?: boolean;
}

class SftpTransferQueueController {
  private tasks = new Map<string, InternalTask>();
  private order: string[] = [];
  private paused = false;
  private pumpingSessions = new Set<number>();
  private listeners = new Set<() => void>();
  private externalSink: ((job: TransferJobItem) => void) | null = null;
  private eventBooted = false;

  private ensureEventSubscription() {
    if (this.eventBooted) return;
    this.eventBooted = true;
    void Backend.onTerminalEvent((ev) => {
      if (ev.kind !== "toolProgress" || !ev.toolProgress) return;
      const running = this.findRunningForSession(ev.sessionId);
      if (!running) return;
      const now = performance.now();
      const copied = ev.toolProgress.copiedBytes;
      const total = ev.toolProgress.totalBytes ?? running.job.sizeBytes;
      const dtSec = (now - running.lastSampleMs) / 1000;
      if (dtSec >= 0.08 && copied >= running.lastSampleBytes) {
        const instRate = (copied - running.lastSampleBytes) / dtSec;
        running.ewmaRate =
          running.ewmaRate > 0
            ? 0.35 * instRate + 0.65 * running.ewmaRate
            : instRate;
        running.lastSampleMs = now;
        running.lastSampleBytes = copied;
      }
      running.job = {
        ...running.job,
        copiedBytes: copied,
        sizeBytes: total,
        bytesPerSec: running.ewmaRate > 0 ? running.ewmaRate : running.job.bytesPerSec,
      };
      this.publishJob(running.job);
    });
  }

  setExternalSink(sink: ((job: TransferJobItem) => void) | null) {
    this.externalSink = sink;
  }

  subscribe(cb: () => void): () => void {
    this.ensureEventSubscription();
    this.listeners.add(cb);
    return () => {
      this.listeners.delete(cb);
    };
  }

  private notify() {
    for (const cb of this.listeners) cb();
  }

  private publishJob(job: TransferJobItem) {
    this.externalSink?.(job);
    this.notify();
  }

  isPaused(): boolean {
    return this.paused;
  }

  setPaused(next: boolean) {
    if (this.paused === next) return;
    this.paused = next;
    this.notify();
    if (!next) {
      this.pumpAll();
    }
  }

  getJobs(): TransferJobItem[] {
    return this.order
      .map((id) => this.tasks.get(id)?.job)
      .filter((x): x is TransferJobItem => Boolean(x));
  }

  getTaskOverlay(jobId: string): TransferJobItem | undefined {
    return this.tasks.get(jobId)?.job;
  }

  findRunningForSession(sessionId: number): InternalTask | undefined {
    for (const id of this.order) {
      const t = this.tasks.get(id);
      if (t && t.job.sessionId === sessionId && t.job.state === "running") {
        return t;
      }
    }
    return undefined;
  }

  enqueue(req: EnqueueTransferRequest): string {
    this.ensureEventSubscription();
    const id = `tr-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`;
    const initialCopied =
      req.resume && req.initialCopiedBytes && req.initialCopiedBytes > 0
        ? req.initialCopiedBytes
        : 0;
    const job: TransferJobItem = {
      id,
      profileId: req.profileId,
      sessionId: req.sessionId,
      hostName: req.hostName,
      name: req.name,
      remotePath: req.remotePath,
      localPath: req.localPath,
      isDirectory: req.isDirectory,
      direction: req.direction,
      state: "queued",
      sizeBytes: req.sizeBytes,
      copiedBytes: initialCopied,
      startedAt: Date.now(),
    };
    this.tasks.set(id, {
      job,
      overwrite: req.overwrite,
      resume: req.resume,
      onComplete: req.onComplete,
      lastSampleMs: performance.now(),
      lastSampleBytes: initialCopied,
      ewmaRate: 0,
    });
    this.order = [id, ...this.order];
    this.publishJob(job);
    this.pumpSession(req.sessionId);
    return id;
  }

  async cancelJob(jobOrId: string | TransferJobItem): Promise<void> {
    const id = typeof jobOrId === "string" ? jobOrId : jobOrId.id;
    const task = this.tasks.get(id);
    if (!task) {
      if (typeof jobOrId !== "string" && jobOrId.sessionId != null && jobOrId.state === "running") {
        await Backend.sftpCancelActive(jobOrId.sessionId).catch(() => {});
      }
      return;
    }
    task.cancelledByUser = true;
    if (task.job.state === "queued") {
      task.job = {
        ...task.job,
        state: "cancelled",
        completedAt: Date.now(),
      };
      this.publishJob(task.job);
    } else if (task.job.state === "running" && task.job.sessionId != null) {
      await Backend.sftpCancelActive(task.job.sessionId).catch(() => {});
      task.job = {
        ...task.job,
        state: "cancelled",
        completedAt: Date.now(),
      };
      this.publishJob(task.job);
    }
  }

  async cancelAll(externalJobs?: TransferJobItem[]): Promise<void> {
    const sessionsToCancel = new Set<number>();
    for (const task of this.tasks.values()) {
      if (task.job.state === "queued") {
        task.cancelledByUser = true;
        task.job = { ...task.job, state: "cancelled", completedAt: Date.now() };
        this.publishJob(task.job);
      } else if (task.job.state === "running") {
        task.cancelledByUser = true;
        if (task.job.sessionId != null) sessionsToCancel.add(task.job.sessionId);
        task.job = { ...task.job, state: "cancelled", completedAt: Date.now() };
        this.publishJob(task.job);
      }
    }
    for (const j of externalJobs || []) {
      if (j.state === "running" && j.sessionId != null) {
        sessionsToCancel.add(j.sessionId);
      }
    }
    for (const sid of sessionsToCancel) {
      await Backend.sftpCancelActive(sid).catch(() => {});
    }
    this.notify();
  }

  retryJob(
    job: TransferJobItem,
    onComplete?: () => void,
    preferResume = true
  ): string | null {
    if (job.sessionId == null || !job.localPath || !job.remotePath) return null;
    const existing = this.tasks.get(job.id);
    const canResumeDownload =
      preferResume &&
      job.direction === "download" &&
      !job.isDirectory &&
      (job.copiedBytes ?? 0) > 0;
    return this.enqueue({
      sessionId: job.sessionId,
      profileId: job.profileId,
      hostName: job.hostName,
      name: job.name,
      remotePath: job.remotePath,
      localPath: job.localPath,
      isDirectory: Boolean(job.isDirectory),
      direction: job.direction,
      sizeBytes: job.sizeBytes,
      initialCopiedBytes: canResumeDownload ? job.copiedBytes : 0,
      resume: canResumeDownload,
      overwrite: existing?.overwrite,
      onComplete: onComplete ?? existing?.onComplete,
    });
  }

  removeJob(id: string) {
    this.tasks.delete(id);
    this.order = this.order.filter((x) => x !== id);
    this.notify();
  }

  clearHistory() {
    for (const [id, task] of this.tasks.entries()) {
      if (task.job.state !== "running" && task.job.state !== "queued") {
        this.tasks.delete(id);
      }
    }
    this.order = this.order.filter((id) => this.tasks.has(id));
    this.notify();
  }

  private pumpAll() {
    const sessions = new Set<number>();
    for (const t of this.tasks.values()) {
      if (t.job.state === "queued" && t.job.sessionId != null) {
        sessions.add(t.job.sessionId);
      }
    }
    for (const sid of sessions) {
      this.pumpSession(sid);
    }
  }

  private pumpSession(sessionId: number) {
    if (this.paused || this.pumpingSessions.has(sessionId)) return;
    const nextTask = [...this.order]
      .reverse()
      .map((id) => this.tasks.get(id))
      .find(
        (t): t is InternalTask =>
          Boolean(t && t.job.sessionId === sessionId && t.job.state === "queued")
      );
    if (!nextTask) return;

    this.pumpingSessions.add(sessionId);
    void this.executeTask(sessionId, nextTask).finally(() => {
      this.pumpingSessions.delete(sessionId);
      if (!this.paused) {
        this.pumpSession(sessionId);
      }
    });
  }

  private async executeTask(sessionId: number, task: InternalTask) {
    task.lastSampleMs = performance.now();
    task.lastSampleBytes = task.resume ? task.job.copiedBytes ?? 0 : 0;
    task.ewmaRate = 0;
    task.job = {
      ...task.job,
      state: "running",
      startedAt: Date.now(),
      error: undefined,
    };
    this.publishJob(task.job);

    try {
      if (task.job.direction === "upload") {
        if (task.job.isDirectory) {
          const parentDir = parentOfRemotePath(task.job.remotePath) || "/";
          try {
            await Backend.sftpUploadDir(sessionId, task.job.localPath, parentDir);
          } catch (dirErr) {
            if (!task.overwrite) throw dirErr;
            // Folder merge fallback when target remote directory already exists
            const mergeDirRecursive = async (localDir: string, remoteTarget: string) => {
              await Backend.sftpMkdir(sessionId, remoteTarget).catch(() => {});
              const listing = await Backend.listLocalDir(localDir);
              for (const child of listing.entries) {
                const childRemote =
                  remoteTarget === "/"
                    ? `/${child.name}`
                    : `${remoteTarget}/${child.name}`;
                if (child.kind === "dir") {
                  await mergeDirRecursive(child.path, childRemote);
                } else if (child.kind === "file") {
                  await Backend.sftpUpload(sessionId, child.path, childRemote, true);
                }
              }
            };
            await mergeDirRecursive(task.job.localPath, task.job.remotePath);
          }
        } else {
          await Backend.sftpUpload(
            sessionId,
            task.job.localPath,
            task.job.remotePath,
            task.overwrite
          );
        }
      } else {
        if (task.job.isDirectory) {
          await Backend.sftpDownloadDir(
            sessionId,
            task.job.remotePath,
            task.job.localPath
          );
        } else {
          await callBackend<void>("sftp_download", {
            sessionId,
            remotePath: task.job.remotePath,
            localPath: task.job.localPath,
            resume: Boolean(task.resume),
          });
        }
      }
      if (task.cancelledByUser) {
        task.job = {
          ...task.job,
          state: "cancelled",
          completedAt: Date.now(),
        };
      } else {
        task.job = {
          ...task.job,
          state: "completed",
          copiedBytes: task.job.sizeBytes ?? task.job.copiedBytes,
          completedAt: Date.now(),
        };
        task.onComplete?.();
      }
      this.publishJob(task.job);
    } catch (err) {
      const msg = String(err);
      const isCancelled =
        task.cancelledByUser || msg.toLowerCase().includes("cancelled");
      task.job = {
        ...task.job,
        state: isCancelled ? "cancelled" : "failed",
        error: isCancelled ? undefined : msg,
        completedAt: Date.now(),
      };
      this.publishJob(task.job);
    }
  }
}

export const sftpTransferQueue = new SftpTransferQueueController();

// Shared Remote Clipboard across compact SFTP and Dual-Pane SFTP Manager
let remoteClipboardState: RemoteClipboardState | null = null;
const clipboardListeners = new Set<() => void>();

export function getRemoteClipboard(): RemoteClipboardState | null {
  return remoteClipboardState;
}

export function setRemoteClipboard(next: RemoteClipboardState | null): void {
  remoteClipboardState = next;
  for (const cb of clipboardListeners) cb();
}

export function subscribeRemoteClipboard(cb: () => void): () => void {
  clipboardListeners.add(cb);
  return () => {
    clipboardListeners.delete(cb);
  };
}
