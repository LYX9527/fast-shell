import React from "react";
import { AlertCircle, AlertTriangle, Plus, Trash2 } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import type {
  KafkaHealthInfo,
  KafkaPartitionInfo,
  KafkaWriteDraftState,
  KafkaWriteEncoding,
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

const ENCODING_CHOICES: { value: KafkaWriteEncoding; label: string }[] = [
  { value: "UTF-8", label: "UTF-8" },
  { value: "JSON", label: "JSON" },
  { value: "Hex", label: "Hex" },
  { value: "Base64", label: "Base64" },
];

/** 1:1 `KafkaWriteSheet` (`480px` 2-step modal, `KafkaWriteSheet.swift:16-181`) */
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
          width: 490,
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
                        setWriteDraft({
                          ...writeDraft,
                          keyNull,
                          validation: null,
                        })
                      }
                      label={t("键为 null")}
                    />
                    <div style={{ flex: 1 }} />
                    {!writeDraft.keyNull && writeDraft.keyEncoding === "JSON" && (
                      <button
                        type="button"
                        className="fs-btn compact"
                        disabled={!writeDraft.key.trim()}
                        onClick={() => {
                          const res = formatJsonLossless(writeDraft.key);
                          if (res.ok) {
                            setWriteDraft({
                              ...writeDraft,
                              key: res.formatted,
                              validation: null,
                            });
                          } else {
                            setWriteDraft({
                              ...writeDraft,
                              validation: `${t("键")} ${t("JSON 格式错误")}：${res.error}`,
                            });
                          }
                        }}
                      >
                        {t("格式化 JSON")}
                      </button>
                    )}
                    {!writeDraft.keyNull && (
                      <WorkbenchDropdown
                        ariaLabel="Key Encoding"
                        compact
                        width={96}
                        value={writeDraft.keyEncoding}
                        onChange={(enc) =>
                          setWriteDraft({
                            ...writeDraft,
                            keyEncoding: enc as KafkaWriteEncoding,
                            validation: null,
                          })
                        }
                        choices={ENCODING_CHOICES}
                      />
                    )}
                  </div>
                  {!writeDraft.keyNull &&
                    (writeDraft.keyEncoding === "JSON" ? (
                      <SyntaxCodeEditor
                        language="json"
                        minHeight={64}
                        maxHeight={110}
                        value={writeDraft.key}
                        onChange={(key) =>
                          setWriteDraft({
                            ...writeDraft,
                            key,
                            validation: null,
                          })
                        }
                      />
                    ) : (
                      <textarea
                        className="fs-textarea fs-mono"
                        style={{ height: 60 }}
                        placeholder={
                          writeDraft.keyEncoding === "Hex"
                            ? "48 65 6C 6C 6F"
                            : writeDraft.keyEncoding === "Base64"
                            ? "SGVsbG8="
                            : ""
                        }
                        value={writeDraft.key}
                        onChange={(e) =>
                          setWriteDraft({
                            ...writeDraft,
                            key: e.target.value,
                            validation: null,
                          })
                        }
                      />
                    ))}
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
                        setWriteDraft({
                          ...writeDraft,
                          valueNull,
                          validation: null,
                        })
                      }
                      label={t("值为 null")}
                    />
                    <div style={{ flex: 1 }} />
                    {!writeDraft.valueNull &&
                      writeDraft.valueEncoding === "JSON" && (
                        <button
                          type="button"
                          className="fs-btn compact"
                          disabled={!writeDraft.value.trim()}
                          onClick={() => {
                            const res = formatJsonLossless(writeDraft.value);
                            if (res.ok) {
                              setWriteDraft({
                                ...writeDraft,
                                value: res.formatted,
                                validation: null,
                              });
                            } else {
                              setWriteDraft({
                                ...writeDraft,
                                validation: `${t("值")} ${t("JSON 格式错误")}：${res.error}`,
                              });
                            }
                          }}
                        >
                          {t("格式化 JSON")}
                        </button>
                      )}
                    {!writeDraft.valueNull && (
                      <WorkbenchDropdown
                        ariaLabel="Value Encoding"
                        compact
                        width={96}
                        value={writeDraft.valueEncoding}
                        onChange={(enc) =>
                          setWriteDraft({
                            ...writeDraft,
                            valueEncoding: enc as KafkaWriteEncoding,
                            validation: null,
                          })
                        }
                        choices={ENCODING_CHOICES}
                      />
                    )}
                  </div>
                  {!writeDraft.valueNull &&
                    (writeDraft.valueEncoding === "JSON" ? (
                      <SyntaxCodeEditor
                        language="json"
                        minHeight={94}
                        maxHeight={160}
                        value={writeDraft.value}
                        onChange={(value) =>
                          setWriteDraft({
                            ...writeDraft,
                            value,
                            validation: null,
                          })
                        }
                      />
                    ) : (
                      <textarea
                        className="fs-textarea fs-mono"
                        style={{ height: 84 }}
                        placeholder={
                          writeDraft.valueEncoding === "Hex"
                            ? "7B 22 6F 6B 22 3A 74 72 75 65 7D"
                            : writeDraft.valueEncoding === "Base64"
                            ? "eyJvayI6dHJ1ZX0="
                            : ""
                        }
                        value={writeDraft.value}
                        onChange={(e) =>
                          setWriteDraft({
                            ...writeDraft,
                            value: e.target.value,
                            validation: null,
                          })
                        }
                      />
                    ))}
                </div>

                <div style={{ color: "var(--fs-muted)", fontSize: 10.5 }}>
                  {t(
                    "null 不等于零字节。向压缩主题发布带键的 null 值可能写入墓碑消息。"
                  )}
                </div>

                {/* Custom Headers Editor */}
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 5,
                    paddingTop: 4,
                    borderTop: "1px solid var(--fs-track)",
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                    }}
                  >
                    <strong>{t("kafka.customHeaders")}</strong>
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={() =>
                        setWriteDraft({
                          ...writeDraft,
                          headers: [
                            ...(writeDraft.headers || []),
                            { key: "", value: "", encoding: "utf8" },
                          ],
                        })
                      }
                    >
                      <Plus size={10} />
                      <span>{t("kafka.addHeader")}</span>
                    </button>
                  </div>
                  {(writeDraft.headers || []).map((hdr, idx) => (
                    <div
                      key={idx}
                      style={{
                        display: "grid",
                        gridTemplateColumns: "145px 1fr 26px",
                        gap: 6,
                        alignItems: "center",
                      }}
                    >
                      <input
                        className="fs-input fs-mono"
                        placeholder="Header Key"
                        value={hdr.key}
                        onChange={(e) =>
                          setWriteDraft({
                            ...writeDraft,
                            headers: (writeDraft.headers || []).map((x, i) =>
                              i === idx ? { ...x, key: e.target.value } : x
                            ),
                          })
                        }
                      />
                      <input
                        className="fs-input fs-mono"
                        placeholder="UTF-8 Value"
                        value={hdr.value}
                        onChange={(e) =>
                          setWriteDraft({
                            ...writeDraft,
                            headers: (writeDraft.headers || []).map((x, i) =>
                              i === idx ? { ...x, value: e.target.value } : x
                            ),
                          })
                        }
                      />
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        onClick={() =>
                          setWriteDraft({
                            ...writeDraft,
                            headers: (writeDraft.headers || []).filter(
                              (_, i) => i !== idx
                            ),
                          })
                        }
                      >
                        <Trash2 size={11} />
                      </button>
                    </div>
                  ))}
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
