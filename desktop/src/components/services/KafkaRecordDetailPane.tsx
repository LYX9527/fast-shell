import React, { useEffect, useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { CheckCircle2, Copy, Forward, Pin } from "lucide-react";
import { Backend, base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import type { PluginStatusItem } from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchDropdown,
  WorkbenchFloatingContextMenu,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import {
  inferJsonFieldHintFromText,
  SmartEntityLensFloatingItems,
} from "../workbench/smartEntityLens";
import {
  bytesToBase64,
  bytesToHex,
  type KafkaPayloadFormat,
  type KafkaRecordItem,
} from "./ServicePageHeader";
import { tryUnpackBinaryValue } from "./redisMsgpackAndPrefixTools";

export interface FormattedKafkaPayload {
  resolvedFormat: Exclude<KafkaPayloadFormat, "auto">;
  text: string;
  byteLength: number;
  isJson: boolean;
}

export function formatKafkaField(
  raw: string | null | undefined,
  format: KafkaPayloadFormat,
  rawBase64?: string | null
): FormattedKafkaPayload | null {
  if ((raw === null || raw === undefined) && !rawBase64) return null;
  const textRaw = raw ?? "";
  let bytes: Uint8Array;
  if (rawBase64) {
    try {
      bytes = base64ToUint8Array(rawBase64);
    } catch {
      bytes = new TextEncoder().encode(textRaw);
    }
  } else {
    bytes = new TextEncoder().encode(textRaw);
  }
  const byteLength = bytes.length;
  const lossless =
    textRaw && (format === "auto" || format === "JSON")
      ? formatJsonLossless(textRaw)
      : null;

  if (format === "auto" || format === "JSON") {
    if (lossless?.ok) {
      return {
        resolvedFormat: "JSON",
        text: lossless.formatted,
        byteLength,
        isJson: true,
      };
    }
    return {
      resolvedFormat: "UTF-8",
      text: textRaw,
      byteLength,
      isJson: false,
    };
  }
  if (format === "Hex") {
    return {
      resolvedFormat: "Hex",
      text: bytesToHex(bytes, true),
      byteLength,
      isJson: false,
    };
  }
  if (format === "Base64") {
    return {
      resolvedFormat: "Base64",
      text: rawBase64 ? rawBase64.trim() : bytesToBase64(bytes),
      byteLength,
      isJson: false,
    };
  }
  return {
    resolvedFormat: "UTF-8",
    text: textRaw,
    byteLength,
    isJson: false,
  };
}

export const KafkaDisconnectedSetupCard: React.FC<{
  kafkaReady: boolean;
  installing: boolean;
  setInstalling: (val: boolean) => void;
  setIssue: (err: string | null) => void;
  onPluginsChanged?: (next: PluginStatusItem[]) => void;
  onOpenPluginCenter: () => void;
}> = ({
  kafkaReady,
  installing,
  setInstalling,
  setIssue,
  onPluginsChanged,
  onOpenPluginCenter,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        padding: 14,
        maxWidth: 600,
        display: "flex",
        flexDirection: "column",
        gap: 9,
      }}
    >
      <div style={{ fontSize: 13, fontWeight: 600 }}>{t("Kafka 工作台")}</div>
      <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
        {t(
          "连接后可浏览节点、主题和消费组。消息读取不加入消费组，也不会提交偏移量。"
        )}
      </div>
      {installing ? (
        <>
          <div style={{ color: "var(--fs-accent)", fontSize: 12 }}>
            {t("正在安装插件…")}
          </div>
          <div className="fs-activity-line" />
        </>
      ) : kafkaReady ? (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            color: "var(--fs-good)",
            fontSize: 12,
          }}
        >
          <CheckCircle2 size={13} />
          <span>{t("wb.plugin.ready")}</span>
        </div>
      ) : (
        <div style={{ color: "var(--fs-warning)", fontSize: 12 }}>
          {t("未安装 Kafka 插件，安装后即可连接。")}
        </div>
      )}
      <div style={{ display: "flex", gap: 8 }}>
        {!kafkaReady && !installing && (
          <button
            className="fs-btn fs-btn-primary compact"
            onClick={async () => {
              setInstalling(true);
              try {
                await Backend.downloadPlugin("kafka");
                const list = await Backend.listPlugins();
                onPluginsChanged?.(list);
              } catch (e) {
                setIssue(String(e));
              } finally {
                setInstalling(false);
              }
            }}
          >
            {t("安装插件")}
          </button>
        )}
        <button className="fs-btn compact" onClick={onOpenPluginCenter}>
          {t("wb.pluginManager")}
        </button>
      </div>
    </div>
  );
};

export const KafkaRecordDetailPane: React.FC<{
  tabId?: string;
  inspectedRecord: KafkaRecordItem | null;
  onRequestReplay?: (record: KafkaRecordItem) => void;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ tabId, inspectedRecord, onRequestReplay, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  const [keyFormat, setKeyFormat] = useState<KafkaPayloadFormat>("auto");
  const [valueFormat, setValueFormat] = useState<KafkaPayloadFormat>("auto");
  const [showDecodedView, setShowDecodedView] = useState(true);
  const [gzipUnpacked, setGzipUnpacked] = useState<{
    format: string;
    text: string;
  } | null>(null);
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    text: string;
    fieldHint?: string;
  } | null>(null);

  useEffect(() => {
    setGzipUnpacked(null);
    if (!inspectedRecord?.valueBase64) return;
    try {
      const bytes = base64ToUint8Array(inspectedRecord.valueBase64);
      void tryUnpackBinaryValue(bytes).then((res) => {
        if (res) setGzipUnpacked(res);
      });
    } catch {
      // ignore
    }
  }, [inspectedRecord?.valueBase64, inspectedRecord?.offset]);

  const effectiveDecodedRaw =
    inspectedRecord?.decodedJson || gzipUnpacked?.text || "";
  const hasDecodedJson = Boolean(effectiveDecodedRaw.trim());

  useEffect(() => {
    setShowDecodedView(hasDecodedJson);
  }, [hasDecodedJson, inspectedRecord?.offset, inspectedRecord?.partition]);

  const decodedFormattedJson = useMemo(() => {
    if (!effectiveDecodedRaw) return "";
    const res = formatJsonLossless(effectiveDecodedRaw);
    return res.ok ? res.formatted : effectiveDecodedRaw;
  }, [effectiveDecodedRaw]);

  const keyFormatted = useMemo(
    () =>
      formatKafkaField(
        inspectedRecord?.key,
        keyFormat,
        inspectedRecord?.keyBase64
      ),
    [inspectedRecord?.key, inspectedRecord?.keyBase64, keyFormat]
  );

  const valueFormatted = useMemo(
    () =>
      formatKafkaField(
        inspectedRecord?.value,
        valueFormat,
        inspectedRecord?.valueBase64
      ),
    [inspectedRecord?.value, inspectedRecord?.valueBase64, valueFormat]
  );

  const openPayloadContextMenu = (
    e: React.MouseEvent<HTMLElement>,
    rawBlock: string,
    defaultHint: string
  ) => {
    const sel = window.getSelection()?.toString().trim() || "";
    const fallback =
      rawBlock.trim().length > 0 && rawBlock.trim().length <= 256
        ? rawBlock.trim()
        : "";
    const chosen = sel || fallback;
    if (!chosen) return;
    e.preventDefault();
    e.stopPropagation();
    setCtxMenu({
      x: e.clientX,
      y: e.clientY,
      text: chosen,
      fieldHint:
        inferJsonFieldHintFromText(rawBlock, chosen) || defaultHint,
    });
  };

  const formatChoices: { value: KafkaPayloadFormat; label: string }[] = [
    { value: "auto", label: t("自动") },
    { value: "UTF-8", label: "UTF-8" },
    { value: "JSON", label: "JSON" },
    { value: "Hex", label: "Hex" },
    { value: "Base64", label: "Base64" },
  ];

  return (
    <div
      style={{
        flex: 1,
        minWidth: 220,
        paddingLeft: 10,
        display: "flex",
        flexDirection: "column",
        gap: 8,
        minHeight: 0,
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 6,
        }}
      >
        <strong style={{ fontSize: 13 }}>{t("消息详情")}</strong>
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          {gzipUnpacked && (
            <span className="fs-badge fs-badge-good">
              {gzipUnpacked.format}
            </span>
          )}
          {inspectedRecord && (
            <button
              type="button"
              className="fs-btn compact"
              title={t("inc.pinToIncidentBtn")}
              onClick={() => {
                pinIncidentEvidence({
                  kind: "kafka",
                  title: `Kafka [P${inspectedRecord.partition} @ ${inspectedRecord.offset}]`,
                  sourceLabel: inspectedRecord.key
                    ? `key=${inspectedRecord.key}`
                    : "Kafka Record",
                  content:
                    effectiveDecodedRaw ||
                    inspectedRecord.value ||
                    "(null tombstone)",
                });
                onStatusMessage(t("inc.pinnedToast"));
              }}
            >
              <Pin size={11} />
            </button>
          )}
          {inspectedRecord && onRequestReplay && (
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              onClick={() => onRequestReplay(inspectedRecord)}
            >
              <Forward size={11} />
              <span>{t("kafka.dlqReplayBtn")}</span>
            </button>
          )}
          {inspectedRecord && (
            <button className="fs-btn compact" onClick={onClose}>
              {t("关闭详情")}
            </button>
          )}
        </div>
      </div>

      {inspectedRecord ? (
        <div
          style={{
            flex: 1,
            overflowY: "auto",
            padding: 10,
            borderRadius: 5,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 10,
          }}
        >
          <div className="fs-mono">
            <strong>
              {t("分区")} {inspectedRecord.partition} / {t("偏移量")}{" "}
              {inspectedRecord.offset}
            </strong>
            {inspectedRecord.timestampMs > 0 && (
              <span style={{ marginLeft: 8, color: "var(--fs-muted)" }}>
                {new Date(inspectedRecord.timestampMs).toLocaleString()}
              </span>
            )}
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
              <strong>{t("键")}</strong>
              <span
                className="fs-mono"
                style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
              >
                {keyFormatted ? `${keyFormatted.byteLength} ${t("字节")}` : "null"}
              </span>
              {keyFormatted && keyFormat === "auto" && (
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 10,
                    padding: "1px 4px",
                    borderRadius: 3,
                    background: "var(--fs-selected)",
                    color: "var(--fs-accent)",
                  }}
                >
                  {keyFormatted.resolvedFormat}
                </span>
              )}
              <div style={{ flex: 1 }} />
              {keyFormatted && (
                <>
                  <WorkbenchDropdown
                    ariaLabel={t("键的显示格式")}
                    compact
                    width={92}
                    value={keyFormat}
                    onChange={(v) => setKeyFormat(v as KafkaPayloadFormat)}
                    choices={formatChoices}
                  />
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      await writeText(keyFormatted.text);
                      onStatusMessage(t("common.copied"));
                    }}
                  >
                    <Copy size={11} /> {t("复制键")}
                  </button>
                </>
              )}
            </div>
            {keyFormatted ? (
              keyFormatted.isJson ? (
                <SyntaxCodeEditor
                  readOnly
                  enableFolding
                  kafkaJsonLiterals
                  language="json"
                  minHeight={54}
                  maxHeight={142}
                  onContextMenu={(e) =>
                    openPayloadContextMenu(
                      e,
                      inspectedRecord.key || keyFormatted.text,
                      "kafka_key"
                    )
                  }
                  value={keyFormatted.text}
                />
              ) : (
                <pre
                  className="fs-mono"
                  onContextMenu={(e) =>
                    openPayloadContextMenu(
                      e,
                      inspectedRecord.key || keyFormatted.text,
                      "kafka_key"
                    )
                  }
                  style={{
                    margin: 0,
                    padding: 7,
                    borderRadius: 4,
                    background: "var(--fs-surface)",
                    border: "1px solid var(--fs-track)",
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-word",
                    userSelect: "text",
                  }}
                >
                  {keyFormatted.text || t("（空数据）")}
                </pre>
              )
            ) : null}
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap" }}>
              <strong>{t("值")}</strong>
              <span
                className="fs-mono"
                style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
              >
                {valueFormatted
                  ? `${valueFormatted.byteLength} ${t("字节")}`
                  : "null"}
              </span>
              {hasDecodedJson && (
                <span className="fs-badge fs-badge-good">
                  {t(
                    "kafka.decodedBadge",
                    `${(inspectedRecord.schemaFormat || "SCHEMA").toUpperCase()}${
                      inspectedRecord.schemaId != null
                        ? ` #${inspectedRecord.schemaId}`
                        : ""
                    }`
                  )}
                </span>
              )}
              {valueFormatted && !hasDecodedJson && valueFormat === "auto" && (
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 10,
                    padding: "1px 4px",
                    borderRadius: 3,
                    background: "var(--fs-selected)",
                    color: "var(--fs-accent)",
                  }}
                >
                  {valueFormatted.resolvedFormat}
                </span>
              )}
              <div style={{ flex: 1 }} />
              {hasDecodedJson && (
                <div style={{ width: 196 }}>
                  <WorkbenchSegmented
                    value={showDecodedView ? "decoded" : "raw"}
                    onChange={(v) => setShowDecodedView(v === "decoded")}
                    options={[
                      { value: "decoded", label: t("kafka.viewDecoded") },
                      { value: "raw", label: t("kafka.viewRawWire") },
                    ]}
                  />
                </div>
              )}
              {valueFormatted && (!hasDecodedJson || !showDecodedView) && (
                <WorkbenchDropdown
                  ariaLabel={t("值的显示格式")}
                  compact
                  width={92}
                  value={valueFormat}
                  onChange={(v) => setValueFormat(v as KafkaPayloadFormat)}
                  choices={formatChoices}
                />
              )}
              {(valueFormatted || hasDecodedJson) && (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={async () => {
                    const textToCopy =
                      hasDecodedJson && showDecodedView
                        ? decodedFormattedJson
                        : valueFormatted?.text || "";
                    await writeText(textToCopy);
                    onStatusMessage(t("common.copied"));
                  }}
                >
                  <Copy size={11} /> {t("复制值")}
                </button>
              )}
            </div>
            {hasDecodedJson && showDecodedView ? (
              <SyntaxCodeEditor
                readOnly
                enableFolding
                kafkaJsonLiterals
                language="json"
                minHeight={110}
                maxHeight={320}
                onContextMenu={(e) =>
                  openPayloadContextMenu(
                    e,
                    decodedFormattedJson,
                    "kafka_value"
                  )
                }
                value={decodedFormattedJson}
              />
            ) : valueFormatted ? (
              valueFormatted.isJson ? (
                <SyntaxCodeEditor
                  readOnly
                  enableFolding
                  kafkaJsonLiterals
                  language="json"
                  minHeight={110}
                  maxHeight={320}
                  onContextMenu={(e) =>
                    openPayloadContextMenu(
                      e,
                      inspectedRecord.value || valueFormatted.text,
                      "kafka_value"
                    )
                  }
                  value={valueFormatted.text}
                />
              ) : (
                <pre
                  className="fs-mono"
                  onContextMenu={(e) =>
                    openPayloadContextMenu(
                      e,
                      inspectedRecord.value || valueFormatted.text,
                      "kafka_value"
                    )
                  }
                  style={{
                    margin: 0,
                    padding: 8,
                    borderRadius: 4,
                    background: "var(--fs-surface)",
                    border: "1px solid var(--fs-track)",
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-word",
                    userSelect: "text",
                  }}
                >
                  {valueFormatted.text || t("（空数据）")}
                </pre>
              )
            ) : null}
          </div>

          <div>
            <strong style={{ display: "block", marginBottom: 4 }}>
              {t("消息头")}
            </strong>
            {Array.isArray(inspectedRecord.headers) ? (
              inspectedRecord.headers.length === 0 ? (
                <span style={{ color: "var(--fs-muted)" }}>
                  {t("没有消息头。")}
                </span>
              ) : (
                <table className="fs-grid-table">
                  <thead>
                    <tr>
                      <th style={{ width: 150 }}>Key</th>
                      <th>UTF-8 Value</th>
                    </tr>
                  </thead>
                  <tbody>
                    {inspectedRecord.headers.map((hdr, idx) => (
                      <tr key={`${hdr.key}-${idx}`}>
                        <td className="fs-mono" style={{ fontWeight: 600 }}>
                          {hdr.key}
                        </td>
                        <td
                          className="fs-mono"
                          style={{
                            wordBreak: "break-all",
                            userSelect: "text",
                          }}
                        >
                          {hdr.valueUtf8 || hdr.valueBase64 || ""}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )
            ) : inspectedRecord.headers ? (
              <pre
                className="fs-mono"
                style={{
                  margin: 0,
                  padding: 7,
                  borderRadius: 4,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  whiteSpace: "pre-wrap",
                  wordBreak: "break-word",
                  userSelect: "text",
                }}
              >
                {inspectedRecord.headers}
              </pre>
            ) : (
              <span style={{ color: "var(--fs-muted)" }}>
                {t("没有消息头。")}
              </span>
            )}
          </div>
        </div>
      ) : (
        <div style={{ color: "var(--fs-muted)" }}>
          {t("从消息列表选择一条记录，即可查看键、值和消息头。")}
        </div>
      )}

      {ctxMenu && (
        <WorkbenchFloatingContextMenu
          x={ctxMenu.x}
          y={ctxMenu.y}
          onClose={() => setCtxMenu(null)}
        >
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              await writeText(ctxMenu.text);
              onStatusMessage(t("common.copied"));
              setCtxMenu(null);
            }}
          >
            <span>{t("common.copy")}</span>
          </button>
          <SmartEntityLensFloatingItems
            value={ctxMenu.text}
            fieldHint={ctxMenu.fieldHint}
            sourceTabId={tabId}
            onAfterSelect={() => setCtxMenu(null)}
          />
        </WorkbenchFloatingContextMenu>
      )}
    </div>
  );
};
