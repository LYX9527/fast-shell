import React, { useMemo, useRef, useState } from "react";
import { Check, CheckCircle2, Play, Square, X, XCircle } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ApiLibraryState } from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import {
  ApiSheetFrame,
  collectCollectionRequests,
  executeApiRequest,
  findCollectionById,
  flattenCollectionChoices,
} from "./apiModels";

export interface ApiCollectionRunnerModalProps {
  open: boolean;
  initialCollectionId?: string | null;
  initialEnvironmentId?: string | null;
  library: ApiLibraryState;
  onClose: () => void;
  onApplyExtractedVars: (envId: string | null, vars: Record<string, string>) => void;
}

interface RunnerStepResult {
  id: string;
  name: string;
  method: string;
  url: string;
  status: number;
  elapsedMs: number;
  passed: boolean;
  error?: string;
  verdicts: { label: string; passed: boolean }[];
  extractedKeys: string[];
}

export const ApiCollectionRunnerModal: React.FC<
  ApiCollectionRunnerModalProps
> = ({
  open,
  initialCollectionId,
  initialEnvironmentId,
  library,
  onClose,
  onApplyExtractedVars,
}) => {
  const { t } = useI18n();
  const [collectionId, setCollectionId] = useState<string>(
    initialCollectionId || library.collections[0]?.id || ""
  );
  const [environmentId, setEnvironmentId] = useState<string>(
    initialEnvironmentId || ""
  );
  const [stopOnFailure, setStopOnFailure] = useState(false);
  const [running, setRunning] = useState(false);
  const [rows, setRows] = useState<RunnerStepResult[]>([]);
  const cancelRef = useRef<{ cancelled: boolean; inflightId: string | null }>({
    cancelled: false,
    inflightId: null,
  });

  const collectionChoices = useMemo(
    () => flattenCollectionChoices(library.collections),
    [library.collections]
  );

  const selectedCollection = useMemo(
    () =>
      findCollectionById(library.collections, collectionId) ||
      library.collections[0] ||
      null,
    [library.collections, collectionId]
  );

  const requestsToRun = useMemo(
    () =>
      selectedCollection ? collectCollectionRequests(selectedCollection) : [],
    [selectedCollection]
  );

  if (!open) return null;

  const startRun = async () => {
    if (!selectedCollection || requestsToRun.length === 0) return;
    cancelRef.current = { cancelled: false, inflightId: null };
    setRunning(true);
    setRows([]);

    const activeEnv =
      library.environments.find((e) => e.id === environmentId) || null;
    const runtimeVars: Record<string, string> = {};

    for (const req of requestsToRun) {
      if (cancelRef.current.cancelled) break;
      const reqId = `run-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
      cancelRef.current.inflightId = reqId;
      try {
        const { response, finalUrl } = await executeApiRequest(req, activeEnv, t, {
          requestId: reqId,
          collections: library.collections,
          fallbackCollectionId: selectedCollection.id,
          extraVars: runtimeVars,
        });
        Object.assign(runtimeVars, response.extractedVars);
        const allAssertionsPass = response.verdicts.every((v) => v.passed);
        const statusOk =
          response.verdicts.length > 0
            ? allAssertionsPass
            : response.status >= 200 && response.status < 400;
        const step: RunnerStepResult = {
          id: `${req.id}-${Date.now()}`,
          name: req.name || finalUrl,
          method: req.bodyKind === "graphql" ? "POST" : req.method,
          url: finalUrl,
          status: response.status,
          elapsedMs: response.elapsedMs,
          passed: statusOk,
          verdicts: response.verdicts,
          extractedKeys: Object.keys(response.extractedVars),
        };
        setRows((prev) => [...prev, step]);
        if (!statusOk && stopOnFailure) {
          break;
        }
      } catch (err) {
        if (cancelRef.current.cancelled) break;
        setRows((prev) => [
          ...prev,
          {
            id: `${req.id}-${Date.now()}`,
            name: req.name || req.url,
            method: req.method,
            url: req.url,
            status: 0,
            elapsedMs: 0,
            passed: false,
            error: String(err),
            verdicts: [],
            extractedKeys: [],
          },
        ]);
        if (stopOnFailure) break;
      }
    }

    if (Object.keys(runtimeVars).length > 0) {
      onApplyExtractedVars(environmentId || null, runtimeVars);
    }
    cancelRef.current.inflightId = null;
    setRunning(false);
  };

  const stopRun = () => {
    cancelRef.current.cancelled = true;
    if (cancelRef.current.inflightId) {
      void Backend.apiCancelRequest(cancelRef.current.inflightId);
    }
    setRunning(false);
  };

  const passedCount = rows.filter((r) => r.passed).length;
  const totalElapsed = rows.reduce((acc, r) => acc + r.elapsedMs, 0);

  return (
    <ApiSheetFrame
      title={t("集合运行结果")}
      note={t(
        "顺序执行；提取值在本次运行内自动传递给后续请求，并同步至当前运行环境。"
      )}
      width={560}
      onClose={() => {
        if (!running) onClose();
      }}
      actions={
        <>
          {running ? (
            <button className="fs-btn fs-btn-danger" onClick={stopRun}>
              <Square size={11} /> {t("停止运行")}
            </button>
          ) : (
            <button
              className="fs-btn fs-btn-primary"
              disabled={requestsToRun.length === 0}
              onClick={() => void startRun()}
            >
              <Play size={11} /> {t("开始运行")} ({requestsToRun.length})
            </button>
          )}
          <button className="fs-btn" disabled={running} onClick={onClose}>
            {t("common.close")}
          </button>
        </>
      }
    >
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "1fr 1fr",
          gap: 8,
        }}
      >
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("集合")}
          </span>
          <WorkbenchDropdown
            ariaLabel={t("集合")}
            disabled={running}
            value={collectionId}
            onChange={setCollectionId}
            choices={collectionChoices}
          />
        </div>
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("请求环境")}
          </span>
          <WorkbenchDropdown
            ariaLabel={t("请求环境")}
            disabled={running}
            value={environmentId}
            onChange={setEnvironmentId}
            choices={[
              { value: "", label: t("无环境") },
              ...library.environments.map((e) => ({
                value: e.id,
                label: e.name,
              })),
            ]}
          />
        </div>
      </div>

      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
        }}
      >
        <WorkbenchCheckbox
          checked={stopOnFailure}
          disabled={running}
          onChange={setStopOnFailure}
          label={t("遇到失败时停止")}
        />
        {rows.length > 0 && (
          <span className="fs-mono" style={{ fontSize: 11.5 }}>
            <span style={{ color: "var(--fs-good)", fontWeight: 600 }}>
              {t("通过")} {passedCount}
            </span>{" "}
            / {rows.length} · {totalElapsed} ms
          </span>
        )}
      </div>

      {running && <div className="fs-activity-line" />}

      <div
        style={{
          height: 242,
          overflowY: "auto",
          padding: 8,
          borderRadius: 5,
          border: "1px solid var(--fs-track)",
          background: "var(--fs-listing)",
          display: "flex",
          flexDirection: "column",
          gap: 7,
        }}
      >
        {rows.length === 0 ? (
          <div style={{ color: "var(--fs-muted)", fontSize: 11.5 }}>
            {requestsToRun.length === 0
              ? t("所选集合中没有已保存请求。")
              : t("点击「开始运行」按顺序执行集合中的请求并校验断言。")}
          </div>
        ) : (
          rows.map((row) => (
            <div
              key={row.id}
              style={{
                padding: "6px 8px",
                borderRadius: 4,
                background: "var(--fs-surface)",
                border: "1px solid var(--fs-track)",
                display: "flex",
                flexDirection: "column",
                gap: 4,
              }}
            >
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  fontSize: 12,
                }}
              >
                {row.passed ? (
                  <CheckCircle2 size={13} color="var(--fs-good)" />
                ) : (
                  <XCircle size={13} color="var(--fs-error)" />
                )}
                <span
                  className="fs-mono"
                  style={{ color: "var(--fs-accent)", fontWeight: 600 }}
                >
                  {row.method}
                </span>
                <strong
                  style={{
                    flex: 1,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {row.name}
                </strong>
                <span
                  className="fs-mono"
                  style={{ fontSize: 11, color: "var(--fs-muted)" }}
                >
                  {row.status ? `HTTP ${row.status} · ${row.elapsedMs} ms` : "ERR"}
                </span>
              </div>

              {row.error && (
                <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
                  {row.error}
                </div>
              )}

              {row.verdicts.map((v, vi) => (
                <div
                  key={vi}
                  style={{
                    fontSize: 11,
                    paddingLeft: 18,
                    display: "flex",
                    alignItems: "center",
                    gap: 5,
                    color: v.passed ? "var(--fs-good)" : "var(--fs-error)",
                  }}
                >
                  {v.passed ? <Check size={12} /> : <X size={12} />}
                  <span>{v.label}</span>
                </div>
              ))}

              {row.extractedKeys.length > 0 && (
                <div
                  className="fs-mono"
                  style={{
                    fontSize: 10.5,
                    paddingLeft: 18,
                    color: "var(--fs-muted)",
                  }}
                >
                  {t("已验证提取")}：{row.extractedKeys.join(", ")}
                </div>
              )}
            </div>
          ))
        )}
      </div>
    </ApiSheetFrame>
  );
};
