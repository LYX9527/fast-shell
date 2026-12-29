import React, { useCallback, useEffect, useMemo, useState } from "react";
import { getCurrentWebview } from "@tauri-apps/api/webview";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import { FileUp, FolderOpen, UploadCloud } from "lucide-react";
import { Backend, callBackend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionImportKind,
  ConnectionProfile,
  MigrationCommitResponse,
} from "../../types";
import { type DropdownChoice, WorkbenchSegmented } from "../common/WorkbenchControls";
import { EncryptedBackupPanel } from "./EncryptedBackupPanel";
import { MigrationPreviewList } from "./MigrationPreviewList";
import { buildGroupChoices } from "./WorkbenchIconsAndEditor";

interface UnifiedMigrationPreview {
  previewToken?: string;
  legacyKind?: ConnectionImportKind;
  legacyFilePath?: string;
  detectedSources: string[];
  profiles: ConnectionProfile[];
  groups: ConnectionGroup[];
  hasEncryptedPasswords: boolean;
}

export const ConnectionMigrationModal: React.FC<{
  groups: ConnectionGroup[];
  existingProfiles?: ConnectionProfile[];
  initialPreview?: {
    kind: ConnectionImportKind;
    version?: number;
    profiles: ConnectionProfile[];
    groups: ConnectionGroup[];
  } | null;
  onImported: (
    profiles: ConnectionProfile[],
    groups?: ConnectionGroup[]
  ) => Promise<void>;
  onProfilesSynced?: (
    profiles: ConnectionProfile[],
    groups?: ConnectionGroup[]
  ) => void;
  onToast: (msg: string) => void;
  onClose: () => void;
}> = ({
  groups,
  initialPreview = null,
  onImported,
  onProfilesSynced,
  onToast,
  onClose,
}) => {
  const { t } = useI18n();
  const [modalTab, setModalTab] = useState<"competitors" | "backup">(
    "competitors"
  );
  const [preview, setPreview] = useState<UnifiedMigrationPreview | null>(() =>
    initialPreview
      ? {
          legacyKind: initialPreview.kind,
          detectedSources: [initialPreview.kind],
          profiles: initialPreview.profiles,
          groups: initialPreview.groups,
          hasEncryptedPasswords: initialPreview.profiles.some(
            (p) =>
              p.options?.ncxHasPassword === "true" ||
              p.options?.migHasPassword === "true"
          ),
        }
      : null
  );
  const [selectedIds, setSelectedIds] = useState<Record<string, boolean>>(() => {
    const init: Record<string, boolean> = {};
    for (const p of initialPreview?.profiles || []) init[p.id] = true;
    return init;
  });
  const [destGroupId, setDestGroupId] = useState<string>("");
  const [savePasswords, setSavePasswords] = useState(true);
  const [dragHover, setDragHover] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const groupChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("mig.keepSourceGroups") },
      { value: "__ungrouped__", label: t("wb.ungrouped") },
      ...buildGroupChoices(groups).map((c) => ({
        value: c.id,
        label: c.label,
      })),
    ],
    [groups, t]
  );

  const applyPreviewData = useCallback((next: UnifiedMigrationPreview) => {
    const sel: Record<string, boolean> = {};
    for (const p of next.profiles) sel[p.id] = true;
    setSelectedIds(sel);
    setPreview(next);
  }, []);

  const sniffPaths = useCallback(
    async (paths: string[]) => {
      if (paths.length === 0) return;
      setErr(null);
      setBusy(true);
      try {
        const res = await Backend.detectAndPreviewMigration({ paths });
        const hasPw =
          Boolean((res as { hasPasswords?: boolean }).hasPasswords) ||
          (res.items || []).some(
            (it) => Boolean((it as { hasPassword?: boolean }).hasPassword)
          ) ||
          (res.profiles || []).some(
            (p) =>
              p.options?.ncxHasPassword === "true" ||
              p.options?.migHasPassword === "true"
          );
        applyPreviewData({
          previewToken: res.previewToken,
          detectedSources: res.detectedSources || [],
          profiles: res.profiles || [],
          groups: res.groups || [],
          hasEncryptedPasswords: hasPw,
        });
      } catch (e) {
        // Fallback to legacy single-file sniffer if backend preview command throws
        const first = paths[0];
        const lower = first.toLowerCase();
        const kind: ConnectionImportKind = lower.endsWith(".ncx")
          ? "navicat"
          : lower.endsWith(".xsh")
          ? "xshell"
          : "fastshell";
        try {
          const legacy = await Backend.previewConnections(kind, first);
          applyPreviewData({
            legacyKind: kind,
            legacyFilePath: first,
            detectedSources: [kind],
            profiles: legacy.profiles,
            groups: legacy.groups,
            hasEncryptedPasswords:
              Boolean((legacy as { hasPasswords?: boolean }).hasPasswords) ||
              legacy.profiles.some(
                (p) =>
                  p.options?.ncxHasPassword === "true" ||
                  p.options?.migHasPassword === "true"
              ),
          });
        } catch {
          setErr(String(e));
        }
      } finally {
        setBusy(false);
      }
    },
    [applyPreviewData]
  );

  // Listen to native Tauri Webview file/folder drag-drop events
  useEffect(() => {
    if (!isTauriRuntime() || modalTab !== "competitors") return;
    let unlisten: (() => void) | undefined;
    void getCurrentWebview()
      .onDragDropEvent((event) => {
        if (event.payload.type === "over" || event.payload.type === "enter") {
          setDragHover(true);
        } else if (event.payload.type === "leave") {
          setDragHover(false);
        } else if (event.payload.type === "drop") {
          setDragHover(false);
          if (event.payload.paths?.length) {
            void sniffPaths(event.payload.paths);
          }
        }
      })
      .then((fn) => {
        unlisten = fn;
      })
      .catch(() => {});
    return () => unlisten?.();
  }, [modalTab, sniffPaths]);

  const pickFilesOrFolder = async (directory: boolean) => {
    if (!isTauriRuntime()) return;
    const res = await openFileDialog({
      multiple: !directory,
      directory,
    });
    if (!res) return;
    const paths = Array.isArray(res) ? res : [res];
    await sniffPaths(paths);
  };

  const scanLocalOpenSsh = async () => {
    setErr(null);
    setBusy(true);
    try {
      const res = await Backend.previewConnections("openssh");
      applyPreviewData({
        legacyKind: "openssh",
        detectedSources: ["openssh (~/.ssh/config)"],
        profiles: res.profiles,
        groups: res.groups,
        hasEncryptedPasswords: false,
      });
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const handleExportJson = async () => {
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
    const checkedIds = preview.profiles
      .filter((p) => selectedIds[p.id])
      .map((p) => p.id);
    if (checkedIds.length === 0) return;

    setBusy(true);
    setErr(null);
    try {
      const resolvedDestGroup =
        destGroupId === "__ungrouped__"
          ? ""
          : destGroupId
          ? destGroupId
          : null;

      if (preview.previewToken && isTauriRuntime()) {
        const committed = await callBackend<MigrationCommitResponse>(
          "commit_migration_preview",
          {
            previewToken: preview.previewToken,
            selectedProfileIds: checkedIds,
            destinationGroupId: resolvedDestGroup,
            savePasswords,
          }
        );
        if (onProfilesSynced) {
          onProfilesSynced(committed.profiles, committed.groups);
        } else {
          await onImported([], committed.groups);
        }
        onClose();
        return;
      }

      // Deterministic filtered commit for legacy / OpenSSH preview
      const targetGroupObj =
        resolvedDestGroup && resolvedDestGroup !== ""
          ? groups.find((g) => g.id === resolvedDestGroup)
          : undefined;
      const chosen = preview.profiles
        .filter((p) => selectedIds[p.id])
        .map((p) => ({
          ...p,
          id: `conn-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
          groupId:
            destGroupId === "__ungrouped__"
              ? null
              : targetGroupObj
              ? targetGroupObj.id
              : p.groupId || null,
          group:
            destGroupId === "__ungrouped__"
              ? ""
              : targetGroupObj
              ? targetGroupObj.name
              : p.group,
        }));
      await onImported(
        chosen,
        destGroupId ? [] : preview.groups
      );
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const selectedCount = Object.values(selectedIds).filter(Boolean).length;

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 650,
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

        <WorkbenchSegmented
          value={modalTab}
          onChange={setModalTab}
          options={[
            { value: "competitors", label: t("mig.tabCompetitors") },
            { value: "backup", label: t("mig.tabEncryptedBackup") },
          ]}
        />

        {modalTab === "backup" ? (
          <>
            <EncryptedBackupPanel
              onRestored={async () => {
                const boot = await Backend.bootstrap();
                if (onProfilesSynced) {
                  onProfilesSynced(boot.profiles, boot.groups || []);
                } else {
                  await onImported([], boot.groups || []);
                }
                window.dispatchEvent(
                  new CustomEvent("fastshell:profiles-mutated")
                );
              }}
              onToast={onToast}
            />
            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button type="button" className="fs-btn" onClick={onClose}>
                {t("common.close")}
              </button>
            </div>
          </>
        ) : (
          <>
            <div
              onDragOver={(e) => {
                e.preventDefault();
                setDragHover(true);
              }}
              onDragLeave={() => setDragHover(false)}
              onDrop={(e) => {
                e.preventDefault();
                setDragHover(false);
              }}
              style={{
                padding: "14px 16px",
                borderRadius: 8,
                border: dragHover
                  ? "1.5px dashed var(--fs-copper, #F39C75)"
                  : "1.5px dashed var(--fs-accent)",
                background: dragHover
                  ? "rgba(243, 156, 117, 0.1)"
                  : "var(--fs-listing)",
                display: "flex",
                flexDirection: "column",
                alignItems: "center",
                gap: 8,
                textAlign: "center",
              }}
            >
              <UploadCloud size={22} color="var(--fs-accent)" />
              <div style={{ fontSize: 12.5, fontWeight: 600 }}>
                {t("mig.dropZoneTitle")}
              </div>
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("mig.dropZoneSub")}
              </div>
              <div style={{ display: "flex", gap: 8, marginTop: 2, flexWrap: "wrap" }}>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={busy}
                  onClick={() => void pickFilesOrFolder(false)}
                >
                  <FileUp size={12} />
                  <span>{t("mig.pickFilesBtn")}</span>
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  disabled={busy}
                  onClick={() => void pickFilesOrFolder(true)}
                >
                  <FolderOpen size={12} />
                  <span>{t("mig.pickFolderBtn")}</span>
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  disabled={busy}
                  onClick={() => void scanLocalOpenSsh()}
                >
                  <span>~/.ssh/config</span>
                </button>
                <button
                  type="button"
                  className="fs-btn compact"
                  disabled={busy}
                  onClick={() => void handleExportJson()}
                >
                  <span>{t("导出 FastShell 配置…")}</span>
                </button>
              </div>
            </div>

            {preview && (
              <MigrationPreviewList
                profiles={preview.profiles}
                detectedSources={preview.detectedSources}
                selectedIds={selectedIds}
                onToggleId={(id, next) =>
                  setSelectedIds((prev) => ({ ...prev, [id]: next }))
                }
                onToggleAll={(next) => {
                  const all: Record<string, boolean> = {};
                  for (const p of preview.profiles) all[p.id] = next;
                  setSelectedIds(all);
                }}
                destGroupId={destGroupId}
                groupChoices={groupChoices}
                onChangeDestGroupId={setDestGroupId}
                hasEncryptedPasswords={preview.hasEncryptedPasswords}
                savePasswords={savePasswords}
                onChangeSavePasswords={setSavePasswords}
              />
            )}

            {err && (
              <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>
                {err}
              </div>
            )}

            <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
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
                  disabled={busy || selectedCount === 0}
                  onClick={() => void confirmImport()}
                >
                  {busy
                    ? t("处理中…")
                    : t("mig.commitSelectedBtn", selectedCount)}
                </button>
              )}
            </div>
          </>
        )}
      </div>
    </div>
  );
};
