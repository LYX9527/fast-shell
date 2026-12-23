import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ArrowLeftRight,
  Check,
  Copy,
  Eye,
  EyeOff,
  Info,
  Pause,
  Play,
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
  WorkspaceTab,
} from "../../types";
import {
  buildGroupChoices,
  defaultIconForProfile,
  ServerIconBadge,
} from "../WorkbenchChrome";

export interface ForwardTemplateItem {
  id: string;
  name: string;
  ipv6: boolean;
  localPort: string;
  remotePort: string;
}

export const formatBytes = (b?: number | null): string => {
  if (!b) return "0 B";
  if (b >= 1024 * 1024 * 1024) return `${(b / (1024 * 1024 * 1024)).toFixed(1)} GiB`;
  if (b >= 1024 * 1024) return `${(b / (1024 * 1024)).toFixed(1)} MiB`;
  if (b >= 1024) return `${(b / 1024).toFixed(1)} KiB`;
  return `${b} B`;
};

export const parentOfPath = (p: string): string | null => {
  if (!p || p === "/") return null;
  const idx = p.lastIndexOf("/");
  return idx <= 0 ? "/" : p.slice(0, idx);
};

export interface TerminalConnectionToolsPanelProps {
  activeTab?: WorkspaceTab;
  activeProfile?: ConnectionProfile;
  previewedProfile?: ConnectionProfile | null;
  groups: ConnectionGroup[];
  showSftp: boolean;
  toolsRatio: number;
  topTab: "details" | "forwards";
  onChangeTopTab: (tab: "details" | "forwards") => void;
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
  onSetForwards: (next: ForwardRuleInfo[]) => void;
  forwardTemplates: ForwardTemplateItem[];
  onDeleteForwardTemplate: (id: string) => void;
  onOpenNewForwardModal: () => void;
  onFillForwardTemplate: (tpl: ForwardTemplateItem) => void;
  onCloseTools: () => void;
  onConnectPreview: (profile: ConnectionProfile) => void;
  onEditProfile: (profile: ConnectionProfile) => void;
  onReconnectTab: (tab: WorkspaceTab) => void;
  onCloseTab: (tabId: string) => void;
  onToast: (msg: string) => void;
}

const ResourceMeter: React.FC<{
  label: string;
  used?: number | null;
  total: number;
}> = ({ label, used, total }) => (
  <div>
    <div style={{ display: "flex", justifyContent: "space-between", marginBottom: 3 }}>
      <span>{label}</span>
      <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
        {formatBytes(used)} / {formatBytes(total)}
      </span>
    </div>
    <div className="fs-transfer-meter">
      <div
        className="fs-transfer-meter-fill"
        style={{ width: `${Math.min(100, Math.round(((used || 0) / total) * 100))}%` }}
      />
    </div>
  </div>
);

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
  onSetForwards,
  forwardTemplates,
  onDeleteForwardTemplate,
  onOpenNewForwardModal,
  onFillForwardTemplate,
  onCloseTools,
  onConnectPreview,
  onEditProfile,
  onReconnectTab,
  onCloseTab,
  onToast,
}) => {
  const { t, hostLabel } = useI18n();

  const groupPathFor = (profile: ConnectionProfile): string => {
    if (profile.groupId) {
      const found = buildGroupChoices(groups).find((g) => g.id === profile.groupId);
      if (found) return found.label;
    }
    return profile.group || t("wb.ungrouped");
  };

  const authTitleFor = (mode: string): string => {
    switch (mode) {
      case "privateKey":
        return t("私钥");
      case "keyboardInteractive":
        return t("键盘交互");
      case "agent":
        return "SSH Agent";
      default:
        return t("密码");
    }
  };

  const isTerminalKind =
    activeTab &&
    (activeTab.kind === "localTerminal" ||
      activeTab.kind === "ssh" ||
      activeTab.kind === "mosh" ||
      activeTab.kind === "telnet" ||
      activeTab.kind === "serial");

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: showSftp ? `0 0 ${Math.round(toolsRatio * 100)}%` : 1,
        minHeight: 165,
        overflow: "hidden",
      }}
    >
      <div className="fs-inspector-hdr">
        <button
          type="button"
          className={`fs-inspector-tab ${topTab === "details" ? "copper-active" : ""}`}
          onClick={() => onChangeTopTab("details")}
        >
          <Info size={12} />
          <span>{t("连接详情")}</span>
        </button>
        <button
          type="button"
          className={`fs-inspector-tab ${topTab === "forwards" ? "copper-active" : ""}`}
          onClick={() => onChangeTopTab("forwards")}
        >
          <ArrowLeftRight size={12} />
          <span>{t("端口转发")}</span>
        </button>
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
        {topTab === "details" ? (
          previewedProfile ? (
            <div style={{ display: "flex", flexDirection: "column", gap: 9 }}>
              <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
                <ServerIconBadge
                  preset={previewedProfile.icon || defaultIconForProfile(previewedProfile.kind)}
                />
                <span
                  style={{
                    fontSize: 15,
                    fontWeight: 600,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {previewedProfile.name}
                </span>
              </div>

              <div style={{ color: "var(--fs-muted)" }}>{t("已保存的连接配置")}</div>

              <div style={{ display: "grid", gridTemplateColumns: "68px 1fr", gap: "6px 12px" }}>
                <span style={{ color: "var(--fs-muted)" }}>{t("分组")}</span>
                <span>{groupPathFor(previewedProfile)}</span>

                <span style={{ color: "var(--fs-muted)" }}>{t("主机")}</span>
                <span className="fs-mono">{previewedProfile.host || previewedProfile.filePath}</span>

                {previewedProfile.port > 0 && (
                  <>
                    <span style={{ color: "var(--fs-muted)" }}>{t("端口")}</span>
                    <span className="fs-mono">{previewedProfile.port}</span>
                  </>
                )}

                {previewedProfile.user && (
                  <>
                    <span style={{ color: "var(--fs-muted)" }}>{t("用户名")}</span>
                    <span className="fs-mono">{previewedProfile.user}</span>
                  </>
                )}

                {previewedProfile.kind === "ssh" && (
                  <>
                    <span style={{ color: "var(--fs-muted)" }}>{t("认证方式")}</span>
                    <span>{authTitleFor(previewedProfile.authMode || "password")}</span>
                  </>
                )}
              </div>

              {(previewedProfile.kind !== "ssh" ||
                (previewedProfile.authMode || "password") === "password") && (
                <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("密码")}</span>
                  {hasSavedSecret ? (
                    <div
                      className="fs-mono"
                      style={{
                        height: 30,
                        padding: "0 3px 0 8px",
                        borderRadius: 5,
                        background: "var(--fs-field)",
                        border: "1px solid var(--fs-edge)",
                        display: "flex",
                        alignItems: "center",
                        gap: 5,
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
                          if (revealedSecret) onSetRevealedSecret(null);
                          else {
                            const sec = await Backend.getProfileSecret(
                              previewedProfile.id,
                              "password"
                            );
                            onSetRevealedSecret(sec);
                          }
                        }}
                      >
                        {revealedSecret ? <EyeOff size={12} /> : <Eye size={12} />}
                      </button>
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        style={{ color: "var(--fs-accent)" }}
                        title={t("复制密码")}
                        onClick={async () => {
                          const sec = await Backend.getProfileSecret(
                            previewedProfile.id,
                            "password"
                          );
                          if (sec) {
                            await writeText(sec);
                            onToast(t("已复制密码"));
                          }
                        }}
                      >
                        <Copy size={12} />
                      </button>
                    </div>
                  ) : (
                    <span style={{ color: "var(--fs-muted)" }}>{t("未保存")}</span>
                  )}
                </div>
              )}

              <div style={{ display: "flex", gap: 6, paddingTop: 2 }}>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary"
                  onClick={() => onConnectPreview(previewedProfile)}
                >
                  {t("common.connect")}
                </button>
                <button
                  type="button"
                  className="fs-btn"
                  onClick={() => onEditProfile(previewedProfile)}
                >
                  {t("common.edit")}
                </button>
                {hasSavedSecret && (
                  <button
                    type="button"
                    className="fs-btn"
                    onClick={async () => {
                      await Backend.saveProfile(previewedProfile, "");
                      onClearSavedSecret();
                      onToast(t("已移除已保存的密码"));
                    }}
                  >
                    {t("移除密码")}
                  </button>
                )}
              </div>
            </div>
          ) : !activeTab || !isTerminalKind ? (
            <div style={{ color: "var(--fs-muted)" }}>{t("连接后在这里查看主机与会话。")}</div>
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
                <ServerIconBadge preset={activeProfile?.icon || defaultIconForProfile("ssh")} />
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
                  {activeProfile?.name || activeTab.title}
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
                  {activeProfile.user}@{activeProfile.host}:{activeProfile.port || 22}
                </div>
              )}

              <div className="fs-rule" style={{ margin: "2px 0" }} />

              <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: "7px 12px" }}>
                <div style={{ display: "flex", gap: 7 }}>
                  <span style={{ color: "var(--fs-muted)" }}>{t("角色")}</span>
                  <span>{t("最终主机")}</span>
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
                  <span>{activeTab.connected ? t("运行中") : t("正在连接")}</span>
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

                  {Object.keys(sshFacts).length > 0 && (
                    <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
                      <div style={{ fontSize: 11, fontWeight: 600 }}>{t("系统信息")}</div>
                      <div
                        style={{
                          display: "grid",
                          gridTemplateColumns: "68px 1fr",
                          gap: "3px 8px",
                          fontSize: 10.5,
                        }}
                      >
                        <span style={{ color: "var(--fs-muted)" }}>{t("操作系统")}</span>
                        <span>{sshFacts.os || sshFacts.PRETTY_NAME || "—"}</span>
                        <span style={{ color: "var(--fs-muted)" }}>{t("内核")}</span>
                        <span className="fs-mono">{sshFacts.kernel || "—"}</span>
                        <span style={{ color: "var(--fs-muted)" }}>{t("主机名")}</span>
                        <span className="fs-mono">{sshFacts.hostname || "—"}</span>
                        <span style={{ color: "var(--fs-muted)" }}>{t("架构")}</span>
                        <span className="fs-mono">
                          {sshFacts.arch || sshFacts.architecture || "—"}
                        </span>
                      </div>
                      <div className="fs-rule" style={{ margin: "3px 0" }} />
                    </div>
                  )}

                  <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
                    <div
                      style={{
                        display: "flex",
                        alignItems: "center",
                        justifyContent: "space-between",
                      }}
                    >
                      <span style={{ fontSize: 12, fontWeight: 600 }}>{t("服务器资源")}</span>
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        onClick={onToggleMetricsPaused}
                        title={metricsPaused ? t("继续采集") : t("暂停采集")}
                      >
                        {metricsPaused ? <Play size={11} /> : <Pause size={11} />}
                      </button>
                    </div>

                    {sshMetrics && !metricsPaused && (
                      <>
                        {sshMetrics.memTotalBytes ? (
                          <ResourceMeter
                            label={t("内存")}
                            used={sshMetrics.memUsedBytes}
                            total={sshMetrics.memTotalBytes}
                          />
                        ) : null}
                        {sshMetrics.diskTotalBytes ? (
                          <ResourceMeter
                            label={t("磁盘 /")}
                            used={sshMetrics.diskUsedBytes}
                            total={sshMetrics.diskTotalBytes}
                          />
                        ) : null}
                      </>
                    )}
                  </div>
                </>
              )}
            </div>
          )
        ) : (
          <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
            {activeTab && activeTab.kind === "localTerminal" ? (
              <div style={{ color: "var(--fs-muted)" }}>{t("端口转发只用于 SSH 会话。")}</div>
            ) : (
              <>
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    justifyContent: "space-between",
                  }}
                >
                  <span style={{ fontSize: 12, fontWeight: 600 }}>{t("SSH 端口转发")}</span>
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
                  <div style={{ color: "var(--fs-muted)" }}>{t("连接 SSH 后才能启动转发。")}</div>
                ) : forwards.length === 0 ? (
                  <div style={{ color: "var(--fs-muted)" }}>{t("没有运行中的转发")}</div>
                ) : (
                  forwards.map((rule) => (
                    <div
                      key={rule.id}
                      style={{
                        padding: 7,
                        borderRadius: 5,
                        background: "var(--fs-raised)",
                        display: "flex",
                        flexDirection: "column",
                        gap: 4,
                      }}
                    >
                      <div className="fs-mono" style={{ fontSize: 11 }}>
                        {rule.kind === "dynamic"
                          ? `SOCKS5 127.0.0.1:${rule.listenPort}`
                          : `127.0.0.1:${rule.listenPort} → ${rule.targetHost}:${rule.targetPort}`}
                      </div>
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          justifyContent: "space-between",
                        }}
                      >
                        <span style={{ color: "var(--fs-good)", fontSize: 10.5 }}>
                          ● {`${t("监听中")} · ${rule.connections} ${t("个连接")}`}
                        </span>
                        <button
                          type="button"
                          className="fs-btn compact"
                          onClick={async () => {
                            if (!sshSessionId) return;
                            await Backend.stopForward(sshSessionId, rule.id);
                            onSetForwards(await Backend.listForwards(sshSessionId));
                          }}
                        >
                          {t("停止")}
                        </button>
                      </div>
                    </div>
                  ))
                )}

                {forwardTemplates.length > 0 && (
                  <>
                    <div className="fs-rule" />
                    <div style={{ fontSize: 11, fontWeight: 600 }}>{t("已保存的模板")}</div>
                    {forwardTemplates.map((tpl) => (
                      <div key={tpl.id} style={{ display: "flex", alignItems: "center", gap: 6 }}>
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
              </>
            )}
          </div>
        )}
      </div>
    </div>
  );
};
