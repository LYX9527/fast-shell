import React from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Cpu, Monitor, ShieldCheck } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { VendorBrandIcon } from "../common/VendorBrandIcons";
import type { ServerIconPreset } from "../../types";
import {
  ServerIconPicker,
  WorkbenchCheckbox,
  WorkbenchDisclosure,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import { ConnectionModalFooter } from "./ConnectionModalFooter";
import {
  type ConnectionFormSharedProps,
  renderConnectionFeedback,
  renderLabeledFlexField,
  renderSwitchKindButton,
  VDB_ENGINES,
} from "./connectionFormTypes";

/* ==========================================================================
   EDITOR 3: 1:1 RDPProfileEditor (width: 440px)
   WorkbenchConnectionEditors.swift:189-399
   ========================================================================== */
export const RdpFormSection: React.FC<ConnectionFormSharedProps> = (shared) => {
  const {
    initial,
    draft,
    setDraft,
    setOpt,
    advanced,
    setAdvanced,
    busy,
    feedback,
    groupChoices,
    sshTunnelChoices,
    onSwitchKind,
  } = shared;
  const { t } = useI18n();
  const strictCa = draft.tlsMode === "verify";
  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 440,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Monitor size={15} color="var(--fs-accent)" />
          <span style={{ fontSize: 15, fontWeight: 600, flex: 1 }}>
            {initial ? t("编辑远程桌面连接") : t("新建远程桌面连接")}
          </span>
          {switchKindBtn}
        </div>

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {initial
            ? t(
                "更改将在下次连接时生效。修改主机、端口、用户名或域会移除已保存的密码。"
              )
            : t("可在首次成功登录后加密保存密码。")}
        </div>

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "68px 1fr",
            alignItems: "center",
            gap: "9px 12px",
            fontSize: 12,
          }}
        >
          <span>{t("名称")}</span>
          <input
            autoFocus
            className="fs-input"
            placeholder={t("例如：办公室电脑")}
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
            value={(draft.icon as ServerIconPreset) || "desktop"}
            onChange={(icon) => setDraft({ ...draft, icon })}
          />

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
          </div>

          <span>{t("主机")}</span>
          <input
            className="fs-input fs-mono"
            placeholder={t("DNS 名称、IPv4 或 IPv6")}
            value={draft.host}
            onChange={(e) => setDraft({ ...draft, host: e.target.value })}
          />

          <span>{t("端口")}</span>
          <input
            className="fs-input fs-mono"
            placeholder="3389"
            value={draft.port || ""}
            onChange={(e) =>
              setDraft({ ...draft, port: Number(e.target.value) || 3389 })
            }
          />

          <span>{t("用户名")}</span>
          <input
            className="fs-input fs-mono"
            placeholder={t("用户名、域\\用户名或用户名@域")}
            value={draft.user}
            onChange={(e) => setDraft({ ...draft, user: e.target.value })}
          />

          <span>{t("域")}</span>
          <input
            className="fs-input"
            placeholder={t("可选；用户名已包含域时留空")}
            value={draft.options.domain || ""}
            onChange={(e) => setOpt("domain", e.target.value)}
          />
        </div>

        <WorkbenchDisclosure
          open={advanced}
          onToggle={() => setAdvanced((v) => !v)}
          icon={<ShieldCheck size={13} color="var(--fs-accent)" />}
          title={t("服务器证书设置")}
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
              checked={strictCa}
              onChange={(checked) =>
                setDraft({
                  ...draft,
                  tlsMode: checked ? "verify" : "automatic",
                })
              }
              label={t("严格 CA 验证")}
            />
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {strictCa
                ? t(
                    "验证证书链、有效期和主机名/IP。仅在使用私有 CA 时需要导入 CA 证书。"
                  )
                : t(
                    "首次连接或证书变化时，手动核对 SHA-256 指纹。已确认的证书无需安装 CA。"
                  )}
            </div>
            {strictCa && (
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                }}
              >
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={async () => {
                    const p = await openFileDialog({
                      multiple: false,
                      filters: [
                        {
                          name: "CA Certificate",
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
                  {draft.caPem ? t("更换 CA 证书…") : t("选择 CA 证书…")}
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
                <span
                  style={{
                    marginLeft: "auto",
                    fontSize: 11,
                    color: "var(--fs-muted)",
                  }}
                >
                  {draft.caPem
                    ? t("已添加 1 张私有 CA 证书")
                    : t("未添加私有 CA")}
                </span>
              </div>
            )}
          </div>
        </WorkbenchDisclosure>

        {renderConnectionFeedback(feedback)}

        <ConnectionModalFooter shared={shared} t={t} />
      </div>
    </div>
  );
};

/* ==========================================================================
   EDITOR 5: 1:1 VectorDBConnectionDialog (width: 452px, all 5 engines!)
   VectorDBConnectionDialog.swift:7-334
   ========================================================================== */
export const VectorDbFormSection: React.FC<ConnectionFormSharedProps> = (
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
    feedback,
    groupChoices,
    sshTunnelChoices,
    onSwitchKind,
    onTestVectorDb,
  } = shared;
  const { t } = useI18n();
  const switchKindBtn = renderSwitchKindButton(
    initial,
    busy,
    onSwitchKind,
    t("更换连接类型")
  );
  const vdbMeta =
    VDB_ENGINES.find((e) => e.id === draft.engine) || VDB_ENGINES[0];
  const scheme = draft.options.vdbScheme || "http";
  const isPg = vdbMeta.id === "pgvector";

  const handleHostInput = (raw: string) => {
    if (
      raw.startsWith("http://") ||
      raw.startsWith("https://") ||
      raw.startsWith("postgres://")
    ) {
      try {
        const u = new URL(raw);
        const nextScheme = u.protocol === "https:" ? "https" : "http";
        setDraft({
          ...draft,
          host: u.hostname,
          port: u.port ? Number(u.port) : draft.port,
          user: u.username || draft.user,
          options: { ...draft.options, vdbScheme: nextScheme },
        });
        return;
      } catch {
        // keep raw
      }
    }
    setDraft({ ...draft, host: raw });
  };

  return (
    <div className="fs-modal-backdrop">
      <div
        className="fs-modal"
        style={{
          width: 452,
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
            {initial ? t("编辑向量数据库连接") : t("新建向量数据库连接")}
          </span>
          {switchKindBtn}
        </div>

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(vdbMeta.hint)}
        </div>

        <div
          style={{
            maxHeight: 400,
            overflowY: "auto",
            display: "flex",
            flexDirection: "column",
            gap: 9,
            paddingRight: 2,
          }}
        >
          {renderLabeledFlexField(
            t("引擎类型"),
            <WorkbenchDropdown
              value={vdbMeta.id}
              disabled={Boolean(initial)}
              leading={
                <VendorBrandIcon
                  brand={vdbMeta.id}
                  size={15}
                  fallback={<Cpu size={13} color="var(--fs-accent)" />}
                />
              }
              choices={VDB_ENGINES.map((e) => ({
                value: e.id,
                label: e.label,
              }))}
              onChange={(eng) => {
                const found =
                  VDB_ENGINES.find((x) => x.id === eng) || VDB_ENGINES[0];
                setDraft({
                  ...draft,
                  engine: eng,
                  port: found.defaultPort,
                  user: "",
                  database: "",
                  options: {
                    ...draft.options,
                    vdbScheme:
                      eng === "pinecone"
                        ? "https"
                        : draft.options.vdbScheme || "http",
                  },
                });
              }}
            />
          )}

          {renderLabeledFlexField(
            t("名称"),
            <input
              autoFocus
              className="fs-input"
              placeholder={t("选填，默认使用主机地址")}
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
              value={(draft.icon as ServerIconPreset) || "layers"}
              onChange={(icon) => setDraft({ ...draft, icon })}
            />
          )}

          {renderLabeledFlexField(
            t("conn.sshTunnelLabel"),
            <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
              <WorkbenchDropdown
                value={draft.sshTunnelProfileId || ""}
                choices={sshTunnelChoices}
                onChange={(v) => setDraft({ ...draft, sshTunnelProfileId: v })}
              />
              {draft.sshTunnelProfileId && (
                <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("conn.sshTunnelHint")}
                </div>
              )}
            </div>
          )}

          {renderLabeledFlexField(
            t("协议"),
            <WorkbenchDropdown
              value={scheme}
              choices={
                isPg
                  ? [
                      { value: "http", label: t("PostgreSQL 明文") },
                      { value: "https", label: "PostgreSQL TLS" },
                      {
                        value: "httpsInsecure",
                        label: t("PostgreSQL TLS（跳过证书校验）"),
                      },
                    ]
                  : [
                      { value: "http", label: "HTTP" },
                      { value: "https", label: "HTTPS" },
                      {
                        value: "httpsInsecure",
                        label: t("HTTPS（跳过证书校验）"),
                      },
                    ]
              }
              onChange={(v) => setOpt("vdbScheme", v)}
            />
          )}

          {renderLabeledFlexField(
            t("主机"),
            <input
              className="fs-input fs-mono"
              placeholder={t("主机名、IP，或直接粘贴完整 Endpoint URL")}
              value={draft.host}
              onChange={(e) => handleHostInput(e.target.value)}
            />
          )}

          {renderLabeledFlexField(
            t("端口"),
            <input
              className="fs-input fs-mono"
              placeholder={String(vdbMeta.defaultPort)}
              value={draft.port || ""}
              onChange={(e) =>
                setDraft({ ...draft, port: Number(e.target.value) || 0 })
              }
            />
          )}

          {vdbMeta.supportsUser &&
            renderLabeledFlexField(
              t("用户名"),
              <input
                className="fs-input fs-mono"
                placeholder={t(vdbMeta.userPlaceholder)}
                value={draft.user}
                onChange={(e) => setDraft({ ...draft, user: e.target.value })}
              />
            )}

          {vdbMeta.id === "chroma" &&
            renderLabeledFlexField(
              "Tenant",
              <input
                className="fs-input fs-mono"
                placeholder="default_tenant (or Chroma Cloud Tenant UUID)"
                value={draft.options.chromaTenant || ""}
                onChange={(e) => setOpt("chromaTenant", e.target.value)}
              />
            )}

          {renderLabeledFlexField(
            t(vdbMeta.secretLabel),
            <input
              type="password"
              className="fs-input"
              placeholder={
                initial
                  ? t("已保存，留空继续使用")
                  : t(vdbMeta.secretPlaceholder)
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
              label={t("加密保存凭据")}
            />
          )}

          {scheme !== "https" &&
            renderLabeledFlexField(
              null,
              <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>
                {scheme === "httpsInsecure"
                  ? t("不会验证服务器证书。建议导入自定义 CA 并开启校验。")
                  : t("当前连接不加密，请勿在不受信的网络发送凭据。")}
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
              {vdbMeta.supportsDb &&
                renderLabeledFlexField(
                  t("数据库"),
                  <input
                    className="fs-input fs-mono"
                    placeholder={`${t("留空列出全部数据库，或指定如")} ${
                      vdbMeta.defaultDb
                    }`}
                    value={draft.database}
                    onChange={(e) =>
                      setDraft({ ...draft, database: e.target.value })
                    }
                  />
                )}
              {scheme === "https" &&
                renderLabeledFlexField(
                  t("自定义 CA"),
                  <div
                    style={{
                      display: "flex",
                      flexDirection: "column",
                      gap: 5,
                    }}
                  >
                    <div>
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
                    </div>
                    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t(
                        "可留空，使用系统信任库。支持单张 PEM 或 DER 格式 CA 证书。"
                      )}
                    </div>
                  </div>
                )}
            </>
          )}
        </div>

        {renderConnectionFeedback(feedback)}
        {busy && <div className="fs-activity-line" />}

        <ConnectionModalFooter
          shared={shared}
          t={t}
          testAction={{
            disabled: !draft.host.trim(),
            onTest: () => void onTestVectorDb(),
          }}
        />
      </div>
    </div>
  );
};
