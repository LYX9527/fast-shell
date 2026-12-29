import React, { useState } from "react";
import { createPortal } from "react-dom";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ArrowDown,
  ArrowUp,
  ClipboardList,
  FileCode,
  FileText,
  Loader2,
  Plus,
  ShieldCheck,
  Trash2,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";
import {
  redactIncidentText,
  useIncidentPinboard,
} from "./incidentPinboardStore";

export const IncidentPinboardDrawer: React.FC<{
  open: boolean;
  onClose: () => void;
  onToast: (msg: string) => void;
}> = ({ open, onClose, onToast }) => {
  const { t } = useI18n();
  const { doc, pinEvidence, updateMeta, removeItem, moveItem, clearAll } =
    useIncidentPinboard();
  const [redactSecrets, setRedactSecrets] = useState(true);
  const [noteText, setNoteText] = useState("");
  const [exporting, setExporting] = useState(false);
  const [confirmClear, setConfirmClear] = useState(false);

  if (!open) return null;

  const handleExport = async (format: "markdown" | "html") => {
    const ext = format === "html" ? "html" : "md";
    const out = await saveFileDialog({
      defaultPath: `incident_postmortem_${Date.now()}.${ext}`,
    });
    if (!out) return;
    setExporting(true);
    try {
      const preparedDoc = redactSecrets
        ? {
            ...doc,
            summary: redactIncidentText(doc.summary),
            rootCause: redactIncidentText(doc.rootCause),
            actionItems: redactIncidentText(doc.actionItems),
            items: doc.items.map((it) => ({
              ...it,
              content: redactIncidentText(it.content),
            })),
          }
        : doc;
      const savedPath = await Backend.exportIncidentReport({
        outputPath: out,
        format,
        redactSecrets,
        reportJson: JSON.stringify(preparedDoc),
      });
      onToast(t("inc.exportedToast", savedPath || out));
    } catch (e) {
      onToast(String(e));
    } finally {
      setExporting(false);
    }
  };

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ justifyContent: "flex-end", alignItems: "stretch" }}
      onClick={onClose}
    >
      <div
        className="fs-modal"
        style={{
          width: "min(680px, 92vw)",
          height: "100vh",
          maxHeight: "100vh",
          borderRadius: 0,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 10,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header */}
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
          }}
        >
          <strong style={{ fontSize: 14.5, display: "flex", alignItems: "center", gap: 7 }}>
            <ClipboardList size={15} color="var(--fs-accent)" />
            <span>{t("inc.drawerTitle")}</span>
          </strong>
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            {doc.items.length > 0 && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setConfirmClear(true)}
              >
                <Trash2 size={11} />
                <span>{t("inc.clearAllBtn")}</span>
              </button>
            )}
            <button type="button" className="fs-btn-icon sm" onClick={onClose}>
              <X size={14} />
            </button>
          </div>
        </div>

        {/* Zero-Trust Redaction Switch Banner */}
        <div
          style={{
            padding: "7px 10px",
            borderRadius: 6,
            background: "rgba(184, 167, 217, 0.12)",
            border: "1px solid var(--fs-edge)",
            display: "flex",
            alignItems: "center",
            gap: 8,
          }}
        >
          <ShieldCheck size={14} color="var(--fs-good)" />
          <WorkbenchSwitch
            checked={redactSecrets}
            onChange={setRedactSecrets}
            label={t("inc.redactToggle")}
          />
        </div>

        {/* Metadata Form */}
        <div style={{ display: "grid", gridTemplateColumns: "1fr 125px 150px", gap: 7 }}>
          <input
            className="fs-input"
            placeholder={t("inc.titleLabel")}
            value={doc.title}
            onChange={(e) => updateMeta({ title: e.target.value })}
          />
          <WorkbenchDropdown
            compact
            value={doc.severity}
            onChange={(v) =>
              updateMeta({
                severity: v as "SEV-1" | "SEV-2" | "SEV-3" | "SEV-4",
              })
            }
            choices={[
              { value: "SEV-1", label: "SEV-1 Critical" },
              { value: "SEV-2", label: "SEV-2 High" },
              { value: "SEV-3", label: "SEV-3 Medium" },
              { value: "SEV-4", label: "SEV-4 Low" },
            ]}
          />
          <input
            className="fs-input"
            placeholder={t("inc.ownerLabel")}
            value={doc.owner}
            onChange={(e) => updateMeta({ owner: e.target.value })}
          />
        </div>

        <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 7 }}>
          <textarea
            className="fs-input"
            style={{ height: 54, resize: "vertical", padding: 6 }}
            placeholder={t("inc.summaryLabel")}
            value={doc.summary}
            onChange={(e) => updateMeta({ summary: e.target.value })}
          />
          <textarea
            className="fs-input"
            style={{ height: 54, resize: "vertical", padding: 6 }}
            placeholder={t("inc.rootCauseLabel")}
            value={doc.rootCause}
            onChange={(e) => updateMeta({ rootCause: e.target.value })}
          />
        </div>

        <textarea
          className="fs-input"
          style={{ height: 52, resize: "vertical", padding: 6 }}
          placeholder="Action Items / Follow-up Tasks (1. ...)"
          value={doc.actionItems}
          onChange={(e) => updateMeta({ actionItems: e.target.value })}
        />

        {/* Quick Engineer Note Adder */}
        <div style={{ display: "flex", gap: 6 }}>
          <input
            className="fs-input"
            style={{ flex: 1 }}
            placeholder={t("inc.notePlaceholder")}
            value={noteText}
            onChange={(e) => setNoteText(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && noteText.trim()) {
                pinEvidence({
                  kind: "note",
                  title: t("inc.addNoteBtn"),
                  sourceLabel: doc.owner || "SRE",
                  content: noteText.trim(),
                });
                setNoteText("");
              }
            }}
          />
          <button
            type="button"
            className="fs-btn compact"
            disabled={!noteText.trim()}
            onClick={() => {
              pinEvidence({
                kind: "note",
                title: t("inc.addNoteBtn"),
                sourceLabel: doc.owner || "SRE",
                content: noteText.trim(),
              });
              setNoteText("");
            }}
          >
            <Plus size={11} />
            <span>{t("inc.addNoteBtn")}</span>
          </button>
        </div>

        {/* Chronological Pinned Evidence Timeline */}
        <div
          style={{
            flex: 1,
            minHeight: 0,
            overflowY: "auto",
            display: "flex",
            flexDirection: "column",
            gap: 8,
            paddingRight: 2,
          }}
        >
          {doc.items.length === 0 ? (
            <div
              style={{
                padding: 28,
                textAlign: "center",
                color: "var(--fs-muted)",
                fontSize: 12,
                lineHeight: 1.6,
              }}
            >
              {t("inc.emptyHint")}
            </div>
          ) : (
            doc.items.map((item, idx) => {
              const dt = new Date(item.timestampMs);
              const ts = dt.toLocaleTimeString();
              const shownText = redactSecrets
                ? redactIncidentText(item.content)
                : item.content;
              return (
                <div
                  key={item.id}
                  style={{
                    padding: 10,
                    borderRadius: 6,
                    background: "var(--fs-listing)",
                    border: "1px solid var(--fs-edge)",
                    display: "flex",
                    flexDirection: "column",
                    gap: 6,
                  }}
                >
                  <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                    <span
                      className="fs-mono"
                      style={{
                        fontSize: 10.5,
                        padding: "1px 6px",
                        borderRadius: 4,
                        background: "var(--fs-surface)",
                        color: "var(--fs-accent)",
                      }}
                    >
                      {ts} · {item.kind.toUpperCase()}
                    </span>
                    <strong style={{ fontSize: 12 }}>{item.title}</strong>
                    <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      ({item.sourceLabel})
                    </span>
                    <div style={{ flex: 1 }} />
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      disabled={idx === 0}
                      onClick={() => moveItem(item.id, -1)}
                    >
                      <ArrowUp size={11} />
                    </button>
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      disabled={idx === doc.items.length - 1}
                      onClick={() => moveItem(item.id, 1)}
                    >
                      <ArrowDown size={11} />
                    </button>
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      onClick={() => removeItem(item.id)}
                    >
                      <Trash2 size={11} color="var(--fs-error)" />
                    </button>
                  </div>

                  {item.imageDataUrl && (
                    <img
                      src={item.imageDataUrl}
                      alt={item.title}
                      style={{
                        maxHeight: 190,
                        objectFit: "contain",
                        borderRadius: 5,
                        alignSelf: "flex-start",
                      }}
                    />
                  )}

                  {shownText && (
                    <pre
                      className="fs-mono"
                      style={{
                        margin: 0,
                        maxHeight: 160,
                        overflow: "auto",
                        padding: 8,
                        borderRadius: 5,
                        background: "var(--fs-surface)",
                        fontSize: 11,
                        whiteSpace: "pre-wrap",
                      }}
                    >
                      {shownText}
                    </pre>
                  )}
                </div>
              );
            })
          )}
        </div>

        {/* Footer Export Buttons */}
        <div
          style={{
            display: "flex",
            justifyContent: "flex-end",
            gap: 8,
            paddingTop: 6,
            borderTop: "1px solid var(--fs-track)",
          }}
        >
          <button
            type="button"
            className="fs-btn"
            disabled={exporting}
            onClick={() => void handleExport("markdown")}
          >
            {exporting ? <Loader2 size={12} className="fs-spin" /> : <FileText size={12} />}
            <span>{t("inc.exportMdBtn")}</span>
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={exporting}
            onClick={() => void handleExport("html")}
          >
            {exporting ? <Loader2 size={12} className="fs-spin" /> : <FileCode size={12} />}
            <span>{t("inc.exportHtmlBtn")}</span>
          </button>
        </div>

        {confirmClear && (
          <WorkbenchConfirmAlert
            title={t("inc.clearAllBtn")}
            message={t("inc.drawerTitle")}
            confirmLabel={t("common.confirm")}
            danger
            onCancel={() => setConfirmClear(false)}
            onConfirm={() => {
              setConfirmClear(false);
              clearAll();
            }}
          />
        )}
      </div>
    </div>,
    document.body
  );
};
