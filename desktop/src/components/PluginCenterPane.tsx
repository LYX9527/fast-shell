import React, { useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Database, FileSpreadsheet, Layers, Radio, Server } from "lucide-react";
import { Backend } from "../api";
import { useI18n } from "../i18n";
import type { PluginStatusItem } from "../types";
import { VendorBrandIcon } from "./common/VendorBrandIcons";
import { WorkbenchConfirmAlert } from "./WorkbenchChrome";

interface PluginCenterPaneProps {
  plugins: PluginStatusItem[];
  initialCategory?: "database" | "messaging";
  onBack?: () => void;
  onPluginsChanged: (next: PluginStatusItem[]) => void;
  onStatusMessage: (msg: string) => void;
}

/**
 * 1:1 port of `app/FastShell/Drivers/DriverCenter.swift`.
 */
type ManagedPluginId = "sql" | "mongo" | "kafka" | "duckdb";

export const PluginCenterPane: React.FC<PluginCenterPaneProps> = ({
  plugins,
  initialCategory = "database",
  onBack,
  onPluginsChanged,
  onStatusMessage,
}) => {
  const { t, lang } = useI18n();
  const [category, setCategory] = useState<"database" | "messaging">(
    initialCategory
  );
  const [installingId, setInstallingId] = useState<ManagedPluginId | null>(
    null
  );
  const [confirmRemove, setConfirmRemove] = useState<ManagedPluginId | null>(
    null
  );
  const [errorText, setErrorText] = useState<string | null>(null);

  const sqlPlugin = plugins.find((p) => p.id === "sql");
  const mongoPlugin = plugins.find((p) => p.id === "mongo");
  const kafkaPlugin = plugins.find((p) => p.id === "kafka");
  const duckdbPlugin = plugins.find((p) => p.id === "duckdb");

  const titleFor = (id: ManagedPluginId) =>
    id === "sql"
      ? t("wb.plugin.sqlTitle")
      : id === "mongo"
      ? mongoTitle
      : id === "duckdb"
      ? t("wb.plugin.duckdbTitle")
      : t("wb.plugin.kafkaTitle");

  const mongoTitle =
    lang === "en" ? "MongoDB Document Plugin" : "MongoDB 文档数据库插件";
  const mongoDesc =
    lang === "en"
      ? "Supports MongoDB wire protocol, Replica Set / SRV connections, document CRUD, aggregation pipelines, and index management."
      : "支持 MongoDB 文档浏览与编辑、聚合管道、索引管理、runCommand 控制台及副本集 / SRV 连接。";

  const refreshPlugins = async () => {
    setErrorText(null);
    try {
      const list = await Backend.listPlugins();
      onPluginsChanged(list);
    } catch (e) {
      setErrorText(String(e));
    }
  };

  const handleDownload = async (id: ManagedPluginId) => {
    setInstallingId(id);
    setErrorText(null);
    try {
      await Backend.downloadPlugin(id);
      await refreshPlugins();
      onStatusMessage(t("wb.plugin.ready"));
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setInstallingId(null);
    }
  };

  const handleImportOffline = async (id: ManagedPluginId) => {
    setErrorText(null);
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
    try {
      const next = await Backend.removePlugin(target);
      onPluginsChanged(next);
    } catch (err) {
      setErrorText(String(err));
    } finally {
      setInstallingId(null);
    }
  };

  const renderManagedRow = (
    id: ManagedPluginId,
    title: string,
    detail: string,
    icon: React.ReactNode,
    status?: PluginStatusItem
  ) => {
    const ready = Boolean(status?.installed);
    const busy = installingId !== null;
    return (
      <div
        style={{
          padding: "9px 11px",
          minHeight: 52,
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
          <span
            style={{
              fontSize: 11,
              color: ready ? "var(--fs-good)" : "var(--fs-muted)",
            }}
          >
            {ready ? t("wb.plugin.ready") : t("wb.plugin.notInstalled")}
          </span>
          <div style={{ display: "flex", gap: 6 }}>
            <button
              className="fs-btn compact"
              disabled={busy}
              onClick={() => void handleImportOffline(id)}
            >
              {t("wb.plugin.importOffline")}
            </button>
            {!ready ? (
              <button
                className="fs-btn fs-btn-primary compact"
                disabled={busy}
                onClick={() => void handleDownload(id)}
              >
                {t("wb.plugin.downloadInstall")}
              </button>
            ) : (
              !status?.bundled && (
                <button
                  className="fs-btn compact"
                  disabled={busy}
                  onClick={() => setConfirmRemove(id)}
                >
                  {t("wb.plugin.uninstall")}
                </button>
              )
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
          }}
        >
          <span style={{ fontSize: 16, fontWeight: 600 }}>
            {t("wb.pluginManager")}
          </span>
          {onBack && (
            <button className="fs-btn compact" onClick={onBack}>
              {t("common.back")}
            </button>
          )}
        </div>

        <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
          {t(
            "按需管理数据库与消息组件插件。内置组件可直接连接，扩展插件安装后立即生效。"
          )}
        </div>

        {/* Category Segmented Selector (DriverCenter.swift:79-96) */}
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

        {/* Category Contents Card (DriverCenter.swift:98-115) */}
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
                mongoTitle,
                mongoDesc,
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
          <div style={{ width: "100%", display: "flex", flexDirection: "column", gap: 6 }}>
            <div style={{ fontSize: 12, color: "var(--fs-accent)" }}>
              {t("wb.plugin.installing", titleFor(installingId))}
            </div>
            <div className="fs-activity-line" />
          </div>
        )}

        {errorText && (
          <div style={{ fontSize: 12, color: "var(--fs-error)" }}>
            {errorText}
          </div>
        )}

        <button
          className="fs-btn compact"
          disabled={installingId !== null}
          onClick={() => void refreshPlugins()}
        >
          {t("wb.plugin.recheck")}
        </button>
      </div>

      {/* Uninstall Confirmation Modal (DriverCenter.swift:37-55) */}
      {confirmRemove && (
        <WorkbenchConfirmAlert
          title={t("卸载已安装插件？")}
          message={
            confirmRemove === "sql"
              ? t(
                  "卸载关系型数据库插件后，已保存的数据库连接配置和凭据均会保留，之后可随时重新安装。"
                )
              : confirmRemove === "mongo"
              ? lang === "en"
                ? "Uninstalling the MongoDB plugin keeps your saved MongoDB connections and credentials intact. You can reinstall it anytime."
                : "卸载 MongoDB 插件后，已保存的 MongoDB 连接配置和凭据均会保留，之后可随时重新安装。"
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
