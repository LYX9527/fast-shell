import React from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Layers, Radio, Server, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ServerIconPreset } from "../../types";
import {
  ServerIconPicker,
  WorkbenchCheckbox,
  WorkbenchDisclosure,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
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

export { RdpFormSection, VectorDbFormSection } from "./RemoteAndVectorFormSection";

/* ==========================================================================
   EDITOR 6: 1:1 ServiceProfileEditor (Redis / MQTT / Kafka, 484×520)
   ServiceProfileEditor.swift:5-391
   ========================================================================== */
export const MessagingFormSection: React.FC<ConnectionFormSharedProps> = (
  shared
) => {
  const {
    initial,
    draft,
    setDraft,
    setOpt,
    password,
    setPassword,
    advanced,
    setAdvanced,
    busy,
    installingPlugin,
    setInstallingPlugin,
    feedback,
    setFeedback,
    groupChoices,
    sshTunnelChoices,
    plugins,
    onPluginsChanged,
    onManageDrivers,
    onSwitchKind,
    onTestKafka,
  } = shared;
  const { t } = useI18n();
  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );

  const svcTitle =
    draft.kind === "redis"
      ? "Redis"
      : draft.kind === "mqtt"
      ? "MQTT"
      : "Kafka";
  const svcIcon =
    draft.kind === "redis" ? (
      <Server size={15} color="var(--fs-accent)" />
    ) : draft.kind === "mqtt" ? (
      <Radio size={15} color="var(--fs-accent)" />
    ) : (
      <Layers size={15} color="var(--fs-accent)" />
    );

  const transport = draft.options.transport || "tcp";
  const kafkaSec = draft.options.kafkaSecurity || "plaintext";
  const kafkaSasl = kafkaSec === "sasl_plaintext" || kafkaSec === "sasl_ssl";
  const isEncrypted =
    draft.kind === "kafka"
      ? kafkaSec === "tls" || kafkaSec === "sasl_ssl"
      : transport === "tls" || transport === "wss";

  const kafkaPluginReady = Boolean(
    plugins.find((p) => p.id === "kafka")?.installed
  );

  const [srSecret, setSrSecret] = React.useState<string>(
    () => draft.options.kafkaSchemaRegistrySecret || ""
  );

  React.useEffect(() => {
    if (draft.kind !== "kafka" || !draft.id) return;
    let cancelled = false;
    const vaultId = `kafka_sr:${draft.id}`;
    void Backend.getApiSecret(vaultId)
      .then((saved) => {
        if (cancelled) return;
        if (saved && saved.length > 0) {
          setSrSecret(saved);
          if (draft.options.kafkaSchemaRegistrySecret) {
            setOpt("kafkaSchemaRegistrySecret", "");
          }
        } else if (draft.options.kafkaSchemaRegistrySecret) {
          const legacy = draft.options.kafkaSchemaRegistrySecret;
          setSrSecret(legacy);
          void Backend.setApiSecret(vaultId, legacy).catch(() => {});
          setOpt("kafkaSchemaRegistrySecret", "");
        } else {
          setSrSecret("");
        }
      })
      .catch(() => {
        if (!cancelled) {
          setSrSecret(draft.options.kafkaSchemaRegistrySecret || "");
        }
      });
    return () => {
      cancelled = true;
    };
  }, [draft.id, draft.kind]);

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 484,
          height: 520,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          {svcIcon}
          <span style={{ fontSize: 15, fontWeight: 600, flex: 1 }}>
            {initial
              ? `${t("编辑")} ${svcTitle} ${t("连接")}`
              : `${t("新建")} ${svcTitle} ${t("连接")}`}
          </span>
          {switchKindBtn}
        </div>

        <div
          style={{
            flex: 1,
            minHeight: 0,
            overflowY: "auto",
            paddingRight: 6,
            display: "flex",
            flexDirection: "column",
            gap: 10,
          }}
        >
          <div
            style={{
              display: "grid",
              gridTemplateColumns: "106px 1fr",
              alignItems: "center",
              gap: "9px 12px",
              fontSize: 12,
            }}
          >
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
              value={(draft.icon as ServerIconPreset) || "layers"}
              onChange={(icon) => setDraft({ ...draft, icon })}
            />

            {draft.kind === "kafka" && !kafkaPluginReady && (
              <>
                <span>{t("插件")}</span>
                <div style={{ display: "flex", gap: 6, alignItems: "center" }}>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    disabled={installingPlugin}
                    onClick={async () => {
                      setInstallingPlugin(true);
                      try {
                        await Backend.downloadPlugin("kafka");
                        const list = await Backend.listPlugins();
                        onPluginsChanged(list);
                      } catch (e) {
                        setFeedback({ ok: false, text: String(e) });
                      } finally {
                        setInstallingPlugin(false);
                      }
                    }}
                  >
                    {installingPlugin ? t("正在安装插件…") : t("安装插件")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => onManageDrivers("messaging")}
                  >
                    {t("wb.pluginManager")}
                  </button>
                </div>
              </>
            )}

            <span>{t("conn.sshTunnelLabel")}</span>
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <WorkbenchDropdown
                value={draft.sshTunnelProfileId || ""}
                choices={sshTunnelChoices}
                onChange={(v) => setDraft({ ...draft, sshTunnelProfileId: v })}
              />
              {draft.sshTunnelProfileId && (
                <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("conn.sshTunnelHint")}
                </span>
              )}
              {(draft.kind === "redis" || draft.kind === "kafka") && (
                <K8sTunnelSelectorCard
                  spec={parseK8sTunnelJson(draft.options.k8sTunnelJson)}
                  k8sProfiles={shared.k8sProfiles || []}
                  defaultRemotePort={draft.port || (draft.kind === "redis" ? 6379 : 9092)}
                  onChange={(spec) =>
                    setOpt("k8sTunnelJson", spec ? JSON.stringify(spec) : "")
                  }
                />
              )}
            </div>

            <span>
              {draft.kind === "kafka" ? t("Bootstrap 主机") : t("主机")}
            </span>
            <input
              className="fs-input fs-mono"
              placeholder={t("DNS 名称或 IPv4 / IPv6")}
              value={draft.host}
              onChange={(e) => setDraft({ ...draft, host: e.target.value })}
            />

            <span>{t("端口")}</span>
            <input
              className="fs-input fs-mono"
              value={draft.port || ""}
              onChange={(e) =>
                setDraft({ ...draft, port: Number(e.target.value) || 0 })
              }
            />

            {draft.kind === "kafka" ? (
              <>
                <span>{t("备用 Bootstrap")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder={t("可选，多个 host:port 用逗号分隔")}
                  value={draft.options.kafkaAdditionalBootstrap || ""}
                  onChange={(e) =>
                    setOpt("kafkaAdditionalBootstrap", e.target.value)
                  }
                />

                <span>{t("安全协议")}</span>
                <WorkbenchDropdown
                  value={kafkaSec}
                  choices={[
                    { value: "plaintext", label: "PLAINTEXT" },
                    { value: "tls", label: "TLS (SSL)" },
                    { value: "sasl_plaintext", label: "SASL_PLAINTEXT" },
                    { value: "sasl_ssl", label: "SASL_SSL" },
                  ]}
                  onChange={(v) => setOpt("kafkaSecurity", v)}
                />

                {kafkaSasl && (
                  <>
                    <span>{t("SASL 机制")}</span>
                    <WorkbenchDropdown
                      value={draft.options.kafkaMechanism || "PLAIN"}
                      choices={[
                        { value: "PLAIN", label: "PLAIN" },
                        { value: "SCRAM-SHA-256", label: "SCRAM-SHA-256" },
                        { value: "SCRAM-SHA-512", label: "SCRAM-SHA-512" },
                      ]}
                      onChange={(v) => setOpt("kafkaMechanism", v)}
                    />

                    <span>{t("用户名")}</span>
                    <input
                      className="fs-input fs-mono"
                      value={draft.user}
                      onChange={(e) =>
                        setDraft({ ...draft, user: e.target.value })
                      }
                    />

                    <span>{t("密码")}</span>
                    <input
                      type="password"
                      className="fs-input"
                      placeholder={t("加密保存")}
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                    />
                  </>
                )}

                {kafkaSec === "tls" && (
                  <>
                    <span>{t("客户端证书")}</span>
                    <div
                      style={{
                        display: "flex",
                        alignItems: "center",
                        gap: 6,
                        minWidth: 0,
                      }}
                    >
                      <button
                        type="button"
                        className="fs-btn compact"
                        onClick={async () => {
                          const p = await openFileDialog({
                            multiple: false,
                            filters: [
                              { name: "PKCS#12", extensions: ["p12", "pfx"] },
                            ],
                          });
                          if (typeof p === "string") {
                            setOpt("kafkaClientP12", p);
                          }
                        }}
                      >
                        {t("选择 PKCS#12…")}
                      </button>
                      {draft.options.kafkaClientP12 && (
                        <>
                          <span
                            className="fs-mono"
                            title={draft.options.kafkaClientP12}
                            style={{
                              flex: 1,
                              fontSize: 11,
                              color: "var(--fs-ink)",
                              overflow: "hidden",
                              textOverflow: "ellipsis",
                              whiteSpace: "nowrap",
                            }}
                          >
                            {draft.options.kafkaClientP12.split(/[\\/]/).pop()}
                          </span>
                          <button
                            type="button"
                            className="fs-btn-icon sm"
                            title={t("conn.clearSelectedFile")}
                            onClick={() => {
                              setDraft({
                                ...draft,
                                options: {
                                  ...draft.options,
                                  kafkaClientP12: "",
                                  kafkaClientP12Password: "",
                                },
                              });
                            }}
                          >
                            <X size={11} />
                          </button>
                        </>
                      )}
                    </div>

                    {Boolean(draft.options.kafkaClientP12) && (
                      <>
                        <span>{t("conn.kafkaP12Password")}</span>
                        <input
                          type="password"
                          className="fs-input"
                          placeholder={t("conn.kafkaP12PasswordPlaceholder")}
                          value={draft.options.kafkaClientP12Password || ""}
                          onChange={(e) =>
                            setOpt("kafkaClientP12Password", e.target.value)
                          }
                        />
                      </>
                    )}
                  </>
                )}

                <span>Schema Registry</span>
                <input
                  className="fs-input fs-mono"
                  placeholder={t("可选 HTTPS 地址（与 Kafka 认证分开）")}
                  value={draft.options.kafkaSchemaRegistry || ""}
                  onChange={(e) =>
                    setOpt("kafkaSchemaRegistry", e.target.value)
                  }
                />

                {Boolean(draft.options.kafkaSchemaRegistry?.trim()) && (
                  <>
                    <span>{t("kafka.srAuthMode")}</span>
                    <WorkbenchDropdown
                      value={draft.options.kafkaSchemaRegistryAuth || "none"}
                      choices={[
                        { value: "none", label: t("无") },
                        { value: "basic", label: "Basic Auth" },
                        { value: "bearer", label: "Bearer Token" },
                      ]}
                      onChange={(v) => setOpt("kafkaSchemaRegistryAuth", v)}
                    />
                    {draft.options.kafkaSchemaRegistryAuth === "basic" && (
                      <>
                        <span>{t("kafka.srUser")}</span>
                        <input
                          className="fs-input fs-mono"
                          value={draft.options.kafkaSchemaRegistryUser || ""}
                          onChange={(e) =>
                            setOpt("kafkaSchemaRegistryUser", e.target.value)
                          }
                        />
                      </>
                    )}
                    {(draft.options.kafkaSchemaRegistryAuth === "basic" ||
                      draft.options.kafkaSchemaRegistryAuth === "bearer") && (
                      <>
                        <span>{t("kafka.srSecret")}</span>
                        <input
                          type="password"
                          className="fs-input"
                          placeholder={t("加密保存")}
                          value={srSecret}
                          onChange={(e) => {
                            const val = e.target.value;
                            setSrSecret(val);
                            if (draft.id) {
                              void Backend.setApiSecret(
                                `kafka_sr:${draft.id}`,
                                val
                              ).catch(() => {
                                // non-Tauri browser fallback
                                setOpt("kafkaSchemaRegistrySecret", val);
                              });
                            }
                            if (draft.options.kafkaSchemaRegistrySecret) {
                              setOpt("kafkaSchemaRegistrySecret", "");
                            }
                          }}
                        />
                      </>
                    )}
                  </>
                )}
              </>
            ) : (
              <>
                {draft.kind === "redis" && (
                  <>
                    <span>{t("redis.modeLabel")}</span>
                    <WorkbenchDropdown
                      value={draft.options.redisMode || "standalone"}
                      choices={[
                        {
                          value: "standalone",
                          label: t("redis.modeStandalone"),
                        },
                        { value: "cluster", label: t("redis.modeCluster") },
                        { value: "sentinel", label: t("redis.modeSentinel") },
                      ]}
                      onChange={(v) => setOpt("redisMode", v)}
                    />
                    {draft.options.redisMode === "sentinel" && (
                      <>
                        <span>{t("redis.sentinelMaster")}</span>
                        <input
                          className="fs-input fs-mono"
                          placeholder="mymaster"
                          value={draft.options.sentinelMasterName || ""}
                          onChange={(e) =>
                            setOpt("sentinelMasterName", e.target.value)
                          }
                        />
                      </>
                    )}
                  </>
                )}

                <span>{t("传输")}</span>
                <WorkbenchDropdown
                  value={transport}
                  choices={
                    draft.kind === "mqtt"
                      ? [
                          { value: "tcp", label: "TCP" },
                          { value: "tls", label: "TLS" },
                          { value: "ws", label: "WebSocket" },
                          { value: "wss", label: "WSS" },
                        ]
                      : [
                          { value: "tcp", label: "TCP" },
                          { value: "tls", label: "TLS" },
                        ]
                  }
                  onChange={(v) => {
                    const nextPort =
                      draft.kind === "redis"
                        ? 6379
                        : v === "tls"
                        ? 8883
                        : v === "ws"
                        ? 8083
                        : v === "wss"
                        ? 8084
                        : 1883;
                    setDraft({
                      ...draft,
                      port: nextPort,
                      options: { ...draft.options, transport: v },
                    });
                  }}
                />

                {(transport === "ws" || transport === "wss") && (
                  <>
                    <span>{t("路径")}</span>
                    <input
                      className="fs-input fs-mono"
                      placeholder="/mqtt"
                      value={draft.options.wsPath || "/mqtt"}
                      onChange={(e) => setOpt("wsPath", e.target.value)}
                    />
                  </>
                )}

                <span>{t("用户名")}</span>
                <input
                  className="fs-input fs-mono"
                  placeholder={t("可选")}
                  value={draft.user}
                  onChange={(e) => setDraft({ ...draft, user: e.target.value })}
                />

                <span>{t("密码")}</span>
                <input
                  type="password"
                  className="fs-input"
                  placeholder={
                    initial ? t("留空保留旧密码") : t("可选 · 加密保存")
                  }
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                />

                {draft.kind === "mqtt" && (
                  <>
                    <span>{t("协议版本")}</span>
                    <WorkbenchDropdown
                      value={draft.options.mqttVersion || "3.1.1"}
                      choices={[
                        { value: "3.1", label: "MQTT 3.1" },
                        { value: "3.1.1", label: "MQTT 3.1.1" },
                        { value: "5.0", label: "MQTT 5.0" },
                      ]}
                      onChange={(v) => setOpt("mqttVersion", v)}
                    />

                    <span>{t("客户端 ID")}</span>
                    <input
                      className="fs-input fs-mono"
                      value={draft.options.mqttClientId || ""}
                      onChange={(e) => setOpt("mqttClientId", e.target.value)}
                    />
                  </>
                )}
              </>
            )}
          </div>

          {isEncrypted ? (
            <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
              <div style={{ display: "flex", gap: 7 }}>
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={async () => {
                    const p = await openFileDialog({
                      multiple: false,
                      filters: [
                        {
                          name: "CA",
                          extensions: ["pem", "crt", "cer"],
                        },
                      ],
                    });
                    if (typeof p === "string") {
                      const pem = await Backend.readLocalTextFile(p);
                      setDraft({ ...draft, caPem: pem });
                    }
                  }}
                >
                  {draft.caPem ? t("更换私有 CA…") : t("选择私有 CA…")}
                </button>
                {draft.caPem && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => setDraft({ ...draft, caPem: "" })}
                  >
                    {t("用系统信任")}
                  </button>
                )}
              </div>
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {draft.caPem
                  ? t("仅信任所选 CA，仍验证证书有效期和主机名。")
                  : t("验证系统信任链和主机名，不允许跳过验证。")}
              </div>
            </div>
          ) : (
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("此传输未加密；密码和数据会以明文传输。请仅在可信网络中使用。")}
            </div>
          )}

          {draft.kind === "mqtt" && (
            <WorkbenchDisclosure
              open={advanced}
              onToggle={() => setAdvanced((v) => !v)}
              title={t("MQTT 会话和遗嘱")}
            >
              <div
                style={{
                  display: "flex",
                  flexDirection: "column",
                  gap: 8,
                  paddingTop: 4,
                }}
              >
                <WorkbenchCheckbox
                  checked={draft.options.mqttCleanStart !== "false"}
                  onChange={(checked) =>
                    setOpt("mqttCleanStart", checked ? "true" : "false")
                  }
                  label={
                    draft.options.mqttVersion === "5.0"
                      ? t("清理开始 (Clean Start)")
                      : t("清理会话 (Clean Session)")
                  }
                />
                <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t(
                    "此预览不恢复 Broker 已有会话的订阅或 QoS 状态。检测到旧会话时请启用清理后重试。"
                  )}
                </div>
                <input
                  className="fs-input fs-mono"
                  placeholder={t("5–600 秒")}
                  value={draft.options.mqttKeepAlive || "60"}
                  onChange={(e) => setOpt("mqttKeepAlive", e.target.value)}
                />
                {draft.options.mqttVersion === "5.0" && (
                  <input
                    className="fs-input fs-mono"
                    placeholder={t("0 · 断开时到期")}
                    value={draft.options.mqttExpiry || "0"}
                    onChange={(e) => setOpt("mqttExpiry", e.target.value)}
                  />
                )}
                <WorkbenchCheckbox
                  checked={draft.options.mqttUseWill === "true"}
                  onChange={(checked) =>
                    setOpt("mqttUseWill", checked ? "true" : "false")
                  }
                  label={t("配置遗嘱")}
                />
                {draft.options.mqttUseWill === "true" && (
                  <>
                    <input
                      className="fs-input"
                      placeholder={t("遗嘱主题（不含通配符）")}
                      value={draft.options.mqttWillTopic || ""}
                      onChange={(e) => setOpt("mqttWillTopic", e.target.value)}
                    />
                    <input
                      className="fs-input"
                      placeholder={t("UTF-8 负载（可为空）")}
                      value={draft.options.mqttWillPayload || ""}
                      onChange={(e) =>
                        setOpt("mqttWillPayload", e.target.value)
                      }
                    />
                    <div
                      style={{
                        display: "flex",
                        alignItems: "center",
                        gap: 10,
                      }}
                    >
                      <WorkbenchDropdown
                        value={draft.options.mqttWillQos || "0"}
                        choices={[
                          { value: "0", label: "QoS 0" },
                          { value: "1", label: "QoS 1" },
                          { value: "2", label: "QoS 2" },
                        ]}
                        onChange={(v) => setOpt("mqttWillQos", v)}
                        style={{ flex: 1 }}
                      />
                      <WorkbenchCheckbox
                        checked={draft.options.mqttWillRetain === "true"}
                        onChange={(checked) =>
                          setOpt("mqttWillRetain", checked ? "true" : "false")
                        }
                        label={t("保留")}
                      />
                    </div>
                  </>
                )}
              </div>
            </WorkbenchDisclosure>
          )}
        </div>

        {renderConnectionFeedback(feedback)}
        {(busy || installingPlugin) && <div className="fs-activity-line" />}

        <ConnectionModalFooter
          shared={shared}
          t={t}
          testAction={
            draft.kind === "kafka"
              ? {
                  disabled: !draft.host.trim() || !kafkaPluginReady,
                  onTest: () => void onTestKafka(),
                }
              : undefined
          }
        />
      </div>
    </div>
  );
};
