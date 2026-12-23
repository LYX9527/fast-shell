import React, { useEffect, useRef, useState } from "react";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { Backend, isTauriRuntime } from "../../api";
import type { SftpEntry } from "../../types";

/* ============================================================================
   Shared Tauri v2 + HTML5 SFTP Drop-Zone Hook & Terminal CWD / Settings Sync
   ============================================================================ */

const latestSessionCwds = new Map<number, string>();

export function recordSessionCwd(sessionId: number, cwd: string): void {
  latestSessionCwds.set(sessionId, cwd);
}

export function getLatestSessionCwd(sessionId?: number): string | null {
  if (sessionId == null) return null;
  return latestSessionCwds.get(sessionId) ?? null;
}

let cachedHideHiddenFiles = false;
const sftpSettingsSubs = new Set<(hide: boolean) => void>();

export function getSftpHideHiddenFiles(): boolean {
  return cachedHideHiddenFiles;
}

export function setSftpHideHiddenFiles(next: boolean): void {
  cachedHideHiddenFiles = next;
  for (const cb of sftpSettingsSubs) cb(next);
  window.dispatchEvent(
    new CustomEvent("fastshell:sftp-settings-change", {
      detail: { sftpHideHiddenFiles: next },
    })
  );
}

export function useSftpHideHiddenFiles(initial?: boolean): [boolean, (next: boolean) => void] {
  const [hide, setHide] = useState<boolean>(() =>
    initial !== undefined ? initial : cachedHideHiddenFiles
  );

  useEffect(() => {
    if (initial !== undefined && initial !== cachedHideHiddenFiles) {
      cachedHideHiddenFiles = initial;
      setHide(initial);
    }
  }, [initial]);

  useEffect(() => {
    const sub = (val: boolean) => setHide(val);
    sftpSettingsSubs.add(sub);
    const onEvt = (ev: Event) => {
      const detail = (ev as CustomEvent<{ sftpHideHiddenFiles?: boolean }>).detail;
      if (typeof detail?.sftpHideHiddenFiles === "boolean") {
        cachedHideHiddenFiles = detail.sftpHideHiddenFiles;
        setHide(detail.sftpHideHiddenFiles);
      }
    };
    window.addEventListener("fastshell:sftp-settings-change", onEvt);
    return () => {
      sftpSettingsSubs.delete(sub);
      window.removeEventListener("fastshell:sftp-settings-change", onEvt);
    };
  }, []);

  return [hide, setSftpHideHiddenFiles];
}

export function useSftpOSFileDropZone(params: {
  enabled: boolean;
  zoneKind: "remote" | "local";
  zoneRef: React.RefObject<HTMLDivElement | null>;
  onDropEntries: (entries: SftpEntry[]) => void;
  onInvalidDrop?: (msg: string) => void;
}): {
  isDropHovering: boolean;
  html5Handlers: {
    onDragOver: (e: React.DragEvent<HTMLDivElement>) => void;
    onDragLeave: (e: React.DragEvent<HTMLDivElement>) => void;
    onDrop: (e: React.DragEvent<HTMLDivElement>) => void;
  };
} {
  const { enabled, zoneKind, zoneRef, onDropEntries, onInvalidDrop } = params;
  const [isDropHovering, setIsDropHovering] = useState(false);
  const hoveringRef = useRef(false);
  const latestCallbacks = useRef({ enabled, onDropEntries, onInvalidDrop });
  latestCallbacks.current = { enabled, onDropEntries, onInvalidDrop };

  const setHover = (val: boolean) => {
    hoveringRef.current = val;
    setIsDropHovering(val);
  };

  useEffect(() => {
    if (!enabled) {
      setHover(false);
      return;
    }
    if (!isTauriRuntime()) return;

    let cancelled = false;
    let unlisten: (() => void) | null = null;

    const hitMatchesThisZone = (physX: number, physY: number): boolean => {
      const el = zoneRef.current;
      if (!el) return false;
      const dpr = window.devicePixelRatio || 1;
      const cssX = physX / dpr;
      const cssY = physY / dpr;
      const topHit = document.elementFromPoint(cssX, cssY);
      const closestZone = topHit?.closest("[data-sftp-drop-zone]");
      return closestZone === el;
    };

    void getCurrentWindow()
      .onDragDropEvent(async (event) => {
        if (cancelled || !latestCallbacks.current.enabled) return;
        const payload = event.payload;
        if (payload.type === "enter" || payload.type === "over") {
          const hit = hitMatchesThisZone(payload.position.x, payload.position.y);
          setHover(hit);
        } else if (payload.type === "leave") {
          setHover(false);
        } else if (payload.type === "drop") {
          const wasHovered =
            hitMatchesThisZone(payload.position.x, payload.position.y) ||
            hoveringRef.current;
          setHover(false);
          if (!wasHovered || zoneKind !== "remote") return;
          const paths = payload.paths || [];
          if (paths.length === 0) return;
          try {
            const stats = await Backend.statLocalPaths(paths);
            if (stats.length > 0) {
              latestCallbacks.current.onDropEntries(stats);
            }
          } catch (err) {
            latestCallbacks.current.onInvalidDrop?.(String(err));
          }
        }
      })
      .then((fn) => {
        if (cancelled) fn();
        else unlisten = fn;
      })
      .catch(() => {});

    return () => {
      cancelled = true;
      if (unlisten) unlisten();
    };
  }, [enabled, zoneKind, zoneRef]);

  const onDragOver = (e: React.DragEvent<HTMLDivElement>) => {
    if (!enabled || zoneKind !== "remote") return;
    if (e.dataTransfer?.types?.includes("Files")) {
      e.preventDefault();
      e.stopPropagation();
      e.dataTransfer.dropEffect = "copy";
      if (!isDropHovering) setHover(true);
    }
  };

  const onDragLeave = (e: React.DragEvent<HTMLDivElement>) => {
    if (!enabled) return;
    const related = e.relatedTarget as Node | null;
    if (related && zoneRef.current?.contains(related)) return;
    setHover(false);
  };

  const onDrop = async (e: React.DragEvent<HTMLDivElement>) => {
    if (!enabled || zoneKind !== "remote") return;
    e.preventDefault();
    e.stopPropagation();
    setHover(false);
    // When running inside Tauri v2, onDragDropEvent provides canonical OS paths.
    if (isTauriRuntime()) return;
    const files = Array.from(e.dataTransfer?.files || []);
    const paths = files
      .map((f) => (f as File & { path?: string }).path)
      .filter((p): p is string => Boolean(p));
    if (paths.length > 0) {
      try {
        const stats = await Backend.statLocalPaths(paths);
        if (stats.length > 0) onDropEntries(stats);
      } catch (err) {
        onInvalidDrop?.(String(err));
      }
    }
  };

  return {
    isDropHovering,
    html5Handlers: { onDragOver, onDragLeave, onDrop },
  };
}
