import React, { useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Terminal as TerminalIcon, Upload, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";

/* ============================================================================
   1. LIVE KEYSTROKE BROADCAST STORE
   Coordinates real-time keystroke mirroring + amber breathing frame on targets
   ============================================================================ */

export interface LiveKeystrokeBroadcastState {
  active: boolean;
  masterTabId: string | null;
  targetSessionIds: number[];
}

class LiveKeystrokeBroadcastStore {
  private state: LiveKeystrokeBroadcastState = {
    active: false,
    masterTabId: null,
    targetSessionIds: [],
  };
  private listeners = new Set<() => void>();

  getState(): LiveKeystrokeBroadcastState {
    return this.state;
  }

  subscribe(fn: () => void): () => void {
    this.listeners.add(fn);
    return () => {
      this.listeners.delete(fn);
    };
  }

  private emit(): void {
    for (const fn of this.listeners) fn();
  }

  setSessionTargets(
    active: boolean,
    masterTabId: string | null,
    targetSessionIds: number[]
  ): void {
    if (!active || targetSessionIds.length === 0) {
      this.state = { active: false, masterTabId: null, targetSessionIds: [] };
    } else {
      this.state = {
        active: true,
        masterTabId,
        targetSessionIds: Array.from(new Set(targetSessionIds)),
      };
    }
    this.emit();
  }

  removeTargetSession(sessionId: number): void {
    const nextTargets = this.state.targetSessionIds.filter(
      (id) => id !== sessionId
    );
    this.setSessionTargets(
      nextTargets.length > 0 && this.state.active,
      this.state.masterTabId,
      nextTargets
    );
  }

  stopAll(): void {
    if (!this.state.active && this.state.targetSessionIds.length === 0) return;
    this.state = { active: false, masterTabId: null, targetSessionIds: [] };
    this.emit();
  }
}

export const liveBroadcastStore = new LiveKeystrokeBroadcastStore();

export function useLiveBroadcastState(): LiveKeystrokeBroadcastState {
  const [st, setSt] = useState<LiveKeystrokeBroadcastState>(() =>
    liveBroadcastStore.getState()
  );
  useEffect(() => {
    return liveBroadcastStore.subscribe(() => {
      setSt(liveBroadcastStore.getState());
    });
  }, []);
  return st;
}

/* ============================================================================
   2. PARAMETERIZED MULTILINE SNIPPETS (`{{paramName}}`)
   ============================================================================ */

export function extractSnippetPlaceholders(command: string): string[] {
  const regex = /\{\{\s*([^{}\s][^{}]*?)\s*\}\}/g;
  const seen = new Set<string>();
  const ordered: string[] = [];
  let match: RegExpExecArray | null;
  while ((match = regex.exec(command)) !== null) {
    const key = match[1].trim();
    if (key && !seen.has(key)) {
      seen.add(key);
      ordered.push(key);
    }
  }
  return ordered;
}

export function applySnippetParameters(
  command: string,
  values: Record<string, string>
): string {
  return command.replace(/\{\{\s*([^{}\s][^{}]*?)\s*\}\}/g, (_m, rawKey) => {
    const k = String(rawKey).trim();
    return values[k] ?? "";
  });
}

export const SnippetParameterModal: React.FC<{
  snippetName: string;
  commandTemplate: string;
  placeholders: string[];
  onClose: () => void;
  onConfirm: (resolvedCommand: string) => void;
}> = ({ snippetName, commandTemplate, placeholders, onClose, onConfirm }) => {
  const { t } = useI18n();
  const [values, setValues] = useState<Record<string, string>>(() => {
    const init: Record<string, string> = {};
    for (const p of placeholders) init[p] = "";
    return init;
  });

  const preview = applySnippetParameters(commandTemplate, values);

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 370 }}
      onClick={onClose}
    >
      <div
        className="fs-modal"
        style={{ width: 440, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <TerminalIcon size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 14.5 }}>
            {`${t("term.snippetParamsTitle")} · ${snippetName}`}
          </strong>
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
          {placeholders.map((param, idx) => (
            <div
              key={param}
              style={{
                display: "grid",
                gridTemplateColumns: "120px 1fr",
                alignItems: "center",
                gap: 8,
              }}
            >
              <span className="fs-mono" style={{ fontSize: 11.5 }}>
                {`{{${param}}}`}
              </span>
              <input
                autoFocus={idx === 0}
                className="fs-input fs-mono"
                placeholder={param}
                value={values[param] ?? ""}
                onChange={(e) =>
                  setValues((prev) => ({ ...prev, [param]: e.target.value }))
                }
                onKeyDown={(e) => {
                  if (e.key === "Enter" && idx === placeholders.length - 1) {
                    onConfirm(preview);
                  }
                }}
              />
            </div>
          ))}
        </div>

        <pre
          className="fs-mono"
          style={{
            margin: 0,
            padding: 8,
            borderRadius: 5,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            fontSize: 11,
            maxHeight: 110,
            overflow: "auto",
            whiteSpace: "pre-wrap",
          }}
        >
          {preview}
        </pre>

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => onConfirm(preview)}
          >
            {t("term.insertToTerminal")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

/* ============================================================================
   3. PTY STREAM FILE UPLOAD (Works inside `sudo su -` / root shell without SFTP)
   ============================================================================ */

function arrayBufferToBase64(buffer: ArrayBuffer): string {
  const bytes = new Uint8Array(buffer);
  let binary = "";
  const step = 0x8000;
  for (let i = 0; i < bytes.length; i += step) {
    binary += String.fromCharCode(...bytes.subarray(i, i + step));
  }
  return btoa(binary);
}

export const TerminalStreamUploadModal: React.FC<{
  open: boolean;
  sessionId: number | null;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ open, sessionId, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  const [busy, setBusy] = useState(false);
  const [progressPct, setProgressPct] = useState(0);
  const [fileName, setFileName] = useState("");
  const [err, setErr] = useState<string | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

  if (!open || sessionId == null) return null;

  const handleFileChosen = async (file: File) => {
    const MAX_STREAM_UPLOAD_BYTES = 20 * 1024 * 1024; // 20 MiB cap
    if (file.size > MAX_STREAM_UPLOAD_BYTES) {
      setErr("File exceeds 20 MiB inline PTY stream limit; please use SFTP.");
      return;
    }
    setBusy(true);
    setErr(null);
    setProgressPct(0);
    // Preserve full UTF-8 Chinese/Unicode filenames; strip only path slashes & control chars!
    const displayName =
      file.name.replace(/[/\\\x00-\x1f\x7f]/g, "_").trim() || "upload.bin";
    const shellEscapedName = displayName.replace(/'/g, "'\\''");
    setFileName(displayName);
    const tmpName = `.fs_stream_${Date.now()}.b64`;

    try {
      const buf = await file.arrayBuffer();
      const b64 = arrayBufferToBase64(buf);
      const chunkSize = 2048;
      await Backend.writeTerminal(sessionId, `rm -f '${tmpName}'\r`);
      for (let offset = 0; offset < b64.length; offset += chunkSize) {
        const slice = b64.slice(offset, offset + chunkSize);
        await Backend.writeTerminal(
          sessionId,
          `printf '%s' '${slice}' >> '${tmpName}'\r`
        );
        setProgressPct(
          Math.min(
            99,
            Math.round(((offset + slice.length) / Math.max(1, b64.length)) * 100)
          )
        );
        await new Promise((r) => setTimeout(r, 12));
      }
      await Backend.writeTerminal(
        sessionId,
        `(base64 -d '${tmpName}' 2>/dev/null || base64 -D '${tmpName}') > '${shellEscapedName}' && rm -f '${tmpName}'\r`
      );
      setProgressPct(100);
      onStatusMessage(t("term.streamUploadDone", displayName));
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 370 }}
      onClick={() => !busy && onClose()}
    >
      <div
        className="fs-modal"
        style={{ width: 450, padding: 16, gap: 12 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Upload size={15} color="var(--fs-accent)" />
            <strong style={{ fontSize: 14.5 }}>
              {t("term.streamUploadTitle")}
            </strong>
          </div>
          <button
            type="button"
            className="fs-btn-icon sm"
            disabled={busy}
            onClick={onClose}
          >
            <X size={13} />
          </button>
        </div>

        <div style={{ fontSize: 11.5, color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("term.streamUploadHint")}
        </div>

        <input
          ref={fileInputRef}
          type="file"
          style={{ display: "none" }}
          onChange={(e) => {
            const f = e.target.files?.[0];
            if (f) void handleFileChosen(f);
          }}
        />

        {busy && (
          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <div
              className="fs-mono"
              style={{
                display: "flex",
                justifyContent: "space-between",
                fontSize: 11,
              }}
            >
              <span>{fileName}</span>
              <span>{`${progressPct}%`}</span>
            </div>
            <div className="fs-transfer-meter">
              <div
                className="fs-transfer-meter-fill"
                style={{ width: `${progressPct}%` }}
              />
            </div>
          </div>
        )}

        {err && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>
        )}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button
            type="button"
            className="fs-btn"
            disabled={busy}
            onClick={onClose}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy}
            onClick={() => fileInputRef.current?.click()}
          >
            <Upload size={12} />
            <span>{t("term.streamUploadPick")}</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
