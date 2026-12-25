import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { Layers, Plus, SlidersHorizontal, Trash2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import type { KafkaTopicConfigItem } from "./ServicePageHeader";

export { KafkaResetOffsetsModal } from "./KafkaResetOffsetsModal";

export const KafkaExpandPartitionsModal: React.FC<{
  open: boolean;
  profile: ConnectionProfile;
  topic: string;
  currentCount: number;
  isProd?: boolean;
  onClose: () => void;
  onCompleted: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  profile,
  topic,
  currentCount,
  isProd = false,
  onClose,
  onCompleted,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [totalText, setTotalText] = useState(String(currentCount + 1));
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      setTotalText(String(Math.max(1, currentCount + 1)));
      setErr(null);
    }
  }, [open, currentCount]);

  if (!open) return null;

  const parsedTotal = Number(totalText);
  const valid =
    Number.isInteger(parsedTotal) && parsedTotal > Math.max(0, currentCount);

  const handleSubmit = async () => {
    if (!valid || busy) return;
    setBusy(true);
    setErr(null);
    try {
      await Backend.kafkaCreatePartitions(profile, topic, parsedTotal);
      onStatusMessage(`${topic} → ${parsedTotal}`);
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
        style={{ width: 420, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Layers size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 14.5 }}>
            {t("kafka.expandPartitionsTitle")}
          </strong>
        </div>

        <div className="fs-mono" style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {`${topic} (${currentCount} → ?)`}
        </div>

        {isProd && (
          <div style={{ fontSize: 11, color: "var(--fs-error)", fontWeight: 600 }}>
            [PROD] {t("env.prodWriteConfirmTitle")}
          </div>
        )}

        <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
          <span style={{ fontSize: 11.5 }}>{t("kafka.totalPartitionsLabel")}</span>
          <input
            autoFocus
            className="fs-input fs-mono"
            value={totalText}
            onChange={(e) => setTotalText(e.target.value)}
          />
        </div>

        {err && <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" disabled={busy} onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className={`fs-btn ${isProd ? "fs-btn-danger" : "fs-btn-primary"}`}
            disabled={!valid || busy}
            onClick={() => void handleSubmit()}
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const KafkaAlterConfigsModal: React.FC<{
  open: boolean;
  profile: ConnectionProfile;
  topic: string;
  existingConfigs: KafkaTopicConfigItem[];
  isProd?: boolean;
  onClose: () => void;
  onCompleted: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  profile,
  topic,
  existingConfigs,
  isProd = false,
  onClose,
  onCompleted,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [rows, setRows] = useState<{ key: string; value: string }[]>([]);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    const editable = existingConfigs
      .filter((c) => !c.sensitive)
      .slice(0, 12)
      .map((c) => ({ key: c.name, value: c.value }));
    setRows(
      editable.length > 0
        ? editable
        : [
            { key: "retention.ms", value: "604800000" },
            { key: "cleanup.policy", value: "delete" },
          ]
    );
    setErr(null);
  }, [open, existingConfigs]);

  if (!open) return null;

  const handleSave = async () => {
    const map: Record<string, string> = {};
    for (const r of rows) {
      if (r.key.trim()) map[r.key.trim()] = r.value;
    }
    if (Object.keys(map).length === 0 || busy) return;
    setBusy(true);
    setErr(null);
    try {
      await Backend.kafkaAlterTopicConfigs(profile, topic, map);
      onStatusMessage(t("common.done"));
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
        style={{ width: 520, padding: 16, gap: 11 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <SlidersHorizontal size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 14.5 }}>
            {`${t("kafka.alterConfigsTitle")} · ${topic}`}
          </strong>
        </div>

        {isProd && (
          <div style={{ fontSize: 11, color: "var(--fs-error)", fontWeight: 600 }}>
            [PROD] {t("env.prodWriteConfirmTitle")}
          </div>
        )}

        <div
          style={{
            maxHeight: 280,
            overflowY: "auto",
            display: "flex",
            flexDirection: "column",
            gap: 6,
            padding: 6,
            borderRadius: 6,
            background: "var(--fs-listing)",
          }}
        >
          {rows.map((r, idx) => (
            <div
              key={idx}
              style={{
                display: "grid",
                gridTemplateColumns: "1fr 1fr 28px",
                gap: 6,
                alignItems: "center",
              }}
            >
              <input
                className="fs-input fs-mono"
                placeholder="config.key"
                value={r.key}
                onChange={(e) =>
                  setRows((prev) =>
                    prev.map((x, i) =>
                      i === idx ? { ...x, key: e.target.value } : x
                    )
                  )
                }
              />
              <input
                className="fs-input fs-mono"
                placeholder="value"
                value={r.value}
                onChange={(e) =>
                  setRows((prev) =>
                    prev.map((x, i) =>
                      i === idx ? { ...x, value: e.target.value } : x
                    )
                  )
                }
              />
              <button
                type="button"
                className="fs-btn-icon sm"
                onClick={() =>
                  setRows((prev) => prev.filter((_, i) => i !== idx))
                }
              >
                <Trash2 size={11} />
              </button>
            </div>
          ))}
        </div>

        <div>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => setRows((prev) => [...prev, { key: "", value: "" }])}
          >
            <Plus size={11} />
            <span>{t("common.add")}</span>
          </button>
        </div>

        {err && <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" disabled={busy} onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className={`fs-btn ${isProd ? "fs-btn-danger" : "fs-btn-primary"}`}
            disabled={busy}
            onClick={() => void handleSave()}
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
