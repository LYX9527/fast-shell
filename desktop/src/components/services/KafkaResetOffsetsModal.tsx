import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { RotateCcw } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import {
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import type { KafkaGroupDetail, KafkaTopicItem } from "./ServicePageHeader";

export const KafkaResetOffsetsModal: React.FC<{
  open: boolean;
  profile: ConnectionProfile;
  groupId: string;
  groupDetail: KafkaGroupDetail | null;
  topics: KafkaTopicItem[];
  isProd?: boolean;
  onClose: () => void;
  onCompleted: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  profile,
  groupId,
  groupDetail,
  topics,
  isProd = false,
  onClose,
  onCompleted,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const groupTopics = Array.from(
    new Set((groupDetail?.offsets || []).map((o) => o[0]).filter(Boolean))
  );
  const topicChoices = (
    groupTopics.length > 0 ? groupTopics : topics.map((tp) => tp.name)
  ).map((name) => ({ value: name, label: name }));

  const [topic, setTopic] = useState(topicChoices[0]?.value || "");
  const [mode, setMode] = useState<
    "earliest" | "latest" | "offset" | "timestamp"
  >("latest");
  const [selectedPartitions, setSelectedPartitions] = useState<number[]>([]);
  const [valueInput, setValueInput] = useState("0");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const availablePartitions = Array.from(
    new Set(
      (groupDetail?.offsets || [])
        .filter((o) => o[0] === topic)
        .map((o) => Number(o[1]))
    )
  ).sort((a, b) => a - b);

  useEffect(() => {
    if (open) {
      const initialTopic = topicChoices[0]?.value || "";
      setTopic(initialTopic);
      setErr(null);
    }
  }, [open, groupId]);

  useEffect(() => {
    const parts = Array.from(
      new Set(
        (groupDetail?.offsets || [])
          .filter((o) => o[0] === topic)
          .map((o) => Number(o[1]))
      )
    );
    setSelectedPartitions(parts.length > 0 ? parts : [0]);
  }, [topic, groupDetail]);

  if (!open) return null;

  const handleReset = async () => {
    if (!topic || selectedPartitions.length === 0 || busy) return;
    setBusy(true);
    setErr(null);
    try {
      const numVal =
        mode === "offset" || mode === "timestamp"
          ? Number(valueInput) || 0
          : undefined;
      await Backend.kafkaResetGroupOffsets({
        profile,
        groupId,
        topic,
        partitions: selectedPartitions,
        mode,
        value: numVal,
      });
      onStatusMessage(t("kafka.offsetsResetToast", groupId));
      await onCompleted();
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={() => !busy && onClose()}>
      <div
        className="fs-modal"
        style={{ width: 480, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <RotateCcw size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 14.5 }}>
            {`${t("kafka.resetOffsetsTitle")} · ${groupId}`}
          </strong>
        </div>

        {isProd && (
          <div style={{ fontSize: 11, color: "var(--fs-error)", fontWeight: 600 }}>
            [PROD] {t("env.prodWriteConfirmDesc", `Reset Offsets (${groupId})`)}
          </div>
        )}

        <WorkbenchDropdown
          value={topic}
          onChange={setTopic}
          choices={topicChoices}
        />

        <WorkbenchSegmented
          value={mode}
          onChange={setMode}
          options={[
            { value: "earliest", label: "Earliest" },
            { value: "latest", label: "Latest" },
            { value: "offset", label: "Offset" },
            { value: "timestamp", label: "Timestamp" },
          ]}
        />

        {(mode === "offset" || mode === "timestamp") && (
          <input
            className="fs-input fs-mono"
            placeholder={
              mode === "offset"
                ? t("kafka.resetModeOffset")
                : t("kafka.resetModeTimestamp")
            }
            value={valueInput}
            onChange={(e) => setValueInput(e.target.value)}
          />
        )}

        {availablePartitions.length > 0 && (
          <div
            style={{
              display: "flex",
              flexWrap: "wrap",
              gap: 10,
              padding: 8,
              borderRadius: 6,
              background: "var(--fs-listing)",
            }}
          >
            {availablePartitions.map((p) => (
              <WorkbenchCheckbox
                key={p}
                checked={selectedPartitions.includes(p)}
                onChange={(chk) =>
                  setSelectedPartitions((prev) =>
                    chk ? [...prev, p] : prev.filter((x) => x !== p)
                  )
                }
                label={`P${p}`}
              />
            ))}
          </div>
        )}

        {err && <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" disabled={busy} onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-danger"
            disabled={!topic || selectedPartitions.length === 0 || busy}
            onClick={() => void handleReset()}
          >
            {isProd ? t("env.confirmExecuteProd") : t("kafka.resetOffsetsBtn")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
