import React, { useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { Loader2, Sparkles, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ApiCollectionModel, ApiHistoryEntry } from "../../types";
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
  const { t } = useI18n();
  const [baselineIdx, setBaselineIdx] = useState("1");
  const [aiReport, setAiReport] = useState<string>("");
  const [aiBusy, setAiBusy] = useState(false);

  React.useEffect(() => {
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

  const diffRows = useMemo(() => {
    if (mode !== "diff" || !currentResponse) return [];
    const snap = history[Number(baselineIdx)]?.snapshot;
    const prevBody = snap?.body || "";
    return buildCompactLineDiff(prevBody, currentResponse.body);
  }, [mode, currentResponse, history, baselineIdx]);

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
            {history.length > 0 && (
              <WorkbenchDropdown
                value={baselineIdx}
                onChange={setBaselineIdx}
                choices={history.slice(0, 15).map((h, i) => ({
                  value: String(i),
                  label: `#${i + 1} · ${h.method} ${h.name} (${h.status})`,
                }))}
              />
            )}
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
