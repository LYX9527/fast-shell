import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ArrowLeftRight,
  Box,
  Check,
  ExternalLink,
  Info,
  Plus,
  RotateCw,
  StopCircle,
  Trash2,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionGroup,
  ConnectionProfile,
  ForwardRuleInfo,
  ServerMetricsSnapshot,
  SshAutoForwardRule,
  WorkspaceTab,
} from "../../types";
import { defaultIconForProfile, ServerIconBadge } from "../WorkbenchChrome";
import { DockerInspectorSection } from "./DockerInspectorSection";
import { ServerMonitorSection } from "./ServerMonitorSection";
import { formatBytesHuman, parentOfRemotePath } from "./sftpTransferQueue";
import { TerminalSavedProfilePreview } from "./TerminalSavedProfilePreview";

export interface ForwardTemplateItem {
  id: string;
  name: string;
  ipv6: boolean;
  localPort: string;
  targetHost?: string;
  remotePort: string;
}

export const formatBytes = formatBytesHuman;
export const parentOfPath = parentOfRemotePath;

export function formatHostPortBracketed(host: string, port: number): string {
  const cleanHost = (host || "127.0.0.1").trim();
  const bracketed =
    cleanHost.includes(":") && !cleanHost.startsWith("[")
      ? `[${cleanHost}]`
      : cleanHost;
  return `${bracketed}:${port}`;
}

export type InspectorTopTab = "details" | "forwards" | "docker";

export interface TerminalConnectionToolsPanelProps {
  activeTab?: WorkspaceTab;
  activeProfile?: ConnectionProfile;
  previewedProfile?: ConnectionProfile | null;
  groups: ConnectionGroup[];
  showSftp: boolean;
  toolsRatio: number;
  topTab: InspectorTopTab;
  onChangeTopTab: (tab: InspectorTopTab) => void;
  isConnectedSsh: boolean;
  sshSessionId?: number;
  sshMetrics: ServerMetricsSnapshot | null;
  sshFacts: Record<string, string>;
  metricsPaused: boolean;
  onToggleMetricsPaused: () => void;
  hasSavedSecret: boolean;
  revealedSecret: string | null;
  onSetRevealedSecret: (val: string | null) => void;
  onClearSavedSecret: () => void;
  forwards: ForwardRuleInfo[];
  remoteForwardLocalPorts?: Record<number, number>;
  onSetForwards: (next: ForwardRuleInfo[]) => void;
  forwardTemplates: ForwardTemplateItem[];
  onDeleteForwardTemplate: (id: string) => void;
  onOpenNewForwardModal: () => void;
  onFillForwardTemplate: (tpl: ForwardTemplateItem) => void;
  onLocateInSftp: (directory: string, fileName?: string) => void;
  onCloseTools: () => void;
  onConnectPreview: (profile: ConnectionProfile) => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onReconnectTab: (tab: WorkspaceTab) => void;
  onCloseTab: (tabId: string) => void;
  onToast: (msg: string) => void;
}

export const TerminalConnectionToolsPanel: React.FC<
  TerminalConnectionToolsPanelProps
> = ({
  activeTab,
  activeProfile,
  previewedProfile,
  groups,
  showSftp,
  toolsRatio,
  topTab,
  onChangeTopTab,
  isConnectedSsh,
  sshSessionId,
  sshMetrics,
  sshFacts,
  metricsPaused,
  onToggleMetricsPaused,
  hasSavedSecret,
  revealedSecret,
  onSetRevealedSecret,
  onClearSavedSecret,
  forwards,
  remoteForwardLocalPorts = {},
  onSetForwards,
  forwardTemplates,
  onDeleteForwardTemplate,
  onOpenNewForwardModal,
  onFillForwardTemplate,
  onLocateInSftp,
  onCloseTools,
  onConnectPreview,
  onEditProfile,
  onReconnectTab,
  onCloseTab,
  onToast,
}) => {
  const { t, hostLabel } = useI18n();

  const isTerminalKind =
    activeTab &&
    (activeTab.kind === "localTerminal" ||
      activeTab.kind === "ssh" ||
      activeTab.kind === "dockerExec" ||
      activeTab.kind === "mosh" ||
      activeTab.kind === "telnet" ||
      activeTab.kind === "serial");

  const isSshInspectorScope =
    Boolean(previewedProfile ? previewedProfile.kind === "ssh" : !activeTab || activeTab.kind === "ssh");
  const effectiveTopTab: InspectorTopTab = isSshInspectorScope
    ? topTab
    : "details";
  const hostDisplayName = activeProfile?.name || activeTab?.title || "SSH";

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: showSftp && isSshInspectorScope ? `0 0 ${Math.round(toolsRatio * 100)}%` : 1,
        minHeight: 165,
        overflow: "hidden",
      }}
    >
      <div className="fs-inspector-hdr" style={{ gap: 2 }}>
        <button
          type="button"
          className={`fs-inspector-tab ${effectiveTopTab === "details" ? "copper-active" : ""}`}
          style={{ padding: "0 6px" }}
          onClick={() => onChangeTopTab("details")}
        >
          <Info size={12} />
          <span>{isSshInspectorScope ? t("资源监控") : t("term.sessionDetails")}</span>
        </button>
        {isSshInspectorScope && (
          <>
            <button
              type="button"
              className={`fs-inspector-tab ${effectiveTopTab === "forwards" ? "copper-active" : ""}`}
              style={{ padding: "0 6px" }}
              onClick={() => onChangeTopTab("forwards")}
            >
              <ArrowLeftRight size={12} />
              <span>{t("端口转发")}</span>
            </button>
            <button
              type="button"
              className={`fs-inspector-tab ${effectiveTopTab === "docker" ? "copper-active" : ""}`}
              style={{ padding: "0 6px" }}
              onClick={() => onChangeTopTab("docker")}
            >
              <Box size={12} />
              <span>{t("Docker 容器")}</span>
            </button>
          </>
        )}
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("隐藏连接工具")}
          onClick={onCloseTools}
        >
          <X size={13} />
        </button>
      </div>

      <div style={{ flex: 1, overflowY: "auto", padding: 11, fontSize: 11 }}>
        {effectiveTopTab === "docker" ? (
          <DockerInspectorSection
            isConnectedSsh={isConnectedSsh}
            sshSessionId={sshSessionId}
            hostName={hostDisplayName}
            onLocateInSftp={onLocateInSftp}
            onToast={onToast}
          />
        ) : effectiveTopTab === "details" ? (
          previewedProfile ? (
            <TerminalSavedProfilePreview
              previewedProfile={previewedProfile}
              groups={groups}
              hasSavedSecret={hasSavedSecret}
              revealedSecret={revealedSecret}
              onSetRevealedSecret={onSetRevealedSecret}
              onClearSavedSecret={onClearSavedSecret}
              onConnectPreview={onConnectPreview}
              onEditProfile={onEditProfile}
              onToast={onToast}
            />
          ) : !activeTab || !isTerminalKind ? (
            <div style={{ color: "var(--fs-muted)" }}>
              {t("连接后在这里查看主机与会话。")}
            </div>
          ) : activeTab.kind === "localTerminal" ? (
            <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
              <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
                <ServerIconBadge preset="terminal" />
                <span
                  style={{
                    fontSize: 15,
                    fontWeight: 600,
                    flex: 1,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {activeTab.title}
                </span>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  title={t("结束 Shell")}
                  onClick={() => onCloseTab(activeTab.id)}
                >
                  <StopCircle size={13} />
                </button>
              </div>
              <div className="fs-mono" style={{ color: "var(--fs-muted)", fontSize: 11 }}>
                {hostLabel}
              </div>
              <div className="fs-rule" style={{ margin: "2px 0" }} />
              <div style={{ display: "flex", alignItems: "baseline", gap: 14 }}>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("会话")}</span>
                  <span>{activeTab.connected ? t("运行中") : t("已停止")}</span>
                </div>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("编码")}</span>
                  <span className="fs-mono">UTF-8</span>
                </div>
              </div>
            </div>
          ) : (
            <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
              <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
                <ServerIconBadge
                  preset={activeProfile?.icon || defaultIconForProfile("ssh")}
                />
                <span
                  style={{
                    fontSize: 15,
                    fontWeight: 600,
                    flex: 1,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {hostDisplayName}
                </span>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  title={t("重新连接")}
                  onClick={() => onReconnectTab(activeTab)}
                >
                  <RotateCw size={12} />
                </button>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  title={t("断开连接")}
                  onClick={() => onCloseTab(activeTab.id)}
                >
                  <StopCircle size={13} />
                </button>
              </div>

              {activeProfile && (
                <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {activeProfile.user}@
                  {formatHostPortBracketed(
                    activeProfile.host,
                    activeProfile.port || 22
                  )}
                </div>
              )}

              <div className="fs-rule" style={{ margin: "2px 0" }} />

              <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: "7px 12px" }}>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("角色")}</span>
                  <span>
                    {activeProfile?.sshHops?.length
                      ? `${activeProfile.sshHops.length} ${t("跳目标")}`
                      : t("最终主机")}
                  </span>
                </div>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("主机信任")}</span>
                  {activeTab.connected ? (
                    <span
                      style={{
                        color: "var(--fs-good)",
                        display: "inline-flex",
                        alignItems: "center",
                        gap: 3,
                      }}
                    >
                      <Check size={11} />
                      {t("已核对")}
                    </span>
                  ) : (
                    <span>{t("尚未核对")}</span>
                  )}
                </div>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("会话")}</span>
                  <span>{activeTab.connected ? t("运行中") : t("未连接")}</span>
                </div>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("编码")}</span>
                  <span className="fs-mono">UTF-8</span>
                </div>
              </div>

              {isConnectedSsh && (
                <>
                  <div>
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={async () => {
                        await writeText("tmux attach-session");
                        onToast(t("已复制 tmux 附着命令"));
                      }}
                    >
                      {t("复制 tmux 附着命令")}
                    </button>
                  </div>

                  <div className="fs-rule" style={{ margin: "3px 0" }} />

                  <ServerMonitorSection
                    sshSessionId={sshSessionId}
                    hostName={hostDisplayName}
                    incomingMetrics={sshMetrics}
                    incomingFacts={sshFacts}
                    paused={metricsPaused}
                    onTogglePaused={onToggleMetricsPaused}
                    showFacts
                    onToast={onToast}
                  />
                </>
              )}
            </div>
          )
        ) : (
          <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
            {activeTab && activeTab.kind === "localTerminal" ? (
              <div style={{ color: "var(--fs-muted)" }}>
                {t("端口转发只用于 SSH 会话。")}
              </div>
            ) : (
              <>
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    justifyContent: "space-between",
                  }}
                >
                  <span style={{ fontSize: 12, fontWeight: 600 }}>
                    {t("SSH 端口转发")}
                  </span>
                  <button
                    type="button"
                    className="fs-btn compact"
                    disabled={!isConnectedSsh}
                    onClick={onOpenNewForwardModal}
                  >
                    <Plus size={11} /> {t("新增")}
                  </button>
                </div>

                {!isConnectedSsh ? (
                  <div style={{ color: "var(--fs-muted)" }}>
                    {t("连接 SSH 后才能启动转发。")}
                  </div>
                ) : forwards.length === 0 ? (
                  <div style={{ color: "var(--fs-muted)" }}>
                    {t("没有运行中的转发")}
                  </div>
                ) : (
                  forwards.map((rule) => {
                    const bindHost =
                      rule.targetHost === "::1" ? "::1" : "127.0.0.1";
                    const localTargetPort =
                      remoteForwardLocalPorts[rule.id] ?? rule.targetPort;

                    return (
                      <div
                        key={rule.id}
                        style={{
                          padding: 7,
                          borderRadius: 5,
                          background: "var(--fs-raised)",
                          display: "flex",
                          flexDirection: "column",
                          gap: 5,
                        }}
                      >
                        <div
                          className="fs-mono"
                          style={{ fontSize: 11, wordBreak: "break-all" }}
                        >
                          {rule.kind === "dynamic"
                            ? `SOCKS5 ${formatHostPortBracketed(
                                bindHost,
                                rule.listenPort
                              )}`
                            : rule.kind === "remote"
                            ? `${t("远端")} ${formatHostPortBracketed(
                                bindHost,
                                rule.listenPort
                              )} → ${t("本机")} ${formatHostPortBracketed(
                                bindHost,
                                localTargetPort
                              )}`
                            : `${formatHostPortBracketed(
                                bindHost,
                                rule.listenPort
                              )} → ${formatHostPortBracketed(
                                rule.targetHost,
                                rule.targetPort
                              )}`}
                        </div>

                        <div
                          style={{
                            display: "flex",
                            alignItems: "center",
                            justifyContent: "space-between",
                            gap: 5,
                          }}
                        >
                          <span
                            style={{ color: "var(--fs-good)", fontSize: 10.5 }}
                          >
                            ●{" "}
                            {`${t("监听中")} · ${rule.connections} ${t("个连接")}`}
                          </span>

                          <div style={{ display: "flex", gap: 5 }}>
                            {rule.kind === "local" && rule.listenPort > 0 && (
                              <button
                                type="button"
                                className="fs-btn compact"
                                title={`http://${formatHostPortBracketed(
                                  bindHost,
                                  rule.listenPort
                                )}`}
                                onClick={() => {
                                  const url = `http://${formatHostPortBracketed(
                                    bindHost,
                                    rule.listenPort
                                  )}`;
                                  void Backend.openSystemTarget(url).catch(
                                    (err) => onToast(String(err))
                                  );
                                }}
                              >
                                <ExternalLink size={10} />
                                <span>{t("浏览器打开")}</span>
                              </button>
                            )}

                            <button
                              type="button"
                              className="fs-btn compact"
                              disabled={rule.stopping}
                              onClick={async () => {
                                if (!sshSessionId) return;
                                await Backend.stopForward(
                                  sshSessionId,
                                  rule.id
                                );
                                onSetForwards(
                                  await Backend.listForwards(sshSessionId)
                                );
                              }}
                            >
                              {t("停止")}
                            </button>
                          </div>
                        </div>
                      </div>
                    );
                  })
                )}

                {(() => {
                  let autoRules: SshAutoForwardRule[] = [];
                  try {
                    const parsed = JSON.parse(
                      activeProfile?.options?.autoForwardsJson || "[]"
                    );
                    if (Array.isArray(parsed)) autoRules = parsed;
                  } catch {
                    autoRules = [];
                  }
                  if (autoRules.length === 0 || !activeProfile) return null;
                  return (
                    <>
                      <div className="fs-rule" />
                      <div style={{ fontSize: 11, fontWeight: 600 }}>
                        {t("fwd.savedAutoForwards")}
                      </div>
                      {autoRules.map((ar) => (
                        <div
                          key={ar.id}
                          style={{
                            display: "flex",
                            alignItems: "center",
                            gap: 6,
                          }}
                        >
                          <span
                            className="fs-mono"
                            style={{
                              flex: 1,
                              fontSize: 10.5,
                              overflow: "hidden",
                              textOverflow: "ellipsis",
                              whiteSpace: "nowrap",
                            }}
                          >
                            {ar.kind === "dynamic"
                              ? `SOCKS5 :${ar.localPort || "auto"}`
                              : `:${ar.localPort || "auto"} → ${ar.targetHost}:${ar.targetPort ?? ar.remotePort ?? 0}`}
                          </span>
                          <button
                            type="button"
                            className="fs-btn-icon sm"
                            title={t("common.delete")}
                            onClick={async () => {
                              const nextList = autoRules.filter(
                                (x) => x.id !== ar.id
                              );
                              await Backend.saveProfile({
                                ...activeProfile,
                                options: {
                                  ...(activeProfile.options || {}),
                                  autoForwardsJson: JSON.stringify(nextList),
                                },
                              });
                              window.dispatchEvent(
                                new CustomEvent("fastshell:profiles-mutated")
                              );
                            }}
                          >
                            <Trash2 size={11} />
                          </button>
                        </div>
                      ))}
                    </>
                  );
                })()}

                {forwardTemplates.length > 0 && (
                  <>
                    <div className="fs-rule" />
                    <div style={{ fontSize: 11, fontWeight: 600 }}>
                      {t("已保存的模板")}
                    </div>
                    {forwardTemplates.map((tpl) => (
                      <div
                        key={tpl.id}
                        style={{ display: "flex", alignItems: "center", gap: 6 }}
                      >
                        <span style={{ flex: 1 }}>{tpl.name}</span>
                        <button
                          type="button"
                          className="fs-btn compact"
                          disabled={!isConnectedSsh}
                          onClick={() => onFillForwardTemplate(tpl)}
                        >
                          {t("填入")}
                        </button>
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          onClick={() => onDeleteForwardTemplate(tpl.id)}
                        >
                          <Trash2 size={11} />
                        </button>
                      </div>
                    ))}
                  </>
                )}

                {isConnectedSsh && (
                  <>
                    <div className="fs-rule" style={{ margin: "4px 0" }} />
                    <ServerMonitorSection
                      sshSessionId={sshSessionId}
                      hostName={hostDisplayName}
                      incomingMetrics={sshMetrics}
                      incomingFacts={sshFacts}
                      paused={metricsPaused}
                      onTogglePaused={onToggleMetricsPaused}
                      showFacts={false}
                      compact
                      onToast={onToast}
                    />
                  </>
                )}
              </>
            )}
          </div>
        )}
      </div>
    </div>
  );
};
