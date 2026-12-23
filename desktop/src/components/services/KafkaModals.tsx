import React from "react";
import { AlertCircle, AlertTriangle } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import type {
  KafkaHealthInfo,
  KafkaPartitionInfo,
  KafkaWriteDraftState,
  KafkaWriteKind,
} from "./ServicePageHeader";

export interface KafkaWriteSheetModalProps {
  profile: ConnectionProfile;
  health: KafkaHealthInfo | null;
  partitions: KafkaPartitionInfo[];
  writeDraft: KafkaWriteDraftState;
  setWriteDraft: (next: KafkaWriteDraftState | null) => void;
  prepareWriteDraft: () => void;
  executeWriteDraft: () => Promise<void>;
}

/** 1:1 `KafkaWriteSheet` (`460px` 2-step modal, `KafkaWriteSheet.swift:16-181`) */
export const KafkaWriteSheetModal: React.FC<KafkaWriteSheetModalProps> = ({
  profile,
  health,
  partitions,
  writeDraft,
  setWriteDraft,
  prepareWriteDraft,
  executeWriteDraft,
}) => {
  const { t } = useI18n();

  const writeSheetTitle = (kind: KafkaWriteKind) => {
    switch (kind) {
      case "create":
        return t("创建主题");
      case "publish":
        return t("发布消息");
      case "deleteTopic":
        return t("删除主题");
      case "deleteGroup":
        return t("删除消费组");
    }
  };

  return (
    <div className="fs-modal-backdrop" onClick={() => setWriteDraft(null)}>
      <div
        className="fs-modal"
        style={{
          width: 460,
          background: "var(--fs-surface)",
          padding: 16,
          gap: 12,
          fontSize: 11.5,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <strong style={{ fontSize: 13 }}>
          {writeSheetTitle(writeDraft.kind)}
        </strong>

        {writeDraft.pendingSummary ? (
          <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                color: "var(--fs-warning)",
                fontWeight: 600,
              }}
            >
              <AlertTriangle size={14} />
              <span>{t("核对写入目标")}</span>
            </div>
            <div className="fs-mono" style={{ fontWeight: 500 }}>
              {writeDraft.pendingSummary}
            </div>
            {health?.clusterId && (
              <div style={{ color: "var(--fs-muted)" }}>
                {t("集群 ID")}：{health.clusterId}
              </div>
            )}
            <div style={{ color: "var(--fs-muted)" }}>
              {t("引导地址")}：{profile.host}:{profile.port}
            </div>
            <div style={{ color: "var(--fs-muted)" }}>
              {t("确认后仅执行一次操作，不会自动重试。")}
            </div>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                paddingTop: 4,
              }}
            >
              {writeDraft.kind !== "deleteTopic" &&
                writeDraft.kind !== "deleteGroup" && (
                  <button
                    className="fs-btn compact"
                    onClick={() =>
                      setWriteDraft({
                        ...writeDraft,
                        pendingSummary: null,
                      })
                    }
                  >
                    {t("返回编辑")}
                  </button>
                )}
              <div style={{ flex: 1 }} />
              <button
                className="fs-btn compact"
                onClick={() => setWriteDraft(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                className={`fs-btn compact ${
                  writeDraft.kind === "deleteTopic" ||
                  writeDraft.kind === "deleteGroup"
                    ? "fs-btn-danger"
                    : "fs-btn-primary"
                }`}
                onClick={() => void executeWriteDraft()}
              >
                {t("确认")}
                {writeSheetTitle(writeDraft.kind)}
              </button>
            </div>
          </div>
        ) : (
          <>
            <div style={{ color: "var(--fs-muted)" }}>
              {t("目标集群")}：
              {health?.clusterId || `${profile.host}:${profile.port}`}
            </div>

            {writeDraft.kind === "create" ? (
              <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
                <span style={{ color: "var(--fs-muted)" }}>
                  {t("主题名称")}
                </span>
                <input
                  autoFocus
                  className="fs-input fs-mono"
                  placeholder={t("例如 app.events")}
                  value={writeDraft.name}
                  onChange={(e) =>
                    setWriteDraft({ ...writeDraft, name: e.target.value })
                  }
                />
                <div
                  style={{
                    display: "grid",
                    gridTemplateColumns: "1fr 1fr",
                    gap: 8,
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      flexDirection: "column",
                      gap: 4,
                    }}
                  >
                    <span style={{ color: "var(--fs-muted)" }}>
                      {t("分区数")}
                    </span>
                    <input
                      className="fs-input fs-mono"
                      value={writeDraft.partitions}
                      onChange={(e) =>
                        setWriteDraft({
                          ...writeDraft,
                          partitions: e.target.value,
                        })
                      }
                    />
                  </div>
                  <div
                    style={{
                      display: "flex",
                      flexDirection: "column",
                      gap: 4,
                    }}
                  >
                    <span style={{ color: "var(--fs-muted)" }}>
                      {t("副本因子")}
                    </span>
                    <input
                      className="fs-input fs-mono"
                      value={writeDraft.replicas}
                      onChange={(e) =>
                        setWriteDraft({
                          ...writeDraft,
                          replicas: e.target.value,
                        })
                      }
                    />
                  </div>
                </div>
              </div>
            ) : (
              <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                <div className="fs-mono">
                  {t("主题")}：{writeDraft.targetName}
                </div>
                <WorkbenchDropdown
                  ariaLabel={t("发布分区")}
                  width={210}
                  value={writeDraft.partition}
                  onChange={(partition) =>
                    setWriteDraft({ ...writeDraft, partition })
                  }
                  choices={[
                    { value: "", label: t("由生产者选择分区") },
                    ...partitions.map((p) => ({
                      value: String(p.partition),
                      label: `${t("分区")} ${p.partition}`,
                    })),
                  ]}
                />

                {/* Key Input */}
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 5,
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 8,
                    }}
                  >
                    <strong>{t("键")}</strong>
                    <WorkbenchCheckbox
                      checked={writeDraft.keyNull}
                      onChange={(keyNull) =>
                        setWriteDraft({ ...writeDraft, keyNull })
                      }
                      label={t("键为 null")}
                    />
                    <div style={{ flex: 1 }} />
                    {!writeDraft.keyNull && (
                      <WorkbenchDropdown
                        ariaLabel="Key Encoding"
                        compact
                        width={100}
                        value={writeDraft.keyEncoding}
                        onChange={(enc) =>
                          setWriteDraft({
                            ...writeDraft,
                            keyEncoding: enc as "UTF-8" | "Hex" | "Base64",
                          })
                        }
                        choices={["UTF-8", "Hex", "Base64"].map((x) => ({
                          value: x,
                          label: x,
                        }))}
                      />
                    )}
                  </div>
                  {!writeDraft.keyNull && (
                    <textarea
                      className="fs-textarea fs-mono"
                      style={{ height: 64 }}
                      value={writeDraft.key}
                      onChange={(e) =>
                        setWriteDraft({
                          ...writeDraft,
                          key: e.target.value,
                        })
                      }
                    />
                  )}
                </div>

                {/* Value Input */}
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 5,
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 8,
                    }}
                  >
                    <strong>{t("值")}</strong>
                    <WorkbenchCheckbox
                      checked={writeDraft.valueNull}
                      onChange={(valueNull) =>
                        setWriteDraft({ ...writeDraft, valueNull })
                      }
                      label={t("值为 null")}
                    />
                    <div style={{ flex: 1 }} />
                    {!writeDraft.valueNull && (
                      <WorkbenchDropdown
                        ariaLabel="Value Encoding"
                        compact
                        width={100}
                        value={writeDraft.valueEncoding}
                        onChange={(enc) =>
                          setWriteDraft({
                            ...writeDraft,
                            valueEncoding: enc as "UTF-8" | "Hex" | "Base64",
                          })
                        }
                        choices={["UTF-8", "Hex", "Base64"].map((x) => ({
                          value: x,
                          label: x,
                        }))}
                      />
                    )}
                  </div>
                  {!writeDraft.valueNull && (
                    <textarea
                      className="fs-textarea fs-mono"
                      style={{ height: 74 }}
                      value={writeDraft.value}
                      onChange={(e) =>
                        setWriteDraft({
                          ...writeDraft,
                          value: e.target.value,
                        })
                      }
                    />
                  )}
                </div>

                <div style={{ color: "var(--fs-muted)", fontSize: 10.5 }}>
                  {t(
                    "null 不等于零字节。向压缩主题发布带键的 null 值可能写入墓碑消息。"
                  )}
                </div>
              </div>
            )}

            {writeDraft.validation && (
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  color: "var(--fs-error)",
                }}
              >
                <AlertCircle size={13} />
                <span>{writeDraft.validation}</span>
              </div>
            )}

            <div
              style={{
                display: "flex",
                justifyContent: "flex-end",
                gap: 8,
              }}
            >
              <button
                className="fs-btn compact"
                onClick={() => setWriteDraft(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary compact"
                onClick={prepareWriteDraft}
              >
                {t("核对目标…")}
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
};
