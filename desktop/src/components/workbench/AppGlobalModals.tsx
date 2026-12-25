import React from "react";
import type { ConnectionProfile, ServerMetricsSnapshot } from "../../types";
import { IncidentPinboardDrawer } from "../incident/IncidentPinboardDrawer";
import { NetworkTlsDiagModal } from "../netdiag/NetworkTlsDiagModal";
import { HostDeepOpsDrawer } from "../terminal/ops/HostDeepOpsDrawer";
import {
  WorkbenchOverlays,
  type WorkbenchOverlaysProps,
} from "./WorkbenchStatusBar";

export interface AppGlobalModalsProps extends WorkbenchOverlaysProps {
  focusedProfile: ConnectionProfile | undefined;
  hostOpsSession: { sshSessionId: number; hostName: string } | null;
  onCloseHostOps: () => void;
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
  showNetDiag: boolean;
  onCloseNetDiag: () => void;
  showIncidentPinboard: boolean;
  onCloseIncidentPinboard: () => void;
}

export const AppGlobalModals: React.FC<AppGlobalModalsProps> = ({
  focusedProfile,
  hostOpsSession,
  onCloseHostOps,
  sshMetrics,
  sshFacts,
  showNetDiag,
  onCloseNetDiag,
  showIncidentPinboard,
  onCloseIncidentPinboard,
  ...overlayProps
}) => {
  const { tabs, profiles, onSetProfiles, onToast } = overlayProps;

  return (
    <>
      <WorkbenchOverlays {...overlayProps} />

      <HostDeepOpsDrawer
        open={hostOpsSession !== null}
        sshSessionId={hostOpsSession?.sshSessionId}
        hostName={hostOpsSession?.hostName || ""}
        metrics={sshMetrics}
        facts={sshFacts}
        onClose={onCloseHostOps}
        onToast={onToast}
      />

      <NetworkTlsDiagModal
        open={showNetDiag}
        initialHost={focusedProfile?.host || ""}
        initialPort={focusedProfile?.port || 443}
        activeSshTabs={tabs.filter((x) => x.kind === "ssh" && x.connected)}
        profiles={profiles}
        onProfileCaUpdated={(updated) =>
          onSetProfiles((prev) =>
            prev.map((p) => (p.id === updated.id ? updated : p))
          )
        }
        onClose={onCloseNetDiag}
        onToast={onToast}
      />

      <IncidentPinboardDrawer
        open={showIncidentPinboard}
        onClose={onCloseIncidentPinboard}
        onToast={onToast}
      />
    </>
  );
};
