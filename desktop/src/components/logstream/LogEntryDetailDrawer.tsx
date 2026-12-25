import React from "react";
import { FileText, X } from "lucide-react";
import { useI18n } from "../../i18n";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import type { StructuredLogEntry } from "./logLineParser";

export const LogEntryDetailDrawer: React.FC<{
  entry: StructuredLogEntry;
  sourceTitle: string;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ entry, sourceTitle, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  return (
    <aside
      style={{
        width: 330,
        borderLeft: "1px solid var(--fs-track)",
        background: "var(--fs-surface)",
        padding: 10,
        display: "flex",
        flexDirection: "column",
        gap: 8,
      }}
    >
      <div style={{ display: "flex", justifyContent: "space-between" }}>
        <strong style={{ fontSize: 12 }}>{entry.level}</strong>
        <div style={{ display: "flex", gap: 4 }}>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => {
              pinIncidentEvidence({
                kind: "log",
                title: `${sourceTitle} [${entry.level}]`,
                sourceLabel: sourceTitle,
                content: entry.prettyJson || entry.raw,
              });
              onStatusMessage(t("inc.pinnedToast", sourceTitle));
            }}
          >
            <FileText size={11} />
            <span>{t("inc.pinBtn")}</span>
          </button>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={13} />
          </button>
        </div>
      </div>
      <pre
        className="fs-mono"
        style={{
          flex: 1,
          margin: 0,
          padding: 8,
          overflow: "auto",
          borderRadius: 5,
          background: "var(--fs-listing)",
          fontSize: 11,
          whiteSpace: "pre-wrap",
          wordBreak: "break-all",
        }}
      >
        {entry.prettyJson || entry.raw}
        {entry.stack ? `\n\nStack:\n${entry.stack}` : ""}
      </pre>
    </aside>
  );
};
