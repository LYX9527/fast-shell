import React, { useState } from "react";
import { createPortal } from "react-dom";
import { Server, X } from "lucide-react";
import { useI18n } from "../../../i18n";
import type { ServerMetricsSnapshot } from "../../../types";
import { WorkbenchSegmented } from "../../common/WorkbenchControls";
import { ServerMonitorSection } from "../ServerMonitorSection";
import { ServerProcessesPanel } from "../ServerProcessesAndPortsPanel";
import { HostFirewallMatrixPanel } from "./HostFirewallMatrixPanel";
import {
  HostCrontabManagerPanel,
  HostSystemdManagerPanel,
} from "./HostSystemdAndCronPanels";

export type HostOpsTabId =
  | "overview"
  | "processes"
  | "systemd"
  | "crontab"
  | "firewall";

export const HostDeepOpsDrawer: React.FC<{
  open: boolean;
  sshSessionId?: number;
  hostName: string;
  metrics: ServerMetricsSnapshot | null;
  facts: Record<string, string>;
  onClose: () => void;
  onToast: (msg: string) => void;
}> = ({
  open,
  sshSessionId,
  hostName,
  metrics,
  facts,
  onClose,
  onToast,
}) => {
  const { t } = useI18n();
  const [tab, setTab] = useState<HostOpsTabId>("overview");
  const [paused, setPaused] = useState(false);

  if (!open || !sshSessionId) return null;

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ justifyContent: "flex-end", alignItems: "stretch" }}
      onClick={onClose}
    >
      <aside
        style={{
          width: 780,
          maxWidth: "94vw",
          height: "100%",
          background: "var(--fs-popup)",
          borderLeft: "1px solid var(--fs-edge)",
          boxShadow: "-12px 0 32px rgba(0, 0, 0, 0.5)",
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 10,
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Server size={16} color="var(--fs-copper, #F39C75)" />
            <strong style={{ fontSize: 15 }}>{t("ops.drawerTitle")}</strong>
            <span className="fs-badge fs-badge-selected">{hostName}</span>
          </div>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <WorkbenchSegmented
          value={tab}
          onChange={setTab}
          options={[
            { value: "overview", label: t("ops.tabOverview") },
            { value: "processes", label: t("ops.tabProcesses") },
            { value: "systemd", label: t("ops.tabSystemd") },
            { value: "crontab", label: t("ops.tabCrontab") },
            { value: "firewall", label: t("ops.tabFirewall") },
          ]}
        />

        <div
          style={{
            flex: 1,
            minHeight: 0,
            display: "flex",
            flexDirection: "column",
            overflowY: "auto",
          }}
        >
          {tab === "overview" && (
            <ServerMonitorSection
              sshSessionId={sshSessionId}
              hostName={hostName}
              incomingMetrics={metrics}
              incomingFacts={facts}
              paused={paused}
              onTogglePaused={() => setPaused((v) => !v)}
              onToast={onToast}
            />
          )}
          {tab === "processes" && (
            <div style={{ flex: 1, minHeight: 0, overflowY: "auto" }}>
              <ServerProcessesPanel
                sshSessionId={sshSessionId}
                onToast={onToast}
              />
            </div>
          )}
          {tab === "systemd" && (
            <HostSystemdManagerPanel
              sessionId={sshSessionId}
              onToast={onToast}
            />
          )}
          {tab === "crontab" && (
            <HostCrontabManagerPanel
              sessionId={sshSessionId}
              onToast={onToast}
            />
          )}
          {tab === "firewall" && (
            <HostFirewallMatrixPanel
              sessionId={sshSessionId}
              onToast={onToast}
            />
          )}
        </div>
      </aside>
    </div>,
    document.body
  );
};
