import React from "react";
import { Network } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, K8sTunnelSpec } from "../../types";
import {
  WorkbenchDropdown,
  WorkbenchSegmented,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";

export function parseK8sTunnelJson(raw?: string | null): K8sTunnelSpec | null {
  if (!raw || !raw.trim()) return null;
  try {
    const obj = JSON.parse(raw) as Partial<K8sTunnelSpec>;
    if (!obj.k8sProfileId) return null;
    return {
      k8sProfileId: String(obj.k8sProfileId),
      namespace: String(obj.namespace || "default"),
      targetKind: obj.targetKind === "pod" ? "pod" : "service",
      targetName: String(obj.targetName || ""),
      remotePort: Number(obj.remotePort) || 80,
    };
  } catch {
    return null;
  }
}

export const K8sTunnelSelectorCard: React.FC<{
  spec: K8sTunnelSpec | null;
  k8sProfiles: ConnectionProfile[];
  defaultRemotePort?: number;
  onChange: (next: K8sTunnelSpec | null) => void;
}> = ({ spec, k8sProfiles, defaultRemotePort = 5432, onChange }) => {
  const { t } = useI18n();
  const enabled = Boolean(spec);

  const toggleEnabled = (on: boolean) => {
    if (!on) {
      onChange(null);
      return;
    }
    onChange({
      k8sProfileId: k8sProfiles[0]?.id || "",
      namespace: k8sProfiles[0]?.options?.k8sNamespace || "default",
      targetKind: "service",
      targetName: "",
      remotePort: defaultRemotePort,
    });
  };

  return (
    <div
      style={{
        padding: "8px 10px",
        borderRadius: 6,
        border: "1px solid var(--fs-edge)",
        background: "var(--fs-listing)",
        display: "flex",
        flexDirection: "column",
        gap: 8,
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <Network size={13} color="var(--fs-accent)" />
        <WorkbenchSwitch
          checked={enabled}
          onChange={toggleEnabled}
          label={t("k8s.tunnelOptionTitle")}
        />
      </div>

      {enabled && spec && (
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
            gap: 7,
            paddingTop: 2,
          }}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 3 }}>
            <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
              {t("k8s.tunnelCluster")}
            </span>
            <WorkbenchDropdown
              compact
              value={spec.k8sProfileId}
              onChange={(k8sProfileId) =>
                onChange({ ...spec, k8sProfileId })
              }
              choices={[
                { value: "", label: "—" },
                ...k8sProfiles.map((p) => ({
                  value: p.id,
                  label: p.name || p.host || p.id,
                })),
              ]}
            />
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 3 }}>
            <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
              {t("k8s.namespaceLabel")}
            </span>
            <input
              className="fs-input fs-mono"
              style={{ height: 26 }}
              placeholder="default"
              value={spec.namespace}
              onChange={(e) =>
                onChange({ ...spec, namespace: e.target.value })
              }
            />
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 3 }}>
            <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
              {t("k8s.tunnelTargetKind")}
            </span>
            <WorkbenchSegmented
              value={spec.targetKind}
              onChange={(targetKind) => onChange({ ...spec, targetKind })}
              options={[
                { value: "service", label: "Service" },
                { value: "pod", label: "Pod" },
              ]}
            />
          </div>

          <div style={{ display: "flex", gap: 6 }}>
            <div
              style={{
                flex: 1,
                display: "flex",
                flexDirection: "column",
                gap: 3,
              }}
            >
              <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                {t("k8s.tunnelTargetName")}
              </span>
              <input
                className="fs-input fs-mono"
                style={{ height: 26 }}
                placeholder={
                  spec.targetKind === "service"
                    ? "order-service"
                    : "order-pod-0"
                }
                value={spec.targetName}
                onChange={(e) =>
                  onChange({ ...spec, targetName: e.target.value })
                }
              />
            </div>
            <div
              style={{
                width: 78,
                display: "flex",
                flexDirection: "column",
                gap: 3,
              }}
            >
              <span style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                {t("k8s.tunnelRemotePort")}
              </span>
              <input
                type="number"
                className="fs-input fs-mono"
                style={{ height: 26 }}
                value={spec.remotePort}
                onChange={(e) =>
                  onChange({
                    ...spec,
                    remotePort: Number(e.target.value) || defaultRemotePort,
                  })
                }
              />
            </div>
          </div>
        </div>
      )}
    </div>
  );
};
