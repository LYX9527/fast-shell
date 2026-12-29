import React from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { AlertTriangle, Database, Package } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ServerIconPreset } from "../../types";
import {
  ServerIconPicker,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import { VendorBrandIcon } from "../common/VendorBrandIcons";
import {
  K8sTunnelSelectorCard,
  parseK8sTunnelJson,
} from "../k8s/K8sTunnelSelectorCard";
import { ConnectionModalFooter } from "./ConnectionModalFooter";
import {
  type ConnectionFormSharedProps,
  renderConnectionFeedback,
  renderLabeledFlexField,
  renderSwitchKindButton,
  SQL_ENGINES,
} from "./connectionFormTypes";

/* ==========================================================================
   EDITOR 4: 1:1 JDBCConnectionDialog (Database, width: 450px)
   DatabaseConnectionEditor.swift:12-388
   ========================================================================== */
export const DatabaseFormSection: React.FC<ConnectionFormSharedProps> = (
  shared
) => {
  const {
    initial,
    draft,
    setDraft,
    setOpt,
    password,
    setPassword,
    rememberSecret,
    setRememberSecret,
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
    onTestDatabase,
  } = shared;
  const { t, platform } = useI18n();
  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );

  const needsSqlPlugin = !["sqlite", "clickhouse"].includes(draft.engine);
  const sqlPluginReady = Boolean(
    plugins.find((p) => p.id === "sql")?.installed
  );
  const sqliteWritable = draft.options.readWrite === "true";
  const requiresCatalogInMain = [
    "oracle",
    "clickhouse",
    "dm",
    "kingbase",
    "sqlserver",
  ].includes(draft.engine);
  const targetLabel =
    draft.engine === "oracle"
      ? t("服务名")
      : draft.engine === "dm"
      ? t("模式名")
      : t("数据库");
  const targetPlaceholder =
    draft.engine === "oracle"
      ? t("如 FREEPDB1（必填）")
      : draft.engine === "clickhouse"
      ? t("如 default（必填）")
      : draft.engine === "dm"
      ? t("选填，留空列出所有模式")
      : t("选填，留空列出可访问的数据库");
  const targetHint =
    draft.engine === "clickhouse"
      ? t("请填写 ClickHouse 的 HTTP(S) 端口（默认 8443 或 8123）。")
      : draft.engine === "oracle"
      ? t("请填写 Oracle 服务名（例如 FREEPDB1）。")
      : null;

  const cleanHostLower = draft.host
    .trim()
    .toLowerCase()
    .replace(/^\[|\]$/g, "");
  const isLoopbackTarget =
    !cleanHostLower ||
    cleanHostLower === "127.0.0.1" ||
    cleanHostLower === "::1" ||
    cleanHostLower === "localhost";
  const violatesLoopbackPlain =
    draft.engine !== "sqlite" &&
    draft.engine !== "clickhouse" &&
    !draft.sshTunnelProfileId &&
    !isLoopbackTarget &&
    draft.tlsMode === "plain";

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 450,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <span style={{ fontSize: 15, fontWeight: 600 }}>
            {initial ? t("编辑数据库连接") : t("新建数据库连接")}
          </span>
          {switchKindBtn}
        </div>

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(platform === "macos" ? "wb.saveDbNoteMac" : "wb.saveDbNoteWin")}
        </div>

        <div
          style={{
            maxHeight: 410,
            overflowY: "auto",
            display: "flex",
            flexDirection: "column",
            gap: 9,
            paddingRight: 2,
          }}
        >
          {renderLabeledFlexField(
            t("数据库类型"),
            <WorkbenchDropdown
              value={draft.engine}
              disabled={Boolean(initial)}
              leading={
                <VendorBrandIcon
                  brand={draft.engine}
                  size={15}
                  fallback={<Database size={13} color="var(--fs-accent)" />}
                />
              }
              choices={SQL_ENGINES.map((eng) => ({
                value: eng.id,
                label: t(eng.label),
              }))}
              onChange={(eng) => {
                const found = SQL_ENGINES.find((x) => x.id === eng);
                setDraft({
                  ...draft,
                  engine: eng,
                  port: found ? found.defaultPort : draft.port,
                  database: "",
                });
                setFeedback(null);
              }}
            />
          )}

          {renderLabeledFlexField(
            t("名称"),
            <input
              autoFocus
              className="fs-input"
              placeholder={t("选填，默认使用地址或文件名")}
              value={draft.name}
              onChange={(e) => setDraft({ ...draft, name: e.target.value })}
            />
          )}

          {renderLabeledFlexField(
            t("分组"),
            <WorkbenchDropdown
              value={draft.groupId || ""}
              choices={groupChoices}
              onChange={(v) => setDraft({ ...draft, groupId: v || null })}
            />
          )}

          {renderLabeledFlexField(
            t("图标"),
            <ServerIconPicker
              value={(draft.icon as ServerIconPreset) || "database"}
              onChange={(icon) => setDraft({ ...draft, icon })}
            />
          )}

          {needsSqlPlugin &&
            !sqlPluginReady &&
            renderLabeledFlexField(
              t("插件"),
              <div
                style={{
                  display: "flex",
                  flexDirection: "column",
                  gap: 6,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 6,
                    fontSize: 11,
                    color: "var(--fs-muted)",
                  }}
                >
                  <Package size={12} color="var(--fs-accent)" />
                  <span>
                    {installingPlugin
                      ? t("正在安装插件…")
                      : t("未安装关系型数据库插件")}
                  </span>
                </div>
                <div style={{ display: "flex", gap: 6 }}>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    disabled={installingPlugin}
                    onClick={async () => {
                      setInstallingPlugin(true);
                      try {
                        await Backend.downloadPlugin("sql");
                        const list = await Backend.listPlugins();
                        onPluginsChanged(list);
                      } catch (e) {
                        setFeedback({ ok: false, text: String(e) });
                      } finally {
                        setInstallingPlugin(false);
                      }
                    }}
                  >
                    {t("安装插件")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => onManageDrivers("database")}
                  >
                    {t("wb.pluginManager")}
                  </button>
                </div>
              </div>
            )}

          {draft.engine === "sqlite" ? (
            <>
              {renderLabeledFlexField(
                t("数据库文件"),
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    alignItems: "flex-start",
                    gap: 5,
                  }}
                >
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      const p = await openFileDialog({ multiple: false });
                      if (typeof p === "string") {
                        setDraft({ ...draft, filePath: p });
                      }
                    }}
                  >
                    {t("选择文件…")}
                  </button>
                  <span
                    style={{
                      fontSize: 11,
                      color: draft.filePath
                        ? "var(--fs-ink)"
                        : "var(--fs-muted)",
                      wordBreak: "break-all",
                    }}
                  >
                    {draft.filePath
                      ? draft.filePath.split(/[\\/]/).pop()
                      : t("未选择文件")}
                  </span>
                </div>
              )}

              {renderLabeledFlexField(
                t("写入权限"),
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                    paddingTop: 4,
                  }}
                >
                  <WorkbenchCheckbox
                    checked={sqliteWritable}
                    onChange={(checked) =>
                      setOpt("readWrite", checked ? "true" : "false")
                    }
                    label={t("允许修改表格数据与执行写入 SQL")}
                  />
                  <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                    {sqliteWritable
                      ? t(
                          "已开启读写模式，连接后也可在工作台顶部随时切回只读保护。"
                        )
                      : t(
                          "默认以只读保护模式打开，连接后可在工作台顶部一键解锁读写。"
                        )}
                  </div>
                </div>
              )}
            </>
          ) : (
            <>
              {renderLabeledFlexField(
                t("SSH 隧道"),
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <WorkbenchDropdown
                    value={draft.sshTunnelProfileId || ""}
                    choices={sshTunnelChoices}
                    onChange={(v) =>
                      setDraft({ ...draft, sshTunnelProfileId: v })
                    }
                  />
                  {draft.sshTunnelProfileId && (
                    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t(
                        "连接数据库时将自动复用该 SSH 会话建立本地随机端口转发。"
                      )}
                    </div>
                  )}
                  <K8sTunnelSelectorCard
                    spec={parseK8sTunnelJson(draft.options.k8sTunnelJson)}
                    k8sProfiles={shared.k8sProfiles || []}
                    defaultRemotePort={draft.port || 5432}
                    onChange={(spec) =>
                      setOpt("k8sTunnelJson", spec ? JSON.stringify(spec) : "")
                    }
                  />
                </div>
              )}

              {renderLabeledFlexField(
                t("主机"),
                <input
                  className="fs-input fs-mono"
                  placeholder={t(
                    "DNS 名称、IPv4 或 IPv6（隧道模式下填内网目标地址）"
                  )}
                  value={draft.host}
                  onChange={(e) => setDraft({ ...draft, host: e.target.value })}
                />
              )}

              {renderLabeledFlexField(
                t("端口"),
                <input
                  className="fs-input fs-mono"
                  value={draft.port || ""}
                  onChange={(e) =>
                    setDraft({
                      ...draft,
                      port: Number(e.target.value) || 0,
                    })
                  }
                />
              )}

              {requiresCatalogInMain && (
                <>
                  {renderLabeledFlexField(
                    targetLabel,
                    <input
                      className="fs-input fs-mono"
                      placeholder={targetPlaceholder}
                      value={draft.database}
                      onChange={(e) =>
                        setDraft({ ...draft, database: e.target.value })
                      }
                    />
                  )}
                  {targetHint &&
                    renderLabeledFlexField(
                      null,
                      <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                        {targetHint}
                      </div>
                    )}
                </>
              )}

              {renderLabeledFlexField(
                t("用户名"),
                <input
                  className="fs-input fs-mono"
                  placeholder={t("数据库用户名")}
                  value={draft.user}
                  onChange={(e) => setDraft({ ...draft, user: e.target.value })}
                />
              )}

              {renderLabeledFlexField(
                t("密码"),
                <input
                  type="password"
                  className="fs-input"
                  placeholder={
                    initial ? t("已保存，留空继续使用") : t("输入数据库密码")
                  }
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                />
              )}

              {renderLabeledFlexField(
                null,
                <WorkbenchCheckbox
                  checked={rememberSecret}
                  onChange={setRememberSecret}
                  label={t("加密保存密码")}
                />
              )}

              {violatesLoopbackPlain &&
                renderLabeledFlexField(
                  null,
                  <div
                    style={{
                      padding: "8px 10px",
                      borderRadius: 6,
                      background: "var(--fs-listing)",
                      border: "1px solid rgba(242, 203, 142, 0.45)",
                      display: "flex",
                      flexDirection: "column",
                      gap: 7,
                      fontSize: 11,
                      color: "var(--fs-warning)",
                      lineHeight: 1.45,
                    }}
                  >
                    <div style={{ display: "flex", gap: 6, alignItems: "flex-start" }}>
                      <AlertTriangle
                        size={13}
                        style={{ flexShrink: 0, marginTop: 1 }}
                      />
                      <span>{t("db.loopbackPlainWarn")}</span>
                    </div>
                    <div>
                      <button
                        type="button"
                        className="fs-btn fs-btn-primary compact"
                        onClick={() =>
                          setDraft({ ...draft, tlsMode: "automatic" })
                        }
                      >
                        {t("db.switchToAutomaticTls")}
                      </button>
                    </div>
                  </div>
                )}

              {renderLabeledFlexField(
                null,
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() => setAdvanced((v) => !v)}
                >
                  {advanced ? t("收起高级设置") : t("高级设置…")}
                </button>
              )}

              {advanced && (
                <>
                  {!requiresCatalogInMain &&
                    renderLabeledFlexField(
                      t("数据库"),
                      <input
                        className="fs-input fs-mono"
                        placeholder={t("留空列出可访问的数据库")}
                        value={draft.database}
                        onChange={(e) =>
                          setDraft({ ...draft, database: e.target.value })
                        }
                      />
                    )}

                  {renderLabeledFlexField(
                    t("连接加密"),
                    <WorkbenchDropdown
                      value={draft.tlsMode}
                      choices={[
                        { value: "automatic", label: t("自动（默认）") },
                        { value: "verify", label: t("严格 CA 验证") },
                        {
                          value: "encryptOnly",
                          label: t("仅加密（不校验证书）"),
                        },
                        { value: "plain", label: t("明文连接") },
                      ]}
                      onChange={(tlsMode) => setDraft({ ...draft, tlsMode })}
                    />
                  )}

                  {draft.tlsMode === "verify" &&
                    renderLabeledFlexField(
                      t("自定义 CA"),
                      <div
                        style={{
                          display: "flex",
                          flexDirection: "column",
                          gap: 5,
                        }}
                      >
                        <div style={{ display: "flex", gap: 6 }}>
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
                            {draft.caPem ? t("更换 CA…") : t("选择 CA…")}
                          </button>
                          {draft.caPem && (
                            <button
                              type="button"
                              className="fs-btn compact"
                              onClick={() => setDraft({ ...draft, caPem: "" })}
                            >
                              {t("移除")}
                            </button>
                          )}
                        </div>
                        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                          {draft.caPem
                            ? t(
                                "仅信任此连接指定的 CA，仍校验证书与目标主机名或 IP 是否匹配。"
                              )
                            : t(
                                "可留空，使用系统信任库。私有 CA 支持单张 PEM 或 DER 证书。"
                              )}
                        </div>
                      </div>
                    )}

                  {(draft.tlsMode === "automatic" ||
                    draft.tlsMode === "encryptOnly") &&
                    renderLabeledFlexField(
                      null,
                      <div
                        style={{
                          fontSize: 11,
                          color: "var(--fs-warning)",
                          lineHeight: 1.4,
                        }}
                      >
                        {draft.tlsMode === "automatic"
                          ? t(
                              "自动模式不强制校验服务器证书；服务器不提供加密时将回退到普通连接。公网直连建议启用证书验证或搭配 SSH 隧道。"
                            )
                          : t("连接会加密，但不验证服务器身份，存在中间人风险。")}
                      </div>
                    )}
                </>
              )}
            </>
          )}
        </div>

        {renderConnectionFeedback(feedback)}
        {(busy || installingPlugin) && <div className="fs-activity-line" />}

        <ConnectionModalFooter
          shared={shared}
          t={t}
          testAction={{
            disabled: needsSqlPlugin && !sqlPluginReady,
            onTest: () => void onTestDatabase(),
          }}
        />
      </div>
    </div>
  );
};
