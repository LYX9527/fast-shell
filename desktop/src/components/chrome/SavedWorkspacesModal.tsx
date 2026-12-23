import React, { useState } from "react";
import { LayoutGrid } from "lucide-react";
import { useI18n } from "../../i18n";
import type { SavedWorkspaceLayout } from "../../types";
import { WorkbenchConfirmAlert } from "./WorkbenchControls";

/* ============================================================================
   1:1 SAVED WORKSPACES PANEL (SavedWorkspacesPanel.swift)
   width: 490px
   ============================================================================ */

export const SavedWorkspacesModal: React.FC<{
  workspaces: SavedWorkspaceLayout[];
  onSaveCurrent: (name: string) => Promise<void>;
  onRestore: (ws: SavedWorkspaceLayout) => void;
  onDelete: (id: string) => Promise<void>;
  onClose: () => void;
}> = ({ workspaces, onSaveCurrent, onRestore, onDelete, onClose }) => {
  const { t } = useI18n();
  const [name, setName] = useState("");
  const [selectedId, setSelectedId] = useState<string>(
    workspaces[0]?.id ?? ""
  );
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 490 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="fs-modal-hdr">
          <span>{t("工作区")}</span>
        </div>
        <div className="fs-modal-body">
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t(
              "保存窗口、分栏、标签顺序。不保存终端输出、凭据或运行中的任务。"
            )}
          </div>
          <div style={{ display: "flex", gap: 8 }}>
            <input
              autoFocus
              className="fs-input"
              placeholder={t("例如：生产环境")}
              value={name}
              onChange={(e) => setName(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && name.trim()) {
                  void onSaveCurrent(name.trim()).then(() => setName(""));
                }
              }}
            />
            <button
              type="button"
              className="fs-btn"
              disabled={!name.trim()}
              onClick={async () => {
                await onSaveCurrent(name.trim());
                setName("");
              }}
            >
              {t("保存当前布局")}
            </button>
          </div>
          <div
            style={{
              height: 185,
              overflowY: "auto",
              padding: 6,
              borderRadius: 5,
              background: "var(--fs-listing)",
              display: "flex",
              flexDirection: "column",
              gap: 3,
            }}
          >
            {workspaces.length === 0 ? (
              <div
                style={{
                  padding: 6,
                  fontSize: 11,
                  color: "var(--fs-muted)",
                }}
              >
                {t("还没有保存的工作区。")}
              </div>
            ) : (
              workspaces.map((item) => (
                <button
                  key={item.id}
                  type="button"
                  onClick={() => setSelectedId(item.id)}
                  onDoubleClick={() => {
                    onRestore(item);
                    onClose();
                  }}
                  style={{
                    height: 32,
                    padding: "0 8px",
                    borderRadius: 4,
                    border: "none",
                    background:
                      selectedId === item.id
                        ? "var(--fs-selected)"
                        : "transparent",
                    color: "var(--fs-ink)",
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    cursor: "pointer",
                  }}
                >
                  <LayoutGrid size={13} color="var(--fs-accent)" />
                  <span style={{ flex: 1, textAlign: "left" }}>
                    {item.name}
                  </span>
                  <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                    {`${item.entries.length} ${t("标签")}`}
                  </span>
                </button>
              ))
            )}
          </div>
        </div>
        <div className="fs-modal-ftr">
          {selectedId && workspaces.some((w) => w.id === selectedId) && (
            <>
              <button
                type="button"
                className="fs-btn fs-btn-danger"
                onClick={() => setConfirmDeleteId(selectedId)}
              >
                {t("删除…")}
              </button>
              <div style={{ flex: 1 }} />
            </>
          )}
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.close")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={!selectedId || !workspaces.some((w) => w.id === selectedId)}
            onClick={() => {
              const found = workspaces.find((w) => w.id === selectedId);
              if (found) {
                onRestore(found);
                onClose();
              }
            }}
          >
            {t("打开布局")}
          </button>
        </div>
      </div>

      {confirmDeleteId && (
        <WorkbenchConfirmAlert
          title={t("删除保存的工作区？")}
          message={t("删除后无法恢复，当前已打开的标签不会关闭。")}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setConfirmDeleteId(null)}
          onConfirm={() => {
            const id = confirmDeleteId;
            setConfirmDeleteId(null);
            void onDelete(id);
          }}
        />
      )}
    </div>
  );
};
