import React, { useMemo, useState } from "react";
import {
  Cable,
  ChevronRight,
  Cpu,
  Database,
  Layers,
  Monitor,
  Radio,
  RadioTower,
  Server,
  SquareTerminal,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionKind, ConnectionProfile } from "../../types";
import { PluginCenterPane } from "../PluginCenterPane";
import { buildGroupChoices, type DropdownChoice } from "../WorkbenchChrome";
import {
  buildFinalConnectionProfile,
  type ConnectionFeedback,
  type ConnectionFormSharedProps,
  type ConnectionModalProps,
  createInitialDraftProfile,
  makeBlankProfile,
} from "./connectionFormTypes";
import { DatabaseFormSection } from "./DatabaseFormSection";
import {
  MessagingFormSection,
  RdpFormSection,
  VectorDbFormSection,
} from "./MessagingAndVectorFormSection";
import {
  ExternalConnectionFormSection,
  SshFormSection,
} from "./SshAndSerialFormSection";

export const ConnectionModal: React.FC<ConnectionModalProps> = ({
  initial,
  initialGroupId,
  initialKind = null,
  groups,
  sshProfiles,
  plugins,
  onPluginsChanged,
  onClose,
  onSave,
}) => {
  const { t, platform } = useI18n();
  const [pickingKind, setPickingKind] = useState<boolean>(
    !initial && !initialKind
  );
  const [managingDrivers, setManagingDrivers] = useState<
    "database" | "messaging" | null
  >(null);

  const [draft, setDraft] = useState<ConnectionProfile>(() =>
    createInitialDraftProfile(initial, initialKind, initialGroupId, platform)
  );

  const [password, setPassword] = useState("");
  const [passphrase, setPassphrase] = useState("");
  const [rememberSecret, setRememberSecret] = useState(true);
  const [advanced, setAdvanced] = useState(false);
  const [busy, setBusy] = useState(false);
  const [installingPlugin, setInstallingPlugin] = useState(false);
  const [feedback, setFeedback] = useState<ConnectionFeedback | null>(null);

  const groupChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("wb.ungrouped") },
      ...buildGroupChoices(groups).map((c) => ({
        value: c.id,
        label: c.label,
      })),
    ],
    [groups, t]
  );

  const sshJumpChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("无 · 直连") },
      ...sshProfiles
        .filter((sp) => sp.id !== draft.id)
        .map((sp) => ({
          value: sp.id,
          label: `${sp.name} · ${sp.user ? `${sp.user}@` : ""}${sp.host}:${
            sp.port || 22
          }`,
        })),
    ],
    [sshProfiles, draft.id, t]
  );

  const sshTunnelChoices = useMemo<DropdownChoice<string>[]>(
    () => [
      { value: "", label: t("不使用（直连）") },
      ...sshProfiles.map((sp) => ({
        value: sp.id,
        label: `${sp.name} (${sp.user || "root"}@${sp.host})`,
      })),
    ],
    [sshProfiles, t]
  );

  const selectKind = (kind: ConnectionKind) => {
    setDraft(makeBlankProfile(kind, initialGroupId, platform));
    setPassword("");
    setPassphrase("");
    setAdvanced(false);
    setFeedback(null);
    setPickingKind(false);
  };

  const setOpt = (key: string, val: string) =>
    setDraft((prev) => ({
      ...prev,
      options: { ...prev.options, [key]: val },
    }));

  /* ==========================================================================
     VIEW 0: 1:1 NewWorkbenchConnection Type Grid (width: 540px)
     WorkbenchConnectionEditors.swift:148-186 — ALL 11 Connection Types!
     ========================================================================== */
  if (pickingKind) {
    const sections: {
      title: string;
      items: {
        kind: ConnectionKind;
        title: string;
        caption: string;
        icon: React.ReactNode;
      }[];
    }[] = [
      {
        title: t("终端与远程桌面"),
        items: [
          {
            kind: "ssh",
            title: t("SSH 服务器"),
            caption: t("打开终端、SFTP 和端口转发"),
            icon: <SquareTerminal size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "mosh",
            title: "Mosh",
            caption: t("通过 SSH 验证主机后，以 UDP 连接终端"),
            icon: <RadioTower size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "telnet",
            title: "Telnet",
            caption: t("明文连接到 Telnet 终端"),
            icon: <SquareTerminal size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "serial",
            title: t("串口"),
            caption: t("连接本机串口设备"),
            icon: <Cable size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "rdp",
            title: t("远程桌面 (RDP)"),
            caption: t("查看和操控远程 Windows 桌面"),
            icon: <Monitor size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "vnc",
            title: "VNC",
            caption: t("在工作台内查看和控制远程桌面"),
            icon: <Monitor size={15} color="var(--fs-accent)" />,
          },
        ],
      },
      {
        title: t("数据库与消息"),
        items: [
          {
            kind: "database",
            title: t("数据库"),
            caption: t("浏览表、视图并执行 SQL"),
            icon: <Database size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "vectordb",
            title: t("向量数据库"),
            caption: t(
              "连接 Milvus / Qdrant / Weaviate / pgvector / Elasticsearch，浏览并检索向量"
            ),
            icon: <Cpu size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "redis",
            title: "Redis",
            caption: t("浏览键值、TTL 与执行命令"),
            icon: <Server size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "mqtt",
            title: "MQTT",
            caption: t("发布与订阅主题消息"),
            icon: <Radio size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "kafka",
            title: "Kafka",
            caption: t("浏览节点、主题、分区与消费组"),
            icon: <Layers size={15} color="var(--fs-accent)" />,
          },
        ],
      },
    ];

    return (
      <div className="fs-modal-backdrop" onClick={onClose}>
        <div
          className="fs-modal"
          style={{
            width: 540,
            padding: 16,
            display: "flex",
            flexDirection: "column",
            gap: 12,
          }}
          onClick={(e) => e.stopPropagation()}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div style={{ fontSize: 17, fontWeight: 600 }}>
              {t("wb.newConnection")}
            </div>
            <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
              {t("选择要连接的类型。")}
            </div>
          </div>

          <div
            style={{
              maxHeight: 422,
              overflowY: "auto",
              display: "flex",
              flexDirection: "column",
              gap: 13,
              padding: 1,
            }}
          >
            {sections.map((sec) => (
              <div
                key={sec.title}
                style={{ display: "flex", flexDirection: "column", gap: 6 }}
              >
                <div
                  style={{
                    fontSize: 11,
                    fontWeight: 600,
                    color: "var(--fs-muted)",
                  }}
                >
                  {sec.title}
                </div>
                <div
                  style={{
                    display: "grid",
                    gridTemplateColumns: "minmax(0, 1fr) minmax(0, 1fr)",
                    gap: 6,
                  }}
                >
                  {sec.items.map((item) => (
                    <button
                      key={item.kind}
                      type="button"
                      onClick={() => selectKind(item.kind)}
                      style={{
                        height: 47,
                        minWidth: 0,
                        padding: "0 8px",
                        borderRadius: 5,
                        border: "none",
                        background: "var(--fs-listing)",
                        color: "var(--fs-ink)",
                        display: "flex",
                        alignItems: "center",
                        gap: 8,
                        cursor: "pointer",
                        textAlign: "left",
                      }}
                    >
                      <span
                        style={{
                          width: 21,
                          display: "flex",
                          justifyContent: "center",
                          flexShrink: 0,
                        }}
                      >
                        {item.icon}
                      </span>
                      <div style={{ flex: 1, minWidth: 0 }}>
                        <div
                          style={{
                            fontSize: 12,
                            fontWeight: 600,
                            whiteSpace: "nowrap",
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                          }}
                        >
                          {item.title}
                        </div>
                        <div
                          style={{
                            fontSize: 10,
                            color: "var(--fs-muted)",
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {item.caption}
                        </div>
                      </div>
                      <ChevronRight
                        size={10}
                        color="var(--fs-accent)"
                        style={{ flexShrink: 0 }}
                      />
                    </button>
                  ))}
                </div>
              </div>
            ))}
          </div>

          <div
            style={{
              display: "flex",
              justifyContent: "flex-end",
              paddingTop: 2,
            }}
          >
            <button type="button" className="fs-btn" onClick={onClose}>
              {t("common.cancel")}
            </button>
          </div>
        </div>
      </div>
    );
  }

  /* ==========================================================================
     INLINE DRIVER CENTER OVERLAY (508×420, DatabaseConnectionEditor.swift:30-35)
     ========================================================================== */
  if (managingDrivers) {
    return (
      <div className="fs-modal-backdrop" onClick={onClose}>
        <div
          className="fs-modal"
          style={{
            width: 508,
            height: 420,
            display: "flex",
            flexDirection: "column",
            overflow: "hidden",
          }}
          onClick={(e) => e.stopPropagation()}
        >
          <PluginCenterPane
            plugins={plugins}
            initialCategory={managingDrivers}
            onBack={() => setManagingDrivers(null)}
            onPluginsChanged={onPluginsChanged}
            onStatusMessage={(msg) => setFeedback({ ok: true, text: msg })}
          />
        </div>
      </div>
    );
  }

  const buildFinalProfile = (): ConnectionProfile =>
    buildFinalConnectionProfile(draft, groupChoices, t("串口"));

  const handleSubmit = async () => {
    setBusy(true);
    setFeedback(null);
    try {
      await onSave(
        buildFinalProfile(),
        rememberSecret && password ? password : undefined,
        passphrase || undefined
      );
      onClose();
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(false);
    }
  };

  const handleTestDatabase = async () => {
    setBusy(true);
    setFeedback(null);
    try {
      const addr = await Backend.dbTestConnection(
        buildFinalProfile(),
        password || undefined
      );
      setFeedback({ ok: true, text: `${t("连接成功。")} (${addr})` });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(false);
    }
  };

  const sharedProps: ConnectionFormSharedProps = {
    initial,
    draft,
    setDraft,
    setOpt,
    password,
    setPassword,
    passphrase,
    setPassphrase,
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
    sshJumpChoices,
    sshTunnelChoices,
    plugins,
    onPluginsChanged,
    onManageDrivers: setManagingDrivers,
    onSwitchKind: () => setPickingKind(true),
    onClose,
    onSubmit: handleSubmit,
    onTestDatabase: handleTestDatabase,
  };

  if (draft.kind === "ssh") {
    return <SshFormSection {...sharedProps} />;
  }

  if (
    draft.kind === "mosh" ||
    draft.kind === "telnet" ||
    draft.kind === "serial" ||
    draft.kind === "vnc"
  ) {
    return <ExternalConnectionFormSection {...sharedProps} />;
  }

  if (draft.kind === "rdp") {
    return <RdpFormSection {...sharedProps} />;
  }

  if (draft.kind === "database") {
    return <DatabaseFormSection {...sharedProps} />;
  }

  if (draft.kind === "vectordb") {
    return <VectorDbFormSection {...sharedProps} />;
  }

  return <MessagingFormSection {...sharedProps} />;
};
