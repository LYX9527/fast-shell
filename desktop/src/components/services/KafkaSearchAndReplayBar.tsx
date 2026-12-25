import React, { useState } from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { FileCode2, Forward, Search, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { WorkbenchDropdown } from "../common/WorkbenchControls";
import type { KafkaRecordItem } from "./ServicePageHeader";

export const KafkaStreamingSearchBar: React.FC<{
  profileId: string;
  topic: string;
  onSearchResults: (records: KafkaRecordItem[]) => void;
  onAttachSchemaText: (schemaKind: "proto" | "avsc", schemaText: string) => void;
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

  const runBackendSearch = async () => {
    if (!topic || busy) return;
    setBusy(true);
    try {
      const startMs = fromIso ? new Date(fromIso).getTime() : null;
      const endMs = toIso ? new Date(toIso).getTime() : null;
      const rows = await Backend.kafkaSearchRecords<KafkaRecordItem[]>({
        profileId,
        params: {
          topic,
          keyword: keyword.trim() || null,
          startTimestampMs: Number.isFinite(startMs) ? startMs : null,
          endTimestampMs: Number.isFinite(endMs) ? endMs : null,
          limit: 300,
        },
      });
      onSearchResults(Array.isArray(rows) ? rows : []);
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
      const kind = picked.toLowerCase().endsWith(".proto") ? "proto" : "avsc";
      onAttachSchemaText(kind, content);
      onStatusMessage(`${t("kafka.attachSchemaBtn")}: ${picked.split(/[\\/]/).pop()}`);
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
        <span>{t("kafka.attachSchemaBtn")}</span>
      </button>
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

  if (!open || !record) return null;

  const topicChoices = Array.from(new Set([sourceTopic, ...allTopics]))
    .filter(Boolean)
    .map((tp) => ({ value: tp, label: tp }));

  const handleReplay = async () => {
    if (!targetTopic || busy) return;
    setBusy(true);
    try {
      await Backend.kafkaReplayRecord({
        profileId,
        params: {
          sourceTopic,
          targetTopic,
          partition: record.partition,
          offset: record.offset,
          key: record.key ?? null,
          keyBase64: record.keyBase64 ?? null,
          value: overrideValue,
          valueBase64:
            overrideValue === (record.value || "")
              ? record.valueBase64 ?? null
              : null,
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
