import React, { useCallback, useEffect, useMemo, useState } from "react";
import {
  Cable,
  FileCode2,
  Loader2,
  RefreshCw,
  RotateCcw,
  ScrollText,
  Terminal,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  K8sPortForwardItem,
  K8sResourceItem,
  LogStreamSourceSpec,
} from "../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../common/WorkbenchControls";
import {
  K8sManifestDiffModal,
  K8sPodExecModal,
} from "./K8sManifestAndExecModals";
import { K8sPortForwardsView } from "./K8sPortForwardsView";

type K8sTabKind =
  | "pods"
  | "deployments"
  | "services"
  | "configmaps"
  | "secrets"
  | "portforwards";

export const K8sWorkbenchPane: React.FC<{
  profile: ConnectionProfile;
  onOpenLogStream?: (source: LogStreamSourceSpec) => void;
  onToast: (msg: string) => void;
}> = ({ profile, onOpenLogStream, onToast }) => {
  const { t } = useI18n();
  const [tab, setTab] = useState<K8sTabKind>("pods");
  const [namespace, setNamespace] = useState<string>(
    profile.options?.k8sNamespace || "default"
  );
  const [namespaces, setNamespaces] = useState<string[]>(["default", "kube-system"]);
  const [items, setItems] = useState<K8sResourceItem[]>([]);
  const [forwards, setForwards] = useState<K8sPortForwardItem[]>([]);
  const [search, setSearch] = useState("");
  const [loading, setLoading] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const [manifestTarget, setManifestTarget] = useState<K8sResourceItem | null>(null);
  const [execPod, setExecPod] = useState<K8sResourceItem | null>(null);
  const [deletePodTarget, setDeletePodTarget] = useState<K8sResourceItem | null>(null);

  // Port-forward preset jump state
  const [pfKind, setPfKind] = useState<"service" | "pod">("service");
  const [pfTarget, setPfTarget] = useState("");

  const loadNamespaces = useCallback(async () => {
    try {
      const nsList = await Backend.k8sListResources({
        profileId: profile.id,
        kind: "namespaces",
      });
      if (nsList.length > 0) {
        setNamespaces(nsList.map((n) => n.name));
      }
    } catch {
      // keep default fallback
    }
  }, [profile.id]);

  const refreshData = useCallback(async () => {
    setLoading(true);
    setErr(null);
    try {
      if (tab === "portforwards") {
        const list = await Backend.k8sListPortForwards();
        setForwards(list.filter((f) => f.profileId === profile.id || !f.profileId));
      } else {
        const res = await Backend.k8sListResources({
          profileId: profile.id,
          kind: tab,
          namespace: namespace === "__all__" ? null : namespace,
        });
        setItems(res);
      }
    } catch (e) {
      setErr(String(e));
    } finally {
      setLoading(false);
    }
  }, [profile.id, tab, namespace]);

  useEffect(() => {
    void loadNamespaces();
  }, [loadNamespaces]);

  useEffect(() => {
    void refreshData();
  }, [refreshData]);

  const filteredItems = useMemo(() => {
    const q = search.trim().toLowerCase();
    if (!q) return items;
    return items.filter(
      (it) =>
        it.name.toLowerCase().includes(q) ||
        it.namespace.toLowerCase().includes(q) ||
        (it.status || "").toLowerCase().includes(q)
    );
  }, [items, search]);

  const triggerOpenPodLogs = (pod: K8sResourceItem) => {
    const spec: LogStreamSourceSpec = {
      sourceKind: "k8s",
      title: `K8s · ${pod.namespace}/${pod.name}`,
      k8sProfileId: profile.id,
      k8sNamespace: pod.namespace || namespace,
      k8sPod: pod.name,
      k8sContainer: pod.containers?.[0] || "",
    };
    if (onOpenLogStream) {
      onOpenLogStream(spec);
    } else {
      window.dispatchEvent(
        new CustomEvent("fastshell:open-logstream", { detail: spec })
      );
    }
  };

  return (
    <div
      style={{
        flex: 1,
        minWidth: 0,
        minHeight: 0,
        display: "flex",
        flexDirection: "column",
        background: "var(--fs-surface)",
      }}
    >
      {/* Top Toolbar */}
      <div
        style={{
          height: 38,
          minHeight: 38,
          padding: "0 10px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          gap: 8,
        }}
      >
        <strong style={{ fontSize: 12.5 }}>{profile.name || "Kubernetes"}</strong>
        <WorkbenchDropdown
          compact
          width={168}
          value={namespace}
          onChange={setNamespace}
          choices={[
            { value: "__all__", label: t("k8s.allNamespaces") },
            ...Array.from(new Set([namespace, ...namespaces]))
              .filter((x) => x && x !== "__all__")
              .map((ns) => ({ value: ns, label: `ns: ${ns}` })),
          ]}
        />
        <WorkbenchSegmented
          value={tab}
          onChange={setTab}
          options={[
            { value: "pods", label: t("k8s.podsTab") },
            { value: "deployments", label: t("k8s.deploymentsTab") },
            { value: "services", label: t("k8s.servicesTab") },
            { value: "configmaps", label: t("k8s.configMapsTab") },
            { value: "secrets", label: t("k8s.secretsTab") },
            { value: "portforwards", label: t("k8s.portForwardsTab") },
          ]}
        />
        <div style={{ flex: 1 }} />
        <input
          className="fs-input"
          style={{ width: 170, height: 25 }}
          placeholder={t("common.search")}
          value={search}
          onChange={(e) => setSearch(e.target.value)}
        />
        <button
          type="button"
          className="fs-btn compact"
          onClick={() => void refreshData()}
        >
          {loading ? (
            <Loader2 size={12} className="fs-spin" />
          ) : (
            <RefreshCw size={12} />
          )}
        </button>
      </div>

      {err && (
        <div
          style={{
            padding: "6px 12px",
            color: "var(--fs-error)",
            fontSize: 11.5,
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          {err}
        </div>
      )}

      {tab === "portforwards" ? (
        <K8sPortForwardsView
          profileId={profile.id}
          namespace={namespace}
          initialKind={pfKind}
          initialTarget={pfTarget}
          forwards={forwards}
          onRefresh={() => void refreshData()}
          onError={setErr}
          onToast={onToast}
        />
      ) : (
        <div style={{ flex: 1, minHeight: 0, overflow: "auto" }}>
          <table className="fs-grid-table">
            <thead>
              <tr>
                <th>Name</th>
                <th>Namespace</th>
                <th>Status / Ready</th>
                <th>IP / Ports</th>
                <th>Age</th>
                <th style={{ textAlign: "right" }}>Actions</th>
              </tr>
            </thead>
            <tbody>
              {filteredItems.map((it) => (
                <tr key={`${it.namespace}/${it.name}`}>
                  <td className="fs-mono" style={{ fontWeight: 600 }}>
                    {it.name}
                  </td>
                  <td className="fs-mono">{it.namespace}</td>
                  <td>
                    <span
                      style={{
                        color:
                          /running|active|ready/i.test(it.status)
                            ? "var(--fs-good)"
                            : /crash|err|fail/i.test(it.status)
                            ? "var(--fs-error)"
                            : "var(--fs-ink)",
                      }}
                    >
                      {it.status}
                    </span>
                    {it.ready ? ` (${it.ready})` : ""}
                  </td>
                  <td className="fs-mono">
                    {[it.ipOrClusterIp, it.ports].filter(Boolean).join(" · ") || "—"}
                  </td>
                  <td className="fs-mono">{it.age || "—"}</td>
                  <td style={{ textAlign: "right" }}>
                    <div style={{ display: "inline-flex", gap: 5 }}>
                      {tab === "pods" && (
                        <>
                          <button
                            type="button"
                            className="fs-btn compact"
                            title={t("k8s.openLiveLogs")}
                            onClick={() => triggerOpenPodLogs(it)}
                          >
                            <ScrollText size={11} />
                            <span>{t("k8s.openLiveLogs")}</span>
                          </button>
                          <button
                            type="button"
                            className="fs-btn compact"
                            title={t("k8s.podExecConsole")}
                            onClick={() => setExecPod(it)}
                          >
                            <Terminal size={11} />
                          </button>
                        </>
                      )}
                      {tab === "deployments" && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          onClick={async () => {
                            await Backend.k8sRestartDeployment({
                              profileId: profile.id,
                              namespace: it.namespace || "default",
                              name: it.name,
                            });
                            onToast(`${t("k8s.rolloutRestart")}: ${it.name}`);
                            void refreshData();
                          }}
                        >
                          <RotateCcw size={11} />
                          <span>{t("k8s.rolloutRestart")}</span>
                        </button>
                      )}
                      {(tab === "services" || tab === "pods") && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          title={t("k8s.portForwardsTab")}
                          onClick={() => {
                            setPfKind(tab === "services" ? "service" : "pod");
                            setPfTarget(it.name);
                            setTab("portforwards");
                          }}
                        >
                          <Cable size={11} />
                        </button>
                      )}
                      <button
                        type="button"
                        className="fs-btn compact"
                        title={t("k8s.editManifest")}
                        onClick={() => setManifestTarget(it)}
                      >
                        <FileCode2 size={11} />
                      </button>
                      {tab === "pods" && (
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          onClick={() => setDeletePodTarget(it)}
                        >
                          <Trash2 size={12} color="var(--fs-error)" />
                        </button>
                      )}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}

      <K8sManifestDiffModal
        profileId={profile.id}
        resource={manifestTarget}
        onClose={() => setManifestTarget(null)}
        onApplied={() => void refreshData()}
        onToast={onToast}
      />

      <K8sPodExecModal
        profileId={profile.id}
        pod={execPod}
        onClose={() => setExecPod(null)}
      />

      {deletePodTarget && (
        <WorkbenchConfirmAlert
          title={t("k8s.deletePodConfirm", deletePodTarget.name)}
          message={`${deletePodTarget.namespace}/${deletePodTarget.name}`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setDeletePodTarget(null)}
          onConfirm={async () => {
            const target = deletePodTarget;
            setDeletePodTarget(null);
            await Backend.k8sDeletePod({
              profileId: profile.id,
              namespace: target.namespace || "default",
              name: target.name,
            });
            onToast(`Pod ${target.name} deleted`);
            void refreshData();
          }}
        />
      )}
    </div>
  );
};
