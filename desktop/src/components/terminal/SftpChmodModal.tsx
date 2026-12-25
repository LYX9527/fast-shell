import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { Shield } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { SftpEntry } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";

/**
 * Normalizes SFTP mode string (e.g. "0755", "755", "100644", "drwxr-xr-x")
 * into a 3-digit octal string ("755") and symbolic rwx string ("rwxr-xr-x").
 */
export function parseSftpModeToOctal3(rawMode?: string): string | null {
  if (!rawMode) return null;
  const trimmed = rawMode.trim();
  if (!trimmed) return null;

  // Symbolic mode such as "-rw-r--r--" or "drwxr-xr-x" or "rwxr-xr-x"
  const symMatch = /^[dlcbps-]?([r-][w-][xsStT-]){3}$/.exec(trimmed);
  if (symMatch) {
    const nine = trimmed.length === 10 ? trimmed.slice(1) : trimmed;
    const digit = (slice: string) => {
      let d = 0;
      if (slice[0] === "r") d += 4;
      if (slice[1] === "w") d += 2;
      if ("xsSt".includes(slice[2])) d += 1;
      return d;
    };
    return `${digit(nine.slice(0, 3))}${digit(nine.slice(3, 6))}${digit(
      nine.slice(6, 9)
    )}`;
  }

  // Octal string such as "0755", "755", "0100644", or decimal representation of mode
  if (/^[0-7]{3,7}$/.test(trimmed)) {
    return trimmed.slice(-3);
  }
  return null;
}

export function octal3ToSymbolic(octal3: string): string {
  const mapDigit = (ch: string) => {
    const n = parseInt(ch, 8) || 0;
    return `${n & 4 ? "r" : "-"}${n & 2 ? "w" : "-"}${n & 1 ? "x" : "-"}`;
  };
  const padded = octal3.padStart(3, "0").slice(-3);
  return `${mapDigit(padded[0])}${mapDigit(padded[1])}${mapDigit(padded[2])}`;
}

export function formatSftpModeBadge(rawMode?: string): string {
  const oct = parseSftpModeToOctal3(rawMode);
  if (!oct) return "";
  return `${octal3ToSymbolic(oct)} (0${oct})`;
}

export const SftpChmodModal: React.FC<{
  sessionId?: number;
  entry: SftpEntry | null;
  onClose: () => void;
  onSaved: () => Promise<void>;
  onToast: (msg: string) => void;
}> = ({ sessionId, entry, onClose, onSaved, onToast }) => {
  const { t } = useI18n();
  const [octalText, setOctalText] = useState("0755");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    if (!entry) return;
    const parsed = parseSftpModeToOctal3(entry.mode);
    setOctalText(
      parsed ? `0${parsed}` : entry.kind === "dir" ? "0755" : "0644"
    );
    setErr(null);
  }, [entry]);

  if (!entry || !sessionId) return null;

  const clean3 = (() => {
    const digits = octalText.replace(/[^0-7]/g, "");
    if (!digits) return "000";
    return digits.padStart(3, "0").slice(-3);
  })();

  const digitAt = (groupIdx: 0 | 1 | 2): number =>
    parseInt(clean3[groupIdx] || "0", 8) || 0;

  const toggleBit = (groupIdx: 0 | 1 | 2, bitMask: 4 | 2 | 1) => {
    const d = [digitAt(0), digitAt(1), digitAt(2)];
    d[groupIdx] = d[groupIdx] ^ bitMask;
    setOctalText(`0${d[0]}${d[1]}${d[2]}`);
  };

  const handleApply = async () => {
    const normalized = `0${clean3}`;
    setBusy(true);
    setErr(null);
    try {
      await Backend.sftpChmod(sessionId, entry.path, normalized);
      onToast(t("sftp.chmodSuccess", `${octal3ToSymbolic(clean3)} (${normalized})`));
      await onSaved();
      onClose();
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const groups: { idx: 0 | 1 | 2; label: string }[] = [
    { idx: 0, label: t("sftp.owner") },
    { idx: 1, label: t("sftp.group") },
    { idx: 2, label: t("sftp.others") },
  ];

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 370 }}
      onClick={() => !busy && onClose()}
    >
      <div
        className="fs-modal"
        style={{ width: 420, padding: 16, gap: 12 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <Shield size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 15 }}>{t("sftp.chmodTitle")}</strong>
        </div>

        <div
          className="fs-mono"
          style={{
            fontSize: 11,
            color: "var(--fs-muted)",
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
          title={entry.path}
        >
          {entry.path}
        </div>

        {/* 3x3 Permission Grid */}
        <div
          style={{
            padding: 10,
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          {groups.map((g) => {
            const val = digitAt(g.idx);
            return (
              <div
                key={g.idx}
                style={{
                  display: "grid",
                  gridTemplateColumns: "120px 1fr 1fr 1fr",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 11.5,
                }}
              >
                <span style={{ fontWeight: 600 }}>{g.label}</span>
                <WorkbenchCheckbox
                  checked={(val & 4) !== 0}
                  onChange={() => toggleBit(g.idx, 4)}
                  label={t("sftp.permRead")}
                />
                <WorkbenchCheckbox
                  checked={(val & 2) !== 0}
                  onChange={() => toggleBit(g.idx, 2)}
                  label={t("sftp.permWrite")}
                />
                <WorkbenchCheckbox
                  checked={(val & 1) !== 0}
                  onChange={() => toggleBit(g.idx, 1)}
                  label={t("sftp.permExec")}
                />
              </div>
            );
          })}
        </div>

        {/* Bidirectional Octal Input + Symbolic Preview */}
        <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
          <span style={{ fontSize: 12, color: "var(--fs-muted)" }}>
            {t("sftp.octalLabel")}
          </span>
          <input
            className="fs-input fs-mono"
            style={{ width: 96 }}
            maxLength={4}
            value={octalText}
            onChange={(e) =>
              setOctalText(e.target.value.replace(/[^0-7]/g, ""))
            }
            onKeyDown={(e) => {
              if (e.key === "Enter") void handleApply();
            }}
          />
          <span className="fs-badge fs-badge-selected fs-mono">
            {`${octal3ToSymbolic(clean3)} (0${clean3})`}
          </span>
        </div>

        {err && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>
        )}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button
            type="button"
            className="fs-btn"
            disabled={busy}
            onClick={onClose}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy}
            onClick={() => void handleApply()}
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
