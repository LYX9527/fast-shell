import React, { useEffect, useMemo, useState } from "react";
import { RefreshCw, Save } from "lucide-react";
import { Backend } from "../../../api";
import { useI18n } from "../../../i18n";
import { SyntaxCodeEditor } from "../../chrome/SyntaxCodeEditor";
import { buildCompactLineDiff } from "../terminalOutputEnhancer";

export { HostSystemdManagerPanel } from "./HostSystemdManagerPanel";

const CRON_FIELD_RE =
  /^(?:[0-9*,/-]+|(?:JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC|SUN|MON|TUE|WED|THU|FRI|SAT)(?:[,-/][A-Z0-9*]+)*)$/i;

export function translateCronExpression(
  expr: string,
  lang: string
): string | null {
  const parts = expr.trim().split(/\s+/);
  if (parts.length < 5 || !parts.slice(0, 5).every((p) => CRON_FIELD_RE.test(p))) {
    return null;
  }
  const [min, hour, dom, mon, dow] = parts;
  const isEn = lang === "en";
  if (min === "*" && hour === "*" && dom === "*" && mon === "*" && dow === "*") {
    return isEn ? "Every minute" : "每分钟执行";
  }
  if (min.startsWith("*/") && hour === "*" && dom === "*") {
    const n = min.slice(2);
    return isEn ? `Every ${n} minutes` : `每 ${n} 分钟执行`;
  }
  if (/^\d+$/.test(min) && hour.startsWith("*/") && dom === "*") {
    return isEn
      ? `Every ${hour.slice(2)} hours at :${min.padStart(2, "0")}`
      : `每 ${hour.slice(2)} 小时（:${min.padStart(2, "0")} 分）`;
  }
  if (/^\d+$/.test(min) && /^\d+$/.test(hour) && dom === "*" && dow === "*") {
    const hhmm = `${hour.padStart(2, "0")}:${min.padStart(2, "0")}`;
    return isEn ? `Daily at ${hhmm}` : `每天 ${hhmm} 执行`;
  }
  if (/^\d+$/.test(min) && /^\d+$/.test(hour) && dow !== "*") {
    const hhmm = `${hour.padStart(2, "0")}:${min.padStart(2, "0")}`;
    return isEn
      ? `Weekly (DOW=${dow}) at ${hhmm}`
      : `每周 (${dow}) ${hhmm} 执行`;
  }
  return isEn ? `Cron (${min} ${hour} ${dom} ${mon} ${dow})` : `周期 (${min} ${hour} ${dom} ${mon} ${dow})`;
}

export const HostCrontabManagerPanel: React.FC<{
  sessionId: number;
  onToast: (msg: string) => void;
}> = ({ sessionId, onToast }) => {
  const { t, lang } = useI18n();
  const [original, setOriginal] = useState("");
  const [draft, setDraft] = useState("");
  const [showDiff, setShowDiff] = useState(false);
  const [busy, setBusy] = useState(false);

  const loadCron = async (isCancelled?: () => boolean) => {
    setBusy(true);
    try {
      const res = await Backend.sshCrontabOps({ sessionId, action: "get" });
      if (isCancelled?.()) return;
      setOriginal(res.content || "");
      setDraft(res.content || "");
      setShowDiff(false);
    } catch (e) {
      if (!isCancelled?.()) onToast(String(e));
    } finally {
      if (!isCancelled?.()) setBusy(false);
    }
  };

  useEffect(() => {
    let cancelled = false;
    void loadCron(() => cancelled);
    return () => {
      cancelled = true;
    };
  }, [sessionId]);

  const parsedEntries = useMemo(() => {
    return draft
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter((l) => l && !l.startsWith("#"))
      .map((line) => {
        const tokens = line.split(/\s+/);
        const expr = tokens.slice(0, 5).join(" ");
        const cmd = tokens.slice(5).join(" ");
        return {
          expr,
          cmd,
          human: translateCronExpression(expr, lang),
        };
      })
      .filter((x) => x.human);
  }, [draft, lang]);

  const diffRows = useMemo(
    () => (showDiff ? buildCompactLineDiff(original, draft) : []),
    [showDiff, original, draft]
  );

  const commitSave = async () => {
    setBusy(true);
    try {
      await Backend.sshCrontabOps({
        sessionId,
        action: "set",
        content: draft,
      });
      setOriginal(draft);
      setShowDiff(false);
      onToast("Crontab saved");
    } catch (e) {
      onToast(String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8, flex: 1, minHeight: 0 }}>
      <div style={{ display: "flex", justifyContent: "space-between", gap: 6 }}>
        <button
          type="button"
          className="fs-btn compact"
          disabled={busy}
          onClick={() => void loadCron()}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
        <div style={{ display: "flex", gap: 6 }}>
          {!showDiff ? (
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={busy || draft === original}
              onClick={() => setShowDiff(true)}
            >
              <Save size={11} />
              <span>{t("ops.cronSaveDiff")}</span>
            </button>
          ) : (
            <>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => setShowDiff(false)}
              >
                {t("common.back")}
              </button>
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                disabled={busy}
                onClick={() => void commitSave()}
              >
                {t("common.save")}
              </button>
            </>
          )}
        </div>
      </div>

      {showDiff ? (
        <div
          className="fs-mono"
          style={{
            flex: 1,
            overflow: "auto",
            padding: 10,
            borderRadius: 6,
            background: "var(--fs-listing)",
            fontSize: 11,
          }}
        >
          {diffRows.map((r, i) => (
            <div
              key={i}
              style={{
                color:
                  r.kind === "add"
                    ? "var(--fs-good)"
                    : r.kind === "del"
                    ? "var(--fs-error)"
                    : "var(--fs-muted)",
              }}
            >
              {r.text}
            </div>
          ))}
        </div>
      ) : (
        <>
          <SyntaxCodeEditor
            language="shell"
            value={draft}
            onChange={setDraft}
            style={{ flex: 1, minHeight: 170 }}
          />
          {parsedEntries.length > 0 && (
            <div
              style={{
                maxHeight: 145,
                overflowY: "auto",
                padding: 8,
                borderRadius: 6,
                background: "var(--fs-listing)",
                display: "flex",
                flexDirection: "column",
                gap: 4,
              }}
            >
              {parsedEntries.map((item, idx) => (
                <div
                  key={idx}
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    fontSize: 11,
                  }}
                >
                  <span className="fs-badge fs-badge-selected">
                    {item.human}
                  </span>
                  <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                    {item.expr}
                  </span>
                  <span
                    className="fs-mono"
                    style={{
                      flex: 1,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {item.cmd}
                  </span>
                </div>
              ))}
            </div>
          )}
        </>
      )}
    </div>
  );
};
