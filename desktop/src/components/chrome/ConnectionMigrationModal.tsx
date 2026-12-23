import React, { useMemo, useState } from "react";
import { open as openFileDialog, save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionGroup, ConnectionProfile } from "../../types";
import { formatProfileAddress } from "./QuickConnectPalette";
import {
  type DropdownChoice,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "./WorkbenchControls";
import {
  buildGroupChoices,
  defaultIconForProfile,
  ServerIconBadge,
} from "./WorkbenchIconsAndEditor";

/* ============================================================================
   1:1 CONNECTION MIGRATION PANEL (ConnectionMigrationPanel.swift:56-256)
   width: 600px, padding: 18px
   ============================================================================ */

export const ConnectionMigrationModal: React.FC<{
  groups: ConnectionGroup[];
  initialPreview?: {
    kind: "openssh" | "navicat" | "fastshell";
    version?: number;
    profiles: ConnectionProfile[];
    groups: ConnectionGroup[];
  } | null;
  onImported: (
    profiles: ConnectionProfile[],
    groups?: ConnectionGroup[]
  ) => Promise<void>;
  onToast: (msg: string) => void;
  onClose: () => void;
}> = ({ groups, initialPreview = null, onImported, onToast, onClose }) => {
  const { t } = useI18n();
  const [preview, setPreview] = useState(initialPreview);
  const [selectedIds, setSelectedIds] = useState<Record<string, boolean>>(() => {
    const init: Record<string, boolean> = {};
    for (const p of initialPreview?.profiles || []) init[p.id] = true;
    return init;
  });
  const [destGroupId, setDestGroupId] = useState<string>("");
  const [saveNcxPasswords, setSaveNcxPasswords] = useState<boolean>(true);
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const groupChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("wb.ungrouped") },
      ...buildGroupChoices(groups).map((c) => ({
        value: c.id,
        label: c.label,
      })),
    ],
    [groups, t]
  );

  const chooseSource = async (kind: "openssh" | "fastshell" | "navicat") => {
    setErr(null);
    try {
      let picked: string | null = null;
      if (isTauriRuntime()) {
        const resPick = await openFileDialog({
          multiple: false,
          filters:
            kind === "fastshell"
              ? [{ name: "JSON", extensions: ["json"] }]
              : kind === "navicat"
              ? [{ name: "Navicat NCX", extensions: ["ncx", "xml"] }]
              : undefined,
        });
        if (typeof resPick === "string") picked = resPick;
        if (!picked && kind !== "openssh") return;
      }
      const res = await Backend.previewConnections(
        kind,
        picked ?? undefined
      );
      const sel: Record<string, boolean> = {};
      for (const p of res.profiles) sel[p.id] = true;
      setSelectedIds(sel);
      setPreview(res);
    } catch (e) {
      setErr(String(e));
    }
  };

  const handleExport = async () => {
    setErr(null);
    try {
      const out = await saveFileDialog({
        defaultPath: "FastShell-connections.json",
        filters: [{ name: "JSON", extensions: ["json"] }],
      });
      if (!out) return;
      await Backend.exportConnections(out);
      onToast(t("已导出 FastShell 配置"));
    } catch (e) {
      setErr(String(e));
    }
  };

  const confirmImport = async () => {
    if (!preview) return;
    setBusy(true);
    setErr(null);
    try {
      const chosen =
        preview.kind === "fastshell"
          ? preview.profiles.map((p) => ({
              ...p,
              id: `${p.id}-${Date.now()}-${Math.floor(Math.random() * 1000)}`,
            }))
          : preview.profiles
              .filter((p) => selectedIds[p.id])
              .map((p) => ({
                ...p,
                id: `${p.id}-${Date.now()}-${Math.floor(Math.random() * 1000)}`,
                groupId: destGroupId || p.groupId || null,
              }));
      await onImported(chosen, preview.groups);
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const selectedCount = Object.values(selectedIds).filter(Boolean).length;

  return (
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 600,
          padding: 18,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ fontSize: 16, fontWeight: 600 }}>
          {t("配置导入与迁移")}
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            "先预览，再确认导入。导入不会连接服务器，导出不包含凭据或主机信任记录。"
          )}
        </div>

        <div style={{ display: "flex", gap: 7, alignItems: "center" }}>
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={() => void chooseSource("openssh")}
          >
            OpenSSH…
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={() => void chooseSource("fastshell")}
          >
            FastShell JSON…
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={() => void chooseSource("navicat")}
          >
            Navicat NCX…
          </button>
          <div style={{ flex: 1 }} />
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={() => void handleExport()}
          >
            {t("导出 FastShell 配置…")}
          </button>
        </div>

        {preview?.kind === "fastshell" ? (
          <div
            style={{
              padding: 10,
              borderRadius: 5,
              background: "var(--fs-listing)",
              display: "flex",
              flexDirection: "column",
              gap: 8,
            }}
          >
            <div style={{ fontSize: 13, fontWeight: 600 }}>
              {`${t("FastShell 配置")} · ${t("版本")} ${preview.version ?? 1}`}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {`${preview.profiles.length} ${t("个连接")} · ${
                preview.groups.length
              } ${t("个分组")}`}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("按新连接导入；同名分组复用。不连接服务器，也不启动端口转发。")}
            </div>
            <div
              style={{
                maxHeight: 175,
                overflowY: "auto",
                display: "flex",
                flexDirection: "column",
                gap: 4,
              }}
            >
              {preview.profiles.map((p) => (
                <div
                  key={p.id}
                  className="fs-mono"
                  style={{ fontSize: 11, color: "var(--fs-ink)" }}
                >
                  {p.name} · {formatProfileAddress(p)}
                </div>
              ))}
            </div>
          </div>
        ) : preview ? (
          <div style={{ display: "flex", flexDirection: "column", gap: 9 }}>
            {preview.kind === "openssh" && (
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t(
                  "仅支持无条件的字面绝对路径。现有连接不会被覆盖。"
                )}
              </div>
            )}
            <div
              style={{
                minHeight: 170,
                maxHeight: 280,
                overflowY: "auto",
                padding: 9,
                borderRadius: 5,
                background: "var(--fs-listing)",
                display: "flex",
                flexDirection: "column",
                gap: 5,
              }}
            >
              {preview.profiles.map((p) => (
                <div
                  key={p.id}
                  style={{
                    display: "flex",
                    alignItems: "flex-start",
                    gap: 8,
                    padding: 7,
                    borderRadius: 5,
                    background: "var(--fs-surface)",
                  }}
                >
                  <WorkbenchCheckbox
                    checked={Boolean(selectedIds[p.id])}
                    onChange={(next) =>
                      setSelectedIds({ ...selectedIds, [p.id]: next })
                    }
                    style={{ marginTop: 2 }}
                  />
                  <ServerIconBadge
                    preset={p.icon || defaultIconForProfile(p.kind)}
                  />
                  <div style={{ flex: 1, minWidth: 0 }}>
                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        gap: 8,
                      }}
                    >
                      <span style={{ fontSize: 12, fontWeight: 600 }}>
                        {p.name}
                      </span>
                      <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                        {preview.kind === "openssh"
                          ? t("可导入")
                          : (p.engine || p.kind).toUpperCase()}
                      </span>
                    </div>
                    <div
                      className="fs-mono"
                      style={{
                        fontSize: 11,
                        color: "var(--fs-muted)",
                        marginTop: 3,
                      }}
                    >
                      {formatProfileAddress(p)}
                    </div>
                  </div>
                </div>
              ))}
            </div>

            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              <span>{t("导入到分组")}</span>
              <WorkbenchDropdown
                value={destGroupId}
                choices={groupChoices}
                onChange={setDestGroupId}
                style={{ width: 190 }}
                ariaLabel={t("导入到分组")}
              />
              <div style={{ flex: 1 }} />
              <span>{`${t("已选")} ${selectedCount} ${t("项")}`}</span>
            </div>

            {preview.kind === "navicat" && (
              <>
                <WorkbenchCheckbox
                  checked={saveNcxPasswords}
                  onChange={setSaveNcxPasswords}
                  label={t("将文件中兼容的密码加密保存在本机")}
                />
                <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t(
                    "兼容 Navicat 12/15+ 格式。未导出或无法解密的密码需重新输入；普通连接使用默认连接方式。"
                  )}
                </div>
              </>
            )}
          </div>
        ) : (
          <div
            style={{
              minHeight: 100,
              display: "flex",
              alignItems: "center",
              fontSize: 11,
              color: "var(--fs-muted)",
            }}
          >
            {t(
              "选择 OpenSSH 配置、FastShell 导出的 JSON，或 Navicat 导出的 .ncx 文件。"
            )}
          </div>
        )}

        {err && (
          <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>{err}</div>
        )}

        <div
          style={{
            display: "flex",
            justifyContent: "flex-end",
            gap: 8,
            paddingTop: 4,
          }}
        >
          <button
            type="button"
            className="fs-btn"
            disabled={busy}
            onClick={onClose}
          >
            {t("common.close")}
          </button>
          {preview && (
            <button
              type="button"
              className="fs-btn fs-btn-primary"
              disabled={
                busy ||
                (preview.kind !== "fastshell" && selectedCount === 0)
              }
              onClick={() => void confirmImport()}
            >
              {busy ? t("处理中…") : t("确认导入")}
            </button>
          )}
        </div>
      </div>
    </div>
  );
};
