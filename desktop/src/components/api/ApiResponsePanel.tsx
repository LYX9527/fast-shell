import React, { useEffect, useMemo, useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  AlertTriangle,
  Check,
  CheckCircle2,
  ChevronsDownUp,
  Copy,
  Database,
  FileArchive,
  GitCompare,
  Pin,
  Sparkles,
  XCircle,
  Zap,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { mountApiResponseToFederatedSql } from "../filesql/federatedSqlBus";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  type SyntaxLanguage,
  WorkbenchDropdown,
  WorkbenchFloatingContextMenu,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { publishActiveApiRequestId } from "../logstream/logLineParser";
import {
  inferJsonFieldHintFromText,
  SmartEntityLensFloatingItems,
} from "../workbench/smartEntityLens";
import { ApiJsonOutlineTree } from "./ApiJsonOutlineTree";
import type { ApiResponseData, ApiResponseTab } from "./apiModels";

interface ParsedCookieRow {
  name: string;
  value: string;
  domain: string;
  path: string;
  httpOnly: boolean;
  secure: boolean;
  sameSite: string;
}

function parseSetCookieHeader(raw: string): ParsedCookieRow {
  const segments = raw
    .split(";")
    .map((s) => s.trim())
    .filter(Boolean);
  const first = segments[0] || "";
  const eqIdx = first.indexOf("=");
  const name = eqIdx >= 0 ? first.slice(0, eqIdx).trim() : first;
  const value = eqIdx >= 0 ? first.slice(eqIdx + 1).trim() : "";
  let domain = "—";
  let path = "/";
  let httpOnly = false;
  let secure = false;
  let sameSite = "—";

  for (const attr of segments.slice(1)) {
    const aEq = attr.indexOf("=");
    const ak = (aEq >= 0 ? attr.slice(0, aEq) : attr).trim().toLowerCase();
    const av = aEq >= 0 ? attr.slice(aEq + 1).trim() : "";
    if (ak === "domain" && av) domain = av;
    else if (ak === "path" && av) path = av;
    else if (ak === "httponly") httpOnly = true;
    else if (ak === "secure") secure = true;
    else if (ak === "samesite" && av) sameSite = av;
  }

  return { name, value, domain, path, httpOnly, secure, sameSite };
}

export const ApiResponsePanel: React.FC<{
  running: boolean;
  notice: string | null;
  response: ApiResponseData | null;
  ctxMenu: { x: number; y: number; text: string } | null;
  onSetCtxMenu: React.Dispatch<
    React.SetStateAction<{ x: number; y: number; text: string } | null>
  >;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
  onOpenDiff?: () => void;
  onOpenAiDiag?: () => void;
  onOpenNetDiag?: () => void;
  onPinIncident?: () => void;
  onToast: (msg: string) => void;
}> = ({
  running,
  notice,
  response,
  ctxMenu,
  onSetCtxMenu,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onOpenDiff,
  onOpenAiDiag,
  onOpenNetDiag,
  onPinIncident,
  onToast,
}) => {
  const { lang, t } = useI18n();
  const [responseTab, setResponseTab] = useState<ApiResponseTab>("body");
  const [previewStyle, setPreviewStyle] = useState<
    "formatted" | "raw" | "tree"
  >("formatted");
  const [responseSearch, setResponseSearch] = useState("");
  const [foldCmd, setFoldCmd] = useState<{
    action: "collapseAll" | "expandAll";
    seq: number;
  } | null>(null);
  const [showWaterfall, setShowWaterfall] = useState(false);

  // Auto-broadcast X-Request-Id / Trace-Id to Live Log Stream tabs for instant cross-pane correlation!
  useEffect(() => {
    if (!response) return;
    const hit = response.headers.find(([k]) =>
      /^(x-request-id|x-trace-id|trace-id|x-correlation-id|request-id)$/i.test(
        k.trim()
      )
    );
    if (hit && hit[1]?.trim()) {
      publishActiveApiRequestId(hit[1].trim());
    }
  }, [response]);

  const [asyncFormatted, setAsyncFormatted] = useState<{
    source: string;
    formatted: string | null;
    pending: boolean;
  }>({ source: "", formatted: null, pending: false });

  const isLargeResponse = Boolean(
    response && !response.isBinary && response.body.length > 256 * 1024
  );

  const syncLosslessJson = useMemo(() => {
    if (!response || response.isBinary || !response.body.trim()) return null;
    if (response.body.length > 256 * 1024) return null;
    const res = formatJsonLossless(response.body);
    return res.ok ? res.formatted : null;
  }, [response]);

  useEffect(() => {
    if (!response || response.isBinary || !response.body.trim()) {
      setAsyncFormatted({ source: "", formatted: null, pending: false });
      return;
    }
    const raw = response.body;
    if (raw.length <= 256 * 1024) {
      setAsyncFormatted({ source: raw, formatted: null, pending: false });
      return;
    }
    setAsyncFormatted({ source: raw, formatted: null, pending: true });
    let cancelled = false;
    const timer = window.setTimeout(() => {
      if (cancelled) return;
      const res = formatJsonLossless(raw);
      if (!cancelled) {
        setAsyncFormatted({
          source: raw,
          formatted: res.ok ? res.formatted : null,
          pending: false,
        });
      }
    }, 0);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [response]);

  const formattingPending =
    isLargeResponse &&
    (asyncFormatted.pending || asyncFormatted.source !== response?.body);

  const losslessJson = isLargeResponse
    ? asyncFormatted.source === response?.body
      ? asyncFormatted.formatted
      : null
    : syncLosslessJson;

  const detectedSyntax = useMemo<SyntaxLanguage>(() => {
    if (!response || response.isBinary) return "plain";
    if (losslessJson !== null) return "json";
    const ct =
      response.headers
        .find(([k]) => k.toLowerCase() === "content-type")?.[1]
        .toLowerCase() || "";
    const trimmed = response.body.trimStart();
    if (
      trimmed.startsWith("<") ||
      ct.includes("xml") ||
      ct.includes("html") ||
      ct.includes("svg")
    ) {
      return "xml";
    }
    return "plain";
  }, [response, losslessJson]);

  const effectivePreviewStyle =
    previewStyle === "tree" && losslessJson === null
      ? "formatted"
      : previewStyle;

  const displayedText = useMemo(() => {
    if (!response) return "";
    // CRITICAL: "raw" returns the exact untouched wire `response.body` without re-serializing!
    const base =
      effectivePreviewStyle === "formatted" && losslessJson !== null
        ? losslessJson
        : response.body;
    if (!responseSearch.trim()) return base;
    const term = responseSearch.trim().toLowerCase();
    return base
      .split("\n")
      .filter((l) => l.toLowerCase().includes(term))
      .join("\n");
  }, [response, effectivePreviewStyle, losslessJson, responseSearch]);

  const parsedCookies = useMemo(() => {
    if (!response) return [];
    return response.headers
      .filter(([k]) => k.toLowerCase() === "set-cookie")
      .map(([, v]) => parseSetCookieHeader(v));
  }, [response]);

  const extractedEntries = useMemo(
    () => (response ? Object.entries(response.extractedVars || {}) : []),
    [response]
  );

  return (
    <>
      {/* Response Editor (`APIWorkbench.swift:346-448`) */}
      <div
        style={{
          flex: 1,
          minHeight: 110,
          display: "flex",
          flexDirection: "column",
          background: "var(--fs-listing)",
          overflow: "hidden",
        }}
      >
        <div
          style={{
            height: 27,
            minHeight: 27,
            padding: "0 9px",
            display: "flex",
            alignItems: "center",
            gap: 8,
          }}
        >
          <strong style={{ fontSize: 12 }}>{t("响应")}</strong>
          <div style={{ flex: 1 }} />
          {response && (
            <>
              {onOpenNetDiag &&
                !notice &&
                response.status >= 502 &&
                response.status <= 504 && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{ height: 22 }}
                    onClick={onOpenNetDiag}
                  >
                    <Zap size={11} />
                    <span>
                      {lang === "en" ? "Network Diagnose" : "网络诊断"}
                    </span>
                  </button>
                )}
              {(response.status >= 400 ||
                response.verdicts.some((v) => !v.passed)) &&
                onOpenAiDiag && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{
                      height: 22,
                      color: "var(--fs-accent)",
                      borderColor: "var(--fs-accent)",
                    }}
                    onClick={onOpenAiDiag}
                  >
                    <Sparkles size={11} />
                    <span>{t("api.aiCrossDiagBtn")}</span>
                  </button>
                )}
              {onOpenDiff && (
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 22 }}
                  onClick={onOpenDiff}
                >
                  <GitCompare size={11} />
                  <span>{t("api.jsonDiffTab")}</span>
                </button>
              )}
              {!response.isBinary && Boolean(response.body.trim()) && (
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 22 }}
                  title={t("将当前 API JSON 响应挂载至内嵌 DuckDB 联邦分析会话 (api_*)")}
                  onClick={() =>
                    void mountApiResponseToFederatedSql({
                      name: "response",
                      jsonBody: response.body,
                      displaySource: `API HTTP ${response.status}`,
                      onToast,
                    }).catch((e) => onToast(String(e)))
                  }
                >
                  <Database size={11} />
                  <span>{t("挂载至联邦 SQL (DuckDB)")}</span>
                </button>
              )}
              {onPinIncident && (
                <button
                  type="button"
                  className="fs-btn compact"
                  style={{ height: 22 }}
                  onClick={onPinIncident}
                  title={t("inc.pinBtn")}
                >
                  <Pin size={11} />
                  <span>{t("inc.pinBtn")}</span>
                </button>
              )}
              <span
                style={{
                  color:
                    response.status >= 400
                      ? "var(--fs-error)"
                      : "var(--fs-good)",
                  fontWeight: 600,
                }}
              >
                ●{" "}
                {response.statusText?.startsWith(String(response.status))
                  ? response.statusText
                  : `${response.status} ${response.statusText}`}
              </span>
              <span
                className="fs-mono"
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  position: "relative",
                  cursor: response.timing ? "pointer" : "default",
                }}
                onMouseEnter={() => setShowWaterfall(true)}
                onMouseLeave={() => setShowWaterfall(false)}
              >
                {response.elapsedMs} ms ·{" "}
                {response.sizeBytes >= 1024 * 1024
                  ? `${(response.sizeBytes / (1024 * 1024)).toFixed(2)} MB`
                  : response.sizeBytes >= 1024
                  ? `${(response.sizeBytes / 1024).toFixed(1)} KB`
                  : `${response.sizeBytes} B`}

                {showWaterfall && response.timing && (
                  <div
                    style={{
                      position: "absolute",
                      top: 22,
                      right: 0,
                      width: 248,
                      padding: 10,
                      borderRadius: 6,
                      background: "var(--fs-popup)",
                      border: "1px solid var(--fs-edge)",
                      boxShadow: "var(--fs-shadow)",
                      zIndex: 180,
                      display: "flex",
                      flexDirection: "column",
                      gap: 6,
                      color: "var(--fs-ink)",
                    }}
                  >
                    <strong style={{ fontSize: 11.5 }}>
                      {t("api.timingWaterfall")}
                    </strong>
                    {(
                      [
                        {
                          label: t("api.timingConnect"),
                          ms: response.timing.connectMs,
                          color: "#38bdf8",
                        },
                        {
                          label: t("api.timingTtfb"),
                          ms: response.timing.ttfbMs,
                          color: "#f59e0b",
                        },
                        {
                          label: t("api.timingDownload"),
                          ms: response.timing.downloadMs,
                          color: "#10b981",
                        },
                      ] as const
                    ).map((ph) => {
                      const total = Math.max(
                        1,
                        response.timing?.totalMs || response.elapsedMs
                      );
                      const pct = Math.min(
                        100,
                        Math.max(3, Math.round((ph.ms / total) * 100))
                      );
                      return (
                        <div
                          key={ph.label}
                          style={{
                            display: "flex",
                            flexDirection: "column",
                            gap: 2,
                          }}
                        >
                          <div
                            style={{
                              display: "flex",
                              justifyContent: "space-between",
                              fontSize: 10.5,
                            }}
                          >
                            <span style={{ color: "var(--fs-muted)" }}>
                              {ph.label}
                            </span>
                            <span>{`${ph.ms} ms`}</span>
                          </div>
                          <div
                            style={{
                              height: 4,
                              borderRadius: 2,
                              background: "var(--fs-track)",
                              overflow: "hidden",
                            }}
                          >
                            <div
                              style={{
                                width: `${pct}%`,
                                height: "100%",
                                background: ph.color,
                              }}
                            />
                          </div>
                        </div>
                      );
                    })}
                    <div
                      style={{
                        display: "flex",
                        justifyContent: "space-between",
                        paddingTop: 4,
                        borderTop: "1px solid var(--fs-track)",
                        fontSize: 11,
                        fontWeight: 600,
                      }}
                    >
                      <span>{t("api.timingTotal")}</span>
                      <span>
                        {`${response.timing.totalMs || response.elapsedMs} ms`}
                      </span>
                    </div>
                  </div>
                )}
              </span>
            </>
          )}
        </div>

        {running && <div className="fs-activity-line" />}

        {notice && (
          <div
            style={{
              padding: "4px 9px",
              color: "var(--fs-warning)",
              fontSize: 11.5,
              display: "flex",
              alignItems: "center",
              gap: 8,
            }}
          >
            <span style={{ flex: 1, wordBreak: "break-word" }}>{notice}</span>
            {onOpenNetDiag && (
              <button
                type="button"
                className="fs-btn compact"
                style={{ flexShrink: 0, height: 22 }}
                onClick={onOpenNetDiag}
              >
                <Zap size={11} />
                <span>{lang === "en" ? "Network Diagnose" : "网络诊断"}</span>
              </button>
            )}
          </div>
        )}

        {response ? (
          <>
            <div
              style={{
                display: "flex",
                gap: 2,
                padding: "3px 7px",
                background: "var(--fs-surface)",
                borderTop: "1px solid var(--fs-track)",
                borderBottom: "1px solid var(--fs-track)",
              }}
            >
              {(
                [
                  { id: "body", label: t("正文") },
                  {
                    id: "headers",
                    label: `${t("响应头")} (${response.headers.length})`,
                  },
                  {
                    id: "cookies",
                    label:
                      parsedCookies.length > 0
                        ? `Cookie (${parsedCookies.length})`
                        : "Cookie",
                  },
                  {
                    id: "checks",
                    label:
                      response.verdicts.length > 0
                        ? `${t("断言结果")} (${
                            response.verdicts.filter((v) => v.passed).length
                          }/${response.verdicts.length})`
                        : t("断言结果"),
                  },
                ] as const
              ).map((rt) => (
                <button
                  key={rt.id}
                  className={`fs-pill ${responseTab === rt.id ? "active" : ""}`}
                  onClick={() => setResponseTab(rt.id)}
                >
                  {rt.label}
                </button>
              ))}
            </div>

            {responseTab === "body" && (
              <div
                style={{
                  flex: 1,
                  minHeight: 0,
                  display: "flex",
                  flexDirection: "column",
                  padding: 7,
                  gap: 6,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 6,
                    flexWrap: "wrap",
                  }}
                >
                  <input
                    className="fs-input"
                    style={{ maxWidth: 190, height: 24 }}
                    placeholder={t("搜索正文")}
                    value={responseSearch}
                    onChange={(e) => setResponseSearch(e.target.value)}
                  />
                  <WorkbenchDropdown
                    ariaLabel={t("视图样式")}
                    compact
                    width={116}
                    value={effectivePreviewStyle}
                    onChange={(v) =>
                      setPreviewStyle(v as "formatted" | "raw" | "tree")
                    }
                    choices={[
                      { value: "formatted", label: t("格式化视图") },
                      { value: "raw", label: t("原文") },
                      ...(losslessJson !== null
                        ? [{ value: "tree", label: t("折叠树") }]
                        : []),
                    ]}
                  />
                  {effectivePreviewStyle === "formatted" &&
                    losslessJson !== null &&
                    !responseSearch.trim() && (
                      <WorkbenchMenuButton
                        title={t("JSON 折叠")}
                        ariaLabel={t("JSON 折叠")}
                        className="fs-btn compact"
                        items={[
                          {
                            label: t("折叠全部"),
                            onClick: () =>
                              setFoldCmd((prev) => ({
                                action: "collapseAll",
                                seq: (prev?.seq || 0) + 1,
                              })),
                          },
                          {
                            label: t("展开全部"),
                            onClick: () =>
                              setFoldCmd((prev) => ({
                                action: "expandAll",
                                seq: (prev?.seq || 0) + 1,
                              })),
                          },
                        ]}
                      >
                        <ChevronsDownUp size={11} />
                        <span>{t("JSON 折叠")}</span>
                      </WorkbenchMenuButton>
                    )}
                  <button
                    className="fs-btn compact"
                    disabled={
                      response.isBinary ||
                      (!displayedText && !response.body)
                    }
                    onClick={async () => {
                      await writeText(displayedText || response.body);
                      onToast(t("common.copied"));
                    }}
                  >
                    <Copy size={11} /> {t("common.copy")}
                  </button>
                  <button
                    className="fs-btn compact"
                    disabled={
                      response.reachedDownloadLimit && !response.cachedBinaryId
                    }
                    onClick={async () => {
                      const ext =
                        losslessJson !== null
                          ? "json"
                          : detectedSyntax === "xml"
                          ? "xml"
                          : response.isBinary
                          ? "bin"
                          : "txt";
                      const out = await saveFileDialog({
                        defaultPath: `response.${ext}`,
                      });
                      if (out) {
                        if (response.cachedBinaryId) {
                          await Backend.apiSaveBinaryResponse(
                            response.cachedBinaryId,
                            out
                          );
                        } else if (response.rawBase64) {
                          await Backend.writeLocalBinaryBase64(
                            out,
                            response.rawBase64
                          );
                        } else {
                          await Backend.writeLocalTextFile(out, response.body);
                        }
                        onToast(t("已保存响应文件"));
                      }
                    }}
                  >
                    {t("另存…")}
                  </button>
                </div>

                {response.isBinary && (
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 6,
                      padding: "5px 8px",
                      borderRadius: 4,
                      background: "var(--fs-surface)",
                      border: "1px solid var(--fs-track)",
                      fontSize: 11.5,
                      color: "var(--fs-warning)",
                    }}
                  >
                    <FileArchive size={13} />
                    <span>
                      {t("二进制响应，可点击「另存…」保存原始字节")} (
                      {response.sizeBytes} B)
                    </span>
                  </div>
                )}

                {response.reachedDownloadLimit && (
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 6,
                      padding: "4px 8px",
                      borderRadius: 4,
                      background: "var(--fs-surface)",
                      border: "1px solid var(--fs-track)",
                      fontSize: 11,
                      color: "var(--fs-warning)",
                    }}
                  >
                    <AlertTriangle size={12} />
                    <span>
                      {t("响应达到 256 MiB 下载上限，无法另存为完整文件。")}
                    </span>
                  </div>
                )}

                {!response.isBinary &&
                  (formattingPending && effectivePreviewStyle !== "raw" ? (
                    <div
                      style={{
                        flex: 1,
                        display: "flex",
                        alignItems: "center",
                        justifyContent: "center",
                        color: "var(--fs-muted)",
                        fontSize: 11.5,
                      }}
                    >
                      {t("正在解析完整响应正文…")}
                    </div>
                  ) : effectivePreviewStyle === "tree" &&
                    losslessJson !== null ? (
                    <ApiJsonOutlineTree
                      source={response.body}
                      searchQuery={responseSearch}
                      onToast={onToast}
                    />
                  ) : (
                    <SyntaxCodeEditor
                      readOnly
                      language={detectedSyntax}
                      enableFolding={
                        effectivePreviewStyle === "formatted" &&
                        losslessJson !== null &&
                        !responseSearch.trim()
                      }
                      foldCommand={foldCmd}
                      value={displayedText}
                      style={{ flex: 1, minHeight: 0 }}
                      onContextMenu={(e) => {
                        const sel = window.getSelection()?.toString().trim();
                        if (sel) {
                          e.preventDefault();
                          onSetCtxMenu({
                            x: e.clientX,
                            y: e.clientY,
                            text: sel,
                          });
                        }
                      }}
                    />
                  ))}
              </div>
            )}

            {responseTab === "headers" && (
              <div
                className="fs-mono"
                style={{
                  flex: 1,
                  overflowY: "auto",
                  padding: 9,
                  fontSize: 11.5,
                  userSelect: "text",
                }}
              >
                {response.headers.length === 0 ? (
                  <span style={{ color: "var(--fs-muted)" }}>
                    {t("没有可显示的条目。")}
                  </span>
                ) : (
                  response.headers.map(([k, v], idx) => (
                    <div key={idx} style={{ padding: "2px 0" }}>
                      <span style={{ color: "var(--fs-accent)" }}>{k}:</span>{" "}
                      {v}
                    </div>
                  ))
                )}
              </div>
            )}

            {responseTab === "cookies" && (
              <div
                style={{
                  flex: 1,
                  overflowY: "auto",
                  padding: 9,
                  fontSize: 11.5,
                  userSelect: "text",
                }}
              >
                {parsedCookies.length === 0 ? (
                  <span style={{ color: "var(--fs-muted)" }}>
                    {t("没有可显示的条目。")}
                  </span>
                ) : (
                  <table className="fs-grid-table">
                    <thead>
                      <tr>
                        <th>{t("名称")}</th>
                        <th>{t("值")}</th>
                        <th>Domain</th>
                        <th>Path</th>
                        <th>HttpOnly</th>
                        <th>Secure</th>
                        <th>SameSite</th>
                      </tr>
                    </thead>
                    <tbody>
                      {parsedCookies.map((ck, idx) => (
                        <tr key={idx}>
                          <td className="fs-mono">{ck.name}</td>
                          <td className="fs-mono">{ck.value}</td>
                          <td className="fs-mono">{ck.domain}</td>
                          <td className="fs-mono">{ck.path}</td>
                          <td>
                            {ck.httpOnly ? (
                              <Check size={13} color="var(--fs-good)" />
                            ) : (
                              "—"
                            )}
                          </td>
                          <td>
                            {ck.secure ? (
                              <Check size={13} color="var(--fs-good)" />
                            ) : (
                              "—"
                            )}
                          </td>
                          <td className="fs-mono">{ck.sameSite}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                )}
              </div>
            )}

            {responseTab === "checks" && (
              <div
                style={{
                  flex: 1,
                  overflowY: "auto",
                  padding: 9,
                  display: "flex",
                  flexDirection: "column",
                  gap: 6,
                }}
              >
                {response.verdicts.length === 0 ? (
                  <span style={{ color: "var(--fs-muted)" }}>
                    {t("没有断言。")}
                  </span>
                ) : (
                  response.verdicts.map((v, idx) => (
                    <div
                      key={idx}
                      style={{
                        display: "flex",
                        alignItems: "center",
                        gap: 6,
                        color: v.passed ? "var(--fs-good)" : "var(--fs-error)",
                      }}
                    >
                      {v.passed ? (
                        <CheckCircle2 size={13} />
                      ) : (
                        <XCircle size={13} />
                      )}
                      <span>
                        {v.passed ? t("通过") : t("失败")} · {v.label}
                      </span>
                    </div>
                  ))
                )}

                {extractedEntries.length > 0 && (
                  <div
                    style={{
                      marginTop: 6,
                      paddingTop: 6,
                      borderTop: "1px solid var(--fs-track)",
                      display: "flex",
                      flexDirection: "column",
                      gap: 4,
                    }}
                  >
                    <strong style={{ fontSize: 11.5 }}>
                      {t("已提取运行变量")}
                    </strong>
                    {extractedEntries.map(([k, val]) => (
                      <div
                        key={k}
                        className="fs-mono"
                        style={{ fontSize: 11, color: "var(--fs-ink)" }}
                      >
                        <span style={{ color: "var(--fs-accent)" }}>
                          {`{{${k}}}`}
                        </span>{" "}
                        = {val}
                      </div>
                    ))}
                  </div>
                )}
              </div>
            )}
          </>
        ) : (
          <div
            style={{
              flex: 1,
              display: "flex",
              alignItems: "center",
              justifyContent: "center",
              color: "var(--fs-muted)",
              fontSize: 12,
            }}
          >
            {running
              ? t("正在等待服务器响应…")
              : t("发送请求后在这里查看响应。")}
          </div>
        )}
      </div>

      {/* Cross-Pane Smart Entity Lens Context Menu on Response Body */}
      {ctxMenu && (
        <WorkbenchFloatingContextMenu
          x={ctxMenu.x}
          y={ctxMenu.y}
          onClose={() => onSetCtxMenu(null)}
        >
          <button
            className="fs-ctx-item"
            onClick={() => {
              void writeText(ctxMenu.text);
              onToast(t("common.copied"));
              onSetCtxMenu(null);
            }}
          >
            {t("common.copy")}
          </button>
          <SmartEntityLensFloatingItems
            value={ctxMenu.text}
            fieldHint={inferJsonFieldHintFromText(
              response?.body || "",
              ctxMenu.text
            )}
            onAfterSelect={() => onSetCtxMenu(null)}
          />
        </WorkbenchFloatingContextMenu>
      )}
    </>
  );
};
