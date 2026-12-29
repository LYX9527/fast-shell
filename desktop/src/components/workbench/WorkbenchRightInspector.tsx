import React, { useCallback, useEffect, useRef, useState } from "react";
import { Copy, Eye, EyeOff } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  DbColumnInfo,
  DbDdlInfo,
  DbObjectEntry,
  ServerMetricsSnapshot,
  TransferJobItem,
  WorkspaceTab,
} from "../../types";
import { TerminalInspectorPane } from "../TerminalInspectorPane";
import type { VectorInspectedCollection } from "../VectorApiDesktopPanes";
import {
  DatabaseRightInspectorSection,
  VectorDbRightInspectorSection,
} from "./InspectorDbAndVectorSections";
import type { DbTabCatalogState } from "./workbenchHelpers";

const SECRET_REVEAL_TIMEOUT_MS = 30_000;

export interface WorkbenchRightInspectorProps {
  effectiveShowInspector: boolean;
  isOverlayMode?: boolean;
  onCloseOverlay?: () => void;
  inspectorWidth: number;
  onChangeInspectorWidth: (width: number) => void;
  focusedTab?: WorkspaceTab;
  focusedProfile?: ConnectionProfile;
  previewedProfile: ConnectionProfile | null;
  groups: ConnectionGroup[];
  showInspectorTools: boolean;
  showInspectorSftp: boolean;
  onCloseInspectorTools: () => void;
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
  onConnectPreview: (profile: ConnectionProfile) => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onReconnectTab: (tab: WorkspaceTab) => void;
  onCloseTab: (tabId: string) => void;
  onRecordTransfer: (job: TransferJobItem) => void;
  onInspectorTopTabChange?: (tab: "details" | "forwards" | "docker") => void;
  onCopySavedPassword?: (profileId: string) => Promise<boolean>;
  inspectedDbObject: DbObjectEntry | null;
  inspectorColumns: DbColumnInfo[];
  inspectorDdl: DbDdlInfo | null;
  dbCatalogByTab: Record<string, DbTabCatalogState>;
  onSetDbCatalogByTab: React.Dispatch<
    React.SetStateAction<Record<string, DbTabCatalogState>>
  >;
  inspectedVdb: VectorInspectedCollection | null;
  onToast: (msg: string) => void;
}

export const WorkbenchRightInspector: React.FC<WorkbenchRightInspectorProps> = ({
  effectiveShowInspector,
  isOverlayMode = false,
  onCloseOverlay,
  inspectorWidth,
  onChangeInspectorWidth,
  focusedTab,
  focusedProfile,
  previewedProfile,
  groups,
  showInspectorTools,
  showInspectorSftp,
  onCloseInspectorTools,
  sshMetrics,
  sshFacts,
  onConnectPreview,
  onEditProfile,
  onReconnectTab,
  onCloseTab,
  onRecordTransfer,
  onInspectorTopTabChange,
  onCopySavedPassword,
  inspectedDbObject,
  inspectorColumns,
  inspectorDdl,
  dbCatalogByTab,
  onSetDbCatalogByTab,
  inspectedVdb,
  onToast,
}) => {
  const { t } = useI18n();
  const inspectorRef = useRef<HTMLElement | null>(null);
  const concealTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  const [hasFocusedSecret, setHasFocusedSecret] = useState(false);
  const [revealedSecret, setRevealedSecret] = useState<string | null>(null);

  const concealAllInspectorSecrets = useCallback(() => {
    if (concealTimerRef.current !== null) {
      clearTimeout(concealTimerRef.current);
      concealTimerRef.current = null;
    }
    setRevealedSecret(null);
    const hideBtn = inspectorRef.current?.querySelector(
      'button[title="隐藏密码"], button[title="Hide Password"]'
    ) as HTMLButtonElement | null;
    if (hideBtn) hideBtn.click();
  }, []);

  const scheduleSecretAutoHide = useCallback(() => {
    if (concealTimerRef.current !== null) {
      clearTimeout(concealTimerRef.current);
    }
    concealTimerRef.current = setTimeout(() => {
      concealTimerRef.current = null;
      concealAllInspectorSecrets();
    }, SECRET_REVEAL_TIMEOUT_MS);
  }, [concealAllInspectorSecrets]);

  useEffect(() => {
    const onWindowBlur = () => concealAllInspectorSecrets();
    window.addEventListener("blur", onWindowBlur);
    return () => {
      window.removeEventListener("blur", onWindowBlur);
      if (concealTimerRef.current !== null) {
        clearTimeout(concealTimerRef.current);
      }
    };
  }, [concealAllInspectorSecrets]);

  useEffect(() => {
    setRevealedSecret(null);
    setHasFocusedSecret(false);
    if (
      !focusedProfile ||
      focusedProfile.kind === "ssh" ||
      (focusedProfile.kind === "database" && focusedProfile.engine === "sqlite")
    ) {
      return;
    }
    void Backend.getProfileSecret(focusedProfile.id, "password")
      .then((sec) => setHasFocusedSecret(Boolean(sec)))
      .catch(() => {});
  }, [focusedProfile?.id, focusedProfile?.kind, focusedProfile?.engine]);

  const renderSavedSecretBox = (profile: ConnectionProfile) => {
    if (!hasFocusedSecret) return null;
    return (
      <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {profile.kind === "vectordb" ? t("凭据 / Token") : t("密码")}
        </div>
        <div
          className="fs-mono"
          style={{
            height: 28,
            padding: "0 4px 0 8px",
            borderRadius: 5,
            background: "var(--fs-field)",
            border: "1px solid var(--fs-edge)",
            display: "flex",
            alignItems: "center",
            gap: 5,
            fontSize: 11,
          }}
        >
          <span
            style={{
              flex: 1,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {revealedSecret ?? "••••••••"}
          </span>
          <button
            type="button"
            className="fs-btn-icon sm"
            style={{ color: "var(--fs-accent)" }}
            title={revealedSecret ? t("隐藏密码") : t("显示密码")}
            onClick={async () => {
              if (revealedSecret) {
                concealAllInspectorSecrets();
              } else {
                const sec = await Backend.getProfileSecret(
                  profile.id,
                  "password"
                );
                if (sec) {
                  setRevealedSecret(sec);
                  scheduleSecretAutoHide();
                }
              }
            }}
          >
            {revealedSecret ? <EyeOff size={12} /> : <Eye size={12} />}
          </button>
          <button
            type="button"
            className="fs-btn-icon sm"
            style={{ color: "var(--fs-accent)" }}
            title={t("复制已保存密码")}
            onClick={() => {
              if (onCopySavedPassword) {
                void onCopySavedPassword(profile.id);
              }
            }}
          >
            <Copy size={12} />
          </button>
        </div>
      </div>
    );
  };

  return (
    <>
      {effectiveShowInspector && isOverlayMode && (
        <div
          onClick={onCloseOverlay}
          style={{
            position: "absolute",
            inset: 0,
            zIndex: 88,
            background: "rgba(0, 0, 0, 0.28)",
          }}
        />
      )}

      {effectiveShowInspector && !isOverlayMode && (
        <div
          className="fs-pane-divider"
          onDoubleClick={() => onChangeInspectorWidth(271)}
          onMouseDown={(e) => {
            const startX = e.clientX;
            const startW = inspectorWidth;
            const onMove = (ev: MouseEvent) => {
              onChangeInspectorWidth(
                Math.min(560, Math.max(232, startW - (ev.clientX - startX)))
              );
            };
            const onUp = () => {
              window.removeEventListener("mousemove", onMove);
              window.removeEventListener("mouseup", onUp);
            };
            window.addEventListener("mousemove", onMove);
            window.addEventListener("mouseup", onUp);
          }}
        />
      )}

      <aside
        ref={inspectorRef}
        className="fs-inspector fs-collapsible-pane"
        onClickCapture={(e) => {
          const btn = (e.target as HTMLElement).closest("button");
          if (
            btn &&
            (btn.title === "显示密码" || btn.title === "Reveal Password")
          ) {
            scheduleSecretAutoHide();
          }
        }}
        style={
          effectiveShowInspector
            ? isOverlayMode
              ? {
                  position: "absolute",
                  right: 0,
                  top: 0,
                  bottom: 0,
                  width: Math.min(inspectorWidth, 320),
                  zIndex: 90,
                  boxShadow: "-10px 0 28px rgba(0, 0, 0, 0.45)",
                  borderLeft: "1px solid var(--fs-track)",
                }
              : { width: inspectorWidth }
            : {
                width: 0,
                minWidth: 0,
                opacity: 0,
                overflow: "hidden",
                pointerEvents: "none",
              }
        }
      >
        {!focusedTab ||
        focusedTab.kind === "localTerminal" ||
        focusedTab.kind === "ssh" ||
        focusedTab.kind === "mosh" ||
        focusedTab.kind === "telnet" ||
        focusedTab.kind === "serial" ||
        focusedTab.kind === "dockerExec" ? (
          <TerminalInspectorPane
            activeTab={focusedTab}
            activeProfile={focusedProfile}
            previewedProfile={previewedProfile}
            groups={groups}
            showTools={showInspectorTools}
            showSftp={showInspectorSftp}
            sshMetrics={sshMetrics}
            sshFacts={sshFacts}
            onCloseTools={onCloseInspectorTools}
            onConnectPreview={onConnectPreview}
            onEditProfile={onEditProfile}
            onReconnectTab={onReconnectTab}
            onCloseTab={onCloseTab}
            onRecordTransfer={onRecordTransfer}
            onTopTabChange={onInspectorTopTabChange}
            onToast={onToast}
          />
        ) : focusedTab.kind === "database" ? (
          <DatabaseRightInspectorSection
            focusedTab={focusedTab}
            focusedProfile={focusedProfile}
            inspectedDbObject={inspectedDbObject}
            inspectorColumns={inspectorColumns}
            inspectorDdl={inspectorDdl}
            dbCatalogByTab={dbCatalogByTab}
            onSetDbCatalogByTab={onSetDbCatalogByTab}
            renderSavedSecretBox={renderSavedSecretBox}
            onToast={onToast}
          />
        ) : (
          <VectorDbRightInspectorSection
            focusedProfile={focusedProfile}
            inspectedVdb={inspectedVdb}
            renderSavedSecretBox={renderSavedSecretBox}
          />
        )}
      </aside>
    </>
  );
};
