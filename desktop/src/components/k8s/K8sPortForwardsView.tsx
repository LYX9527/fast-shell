import React, { useState } from "react";
import { Cable } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { K8sPortForwardItem } from "../../types";
import { WorkbenchSegmented } from "../common/WorkbenchControls";

export const K8sPortForwardsView: React.FC<{
  profileId: string;
  namespace: string;
  initialKind?: "service" | "pod";
  initialTarget?: string;
  forwards: K8sPortForwardItem[];
  onRefresh: () => void;
  onError: (msg: string) => void;
  onToast: (msg: string) => void;
}> = ({
  profileId,
  namespace,
  initialKind = "service",
  initialTarget = "",
  forwards,
  onRefresh,
  onError,
  onToast,
}) => {
  const { t } = useI18n();
  const [pfKind, setPfKind] = useState<"service" | "pod">(initialKind);
  const [pfTarget, setPfTarget] = useState(initialTarget);
  const [pfRemotePort, setPfRemotePort] = useState("80");
  const [pfLocalPort, setPfLocalPort] = useState("0");

  return (
    <div style={{ flex: 1, overflow: "auto", padding: 12, display: "flex", flexDirection: "column", gap: 12 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 8,
          padding: 10,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-edge)",
        }}
      >
        <WorkbenchSegmented
          value={pfKind}
          onChange={setPfKind}
          options={[
            { value: "service", label: "Service" },
            { value: "pod", label: "Pod" },
          ]}
        />
        <input
          className="fs-input fs-mono"
          style={{ width: 190 }}
          placeholder={t("k8s.tunnelTargetName")}
          value={pfTarget}
          onChange={(e) => setPfTarget(e.target.value)}
        />
        <input
          type="number"
          className="fs-input fs-mono"
          style={{ width: 105 }}
          placeholder="Remote Port"
          value={pfRemotePort}
          onChange={(e) => setPfRemotePort(e.target.value)}
        />
        <input
          type="number"
          className="fs-input fs-mono"
          style={{ width: 105 }}
          placeholder="Local (0=auto)"
          value={pfLocalPort}
          onChange={(e) => setPfLocalPort(e.target.value)}
        />
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={!pfTarget.trim()}
          onClick={async () => {
            try {
              const created = await Backend.k8sStartPortForward({
                profileId,
                namespace: namespace === "__all__" ? "default" : namespace,
                targetKind: pfKind,
                targetName: pfTarget.trim(),
                remotePort: Number(pfRemotePort) || 80,
                localPort: Number(pfLocalPort) || 0,
              });
              onToast(
                `127.0.0.1:${created.localPort} → ${created.targetName}:${created.remotePort}`
              );
              onRefresh();
            } catch (e) {
              onError(String(e));
            }
          }}
        >
          <Cable size={12} />
          <span>{t("k8s.startPortForward")}</span>
        </button>
      </div>

      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>Namespace</th>
            <th>Target</th>
            <th>Local → Remote</th>
            <th>Status</th>
            <th>Actions</th>
          </tr>
        </thead>
        <tbody>
          {forwards.map((fw) => (
            <tr key={fw.forwardId}>
              <td className="fs-mono">{fw.namespace}</td>
              <td className="fs-mono">
                {fw.targetKind}/{fw.targetName}
              </td>
              <td className="fs-mono">
                127.0.0.1:{fw.localPort} → {fw.remotePort}
              </td>
              <td style={{ color: fw.active ? "var(--fs-good)" : "var(--fs-muted)" }}>
                {fw.active ? "● Active" : "Stopped"}
              </td>
              <td>
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={async () => {
                    await Backend.k8sStopPortForward({ forwardId: fw.forwardId });
                    onRefresh();
                  }}
                >
                  {t("k8s.stopPortForward")}
                </button>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
};
