import React, { useState } from "react";
import { createPortal } from "react-dom";
import { X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { WorkspaceTab } from "../../types";
import { WorkbenchDropdown } from "../common/WorkbenchControls";

export const FileSqlSftpPullModal: React.FC<{
  open: boolean;
  activeSshTabs: WorkspaceTab[];
  onPulledFile: (localPath: string) => void;
  onError: (msg: string) => void;
  onClose: () => void;
}> = ({ open, activeSshTabs, onPulledFile, onError, onClose }) => {
  const { t } = useI18n();
  const [sftpSessionId, setSftpSessionId] = useState<string>(
    activeSshTabs[0]?.terminalSessionId
      ? String(activeSshTabs[0].terminalSessionId)
      : ""
  );
  const [sftpRemotePath, setSftpRemotePath] = useState("");

  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 460, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 14 }}>{t("filesql.importSftpBtn")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>
        <WorkbenchDropdown
          value={sftpSessionId}
          onChange={setSftpSessionId}
          choices={[
            { value: "", label: t("netdiag.selectSshSession") },
            ...activeSshTabs
              .filter((tb) => tb.terminalSessionId)
              .map((tb) => ({
                value: String(tb.terminalSessionId),
                label: `${tb.title} (#${tb.terminalSessionId})`,
              })),
          ]}
        />
        <input
          className="fs-input fs-mono"
          placeholder="/var/log/events.jsonl or /data/orders.parquet"
          value={sftpRemotePath}
          onChange={(e) => setSftpRemotePath(e.target.value)}
        />
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={!sftpSessionId || !sftpRemotePath.trim()}
            onClick={async () => {
              try {
                const localTmp = await Backend.filesqlExportSftpAndOpen({
                  sshSessionId: Number(sftpSessionId),
                  remotePath: sftpRemotePath.trim(),
                });
                onPulledFile(localTmp);
                onClose();
              } catch (e) {
                onError(String(e));
              }
            }}
          >
            {t("common.confirm")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
