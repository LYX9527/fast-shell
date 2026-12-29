import React, { useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { AlertTriangle, Loader2, Sparkles, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ApiCollectionModel, ApiHistoryEntry } from "../../types";
import { formatJsonLossless } from "../chrome/jsonLosslessFormatter";
import { WorkbenchDropdown } from "../common/WorkbenchControls";
import { buildCompactLineDiff } from "../terminal/terminalOutputEnhancer";
import { workbenchSplitContextStore } from "../workbench/envContextHelpers";
import type { ApiResponseData } from "./apiModels";

export const ApiResponseDiffAndAiModal: React.FC<{
  mode: "diff" | "ai" | null;
  currentResponse: ApiResponseData | null;
  history: ApiHistoryEntry[];
  onClose: () => void;
}> = ({ mode, currentResponse, history, onClose }) => {
  const { lang, t } = useI18n();
  const [baselineIdx, setBaselineIdx] = useState("1");
  const [aiReport, setAiReport] = useState<string>("");
  const [aiBusy, setAiBusy] = useState(false);

  useEffect(() => {
    if (mode !== "diff") return;
    if (history.length <= 1) {
      setBaselineIdx("0");
      return;
    }
    const prevWithRespIdx = history.findIndex(
      (h, idx) => idx >= 1 && typeof h.responseBody === "string"
    );
    if (prevWithRespIdx >= 0) {
      setBaselineIdx(String(prevWithRespIdx));
    } else {
      setBaselineIdx("1");
    }
  }, [mode, history]);

  useEffect(() => {
    if (mode !== "ai" || !currentResponse) return;
    setAiBusy(true);
    setAiReport("");
    const crossDigest =
      workbenchSplitContextStore.buildRedactedCrossStackDigest();
    void Backend.aiAssistantChat({
      systemPrompt:
        "You are a full-stack distributed systems SRE. Correlate the HTTP API response failure with open SSH terminal logs and database schemas across split panes, identify the root cause, and give concrete fix steps.",
      userPrompt: `API Status: ${currentResponse.status} (${currentResponse.elapsedMs} ms)\nResponse Body:\n${currentResponse.body.slice(
        0,
        2000
      )}\n\nCross-Stack Split Context:\n${crossDigest}`,
    })
      .then(setAiReport)
      .catch((e) => setAiReport(String(e)))
      .finally(() => setAiBusy(false));
  }, [mode, currentResponse]);

  const selectedEntry = history[Number(baselineIdx)] || null;
  const hasBaselineResponseBody =
    selectedEntry !== null && typeof selectedEntry.responseBody === "string";

  const diffRows = useMemo(() => {
    if (mode !== "diff" || !currentResponse || !hasBaselineResponseBody || !selectedEntry) {
      return [];
    }
    const rawPrev = selectedEntry.responseBody ?? "";
    const rawCurr = currentResponse.body ?? "";
    const prevFmt = formatJsonLossless(rawPrev);
    const currFmt = formatJsonLossless(rawCurr);
    const normalizedPrev = prevFmt.ok ? prevFmt.formatted : rawPrev;
    const normalizedCurr = currFmt.ok ? currFmt.formatted : rawCurr;
    return buildCompactLineDiff(normalizedPrev, normalizedCurr);
  }, [mode, currentResponse, hasBaselineResponseBody, selectedEntry]);

  if (!mode || !currentResponse) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 660, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 15 }}>
            {mode === "ai" ? t("api.aiCrossDiagBtn") : t("api.jsonDiffTab")}
          </strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        {mode === "diff" ? (
          <>
            {history.length > 0 ? (
              <>
                <WorkbenchDropdown
                  value={baselineIdx}
                  onChange={setBaselineIdx}
                  choices={history.slice(0, 20).map((h, i) => {
                    const st = h.responseStatus ?? h.status;
                    const noSnapTag =
                      typeof h.responseBody !== "string"
                        ? lang === "en"
                          ? " [no response snapshot]"
                          : " [无响应快照]"
                        : "";
                    return {
                      value: String(i),
                      label: `#${i + 1} · ${h.method} ${h.name} (${st} · ${h.elapsedMs} ms)${noSnapTag}`,
                    };
                  })}
                />
                {selectedEntry && (
                  <div
                    className="fs-mono"
                    style={{
                      display: "flex",
                      justifyContent: "space-between",
                      fontSize: 11,
                      color: "var(--fs-muted)",
                    }}
                  >
                    <span>
                      {lang === "en" ? "Baseline" : "历史基准"}: HTTP{" "}
                      {selectedEntry.responseStatus ?? selectedEntry.status}{" "}
                      {selectedEntry.responseStatusText || ""} ({selectedEntry.elapsedMs} ms)
                    </span>
                    <span>
                      {lang === "en" ? "Current" : "当前响应"}: HTTP{" "}
                      {currentResponse.status} {currentResponse.statusText || ""} (
                      {currentResponse.elapsedMs} ms)
                    </span>
                  </div>
                )}
              </>
            ) : null}

            {history.length === 0 ? (
              <div
                style={{
                  padding: 14,
                  borderRadius: 6,
                  background: "var(--fs-listing)",
                  color: "var(--fs-muted)",
                  fontSize: 12,
                }}
              >
                {lang === "en"
                  ? "No historical response snapshots recorded yet. Send a request first to establish a diff baseline."
                  : "暂无历史响应记录可供对比，请先发送请求建立基准快照。"}
              </div>
            ) : !hasBaselineResponseBody ? (
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                  padding: 12,
                  borderRadius: 6,
                  background: "var(--fs-listing)",
                  border: "1px solid var(--fs-warning)",
                  color: "var(--fs-warning)",
                  fontSize: 12,
                  lineHeight: 1.5,
                }}
              >
                <AlertTriangle size={15} style={{ flexShrink: 0 }} />
                <span>
                  {lang === "en"
                    ? "This legacy history entry does not contain a saved response body snapshot (only request metadata was stored). Re-send the request to record response snapshots for accurate diffing."
                    : "该旧历史记录未保存响应体快照（仅记录了请求配置）。请重新发送请求以记录真实响应快照后再做对比。"}
                </span>
              </div>
            ) : (
              <div
                className="fs-mono"
                style={{
                  maxHeight: 360,
                  overflow: "auto",
                  padding: 10,
                  borderRadius: 6,
                  background: "var(--fs-listing)",
                  fontSize: 11,
                }}
              >
                {diffRows.length === 0 ? (
                  <div style={{ color: "var(--fs-muted)" }}>
                    {lang === "en"
                      ? "Responses are identical."
                      : "两次响应正文完全一致，无差异。"}
                  </div>
                ) : (
                  diffRows.map((r, i) => (
                    <div
                      key={i}
                      style={{
                        whiteSpace: "pre-wrap",
                        wordBreak: "break-all",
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
                  ))
                )}
              </div>
            )}
          </>
        ) : (
          <div
            style={{
              minHeight: 180,
              maxHeight: 380,
              overflow: "auto",
              padding: 12,
              borderRadius: 6,
              background: "var(--fs-listing)",
              fontSize: 12,
              lineHeight: 1.55,
              whiteSpace: "pre-wrap",
            }}
          >
            {aiBusy ? (
              <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                <Loader2 size={14} className="fs-spin" />
                <span>{t("api.aiCrossDiagBtn")}…</span>
              </div>
            ) : (
              <>
                <Sparkles size={13} color="var(--fs-accent)" /> {aiReport}
              </>
            )}
          </div>
        )}
      </div>
    </div>,
    document.body
  );
};

export function mergeCollectionIncremental(
  existingCols: ApiCollectionModel[],
  incoming: ApiCollectionModel
): ApiCollectionModel[] {
  const idx = existingCols.findIndex(
    (c) => c.name.trim().toLowerCase() === incoming.name.trim().toLowerCase()
  );
  if (idx < 0) return [...existingCols, incoming];

  const mergeFolder = (
    oldCol: ApiCollectionModel,
    newCol: ApiCollectionModel
  ): ApiCollectionModel => {
    const mergedReqs = [...oldCol.requests];
    for (const nr of newCol.requests) {
      const sig = `${nr.method.toUpperCase()} ${nr.url.split("?")[0]}`;
      const hitIdx = mergedReqs.findIndex(
        (or) => `${or.method.toUpperCase()} ${or.url.split("?")[0]}` === sig
      );
      if (hitIdx >= 0) {
        mergedReqs[hitIdx] = {
          ...nr,
          id: mergedReqs[hitIdx].id,
          assertions:
            mergedReqs[hitIdx].assertions.length > 0
              ? mergedReqs[hitIdx].assertions
              : nr.assertions,
          extractions:
            mergedReqs[hitIdx].extractions.length > 0
              ? mergedReqs[hitIdx].extractions
              : nr.extractions,
        };
      } else {
        mergedReqs.push(nr);
      }
    }
    let nextFolders = [...oldCol.folders];
    for (const nf of newCol.folders) {
      nextFolders = mergeCollectionIncremental(nextFolders, nf);
    }
    return { ...oldCol, requests: mergedReqs, folders: nextFolders };
  };

  const copy = [...existingCols];
  copy[idx] = mergeFolder(copy[idx], incoming);
  return copy;
}
