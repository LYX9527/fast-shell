import React, { useEffect, useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Cable,
  ChevronRight,
  Cpu,
  Database,
  HardDrive,
  Layers,
  Monitor,
  Network,
  Radio,
  RadioTower,
  Server,
  SquareTerminal,
} from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionKind, ConnectionProfile } from "../../types";
import { PluginCenterPane } from "../PluginCenterPane";
import {
  buildGroupChoices,
  type DropdownChoice,
  WorkbenchConfirmAlert,
} from "../WorkbenchChrome";
import {
  buildFinalConnectionProfile,
  type ConnectionFeedback,
  type ConnectionFormSharedProps,
  type ConnectionModalProps,
  createInitialDraftProfile,
  makeBlankProfile,
} from "./connectionFormTypes";
import { CloudAndMongoFormSection } from "./CloudAndMongoFormSection";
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
  k8sProfiles = [],
  plugins,
  onPluginsChanged,
  onCopySavedPassword,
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
  const [hasSavedSecret, setHasSavedSecret] = useState(false);
  const [confirmRemoveSecret, setConfirmRemoveSecret] = useState(false);
  const [advanced, setAdvanced] = useState(false);
  const [busy, setBusy] = useState(false);
  const [installingPlugin, setInstallingPlugin] = useState(false);
  const [feedback, setFeedback] = useState<ConnectionFeedback | null>(null);

  useEffect(() => {
    setHasSavedSecret(false);
    if (!initial) return;
    void Promise.all([
      Backend.getProfileSecret(initial.id, "password").catch(() => null),
      Backend.getProfileSecret(initial.id, "passphrase").catch(() => null),
    ]).then(([pw, pp]) => {
      setHasSavedSecret(Boolean(pw || pp));
    });
  }, [initial?.id]);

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
      {
        title: t("conn.cloudAndDocSection"),
        items: [
          {
            kind: "kubernetes",
            title: t("k8s.kindTitle"),
            caption: t("conn.k8sCaption"),
            icon: <Network size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "mongodb",
            title: t("mongo.kindTitle"),
            caption: t("conn.mongoCaption"),
            icon: <Database size={15} color="var(--fs-accent)" />,
          },
          {
            kind: "s3",
            title: t("s3.kindTitle"),
            caption: t("conn.s3Caption"),
            icon: <HardDrive size={15} color="var(--fs-accent)" />,
          },
        ],
      },
    ];

    return (
      <div className="fs-modal-backdrop">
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

  if (managingDrivers) {
    return (
      <div className="fs-modal-backdrop">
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

  const handleSubmit = async (connectNow = false) => {
    setBusy(true);
    setFeedback(null);
    try {
      await onSave(
        buildFinalProfile(),
        rememberSecret && password ? password : undefined,
        passphrase || undefined,
        connectNow
      );
      onClose();
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(false);
    }
  };

  const handleCopySavedSecret = async () => {
    if (!initial) return;
    if (onCopySavedPassword) {
      const ok = await onCopySavedPassword(initial.id);
      if (ok) {
        setFeedback({
          ok: true,
          text: t("已复制密码（45 秒后自动清除剪贴板）"),
        });
      }
      return;
    }
    const sec =
      (await Backend.getProfileSecret(initial.id, "password")) ??
      (await Backend.getProfileSecret(initial.id, "passphrase"));
    if (sec) {
      await writeText(sec);
      setFeedback({ ok: true, text: t("已复制密码") });
    } else {
      setFeedback({ ok: false, text: t("此凭据不在系统凭据库中。") });
    }
  };

  const handleRemoveSavedSecret = async () => {
    if (!initial) return;
    setConfirmRemoveSecret(false);
    setBusy(true);
    try {
      await Backend.deleteProfileSecret(initial.id, "password").catch(() => {});
      await Backend.deleteProfileSecret(initial.id, "passphrase").catch(
        () => {}
      );
      setHasSavedSecret(false);
      setFeedback({ ok: true, text: t("已移除已保存的密码") });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(false);
    }
  };

  const resolveEffectiveProbePassword = async (): Promise<
    string | undefined
  > => {
    if (password) return password;
    if (initial) {
      const saved = await Backend.getProfileSecret(
        initial.id,
        "password"
      ).catch(() => null);
      if (saved) return saved;
    }
    return undefined;
  };

  const handleTestDatabase = async () => {
    setBusy(true);
    setFeedback(null);
    try {
      const pw = await resolveEffectiveProbePassword();
      const addr = await Backend.dbTestConnection(buildFinalProfile(), pw);
      setFeedback({ ok: true, text: `${t("连接成功。")} (${addr})` });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(false);
    }
  };

  const handleTestKafka = async () => {
    setBusy(true);
    setFeedback(null);
    const tempId = `probe-kafka-${Date.now()}`;
    try {
      const pw = await resolveEffectiveProbePassword();
      const tempProfile: ConnectionProfile = {
        ...buildFinalProfile(),
        id: tempId,
      };
      await Backend.saveProfile(tempProfile, pw);
      const res = await callBackend<{
        clusterId: string;
        controllerId: string;
        brokers: { nodeId: string; host: string; port: string }[];
      }>("kafka_health", { profileId: tempId });
      setFeedback({
        ok: true,
        text: `${t("连接成功。")} (${res.brokers.length} Brokers${
          res.clusterId ? ` · ${res.clusterId}` : ""
        })`,
      });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      await Backend.deleteProfile(tempId).catch(() => {});
      await Backend.deleteProfileSecret(tempId, "password").catch(() => {});
      setBusy(false);
    }
  };

  const handleTestVectorDb = async () => {
    setBusy(true);
    setFeedback(null);
    const tempId = `probe-vdb-${Date.now()}`;
    try {
      const pw = await resolveEffectiveProbePassword();
      const tempProfile: ConnectionProfile = {
        ...buildFinalProfile(),
        id: tempId,
      };
      await Backend.saveProfile(tempProfile, pw);
      const cols = await callBackend<unknown[]>("vdb_list_collections", {
        profileId: tempId,
      });
      setFeedback({
        ok: true,
        text: `${t("连接成功。")} (${cols.length} Collections)`,
      });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      await Backend.deleteProfile(tempId).catch(() => {});
      await Backend.deleteProfileSecret(tempId, "password").catch(() => {});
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
    hasSavedSecret,
    onCopySavedSecret: handleCopySavedSecret,
    onRequestRemoveSavedSecret: () => setConfirmRemoveSecret(true),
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
    k8sProfiles,
    plugins,
    onPluginsChanged,
    onManageDrivers: setManagingDrivers,
    onSwitchKind: () => setPickingKind(true),
    onClose,
    onSubmit: handleSubmit,
    onTestDatabase: handleTestDatabase,
    onTestKafka: handleTestKafka,
    onTestVectorDb: handleTestVectorDb,
  };

  let sectionView: React.ReactNode;
  if (draft.kind === "ssh") {
    sectionView = <SshFormSection {...sharedProps} />;
  } else if (
    draft.kind === "mosh" ||
    draft.kind === "telnet" ||
    draft.kind === "serial" ||
    draft.kind === "vnc"
  ) {
    sectionView = <ExternalConnectionFormSection {...sharedProps} />;
  } else if (draft.kind === "rdp") {
    sectionView = <RdpFormSection {...sharedProps} />;
  } else if (draft.kind === "database") {
    sectionView = <DatabaseFormSection {...sharedProps} />;
  } else if (draft.kind === "vectordb") {
    sectionView = <VectorDbFormSection {...sharedProps} />;
  } else if (
    draft.kind === "kubernetes" ||
    draft.kind === "mongodb" ||
    draft.kind === "s3"
  ) {
    sectionView = <CloudAndMongoFormSection {...sharedProps} />;
  } else {
    sectionView = <MessagingFormSection {...sharedProps} />;
  }

  return (
    <>
      {sectionView}
      {confirmRemoveSecret && (
        <WorkbenchConfirmAlert
          title={t("移除已保存的密码？")}
          message={t("凭据将从系统凭据库中移除，连接配置本身会保留。")}
          confirmLabel={t("移除密码")}
          danger
          onCancel={() => setConfirmRemoveSecret(false)}
          onConfirm={() => void handleRemoveSavedSecret()}
        />
      )}
    </>
  );
};
