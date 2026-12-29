import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { FileCode2, Forward, Search, X } from "lucide-react";
import { Backend, utf8ToBase64 } from "../../api";
import { useI18n } from "../../i18n";
import { WorkbenchDropdown } from "../common/WorkbenchControls";
import type { KafkaRecordItem } from "./ServicePageHeader";

function extractProtoMessageNames(protoText: string): string[] {
  const names: string[] = [];
  const re = /\bmessage\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(protoText)) !== null) {
    if (m[1] && !names.includes(m[1])) {
      names.push(m[1]);
    }
  }
  return names;
}

export const KafkaStreamingSearchBar: React.FC<{
  profileId: string;
  topic: string;
  onSearchResults: (records: KafkaRecordItem[]) => void;
  onAttachSchemaText: (
    schemaKind: "proto" | "avro" | "avsc",
    schemaText: string,
    protobufMessageType?: string
  ) => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  profileId,
  topic,
  onSearchResults,
  onAttachSchemaText,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [keyword, setKeyword] = useState("");
  const [fromIso, setFromIso] = useState("");
  const [toIso, setToIso] = useState("");
  const [busy, setBusy] = useState(false);
  const [attachedSchema, setAttachedSchema] = useState<{
    kind: "proto" | "avro";
    text: string;
    fileName: string;
    protoMessages: string[];
  } | null>(null);
  const [selectedProtoMsg, setSelectedProtoMsg] = useState("");

  const runBackendSearch = async () => {
    if (!topic || busy) return;
    setBusy(true);
    try {
      const startMs = fromIso ? new Date(fromIso).getTime() : null;
      const endMs = toIso ? new Date(toIso).getTime() : null;
      const resp = await Backend.kafkaSearchRecords<
        | KafkaRecordItem[]
        | { matches?: KafkaRecordItem[]; records?: KafkaRecordItem[] }
      >({
        profileId,
        params: {
          topic,
          query: keyword.trim(),
          startTimestampMs:
            startMs !== null && Number.isFinite(startMs) ? startMs : null,
          endTimestampMs:
            endMs !== null && Number.isFinite(endMs) ? endMs : null,
          maxMatches: 300,
          ...(attachedSchema
            ? {
                localSchemaKind: attachedSchema.kind,
                localSchemaText: attachedSchema.text,
                ...(attachedSchema.kind === "proto" && selectedProtoMsg
                  ? { protobufMessageType: selectedProtoMsg }
                  : {}),
              }
            : {}),
        },
      });
      const list = Array.isArray(resp)
        ? resp
        : resp?.matches ?? resp?.records ?? [];
      onSearchResults(list);
      onStatusMessage(
        `${t("kafka.timeSearchBtn")}: ${list.length} ${t("消息")}`
      );
    } catch (e) {
      onStatusMessage(String(e));
    } finally {
      setBusy(false);
    }
  };

  const pickSchemaFile = async () => {
    const picked = await openFileDialog({
      multiple: false,
      filters: [{ name: "Protobuf / Avro", extensions: ["proto", "avsc", "json"] }],
    });
    if (typeof picked !== "string" || !picked) return;
    try {
      const content = await Backend.readLocalTextFile(picked);
      const isProto = picked.toLowerCase().endsWith(".proto");
      const kind: "proto" | "avro" = isProto ? "proto" : "avro";
      const protoMessages = isProto ? extractProtoMessageNames(content) : [];
      const defaultMsg = protoMessages[0] || "";
      const fileName = picked.split(/[\\/]/).pop() || "schema";
      setAttachedSchema({
        kind,
        text: content,
        fileName,
        protoMessages,
      });
      setSelectedProtoMsg(defaultMsg);
      onAttachSchemaText(kind, content, defaultMsg || undefined);
      onStatusMessage(`${t("kafka.attachSchemaBtn")}: ${fileName}`);
    } catch (e) {
      onStatusMessage(String(e));
    }
  };

  return (
    <div
      style={{
        display: "flex",
        alignItems: "center",
        gap: 6,
        padding: "6px 8px",
        borderRadius: 6,
        background: "var(--fs-listing)",
        border: "1px solid var(--fs-track)",
        flexWrap: "wrap",
      }}
    >
      <input
        className="fs-input"
        style={{ width: 170, height: 25 }}
        placeholder="Keyword / TraceID…"
        value={keyword}
        onChange={(e) => setKeyword(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter") void runBackendSearch();
        }}
      />
      <input
        type="datetime-local"
        className="fs-input fs-mono"
        style={{ width: 175, height: 25 }}
        value={fromIso}
        onChange={(e) => setFromIso(e.target.value)}
      />
      <span style={{ color: "var(--fs-muted)" }}>→</span>
      <input
        type="datetime-local"
        className="fs-input fs-mono"
        style={{ width: 175, height: 25 }}
        value={toIso}
        onChange={(e) => setToIso(e.target.value)}
      />
      <button
        type="button"
        className="fs-btn fs-btn-primary compact"
        disabled={busy}
        onClick={() => void runBackendSearch()}
      >
        <Search size={11} />
        <span>{busy ? t("处理中…") : t("kafka.timeSearchBtn")}</span>
      </button>
      <button
        type="button"
        className="fs-btn compact"
        onClick={() => void pickSchemaFile()}
      >
        <FileCode2 size={11} />
        <span>
          {attachedSchema
            ? `${attachedSchema.fileName}`
            : t("kafka.attachSchemaBtn")}
        </span>
      </button>
      {attachedSchema &&
        attachedSchema.kind === "proto" &&
        attachedSchema.protoMessages.length > 0 && (
          <WorkbenchDropdown
            compact
            width={150}
            value={selectedProtoMsg}
            choices={attachedSchema.protoMessages.map((m) => ({
              value: m,
              label: m,
            }))}
            onChange={(nextMsg) => {
              setSelectedProtoMsg(nextMsg);
              onAttachSchemaText("proto", attachedSchema.text, nextMsg);
            }}
          />
        )}
      {attachedSchema && (
        <button
          type="button"
          className="fs-btn-icon sm"
          title={t("common.close")}
          onClick={() => {
            setAttachedSchema(null);
            setSelectedProtoMsg("");
          }}
        >
          <X size={11} />
        </button>
      )}
    </div>
  );
};

export const KafkaDlqReplayModal: React.FC<{
  open: boolean;
  profileId: string;
  sourceTopic: string;
  allTopics: string[];
  record: KafkaRecordItem | null;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  profileId,
  sourceTopic,
  allTopics,
  record,
  onClose,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [targetTopic, setTargetTopic] = useState(sourceTopic);
  const [overrideValue, setOverrideValue] = useState(record?.value || "");
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    setTargetTopic(sourceTopic);
  }, [sourceTopic]);

  useEffect(() => {
    setOverrideValue(record?.value ?? "");
  }, [record?.partition, record?.offset, record?.value]);

  if (!open || !record) return null;

  const topicChoices = Array.from(new Set([sourceTopic, ...allTopics]))
    .filter(Boolean)
    .map((tp) => ({ value: tp, label: tp }));

  const handleReplay = async () => {
    if (!targetTopic || busy) return;
    setBusy(true);
    try {
      const origValue = record.value ?? "";
      const isUnchanged = overrideValue === origValue;
      const wasNullTombstone =
        record.value == null && !record.valueBase64 && isUnchanged;
      const nextValueBase64 = wasNullTombstone
        ? null
        : isUnchanged && record.valueBase64
        ? record.valueBase64
        : utf8ToBase64(overrideValue);

      await Backend.kafkaReplayRecord({
        profileId,
        params: {
          sourceTopic,
          targetTopic,
          partition: record.partition,
          offset: record.offset,
          key: record.key ?? null,
          keyBase64: record.keyBase64 ?? null,
          value: wasNullTombstone ? null : overrideValue,
          valueNull: wasNullTombstone,
          valueBase64: nextValueBase64,
          headers: record.headers ?? [],
        },
      });
      onStatusMessage(`Replayed offset #${record.offset} → ${targetTopic}`);
      onClose();
    } catch (e) {
      onStatusMessage(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 480, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 15 }}>{t("kafka.dlqReplayBtn")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          Source: {sourceTopic} [P{record.partition} @ {record.offset}]
        </div>

        <WorkbenchDropdown
          value={targetTopic}
          choices={topicChoices}
          onChange={setTargetTopic}
        />

        <textarea
          className="fs-textarea fs-mono"
          style={{ height: 130 }}
          value={overrideValue}
          onChange={(e) => setOverrideValue(e.target.value)}
        />

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy}
            onClick={() => void handleReplay()}
          >
            <Forward size={12} />
            <span>Replay</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
