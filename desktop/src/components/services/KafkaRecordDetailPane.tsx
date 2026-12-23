import React, { useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { CheckCircle2, Copy } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { PluginStatusItem } from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import {
  bytesToBase64,
  bytesToHex,
  type KafkaPayloadFormat,
  type KafkaRecordItem,
} from "./ServicePageHeader";

export interface FormattedKafkaPayload {
  resolvedFormat: Exclude<KafkaPayloadFormat, "auto">;
  text: string;
  byteLength: number;
  isJson: boolean;
}

export function formatKafkaField(
  raw: string | null | undefined,
  format: KafkaPayloadFormat
): FormattedKafkaPayload | null {
  if (raw === null || raw === undefined) return null;
  const bytes = new TextEncoder().encode(raw);
  const byteLength = bytes.length;
  const lossless =
    format === "auto" || format === "JSON" ? formatJsonLossless(raw) : null;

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
      text: raw,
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
      text: bytesToBase64(bytes),
      byteLength,
      isJson: false,
    };
  }
  return {
    resolvedFormat: "UTF-8",
    text: raw,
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
  inspectedRecord: KafkaRecordItem | null;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({ inspectedRecord, onClose, onStatusMessage }) => {
  const { t } = useI18n();
  const [keyFormat, setKeyFormat] = useState<KafkaPayloadFormat>("auto");
  const [valueFormat, setValueFormat] = useState<KafkaPayloadFormat>("auto");

  const keyFormatted = useMemo(
    () => formatKafkaField(inspectedRecord?.key, keyFormat),
    [inspectedRecord?.key, keyFormat]
  );

  const valueFormatted = useMemo(
    () => formatKafkaField(inspectedRecord?.value, valueFormat),
    [inspectedRecord?.value, valueFormat]
  );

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
        }}
      >
        <strong style={{ fontSize: 13 }}>{t("消息详情")}</strong>
        {inspectedRecord && (
          <button className="fs-btn compact" onClick={onClose}>
            {t("关闭详情")}
          </button>
        )}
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
                  value={keyFormatted.text}
                />
              ) : (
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
                  {keyFormatted.text || t("（空数据）")}
                </pre>
              )
            ) : null}
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
              <strong>{t("值")}</strong>
              <span
                className="fs-mono"
                style={{ fontSize: 10.5, color: "var(--fs-muted)" }}
              >
                {valueFormatted
                  ? `${valueFormatted.byteLength} ${t("字节")}`
                  : "null"}
              </span>
              {valueFormatted && valueFormat === "auto" && (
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
              {valueFormatted && (
                <>
                  <WorkbenchDropdown
                    ariaLabel={t("值的显示格式")}
                    compact
                    width={92}
                    value={valueFormat}
                    onChange={(v) => setValueFormat(v as KafkaPayloadFormat)}
                    choices={formatChoices}
                  />
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      await writeText(valueFormatted.text);
                      onStatusMessage(t("common.copied"));
                    }}
                  >
                    <Copy size={11} /> {t("复制值")}
                  </button>
                </>
              )}
            </div>
            {valueFormatted ? (
              valueFormatted.isJson ? (
                <SyntaxCodeEditor
                  readOnly
                  enableFolding
                  kafkaJsonLiterals
                  language="json"
                  minHeight={110}
                  maxHeight={320}
                  value={valueFormatted.text}
                />
              ) : (
                <pre
                  className="fs-mono"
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
            {inspectedRecord.headers ? (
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
    </div>
  );
};
