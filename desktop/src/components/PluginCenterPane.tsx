import React, { useEffect, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ArrowUpCircle,
  Database,
  FileSpreadsheet,
  Layers,
  Radio,
  RefreshCw,
  Server,
} from "lucide-react";
import { Backend, isTauriRuntime, onBackendEvent } from "../api";
import { useI18n } from "../i18n";
import type {
  PluginDownloadProgressPayload,
  PluginStatusItem,
} from "../types";
import { VendorBrandIcon } from "./common/VendorBrandIcons";
import { WorkbenchConfirmAlert } from "./WorkbenchChrome";

interface PluginCenterPaneProps {
  plugins: PluginStatusItem[];
  initialCategory?: "database" | "messaging";
  onBack?: () => void;
  onPluginsChanged: (next: PluginStatusItem[]) => void;
  onStatusMessage: (msg: string) => void;
}

type ManagedPluginId = "sql" | "mongo" | "kafka" | "duckdb";

function formatMegabytes(bytes: number): string {
  return (Math.max(0, bytes) / (1024 * 1024)).toFixed(1);
}

export const PluginCenterPane: React.FC<PluginCenterPaneProps> = ({
  plugins,
  initialCategory = "database",
  onBack,
  onPluginsChanged,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [category, setCategory] = useState<"database" | "messaging">(
    initialCategory
  );
  const [installingId, setInstallingId] = useState<ManagedPluginId | null>(
    null
  );
  const [checkingUpdates, setCheckingUpdates] = useState(false);
  const [updatingAll, setUpdatingAll] = useState(false);
  const [downloadProgress, setDownloadProgress] =
    useState<PluginDownloadProgressPayload | null>(null);
  const [confirmRemove, setConfirmRemove] = useState<ManagedPluginId | null>(
    null
  );
  const [errorText, setErrorText] = useState<string | null>(null);
  const [noticeText, setNoticeText] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | null = null;
    void onBackendEvent<PluginDownloadProgressPayload>(
      "plugin-download-progress",
      (payload) => {
        if (active) {
          setDownloadProgress(payload);
        }
      }
    ).then((fn) => {
      if (active) {
        unlisten = fn;
      } else {
        fn();
      }
    });
    return () => {
      active = false;
      if (unlisten) unlisten();
    };
  }, []);

  useEffect(() => {
    if (!isTauriRuntime()) return;
    let cancelled = false;
    void Backend.checkPluginUpdates()
      .then((next) => {
        if (!cancelled) {
          onPluginsChanged(next);
        }
      })
      .catch(() => {});
    return () => {
      cancelled = true;
    };
  }, []);

  const sqlPlugin = plugins.find((p) => p.id === "sql");
  const mongoPlugin = plugins.find((p) => p.id === "mongo");
  const kafkaPlugin = plugins.find((p) => p.id === "kafka");
  const duckdbPlugin = plugins.find((p) => p.id === "duckdb");

  const updatablePlugins = plugins.filter(
    (p): p is PluginStatusItem & { id: ManagedPluginId } =>
      Boolean(p.installed && p.updateAvailable && p.latestVersion) &&
      (p.id === "sql" ||
        p.id === "mongo" ||
        p.id === "kafka" ||
        p.id === "duckdb")
  );

  const titleFor = (id: ManagedPluginId) =>
    id === "sql"
      ? t("wb.plugin.sqlTitle")
      : id === "mongo"
      ? t("wb.plugin.mongoTitle")
      : id === "duckdb"
      ? t("wb.plugin.duckdbTitle")
      : t("wb.plugin.kafkaTitle");

  const refreshPlugins = async () => {
    setErrorText(null);
    try {
      const list = await Backend.listPlugins();
      onPluginsChanged(list);
      return list;
    } catch (e) {
      setErrorText(String(e));
      return null;
    }
  };

  const handleCheckPluginUpdates = async () => {
    if (!isTauriRuntime()) return;
    setCheckingUpdates(true);
    setErrorText(null);
    setNoticeText(null);
    try {
      const next = await Backend.checkPluginUpdates();
      onPluginsChanged(next);
      const count = next.filter((p) => p.installed && p.updateAvailable).length;
      const msg =
        count > 0
          ? t("wb.plugin.updatesFoundNotice", count)
          : t("wb.plugin.upToDateNotice");
      setNoticeText(msg);
      onStatusMessage(msg);
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setCheckingUpdates(false);
    }
  };

  const handleDownload = async (id: ManagedPluginId) => {
    const wasUpdate = Boolean(
      plugins.find((p) => p.id === id)?.updateAvailable
    );
    setInstallingId(id);
    setDownloadProgress({
      id,
      downloadedBytes: 0,
      totalBytes: 0,
      percent: 0,
    });
    setErrorText(null);
    setNoticeText(null);
    try {
      const updated = await Backend.downloadPlugin(id);
      await refreshPlugins();
      const msg = wasUpdate
        ? t("wb.plugin.updatedNotice", titleFor(id), updated.version)
        : t("wb.plugin.ready");
      setNoticeText(msg);
      onStatusMessage(msg);
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setInstallingId(null);
      setDownloadProgress(null);
    }
  };

  const handleUpdateAll = async () => {
    if (updatablePlugins.length === 0) return;
    setUpdatingAll(true);
    setErrorText(null);
    setNoticeText(null);
    try {
      for (const item of updatablePlugins) {
        setInstallingId(item.id);
        setDownloadProgress({
          id: item.id,
          downloadedBytes: 0,
          totalBytes: 0,
          percent: 0,
        });
        await Backend.downloadPlugin(item.id);
        await refreshPlugins();
      }
      const msg = t("wb.plugin.updatedAllNotice");
      setNoticeText(msg);
      onStatusMessage(msg);
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setUpdatingAll(false);
      setInstallingId(null);
      setDownloadProgress(null);
    }
  };

  const handleImportOffline = async (id: ManagedPluginId) => {
    setErrorText(null);
    setNoticeText(null);
    try {
      const selected = await openFileDialog({
        multiple: false,
        filters: [
          {
            name: "FastShell Plugin",
            extensions: ["gz", "tgz", "tar", "fsplugin"],
          },
        ],
      });
      if (!selected || typeof selected !== "string") return;
      setInstallingId(id);
      await Backend.importPluginOffline(selected, id);
      await refreshPlugins();
      onStatusMessage(t("wb.plugin.ready"));
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setInstallingId(null);
    }
  };

  const handleConfirmUninstall = async () => {
    if (!confirmRemove) return;
    const target = confirmRemove;
    setConfirmRemove(null);
    setInstallingId(target);
    setErrorText(null);
    setNoticeText(null);
    try {
      const next = await Backend.removePlugin(target);
      onPluginsChanged(next);
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setInstallingId(null);
    }
  };

  const busy = installingId !== null || checkingUpdates || updatingAll;

  const renderManagedRow = (
    id: ManagedPluginId,
    title: string,
    detail: string,
    icon: React.ReactNode,
    status?: PluginStatusItem
  ) => {
    const ready = Boolean(status?.installed);
    const hasUpdate = Boolean(
      ready && status?.updateAvailable && status.latestVersion
    );
    const verText = status?.version || "1.1.0";
    return (
      <div
        style={{
          padding: "9px 11px",
          minHeight: 54,
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 12,
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "flex-start",
            gap: 9,
            flex: 1,
          }}
        >
          <span
            style={{
              width: 20,
              display: "flex",
              justifyContent: "center",
              paddingTop: 2,
              color: "var(--fs-accent)",
              flexShrink: 0,
            }}
          >
            {icon}
          </span>
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div style={{ fontSize: 13, fontWeight: 600 }}>{title}</div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {detail}
            </div>
          </div>
        </div>

        <div
          style={{
            display: "flex",
            flexDirection: "column",
            alignItems: "flex-end",
            gap: 7,
            flexShrink: 0,
          }}
        >
          {ready ? (
            hasUpdate && status ? (
              <span className="fs-badge fs-badge-selected fs-mono">
                {t("wb.plugin.versionUpdatable", verText, status.latestVersion)}
              </span>
            ) : (
              <span className="fs-badge fs-badge-good fs-mono">
                {t("wb.plugin.versionLoaded", verText)}
              </span>
            )
          ) : (
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("wb.plugin.notInstalled")}
            </span>
          )}
          <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
            <button
              className="fs-btn compact"
              disabled={busy}
              onClick={() => void handleImportOffline(id)}
            >
              {t("wb.plugin.importOffline")}
            </button>
            {!ready && (
              <button
                className="fs-btn fs-btn-primary compact"
                disabled={busy}
                onClick={() => void handleDownload(id)}
              >
                {t("wb.plugin.downloadInstall")}
              </button>
            )}
            {hasUpdate && status && (
              <button
                className="fs-btn fs-btn-primary compact"
                disabled={busy}
                onClick={() => void handleDownload(id)}
              >
                {t("wb.plugin.updateToVersion", status.latestVersion)}
              </button>
            )}
            {ready && !status?.bundled && (
              <button
                className="fs-btn compact"
                disabled={busy}
                onClick={() => setConfirmRemove(id)}
              >
                {t("wb.plugin.uninstall")}
              </button>
            )}
          </div>
        </div>
      </div>
    );
  };

  const renderBuiltInRow = (
    title: string,
    detail: string,
    icon: React.ReactNode
  ) => (
    <div
      style={{
        padding: "9px 11px",
        minHeight: 50,
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        gap: 12,
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "flex-start",
          gap: 9,
          flex: 1,
        }}
      >
        <span
          style={{
            width: 20,
            display: "flex",
            justifyContent: "center",
            paddingTop: 2,
            color: "var(--fs-accent)",
            flexShrink: 0,
          }}
        >
          {icon}
        </span>
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <div style={{ fontSize: 13, fontWeight: 600 }}>{title}</div>
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>{detail}</div>
        </div>
      </div>
      <span style={{ fontSize: 11, color: "var(--fs-good)", flexShrink: 0 }}>
        {t("wb.plugin.builtin")}
      </span>
    </div>
  );

  const rule = (
    <div style={{ height: 1, background: "var(--fs-track)", width: "100%" }} />
  );

  const activeProgress =
    installingId && downloadProgress?.id === installingId
      ? downloadProgress
      : null;
  const pct = Math.min(100, Math.max(0, activeProgress?.percent ?? 0));

  return (
    <div
      style={{
        flex: 1,
        overflowY: "auto",
        background: "var(--fs-surface)",
        padding: 18,
      }}
    >
      <div
        style={{
          maxWidth: 680,
          display: "flex",
          flexDirection: "column",
          alignItems: "flex-start",
          gap: 13,
        }}
      >
        <div
          style={{
            width: "100%",
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
            flexWrap: "wrap",
          }}
        >
          <span style={{ fontSize: 16, fontWeight: 600 }}>
            {t("wb.pluginManager")}
          </span>
          <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
            <button
              type="button"
              className="fs-btn compact"
              disabled={busy}
              onClick={() => void handleCheckPluginUpdates()}
            >
              <RefreshCw size={11} />
              <span>
                {checkingUpdates
                  ? t("wb.plugin.checkingUpdates")
                  : t("wb.plugin.checkUpdates")}
              </span>
            </button>
            {updatablePlugins.length > 0 && (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                disabled={busy}
                onClick={() => void handleUpdateAll()}
              >
                <ArrowUpCircle size={12} />
                <span>{t("wb.plugin.updateAll")}</span>
              </button>
            )}
            {onBack && (
              <button className="fs-btn compact" onClick={onBack}>
                {t("common.back")}
              </button>
            )}
          </div>
        </div>

        <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
          {t(
            "按需管理数据库与消息组件插件。内置组件可直接连接，扩展插件安装后立即生效。"
          )}
        </div>

        <div
          style={{
            display: "flex",
            gap: 2,
            padding: 3,
            width: 260,
            borderRadius: 6,
            background: "var(--fs-listing)",
          }}
        >
          {(
            [
              { id: "database", title: t("数据库") },
              { id: "messaging", title: t("消息服务") },
            ] as const
          ).map((item) => {
            const selected = category === item.id;
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => setCategory(item.id)}
                style={{
                  flex: 1,
                  minHeight: 23,
                  padding: "0 8px",
                  borderRadius: 4,
                  border: "none",
                  background: selected ? "var(--fs-selected)" : "transparent",
                  color: selected ? "var(--fs-ink)" : "var(--fs-muted)",
                  fontSize: 11,
                  fontWeight: selected ? 600 : 400,
                  cursor: "pointer",
                }}
              >
                {item.title}
              </button>
            );
          })}
        </div>

        <div
          style={{
            width: "100%",
            borderRadius: 7,
            background: "var(--fs-listing)",
            overflow: "hidden",
          }}
        >
          {category === "database" ? (
            <>
              {renderManagedRow(
                "sql",
                t("wb.plugin.sqlTitle"),
                t("wb.plugin.sqlDesc"),
                <Database size={15} />,
                sqlPlugin
              )}
              {rule}
              {renderManagedRow(
                "mongo",
                t("wb.plugin.mongoTitle"),
                t("wb.plugin.mongoDesc"),
                <VendorBrandIcon
                  brand="mongodb"
                  size={18}
                  fallback={<Database size={15} />}
                />,
                mongoPlugin
              )}
              {rule}
              {renderManagedRow(
                "duckdb",
                t("wb.plugin.duckdbTitle"),
                t("wb.plugin.duckdbDesc"),
                <VendorBrandIcon
                  brand="duckdb"
                  size={18}
                  fallback={<FileSpreadsheet size={15} />}
                />,
                duckdbPlugin
              )}
              {rule}
              {renderBuiltInRow(
                "SQLite",
                t("wb.plugin.sqliteDesc"),
                <VendorBrandIcon
                  brand="sqlite"
                  size={18}
                  fallback={<Database size={15} />}
                />
              )}
              {rule}
              {renderBuiltInRow(
                "ClickHouse",
                t("wb.plugin.clickhouseDesc"),
                <VendorBrandIcon
                  brand="clickhouse"
                  size={18}
                  fallback={<Database size={15} />}
                />
              )}
              {rule}
              {renderBuiltInRow(
                "Redis",
                t("wb.plugin.redisDesc"),
                <VendorBrandIcon
                  brand="redis"
                  size={18}
                  fallback={<Server size={15} />}
                />
              )}
            </>
          ) : (
            <>
              {renderManagedRow(
                "kafka",
                t("wb.plugin.kafkaTitle"),
                t("wb.plugin.kafkaDesc"),
                <VendorBrandIcon
                  brand="kafka"
                  size={18}
                  fallback={<Layers size={15} />}
                />,
                kafkaPlugin
              )}
              {rule}
              {renderBuiltInRow(
                "MQTT",
                t("wb.plugin.mqttDesc"),
                <VendorBrandIcon
                  brand="mqtt"
                  size={18}
                  fallback={<Radio size={15} />}
                />
              )}
            </>
          )}
        </div>

        {installingId && (
          <div
            style={{
              width: "100%",
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                justifyContent: "space-between",
                alignItems: "center",
                fontSize: 12,
              }}
            >
              <span style={{ color: "var(--fs-accent)" }}>
                {t("wb.plugin.installing", titleFor(installingId))}
              </span>
              {activeProgress && activeProgress.totalBytes > 0 && (
                <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                  {`${formatMegabytes(
                    activeProgress.downloadedBytes
                  )} MB / ${formatMegabytes(
                    activeProgress.totalBytes
                  )} MB · ${Math.round(pct)}%`}
                </span>
              )}
            </div>
            {activeProgress && activeProgress.totalBytes > 0 ? (
              <div
                style={{
                  width: "100%",
                  height: 6,
                  borderRadius: 999,
                  background: "var(--fs-track)",
                  overflow: "hidden",
                }}
              >
                <div
                  style={{
                    width: `${pct.toFixed(1)}%`,
                    height: "100%",
                    borderRadius: 999,
                    background: "var(--fs-accent)",
                    transition: "width 120ms linear",
                  }}
                />
              </div>
            ) : (
              <div className="fs-activity-line" />
            )}
          </div>
        )}

        {checkingUpdates && !installingId && <div className="fs-activity-line" />}

        {errorText && (
          <div style={{ fontSize: 12, color: "var(--fs-error)" }}>
            {errorText}
          </div>
        )}

        {noticeText && !errorText && (
          <div style={{ fontSize: 12, color: "var(--fs-good)" }}>
            {noticeText}
          </div>
        )}

        <button
          className="fs-btn compact"
          disabled={busy}
          onClick={() => void refreshPlugins()}
        >
          {t("wb.plugin.recheck")}
        </button>
      </div>

      {confirmRemove && (
        <WorkbenchConfirmAlert
          title={t("卸载已安装插件？")}
          message={
            confirmRemove === "sql"
              ? t(
                  "卸载关系型数据库插件后，已保存的数据库连接配置和凭据均会保留，之后可随时重新安装。"
                )
              : confirmRemove === "mongo"
              ? t("wb.plugin.mongoRemoveConfirm")
              : confirmRemove === "duckdb"
              ? t("wb.plugin.duckdbRemoveConfirm")
              : t(
                  "卸载 Kafka 消息插件后，已保存的连接配置会保留，之后可随时重新安装。"
                )
          }
          confirmLabel={t("卸载")}
          danger
          onCancel={() => setConfirmRemove(null)}
          onConfirm={() => void handleConfirmUninstall()}
        />
      )}
    </div>
  );
};
