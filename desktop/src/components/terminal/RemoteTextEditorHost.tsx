import React, { useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  AlertCircle,
  Eye,
  FileCode2,
  RefreshCw,
  Save,
  Search,
  ShieldCheck,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { RemoteTextSnapshot } from "../../types";
import {
  detectSyntaxLanguage,
  type DropdownChoice,
  SYNTAX_LANGUAGE_LABELS,
  SyntaxCodeEditor,
  type SyntaxLanguage,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import { buildCompactLineDiff } from "./terminalOutputEnhancer";

/* ============================================================================
   Non-Blocking Multi-File Syntax Remote Text Editor (760×540 floating window)
   Never closes on backdrop click; supports tabs, 512 KiB preview & SHA-256 guard
   ============================================================================ */

const PREVIEW_LIMIT_BYTES = 512 * 1024;
const MAX_FULL_FILE_BYTES = 10 * 1024 * 1024;

function normalizeBackendError(err: unknown): string {
  return String(err).replace(/^Error:\s*/i, "").trim();
}

export interface RemoteEditorTabDoc {
  id: string;
  sessionId: number;
  hostDisplay: string;
  path: string;
  name: string;
  content: string;
  savedContent: string;
  digest: string;
  encoding: string;
  lineEnding: string;
  totalBytes: number;
  loadedBytes: number;
  hasMore: boolean;
  language: SyntaxLanguage;
  cursorLine: number;
  cursorCol: number;
  totalLines: number;
  saving?: boolean;
  reloading?: boolean;
  error?: string | null;
}

export function createRemoteEditorTabDoc(params: {
  sessionId: number;
  hostDisplay: string;
  snap: RemoteTextSnapshot;
  fullLoad?: boolean;
}): RemoteEditorTabDoc {
  const { sessionId, hostDisplay, snap, fullLoad = false } = params;
  const name = snap.path.split("/").pop() || snap.path;
  const rawTotal = snap.byteLength ?? new TextEncoder().encode(snap.content).length;
  const shouldPreview = !fullLoad && rawTotal > PREVIEW_LIMIT_BYTES && snap.content.length > PREVIEW_LIMIT_BYTES;
  let initialText = snap.content;
  let loadedBytes = rawTotal;
  let truncatedByCap = false;

  if (shouldPreview) {
    let sliceEnd = PREVIEW_LIMIT_BYTES;
    const nl = snap.content.lastIndexOf("\n", PREVIEW_LIMIT_BYTES);
    if (nl > PREVIEW_LIMIT_BYTES * 0.6) {
      sliceEnd = nl;
    }
    initialText = snap.content.slice(0, sliceEnd);
    loadedBytes = new TextEncoder().encode(initialText).length;
  } else if (snap.content.length > MAX_FULL_FILE_BYTES) {
    initialText = snap.content.slice(0, MAX_FULL_FILE_BYTES);
    loadedBytes = MAX_FULL_FILE_BYTES;
    truncatedByCap = true;
  }

  const language = detectSyntaxLanguage(snap.path, initialText.slice(0, 1024));
  const totalLines = Math.max(1, initialText.split("\n").length);

  return {
    id: `${sessionId}::${snap.path}`,
    sessionId,
    hostDisplay,
    path: snap.path,
    name,
    content: initialText,
    savedContent: initialText,
    digest: snap.digest,
    encoding: snap.encoding || "UTF-8",
    lineEnding: (snap.lineEnding || "LF").toUpperCase(),
    totalBytes: rawTotal,
    loadedBytes,
    hasMore: shouldPreview || truncatedByCap,
    language,
    cursorLine: 1,
    cursorCol: 1,
    totalLines,
    error: null,
  };
}

export interface RemoteTextEditorHostProps {
  docs: RemoteEditorTabDoc[];
  activeDocId: string | null;
  onSelectDoc: (id: string) => void;
  onUpdateDoc: (id: string, patch: Partial<RemoteEditorTabDoc>) => void;
  onCloseDoc: (id: string) => void;
  onCloseAllDocs: () => void;
  onToast: (msg: string) => void;
}

export const RemoteTextEditorHost: React.FC<RemoteTextEditorHostProps> = ({
  docs,
  activeDocId,
  onSelectDoc,
  onUpdateDoc,
  onCloseDoc,
  onCloseAllDocs,
  onToast,
}) => {
  const { t } = useI18n();
  const [pos, setPos] = useState<{ x: number; y: number } | null>(null);
  const [size, setSize] = useState<{ w: number; h: number }>({
    w: 780,
    h: 560,
  });
  const [showFindBar, setShowFindBar] = useState(false);
  const [findText, setFindText] = useState("");
  const [replaceText, setReplaceText] = useState("");
  const [showDiffPreview, setShowDiffPreview] = useState(false);
  const [pendingDiscard, setPendingDiscard] = useState<
    { kind: "tab"; id: string } | { kind: "all" } | null
  >(null);
  const dragRef = useRef<{
    startX: number;
    startY: number;
    origX: number;
    origY: number;
  } | null>(null);

  const activeDoc = useMemo(
    () => docs.find((d) => d.id === activeDocId) ?? docs[0] ?? null,
    [docs, activeDocId]
  );

  const langChoices = useMemo<DropdownChoice<SyntaxLanguage>[]>(
    () =>
      (Object.entries(SYNTAX_LANGUAGE_LABELS) as [SyntaxLanguage, string][]).map(
        ([value, label]) => ({ value, label })
      ),
    []
  );

  useEffect(() => {
    if (docs.length > 0 && pos === null) {
      const x = Math.max(24, Math.round((window.innerWidth - 760) / 2));
      const y = Math.max(46, Math.round((window.innerHeight - 540) / 2));
      setPos({ x, y });
    }
  }, [docs.length, pos]);

  if (!activeDoc || docs.length === 0) return null;

  const isDirty = (d: RemoteEditorTabDoc) =>
    !d.hasMore && d.content !== d.savedContent;

  const handleSave = async (doc: RemoteEditorTabDoc) => {
    if (doc.saving || doc.reloading || doc.hasMore) return;
    onUpdateDoc(doc.id, { saving: true, error: null });
    try {
      const newDigest = await Backend.sftpSaveText(
        doc.sessionId,
        doc.path,
        doc.digest,
        doc.content,
        doc.encoding,
        doc.lineEnding
      );
      onUpdateDoc(doc.id, {
        digest: newDigest,
        savedContent: doc.content,
        totalBytes: new TextEncoder().encode(doc.content).length,
        loadedBytes: new TextEncoder().encode(doc.content).length,
        saving: false,
        error: null,
      });
      onToast(t("远端文件已保存"));
    } catch (err) {
      const msg = t(normalizeBackendError(err));
      onUpdateDoc(doc.id, {
        saving: false,
        error: msg,
      });
      onToast(msg);
    }
  };

  const handleReload = async (doc: RemoteEditorTabDoc, fullLoad = true) => {
    if (doc.saving || doc.reloading) return;
    onUpdateDoc(doc.id, { reloading: true, error: null });
    try {
      const snap = await Backend.sftpReadText(doc.sessionId, doc.path);
      const cappedSnap: RemoteTextSnapshot =
        fullLoad && snap.content.length > MAX_FULL_FILE_BYTES
          ? { ...snap, content: snap.content.slice(0, MAX_FULL_FILE_BYTES) }
          : snap;
      const fresh = createRemoteEditorTabDoc({
        sessionId: doc.sessionId,
        hostDisplay: doc.hostDisplay,
        snap: cappedSnap,
        fullLoad,
      });
      onUpdateDoc(doc.id, {
        ...fresh,
        language: doc.language,
        reloading: false,
      });
    } catch (err) {
      const msg = t(normalizeBackendError(err));
      onUpdateDoc(doc.id, {
        reloading: false,
        error: msg,
      });
      onToast(msg);
    }
  };

  const requestCloseTab = (doc: RemoteEditorTabDoc) => {
    if (isDirty(doc)) {
      setPendingDiscard({ kind: "tab", id: doc.id });
    } else {
      onCloseDoc(doc.id);
    }
  };

  const requestCloseWindow = () => {
    if (docs.some(isDirty)) {
      setPendingDiscard({ kind: "all" });
    } else {
      onCloseAllDocs();
    }
  };

  const startDragHeader = (e: React.MouseEvent<HTMLDivElement>) => {
    if ((e.target as HTMLElement).closest("button, input, [role='listbox']")) {
      return;
    }
    const curX = pos?.x ?? Math.max(24, Math.round((window.innerWidth - 760) / 2));
    const curY = pos?.y ?? Math.max(46, Math.round((window.innerHeight - 540) / 2));
    dragRef.current = {
      startX: e.clientX,
      startY: e.clientY,
      origX: curX,
      origY: curY,
    };
    const onMove = (ev: MouseEvent) => {
      if (!dragRef.current) return;
      const nx = Math.max(
        8,
        Math.min(
          window.innerWidth - 220,
          dragRef.current.origX + (ev.clientX - dragRef.current.startX)
        )
      );
      const ny = Math.max(
        36,
        Math.min(
          window.innerHeight - 120,
          dragRef.current.origY + (ev.clientY - dragRef.current.startY)
        )
      );
      setPos({ x: nx, y: ny });
    };
    const onUp = () => {
      dragRef.current = null;
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  const left = pos?.x ?? Math.max(24, Math.round((window.innerWidth - 760) / 2));
  const top = pos?.y ?? Math.max(46, Math.round((window.innerHeight - 540) / 2));
  const activeDirty = isDirty(activeDoc);

  return createPortal(
    <>
      <div
        className="fs-modal"
        style={{
          position: "fixed",
          left,
          top,
          zIndex: 250,
          width: size.w,
          height: size.h,
          maxWidth: "95vw",
          maxHeight: "90vh",
          display: "flex",
          flexDirection: "column",
        }}
        onKeyDown={(e) => {
          if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
            e.preventDefault();
            e.stopPropagation();
            if (activeDirty) setShowDiffPreview(true);
          } else if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "f") {
            e.preventDefault();
            e.stopPropagation();
            setShowFindBar((v) => !v);
          }
        }}
      >
        {/* Multi-File Document Tab Strip (Draggable Window Chrome) */}
        <div
          onMouseDown={startDragHeader}
          style={{
            height: 34,
            minHeight: 34,
            padding: "0 8px",
            background: "var(--fs-toolbar)",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 4,
            cursor: "move",
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 4,
              flex: 1,
              minWidth: 0,
              overflowX: "auto",
            }}
          >
            {docs.map((d) => {
              const selected = d.id === activeDoc.id;
              const dirty = isDirty(d);
              return (
                <button
                  key={d.id}
                  type="button"
                  className={`fs-doc-tab ${selected ? "active" : ""}`}
                  onClick={() => onSelectDoc(d.id)}
                  title={`${d.hostDisplay}:${d.path}`}
                >
                  <FileCode2 size={12} color="var(--fs-accent)" />
                  <span
                    style={{
                      maxWidth: 150,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {d.name}
                  </span>
                  {dirty && (
                    <span
                      style={{
                        color: "var(--fs-copper)",
                        fontSize: 11,
                        lineHeight: 1,
                      }}
                    >
                      ●
                    </span>
                  )}
                  <span
                    role="button"
                    tabIndex={0}
                    className="fs-tab-close"
                    style={{ width: 16, height: 16 }}
                    onClick={(ev) => {
                      ev.stopPropagation();
                      requestCloseTab(d);
                    }}
                  >
                    <X size={10} />
                  </span>
                </button>
              );
            })}
          </div>

          <button
            type="button"
            className="fs-btn-icon sm"
            title={t("common.close")}
            onClick={requestCloseWindow}
          >
            <X size={13} />
          </button>
        </div>

        {/* Document Sub-Header: <user@host> + <remotePath> + Language + Reload + Save */}
        <div
          style={{
            padding: "8px 14px",
            borderBottom: "1px solid var(--fs-track)",
            background: "var(--fs-surface)",
            display: "flex",
            alignItems: "center",
            gap: 10,
          }}
        >
          <div style={{ flex: 1, minWidth: 0 }}>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                fontSize: 12,
                fontWeight: 600,
              }}
            >
              <span>{activeDoc.hostDisplay}</span>
              {activeDirty && (
                <span
                  style={{
                    fontSize: 10.5,
                    color: "var(--fs-copper)",
                    fontWeight: 600,
                  }}
                >
                  ● {t("未保存")}
                </span>
              )}
            </div>
            <div
              className="fs-mono"
              title={activeDoc.path}
              style={{
                fontSize: 11,
                color: "var(--fs-muted)",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {activeDoc.path}
            </div>
          </div>

          <WorkbenchDropdown
            compact
            value={activeDoc.language}
            choices={langChoices}
            onChange={(lang) => onUpdateDoc(activeDoc.id, { language: lang })}
            style={{ width: 124 }}
            ariaLabel={t("语法高亮")}
          />

          <button
            type="button"
            className={`fs-btn compact ${showFindBar ? "fs-btn-primary" : ""}`}
            onClick={() => setShowFindBar((v) => !v)}
          >
            <Search size={11} />
            <span>Ctrl+F</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            disabled={Boolean(activeDoc.saving || activeDoc.reloading)}
            onClick={() => void handleReload(activeDoc, !activeDoc.hasMore)}
          >
            <RefreshCw size={11} />
            <span>{t("重新载入")}</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            disabled={!activeDirty}
            onClick={() => setShowDiffPreview((v) => !v)}
          >
            <Eye size={11} />
            <span>Diff</span>
          </button>

          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={Boolean(
              activeDoc.saving || activeDoc.reloading || activeDoc.hasMore
            )}
            title="Ctrl/Cmd+S"
            onClick={() => {
              if (activeDirty && !showDiffPreview) {
                setShowDiffPreview(true);
              } else {
                setShowDiffPreview(false);
                void handleSave(activeDoc);
              }
            }}
          >
            <Save size={11} />
            <span>{t("common.save")}</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            onClick={() => requestCloseTab(activeDoc)}
          >
            {t("common.close")}
          </button>
        </div>

        {/* Large File > 24 KiB Preview Banner */}
        {activeDoc.hasMore && (
          <div
            style={{
              padding: "6px 14px",
              background: "var(--fs-selected)",
              borderBottom: "1px solid var(--fs-track)",
              display: "flex",
              alignItems: "center",
              gap: 10,
              fontSize: 11,
            }}
          >
            <span className="fs-mono" style={{ flex: 1 }}>
              {`${t("已加载前")} ${(activeDoc.loadedBytes / 1024).toFixed(
                1
              )} KiB / ${t("共")} ${(activeDoc.totalBytes / 1024).toFixed(
                1
              )} KiB`}
            </span>
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={Boolean(activeDoc.reloading)}
              onClick={() => void handleReload(activeDoc, true)}
            >
              {t("加载完整文件")}
            </button>
          </div>
        )}

        {/* Error Strip */}
        {activeDoc.error && (
          <div
            style={{
              padding: "6px 14px",
              background: "rgba(246, 164, 156, 0.12)",
              borderBottom: "1px solid var(--fs-track)",
              color: "var(--fs-error)",
              fontSize: 11,
              display: "flex",
              alignItems: "center",
              gap: 6,
            }}
          >
            <AlertCircle size={12} />
            <span style={{ flex: 1 }}>{activeDoc.error}</span>
          </div>
        )}

        {(activeDoc.saving || activeDoc.reloading) && (
          <div className="fs-activity-line" />
        )}

        {showFindBar && (
          <div
            style={{
              padding: "6px 14px",
              borderBottom: "1px solid var(--fs-track)",
              background: "var(--fs-listing)",
              display: "flex",
              alignItems: "center",
              gap: 6,
            }}
          >
            <input
              className="fs-input"
              style={{ height: 24, width: 180 }}
              placeholder="Find…"
              value={findText}
              onChange={(e) => setFindText(e.target.value)}
            />
            <input
              className="fs-input"
              style={{ height: 24, width: 180 }}
              placeholder="Replace…"
              value={replaceText}
              onChange={(e) => setReplaceText(e.target.value)}
            />
            <button
              type="button"
              className="fs-btn compact"
              disabled={!findText}
              onClick={() => {
                if (!findText) return;
                const next = activeDoc.content.replace(findText, replaceText);
                onUpdateDoc(activeDoc.id, { content: next });
              }}
            >
              Replace
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={!findText}
              onClick={() => {
                if (!findText) return;
                const next = activeDoc.content
                  .split(findText)
                  .join(replaceText);
                onUpdateDoc(activeDoc.id, { content: next });
              }}
            >
              Replace All
            </button>
          </div>
        )}

        {/* Syntax Code Editor Body or Pre-Save Diff Preview */}
        <div
          style={{
            flex: 1,
            minHeight: 0,
            padding: 8,
            display: "flex",
            flexDirection: "column",
            background: "var(--fs-surface)",
          }}
        >
          {showDiffPreview ? (
            <div
              style={{
                flex: 1,
                display: "flex",
                flexDirection: "column",
                gap: 6,
                minHeight: 0,
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "space-between",
                  fontSize: 12,
                }}
              >
                <strong>{t("sftp.preSaveDiffTitle")}</strong>
                <div style={{ display: "flex", gap: 6 }}>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => setShowDiffPreview(false)}
                  >
                    {t("common.back")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    onClick={() => {
                      setShowDiffPreview(false);
                      void handleSave(activeDoc);
                    }}
                  >
                    {t("sftp.confirmOverwriteSave")}
                  </button>
                </div>
              </div>
              <div
                className="fs-mono"
                style={{
                  flex: 1,
                  overflow: "auto",
                  padding: 10,
                  borderRadius: 6,
                  background: "var(--fs-listing)",
                  fontSize: 11,
                }}
              >
                {buildCompactLineDiff(
                  activeDoc.savedContent,
                  activeDoc.content
                ).map((r, i) => (
                  <div
                    key={i}
                    style={{
                      color:
                        r.kind === "add"
                          ? "var(--fs-good)"
                          : r.kind === "del"
                          ? "var(--fs-error)"
                          : "var(--fs-muted)",
                    }}
                  >
                    {r.text}
                  </div>
                ))}
              </div>
            </div>
          ) : (
            <SyntaxCodeEditor
              value={activeDoc.content}
              language={activeDoc.language}
              readOnly={Boolean(
                activeDoc.hasMore || activeDoc.saving || activeDoc.reloading
              )}
              style={{ flex: 1, minHeight: 0 }}
              onChange={(next) => {
                onUpdateDoc(activeDoc.id, {
                  content: next,
                  totalLines: Math.max(1, next.split("\n").length),
                });
              }}
              onCursorChange={(info) => {
                if (
                  info.line !== activeDoc.cursorLine ||
                  info.column !== activeDoc.cursorCol ||
                  info.totalLines !== activeDoc.totalLines
                ) {
                  onUpdateDoc(activeDoc.id, {
                    cursorLine: info.line,
                    cursorCol: info.column,
                    totalLines: info.totalLines,
                  });
                }
              }}
            />
          )}
        </div>

        {/* Footer Status Strip */}
        <div
          style={{
            height: 30,
            minHeight: 30,
            padding: "0 14px",
            borderTop: "1px solid var(--fs-track)",
            background: "var(--fs-toolbar)",
            display: "flex",
            alignItems: "center",
            gap: 10,
            fontSize: 11,
            color: "var(--fs-muted)",
          }}
        >
          <span
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 4,
              flex: 1,
              minWidth: 0,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            <ShieldCheck size={12} color="var(--fs-good)" />
            <span>{t("保存前自动校验 SHA-256，防止覆盖并发修改")}</span>
          </span>

          <span className="fs-mono">
            {`${t("第")} ${activeDoc.cursorLine} ${t("行")}，${t("第")} ${
              activeDoc.cursorCol
            } ${t("列")} · ${t("共")} ${activeDoc.totalLines} ${t("行")}`}
          </span>
          <span>|</span>
          <span className="fs-mono">{activeDoc.encoding}</span>
          <span>|</span>
          <span className="fs-mono">{activeDoc.lineEnding.toUpperCase()}</span>
        </div>

        {/* Bottom-Right Resizable Grip */}
        <div
          onMouseDown={(e) => {
            e.preventDefault();
            e.stopPropagation();
            const sx = e.clientX;
            const sy = e.clientY;
            const sw = size.w;
            const sh = size.h;
            const onMove = (ev: MouseEvent) => {
              setSize({
                w: Math.max(520, Math.min(window.innerWidth - 30, sw + (ev.clientX - sx))),
                h: Math.max(360, Math.min(window.innerHeight - 50, sh + (ev.clientY - sy))),
              });
            };
            const onUp = () => {
              window.removeEventListener("mousemove", onMove);
              window.removeEventListener("mouseup", onUp);
            };
            window.addEventListener("mousemove", onMove);
            window.addEventListener("mouseup", onUp);
          }}
          style={{
            position: "absolute",
            right: 0,
            bottom: 0,
            width: 14,
            height: 14,
            cursor: "nwse-resize",
          }}
        />
      </div>

      {/* Unsaved Changes Guard */}
      {pendingDiscard && (
        <WorkbenchConfirmAlert
          title={t("保存更改？")}
          message={t("当前远端文件有未保存的修改。放弃更改将丢弃本次未上传的编辑内容。")}
          confirmLabel={t("放弃更改")}
          cancelLabel={t("继续编辑")}
          danger
          onCancel={() => setPendingDiscard(null)}
          onConfirm={() => {
            const action = pendingDiscard;
            setPendingDiscard(null);
            if (action.kind === "tab") {
              onCloseDoc(action.id);
            } else {
              onCloseAllDocs();
            }
          }}
        />
      )}
    </>,
    document.body
  );
};
