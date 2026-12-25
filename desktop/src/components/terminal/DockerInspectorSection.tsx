import React, { useEffect, useState } from "react";
import {
  Box,
  ChevronDown,
  ChevronRight,
  FileText,
  FolderSearch,
  Play,
  RefreshCw,
  RotateCw,
  Square,
  SquareTerminal,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DockerContainerItem,
  DockerContainerStatItem,
} from "../../types";
import { WorkbenchConfirmAlert } from "../WorkbenchChrome";
import {
  DockerLogsModal,
  type ParsedDockerInspect,
  parseInspectPayload,
} from "./DockerLogsModal";

export interface DockerInspectorSectionProps {
  isConnectedSsh: boolean;
  sshSessionId?: number;
  hostName: string;
  onLocateInSftp: (directory: string, fileName?: string) => void;
  onToast: (msg: string) => void;
}

export const DockerInspectorSection: React.FC<DockerInspectorSectionProps> = ({
  isConnectedSsh,
  sshSessionId,
  hostName,
  onLocateInSftp,
  onToast,
}) => {
  const { t } = useI18n();
  const [socket, setSocket] = useState<string | null>(null);
  const [probed, setProbed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [containers, setContainers] = useState<DockerContainerItem[]>([]);
  const [hasMore, setHasMore] = useState(false);
  const [nextOffset, setNextOffset] = useState(0);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [inspectById, setInspectById] = useState<
    Record<string, ParsedDockerInspect>
  >({});
  const [statsById, setStatsById] = useState<
    Record<string, DockerContainerStatItem>
  >({});
  const [issue, setIssue] = useState<string | null>(null);
  const [pendingAction, setPendingAction] = useState<{
    container: DockerContainerItem;
    action: "start" | "stop" | "restart";
  } | null>(null);
  const [logsTarget, setLogsTarget] = useState<DockerContainerItem | null>(null);

  const probeAndLoad = async () => {
    if (!sshSessionId) return;
    setBusy(true);
    setIssue(null);
    try {
      const detected = await Backend.dockerProbe(sshSessionId);
      setSocket(detected);
      setProbed(true);
      if (detected) {
        const [page, stats] = await Promise.all([
          Backend.dockerList(sshSessionId, detected, 0),
          Backend.dockerStats(sshSessionId, detected).catch(() => ({})),
        ]);
        setContainers(page.containers);
        setHasMore(page.hasMore);
        setNextOffset(page.nextOffset);
        setStatsById(stats || {});
      } else {
        setContainers([]);
        setHasMore(false);
      }
    } catch (err) {
      setIssue(String(err));
    } finally {
      setBusy(false);
    }
  };

  useEffect(() => {
    setSocket(null);
    setProbed(false);
    setContainers([]);
    setSelectedId(null);
    setInspectById({});
    setStatsById({});
    setIssue(null);
    if (isConnectedSsh && sshSessionId) {
      void probeAndLoad();
    }
  }, [isConnectedSsh, sshSessionId]);

  useEffect(() => {
    if (!isConnectedSsh || !sshSessionId || !socket) return;
    const timer = window.setInterval(() => {
      void Backend.dockerStats(sshSessionId, socket)
        .then((st) => setStatsById(st || {}))
        .catch(() => {});
    }, 6000);
    return () => window.clearInterval(timer);
  }, [isConnectedSsh, sshSessionId, socket]);

  const handleLoadMore = async () => {
    if (!sshSessionId || !socket || busy || !hasMore) return;
    setBusy(true);
    try {
      const page = await Backend.dockerList(sshSessionId, socket, nextOffset);
      setContainers((prev) => {
        const seen = new Set(prev.map((c) => c.id));
        return [...prev, ...page.containers.filter((c) => !seen.has(c.id))];
      });
      setHasMore(page.hasMore);
      setNextOffset(page.nextOffset);
    } catch (err) {
      setIssue(String(err));
    } finally {
      setBusy(false);
    }
  };

  const handleToggleContainer = async (c: DockerContainerItem) => {
    if (!sshSessionId || !socket) return;
    if (selectedId === c.id) {
      setSelectedId(null);
      return;
    }
    setSelectedId(c.id);
    if (inspectById[c.id]) return;
    try {
      const raw = await Backend.dockerInspect(sshSessionId, socket, c.id);
      setInspectById((prev) => ({
        ...prev,
        [c.id]: parseInspectPayload(raw, t),
      }));
    } catch (err) {
      onToast(String(err));
    }
  };

  const executeContainerAction = async (
    c: DockerContainerItem,
    action: "start" | "stop" | "restart"
  ) => {
    if (!sshSessionId || !socket) return;
    setBusy(true);
    try {
      await Backend.dockerAction(sshSessionId, socket, c.id, action);
      onToast(
        action === "start"
          ? t("已启动容器。")
          : action === "restart"
          ? t("docker.restartedToast")
          : t("已停止容器。")
      );
      const [page, rawInspect, stats] = await Promise.all([
        Backend.dockerList(sshSessionId, socket, 0),
        Backend.dockerInspect(sshSessionId, socket, c.id).catch(() => null),
        Backend.dockerStats(sshSessionId, socket).catch(() => ({})),
      ]);
      setContainers(page.containers);
      setHasMore(page.hasMore);
      setNextOffset(page.nextOffset);
      setStatsById(stats || {});
      if (rawInspect) {
        setInspectById((prev) => ({
          ...prev,
          [c.id]: parseInspectPayload(rawInspect, t),
        }));
      }
    } catch (err) {
      setIssue(String(err));
    } finally {
      setBusy(false);
    }
  };

  const dispatchOpenExec = (c: DockerContainerItem) => {
    if (!sshSessionId) return;
    window.dispatchEvent(
      new CustomEvent("fastshell:open-docker-exec", {
        detail: {
          sshSessionId,
          containerId: c.id,
          containerName: c.name,
          socket: socket || "system",
        },
      })
    );
  };

  if (!isConnectedSsh) {
    return (
      <div style={{ color: "var(--fs-muted)" }}>
        {t("连接 SSH 后可浏览与管理远端 Docker 容器。")}
      </div>
    );
  }

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
        <Box size={13} color="var(--fs-info)" />
        <span style={{ fontSize: 12, fontWeight: 600 }}>
          {t("Docker 容器")}
        </span>
        {containers.length > 0 && (
          <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
            {`${containers.length} ${t("项")}`}
          </span>
        )}
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn compact"
          disabled={busy}
          onClick={() => void probeAndLoad()}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
      </div>

      {socket && (
        <div style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
          {socket === "rootless"
            ? t("当前 SSH 用户的 rootless Docker")
            : t("SSH 主机的系统 Docker")}
        </div>
      )}

      {busy && <div className="fs-activity-line" />}
      {issue && <div style={{ color: "var(--fs-error)" }}>{issue}</div>}

      {probed && !socket && !busy ? (
        <div style={{ color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("未在此 SSH 主机检测到可用的 Docker 套接字。")}
        </div>
      ) : containers.length === 0 && !busy ? (
        <div style={{ color: "var(--fs-muted)" }}>
          {t("没有运行中或已停止的容器。")}
        </div>
      ) : (
        <div
          style={{
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            overflow: "hidden",
          }}
        >
          {containers.map((c) => {
            const expanded = selectedId === c.id;
            const detail = inspectById[c.id];
            const stat = statsById[c.id] || statsById[c.id.slice(0, 12)] || statsById[c.name];
            const effectiveState = (detail?.state || c.state).toLowerCase();
            const isRunning = effectiveState === "running";
            const canStart =
              effectiveState === "created" || effectiveState === "exited";
            const canStop =
              effectiveState === "running" || effectiveState === "restarting";

            return (
              <div
                key={c.id}
                style={{ borderBottom: "1px solid var(--fs-track)" }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 4,
                    padding: "6px 7px",
                    background: expanded ? "var(--fs-selected)" : "transparent",
                  }}
                >
                  <button
                    type="button"
                    onClick={() => void handleToggleContainer(c)}
                    style={{
                      flex: 1,
                      minWidth: 0,
                      border: "none",
                      background: "transparent",
                      color: "var(--fs-ink)",
                      padding: 0,
                      cursor: "pointer",
                      textAlign: "left",
                      display: "flex",
                      alignItems: "flex-start",
                      gap: 5,
                    }}
                  >
                    {expanded ? (
                      <ChevronDown
                        size={12}
                        color="var(--fs-accent)"
                        style={{ marginTop: 2, flexShrink: 0 }}
                      />
                    ) : (
                      <ChevronRight
                        size={12}
                        color="var(--fs-accent)"
                        style={{ marginTop: 2, flexShrink: 0 }}
                      />
                    )}
                    <div style={{ flex: 1, minWidth: 0 }}>
                      <div
                        style={{
                          fontSize: 11.5,
                          fontWeight: expanded ? 600 : 500,
                          overflow: "hidden",
                          textOverflow: "ellipsis",
                          whiteSpace: "nowrap",
                        }}
                      >
                        {c.name}
                      </div>
                      <div style={{ fontSize: 10, marginTop: 2, display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap" }}>
                        <span
                          style={{
                            color: isRunning
                              ? "var(--fs-good)"
                              : "var(--fs-muted)",
                          }}
                        >
                          ● {c.status || effectiveState}
                        </span>
                        {isRunning && stat && (
                          <span className="fs-mono" style={{ color: "var(--fs-accent)" }}>
                            {`CPU ${stat.cpuPercent} · ${stat.memUsage}`}
                          </span>
                        )}
                      </div>
                    </div>
                  </button>

                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    title={t("查看 Docker 日志")}
                    onClick={() => setLogsTarget(c)}
                  >
                    <FileText size={12} color="var(--fs-info)" />
                  </button>

                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    title={t("打开容器终端")}
                    disabled={!isRunning || !sshSessionId}
                    onClick={() => dispatchOpenExec(c)}
                  >
                    <SquareTerminal size={12} color="var(--fs-info)" />
                  </button>
                </div>

                {expanded && (
                  <div
                    style={{
                      padding: "8px 10px",
                      display: "flex",
                      flexDirection: "column",
                      gap: 7,
                      fontSize: 10.5,
                      background: "var(--fs-surface)",
                    }}
                  >
                    <div
                      style={{
                        display: "flex",
                        alignItems: "center",
                        justifyContent: "space-between",
                      }}
                    >
                      <span
                        className="fs-mono"
                        style={{ color: "var(--fs-muted)" }}
                      >
                        {c.id.slice(0, 12)}
                      </span>
                      <span
                        className={`fs-badge ${
                          isRunning ? "fs-badge-good" : "fs-badge-info"
                        }`}
                      >
                        {isRunning ? t("运行中") : effectiveState}
                      </span>
                    </div>

                    {detail?.image && (
                      <div>
                        <span style={{ color: "var(--fs-muted)" }}>
                          {t("镜像")}：
                        </span>
                        <span className="fs-mono">{detail.image}</span>
                      </div>
                    )}

                    <div style={{ display: "flex", flexWrap: "wrap", gap: 5 }}>
                      {canStart && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          disabled={busy}
                          onClick={() =>
                            setPendingAction({ container: c, action: "start" })
                          }
                        >
                          <Play size={10} />
                          <span>{t("启动…")}</span>
                        </button>
                      )}
                      {canStop && (
                        <>
                          <button
                            type="button"
                            className="fs-btn compact"
                            disabled={busy}
                            onClick={() =>
                              setPendingAction({ container: c, action: "restart" })
                            }
                          >
                            <RotateCw size={10} />
                            <span>{t("docker.restart")}</span>
                          </button>
                          <button
                            type="button"
                            className="fs-btn fs-btn-danger compact"
                            disabled={busy}
                            onClick={() =>
                              setPendingAction({ container: c, action: "stop" })
                            }
                          >
                            <Square size={10} />
                            <span>{t("停止…")}</span>
                          </button>
                        </>
                      )}
                      <button
                        type="button"
                        className="fs-btn compact"
                        onClick={() => setLogsTarget(c)}
                      >
                        {t("查看 Docker 日志")}
                      </button>
                      <button
                        type="button"
                        className="fs-btn compact"
                        disabled={!isRunning || !sshSessionId}
                        onClick={() => dispatchOpenExec(c)}
                      >
                        {t("打开容器终端")}
                      </button>
                    </div>

                    {detail ? (
                      <>
                        <div>
                          <div style={{ fontWeight: 600, marginBottom: 2 }}>
                            {detail.configOnly
                              ? t("端口映射（未运行，显示配置）")
                              : t("端口映射")}
                          </div>
                          {detail.portLines.length === 0 ? (
                            <div style={{ color: "var(--fs-muted)" }}>
                              {t("没有端口映射。")}
                            </div>
                          ) : (
                            <div
                              className="fs-mono"
                              style={{
                                display: "flex",
                                flexDirection: "column",
                                gap: 2,
                              }}
                            >
                              {detail.portLines.map((ln, idx) => (
                                <span key={idx}>{ln}</span>
                              ))}
                            </div>
                          )}
                        </div>

                        <div>
                          <div style={{ fontWeight: 600, marginBottom: 3 }}>
                            {t("Compose 配置文件")}
                          </div>
                          {detail.composePaths.length > 0 ? (
                            <div
                              style={{
                                display: "flex",
                                flexDirection: "column",
                                gap: 4,
                              }}
                            >
                              {detail.composePaths.map((cp) => (
                                <div
                                  key={cp.path}
                                  style={{
                                    display: "flex",
                                    alignItems: "center",
                                    gap: 5,
                                  }}
                                >
                                  <span
                                    className="fs-mono"
                                    title={cp.path}
                                    style={{
                                      flex: 1,
                                      color: "var(--fs-muted)",
                                      overflow: "hidden",
                                      textOverflow: "ellipsis",
                                      whiteSpace: "nowrap",
                                    }}
                                  >
                                    {cp.path}
                                  </span>
                                  <button
                                    type="button"
                                    className="fs-btn compact"
                                    onClick={() =>
                                      onLocateInSftp(cp.directory, cp.name)
                                    }
                                  >
                                    <FolderSearch size={10} />
                                    <span>{t("在 SFTP 定位")}</span>
                                  </button>
                                </div>
                              ))}
                            </div>
                          ) : (
                            <div style={{ color: "var(--fs-muted)" }}>
                              {detail.composeNote}
                            </div>
                          )}
                        </div>
                      </>
                    ) : (
                      <div style={{ color: "var(--fs-muted)" }}>
                        {t("正在读取容器详情…")}
                      </div>
                    )}
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}

      {hasMore && (
        <button
          type="button"
          className="fs-btn compact"
          disabled={busy}
          onClick={() => void handleLoadMore()}
        >
          {t("加载更多")}
        </button>
      )}

      {pendingAction && (
        <WorkbenchConfirmAlert
          title={t("更改容器状态？")}
          message={
            pendingAction.action === "start"
              ? `${t("在")}「${hostName}」${t("上启动容器")}「${
                  pendingAction.container.name
                }」（${pendingAction.container.id.slice(0, 12)}）？`
              : pendingAction.action === "restart"
              ? `${hostName} / ${pendingAction.container.name} (${pendingAction.container.id.slice(0, 12)})`
              : `${t("在")}「${hostName}」${t("上停止容器")}「${
                  pendingAction.container.name
                }」（${pendingAction.container.id.slice(0, 12)}）？`
          }
          confirmLabel={
            pendingAction.action === "start"
              ? t("启动")
              : pendingAction.action === "restart"
              ? t("docker.restartBtn")
              : t("停止")
          }
          danger={pendingAction.action === "stop"}
          onCancel={() => setPendingAction(null)}
          onConfirm={() => {
            const act = pendingAction;
            setPendingAction(null);
            void executeContainerAction(act.container, act.action);
          }}
        />
      )}

      {logsTarget && sshSessionId && socket && (
        <DockerLogsModal
          sshSessionId={sshSessionId}
          socket={socket}
          hostName={hostName}
          container={logsTarget}
          onClose={() => setLogsTarget(null)}
        />
      )}
    </div>
  );
};
