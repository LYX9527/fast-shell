import React, { useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Cloud, Database, FolderOpen, HardDrive, Loader2, Network } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { K8sContextInfo, ServerIconPreset } from "../../types";
import { ServerIconPicker } from "../WorkbenchChrome";
import {
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";
import { VendorBrandIcon } from "../common/VendorBrandIcons";
import {
  K8sTunnelSelectorCard,
  parseK8sTunnelJson,
} from "../k8s/K8sTunnelSelectorCard";
import { ConnectionModalFooter } from "./ConnectionModalFooter";
import {
  type ConnectionFormSharedProps,
  renderConnectionFeedback,
  renderSwitchKindButton,
} from "./connectionFormTypes";

const S3_PROVIDERS = [
  { id: "aws", label: "AWS S3", endpoint: "https://s3.amazonaws.com", region: "us-east-1", pathStyle: false },
  { id: "oss", label: "Aliyun OSS", endpoint: "https://oss-cn-hangzhou.aliyuncs.com", region: "cn-hangzhou", pathStyle: false },
  { id: "cos", label: "Tencent COS", endpoint: "https://cos.ap-shanghai.myqcloud.com", region: "ap-shanghai", pathStyle: false },
  { id: "minio", label: "MinIO / Self-Hosted", endpoint: "http://127.0.0.1:9000", region: "us-east-1", pathStyle: true },
  { id: "r2", label: "Cloudflare R2", endpoint: "https://<accountid>.r2.cloudflarestorage.com", region: "auto", pathStyle: false },
];

export const CloudAndMongoFormSection: React.FC<ConnectionFormSharedProps> = (
  shared
) => {
  const {
    initial,
    draft,
    setDraft,
    setOpt,
    password,
    setPassword,
    busy,
    feedback,
    setFeedback,
    groupChoices,
    sshTunnelChoices,
    k8sProfiles = [],
    plugins,
    onManageDrivers,
    onSwitchKind,
  } = shared;
  const { t } = useI18n();
  const [contexts, setContexts] = useState<K8sContextInfo[]>([]);
  const [loadingCtx, setLoadingCtx] = useState(false);

  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );

  const kindTitle =
    draft.kind === "kubernetes"
      ? t("k8s.kindTitle")
      : draft.kind === "mongodb"
      ? t("mongo.kindTitle")
      : t("s3.kindTitle");

  const kindIcon =
    draft.kind === "kubernetes" ? (
      <VendorBrandIcon
        brand="kubernetes"
        size={16}
        fallback={<Network size={15} color="var(--fs-accent)" />}
      />
    ) : draft.kind === "mongodb" ? (
      <VendorBrandIcon
        brand="mongodb"
        size={16}
        fallback={<Database size={15} color="var(--fs-accent)" />}
      />
    ) : (
      <VendorBrandIcon
        brand={draft.options.s3Provider || "aws"}
        size={16}
        fallback={<HardDrive size={15} color="var(--fs-accent)" />}
      />
    );

  const fetchKubeContexts = async (overridePath?: string) => {
    setLoadingCtx(true);
    setFeedback(null);
    try {
      const list = await Backend.k8sListContexts({
        kubeconfigPath: (overridePath ?? draft.filePath) || null,
      });
      setContexts(list);
      if (list.length > 0 && !draft.options.k8sContext) {
        const cur = list.find((c) => c.isCurrent) || list[0];
        setOpt("k8sContext", cur.name);
        if (cur.namespace && !draft.options.k8sNamespace) {
          setOpt("k8sNamespace", cur.namespace);
        }
      }
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setLoadingCtx(false);
    }
  };

  const mongoPluginMissing =
    draft.kind === "mongodb" &&
    plugins.length > 0 &&
    plugins.some((p) => /mongo/i.test(p.id) && !p.installed);

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{ width: 504, maxHeight: "88vh", padding: 16, display: "flex", flexDirection: "column", gap: 12 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          {kindIcon}
          <span style={{ fontSize: 15, fontWeight: 600, flex: 1 }}>
            {initial ? `${t("编辑")} ${kindTitle}` : `${t("新建")} ${kindTitle}`}
          </span>
          {switchKindBtn}
        </div>

        <div style={{ flex: 1, minHeight: 0, overflowY: "auto", paddingRight: 4, display: "flex", flexDirection: "column", gap: 10 }}>
          <div style={{ display: "grid", gridTemplateColumns: "118px 1fr", alignItems: "center", gap: "9px 12px", fontSize: 12 }}>
            <span>{t("名称")}</span>
            <input
              autoFocus
              className="fs-input"
              value={draft.name}
              onChange={(e) => setDraft({ ...draft, name: e.target.value })}
            />

            <span>{t("分组")}</span>
            <WorkbenchDropdown
              value={draft.groupId || ""}
              choices={groupChoices}
              onChange={(v) => setDraft({ ...draft, groupId: v || null })}
            />

            <span>{t("图标")}</span>
            <ServerIconPicker
              value={(draft.icon as ServerIconPreset) || "cloud"}
              onChange={(icon) => setDraft({ ...draft, icon })}
            />

            {draft.kind === "kubernetes" && (
              <>
                <span>{t("k8s.kubeconfigPath")}</span>
                <div style={{ display: "flex", gap: 6 }}>
                  <input
                    className="fs-input fs-mono"
                    style={{ flex: 1 }}
                    placeholder="~/.kube/config"
                    value={draft.filePath}
                    onChange={(e) =>
                      setDraft({ ...draft, filePath: e.target.value })
                    }
                  />
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      const p = await openFileDialog({ multiple: false });
                      if (typeof p === "string") {
                        setDraft({ ...draft, filePath: p });
                        void fetchKubeContexts(p);
                      }
                    }}
                  >
                    <FolderOpen size={11} />
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    disabled={loadingCtx}
                    onClick={() => void fetchKubeContexts()}
                  >
                    {loadingCtx && <Loader2 size={11} className="fs-spin" />}
                    <span>{t("k8s.fetchContextsBtn")}</span>
                  </button>
                </div>

                <span>{t("k8s.contextLabel")}</span>
                {contexts.length > 0 ? (
                  <WorkbenchDropdown
                    value={draft.options.k8sContext || ""}
                    onChange={(v) => setOpt("k8sContext", v)}
                    choices={contexts.map((c) => ({
                      value: c.name,
                      label: `${c.name} (${c.cluster})`,
                    }))}
                  />
                ) : (
                  <input
                    className="fs-input fs-mono"
                    placeholder="default / prod-eks"
                    value={draft.options.k8sContext || ""}
                    onChange={(e) => setOpt("k8sContext", e.target.value)}
                  />
                )}

                <span>{t("k8s.namespaceLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="default"
                  value={draft.options.k8sNamespace || "default"}
                  onChange={(e) => setOpt("k8sNamespace", e.target.value)}
                />

                <span>{t("SSH 隧道")}</span>
                <WorkbenchDropdown
                  value={draft.sshTunnelProfileId || ""}
                  choices={sshTunnelChoices}
                  onChange={(v) =>
                    setDraft({ ...draft, sshTunnelProfileId: v })
                  }
                />
              </>
            )}

            {draft.kind === "mongodb" && (
              <>
                {mongoPluginMissing && (
                  <>
                    <span>Plugin</span>
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={() => onManageDrivers("database")}
                    >
                      {t("mongo.openPluginCenter")}
                    </button>
                  </>
                )}

                <span>{t("SSH 隧道")}</span>
                <WorkbenchDropdown
                  value={draft.sshTunnelProfileId || ""}
                  choices={sshTunnelChoices}
                  onChange={(v) =>
                    setDraft({ ...draft, sshTunnelProfileId: v })
                  }
                />

                <span>{t("主机")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="127.0.0.1"
                  value={draft.host}
                  onChange={(e) => setDraft({ ...draft, host: e.target.value })}
                />

                <span>{t("端口")}</span>
                <input
                  type="number"
                  className="fs-input fs-mono"
                  value={draft.port || 27017}
                  onChange={(e) =>
                    setDraft({
                      ...draft,
                      port: Number(e.target.value) || 27017,
                    })
                  }
                />

                <span>{t("用户名")}</span>
                <input
                  className="fs-input fs-mono"
                  value={draft.user}
                  onChange={(e) => setDraft({ ...draft, user: e.target.value })}
                />

                <span>{t("密码")}</span>
                <input
                  type="password"
                  className="fs-input"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                />

                <span>Database</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="admin / app_db"
                  value={draft.database}
                  onChange={(e) =>
                    setDraft({ ...draft, database: e.target.value })
                  }
                />

                <span>{t("mongo.authSourceLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="admin"
                  value={draft.options.mongoAuthSource || "admin"}
                  onChange={(e) => setOpt("mongoAuthSource", e.target.value)}
                />

                <span>{t("mongo.replicaSetLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="rs0"
                  value={draft.options.mongoReplicaSet || ""}
                  onChange={(e) => setOpt("mongoReplicaSet", e.target.value)}
                />
              </>
            )}

            {draft.kind === "s3" && (
              <>
                <span>{t("s3.providerPreset")}</span>
                <WorkbenchDropdown
                  value={draft.options.s3Provider || "aws"}
                  leading={
                    <VendorBrandIcon
                      brand={draft.options.s3Provider || "aws"}
                      size={15}
                      fallback={<Cloud size={13} color="var(--fs-accent)" />}
                    />
                  }
                  choices={S3_PROVIDERS.map((p) => ({
                    value: p.id,
                    label: p.label,
                  }))}
                  onChange={(pid) => {
                    const preset = S3_PROVIDERS.find((p) => p.id === pid);
                    if (preset) {
                      setDraft({
                        ...draft,
                        host: draft.host || preset.endpoint,
                        options: {
                          ...draft.options,
                          s3Provider: pid,
                          s3Region: preset.region,
                          s3PathStyle: preset.pathStyle ? "true" : "false",
                        },
                      });
                    }
                  }}
                />

                <span>{t("s3.endpointLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="https://s3.amazonaws.com"
                  value={draft.host}
                  onChange={(e) => setDraft({ ...draft, host: e.target.value })}
                />

                <span>{t("s3.regionLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="us-east-1"
                  value={draft.options.s3Region || "us-east-1"}
                  onChange={(e) => setOpt("s3Region", e.target.value)}
                />

                <span>{t("s3.bucketLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder="my-prod-bucket"
                  value={draft.database}
                  onChange={(e) =>
                    setDraft({ ...draft, database: e.target.value })
                  }
                />

                <span>{t("s3.accessKeyLabel")}</span>
                <input
                  className="fs-input fs-mono"
                  value={draft.user}
                  onChange={(e) => setDraft({ ...draft, user: e.target.value })}
                />

                <span>{t("s3.secretKeyLabel")}</span>
                <input
                  type="password"
                  className="fs-input"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                />
              </>
            )}
          </div>

          {draft.kind === "s3" && (
            <WorkbenchSwitch
              checked={draft.options.s3PathStyle === "true"}
              onChange={(on) => setOpt("s3PathStyle", on ? "true" : "false")}
              label={t("s3.pathStyle")}
            />
          )}

          {draft.kind === "mongodb" && (
            <K8sTunnelSelectorCard
              spec={parseK8sTunnelJson(draft.options.k8sTunnelJson)}
              k8sProfiles={k8sProfiles}
              defaultRemotePort={27017}
              onChange={(spec) =>
                setOpt("k8sTunnelJson", spec ? JSON.stringify(spec) : "")
              }
            />
          )}

          {renderConnectionFeedback(feedback)}
        </div>

        <ConnectionModalFooter shared={shared} t={t} />
      </div>
    </div>
  );
};
