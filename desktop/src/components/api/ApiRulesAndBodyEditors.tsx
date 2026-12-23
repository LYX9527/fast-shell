import React, { useState } from "react";
import { ArrowRight, Plus, Trash2 } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiAssertionRule,
  ApiBodyKind,
  ApiExtractionRule,
  ApiFieldRow,
  ApiRequestModel,
} from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import type { ApiRequestSection } from "./apiModels";

export interface ApiRulesAndBodyEditorsProps {
  section: Extract<ApiRequestSection, "body" | "rules" | "options">;
  request: ApiRequestModel;
  bodyFormatErr: string | null;
  onSetBodyFormatErr: (err: string | null) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  renderFormTable: (
    rows: ApiFieldRow[],
    files: boolean,
    onChange: (next: ApiFieldRow[]) => void
  ) => React.ReactNode;
}

export const ApiRulesAndBodyEditors: React.FC<ApiRulesAndBodyEditorsProps> = ({
  section,
  request,
  bodyFormatErr,
  onSetBodyFormatErr,
  onUpdateRequest,
  renderFormTable,
}) => {
  const { t } = useI18n();
  const [gqlVarsFormatErr, setGqlVarsFormatErr] = useState<string | null>(null);

  if (section === "body") {
    const isTextXml =
      request.bodyKind === "text" && request.body.trimStart().startsWith("<");

    return (
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          gap: 7,
          flex: 1,
          minHeight: 0,
        }}
      >
        {/* Radio Body Kind Strip (`APIWorkbench.swift:264-282`) */}
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            flexWrap: "wrap",
          }}
        >
          {(
            [
              { id: "none", label: t("无正文") },
              { id: "json", label: "JSON" },
              { id: "text", label: t("文本") },
              { id: "form", label: t("表单") },
              { id: "multipart", label: t("多部分表单") },
              { id: "graphql", label: "GraphQL" },
            ] as { id: ApiBodyKind; label: string }[]
          ).map((bk) => {
            const selected = request.bodyKind === bk.id;
            return (
              <button
                key={bk.id}
                type="button"
                onClick={() => {
                  onSetBodyFormatErr(null);
                  setGqlVarsFormatErr(null);
                  onUpdateRequest({
                    ...request,
                    bodyKind: bk.id,
                    method: bk.id === "graphql" ? "POST" : request.method,
                  });
                }}
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 5,
                  height: 25,
                  padding: "0 8px",
                  borderRadius: 4,
                  border: "none",
                  background: selected ? "var(--fs-selected)" : "transparent",
                  color: selected ? "var(--fs-accent)" : "var(--fs-muted)",
                  fontSize: 12,
                  cursor: "pointer",
                }}
              >
                <span>{selected ? "◉" : "○"}</span>
                <span>{bk.label}</span>
              </button>
            );
          })}
        </div>

        {request.bodyKind === "none" ? (
          <div style={{ color: "var(--fs-muted)" }}>
            {t("此请求不发送正文。")}
          </div>
        ) : request.bodyKind === "form" || request.bodyKind === "multipart" ? (
          renderFormTable(
            request.form,
            request.bodyKind === "multipart",
            (form) => onUpdateRequest({ ...request, form })
          )
        ) : request.bodyKind === "json" ? (
          <>
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <span style={{ color: "var(--fs-muted)" }}>{t("JSON 正文")}</span>
              <div style={{ flex: 1 }} />
              <button
                className="fs-btn compact"
                disabled={!request.body.trim()}
                onClick={() => {
                  const res = formatJsonLossless(request.body);
                  if (res.ok) {
                    onUpdateRequest({ ...request, body: res.formatted });
                    onSetBodyFormatErr(null);
                  } else {
                    onSetBodyFormatErr(`${t("JSON 格式错误")}：${res.error}`);
                  }
                }}
              >
                {t("格式化")}
              </button>
            </div>
            {bodyFormatErr && (
              <div
                style={{
                  padding: "4px 8px",
                  borderRadius: 4,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  color: "var(--fs-warning)",
                  fontSize: 11.5,
                }}
              >
                {bodyFormatErr}
              </div>
            )}
            <SyntaxCodeEditor
              language="json"
              value={request.body}
              onChange={(body) => {
                if (bodyFormatErr) onSetBodyFormatErr(null);
                onUpdateRequest({ ...request, body });
              }}
            />
          </>
        ) : request.bodyKind === "text" ? (
          <>
            {isTextXml && (
              <div style={{ fontSize: 11, color: "var(--fs-accent)" }}>
                XML / HTML
              </div>
            )}
            <SyntaxCodeEditor
              language={isTextXml ? "xml" : "plain"}
              value={request.body}
              onChange={(body) => onUpdateRequest({ ...request, body })}
            />
          </>
        ) : (
          <>
            <span style={{ color: "var(--fs-muted)" }}>
              {t("GraphQL 查询")}
            </span>
            <SyntaxCodeEditor
              language="graphql"
              minHeight={96}
              value={request.body}
              onChange={(body) => onUpdateRequest({ ...request, body })}
            />
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <span style={{ color: "var(--fs-muted)" }}>{t("JSON 变量")}</span>
              <div style={{ flex: 1 }} />
              <button
                className="fs-btn compact"
                disabled={!request.graphQLVariables.trim()}
                onClick={() => {
                  const res = formatJsonLossless(request.graphQLVariables);
                  if (res.ok) {
                    onUpdateRequest({
                      ...request,
                      graphQLVariables: res.formatted,
                    });
                    setGqlVarsFormatErr(null);
                  } else {
                    setGqlVarsFormatErr(`${t("JSON 格式错误")}：${res.error}`);
                  }
                }}
              >
                {t("格式化")}
              </button>
            </div>
            {gqlVarsFormatErr && (
              <div
                style={{
                  padding: "4px 8px",
                  borderRadius: 4,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  color: "var(--fs-warning)",
                  fontSize: 11.5,
                }}
              >
                {gqlVarsFormatErr}
              </div>
            )}
            <SyntaxCodeEditor
              language="json"
              minHeight={76}
              maxHeight={130}
              value={request.graphQLVariables}
              onChange={(graphQLVariables) => {
                if (gqlVarsFormatErr) setGqlVarsFormatErr(null);
                onUpdateRequest({ ...request, graphQLVariables });
              }}
            />
          </>
        )}
      </div>
    );
  }

  if (section === "rules") {
    const patchRule = (idx: number, patch: Partial<ApiAssertionRule>) => {
      const next = [...request.assertions];
      next[idx] = { ...next[idx], ...patch };
      onUpdateRequest({ ...request, assertions: next });
    };

    const patchExtraction = (idx: number, patch: Partial<ApiExtractionRule>) => {
      const next = [...request.extractions];
      next[idx] = { ...next[idx], ...patch };
      onUpdateRequest({ ...request, extractions: next });
    };

    return (
      <div style={{ display: "flex", flexDirection: "column", gap: 9 }}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong>{t("响应断言")}</strong>
          <button
            className="fs-btn compact"
            onClick={() =>
              onUpdateRequest({
                ...request,
                assertions: [
                  ...request.assertions,
                  {
                    id: `as-${Date.now()}`,
                    enabled: true,
                    kind: "status",
                    target: "",
                    expected: "200",
                  },
                ],
              })
            }
          >
            <Plus size={11} /> {t("添加断言")}
          </button>
        </div>

        {request.assertions.length === 0 ? (
          <div style={{ color: "var(--fs-muted)" }}>{t("没有断言。")}</div>
        ) : (
          request.assertions.map((rule, idx) => {
            const needsHeaderName =
              rule.kind === "headerContains" || rule.kind === "headerEquals";
            const needsJsonPath =
              rule.kind === "jsonPathEquals" || rule.kind === "jsonPathExists";
            return (
              <div
                key={rule.id}
                style={{ display: "flex", alignItems: "center", gap: 6 }}
              >
                <WorkbenchCheckbox
                  checked={rule.enabled}
                  onChange={(enabled) => patchRule(idx, { enabled })}
                />
                <WorkbenchDropdown
                  ariaLabel={t("断言类型")}
                  width={162}
                  value={rule.kind}
                  onChange={(kind) => {
                    const k = kind as ApiAssertionRule["kind"];
                    patchRule(idx, {
                      kind: k,
                      expected:
                        k === "status"
                          ? "200"
                          : k === "maxDurationMs"
                          ? "1000"
                          : rule.expected,
                    });
                  }}
                  choices={[
                    { value: "status", label: t("状态码等于") },
                    { value: "maxDurationMs", label: t("响应耗时 (ms) <") },
                    { value: "bodyContains", label: t("正文包含") },
                    { value: "jsonPathEquals", label: t("JSON 路径等于") },
                    { value: "jsonPathExists", label: t("JSON 路径存在") },
                    { value: "headerContains", label: t("响应头包含") },
                    { value: "headerEquals", label: t("响应头等于") },
                  ]}
                />
                {(needsHeaderName || needsJsonPath) && (
                  <input
                    className="fs-input fs-mono"
                    style={{ width: 150 }}
                    placeholder={
                      needsHeaderName ? "Content-Type" : "users.0.id"
                    }
                    value={rule.target}
                    onChange={(e) =>
                      patchRule(idx, { target: e.target.value })
                    }
                  />
                )}
                {rule.kind !== "jsonPathExists" && (
                  <input
                    className="fs-input fs-mono"
                    style={{ flex: 1 }}
                    placeholder={
                      rule.kind === "maxDurationMs"
                        ? "1000"
                        : rule.kind === "status"
                        ? "200"
                        : t("期望值")
                    }
                    value={rule.expected}
                    onChange={(e) =>
                      patchRule(idx, { expected: e.target.value })
                    }
                  />
                )}
                <button
                  className="fs-btn-icon sm"
                  onClick={() =>
                    onUpdateRequest({
                      ...request,
                      assertions: request.assertions.filter(
                        (x) => x.id !== rule.id
                      ),
                    })
                  }
                >
                  <Trash2 size={11} />
                </button>
              </div>
            );
          })
        )}

        <div className="fs-rule" />

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong>{t("提取运行变量")}</strong>
          <button
            className="fs-btn compact"
            onClick={() =>
              onUpdateRequest({
                ...request,
                extractions: [
                  ...request.extractions,
                  {
                    id: `ex-${Date.now()}`,
                    enabled: true,
                    source: "jsonPath",
                    path: "data.id",
                    variable: "item_id",
                  },
                ],
              })
            }
          >
            <Plus size={11} /> {t("添加提取")}
          </button>
        </div>

        {request.extractions.length === 0 ? (
          <div style={{ color: "var(--fs-muted)", fontSize: 11.5 }}>
            {t("响应返回后，按 JSON 路径或响应头提取值写入当前环境与会话变量。")}
          </div>
        ) : (
          request.extractions.map((ext, idx) => (
            <div
              key={ext.id}
              style={{ display: "flex", alignItems: "center", gap: 6 }}
            >
              <WorkbenchCheckbox
                checked={ext.enabled}
                onChange={(enabled) => patchExtraction(idx, { enabled })}
              />
              <WorkbenchDropdown
                ariaLabel={t("提取来源")}
                width={118}
                value={ext.source}
                onChange={(src) =>
                  patchExtraction(idx, {
                    source: src as ApiExtractionRule["source"],
                  })
                }
                choices={[
                  { value: "jsonPath", label: t("JSON 路径") },
                  { value: "header", label: t("响应头") },
                ]}
              />
              <input
                className="fs-input fs-mono"
                style={{ flex: 1 }}
                placeholder={
                  ext.source === "header" ? "X-Request-Id" : "users.0.id"
                }
                value={ext.path}
                onChange={(e) => patchExtraction(idx, { path: e.target.value })}
              />
              <ArrowRight size={12} color="var(--fs-muted)" />
              <input
                className="fs-input fs-mono"
                style={{ width: 150 }}
                placeholder="userId"
                value={ext.variable}
                onChange={(e) =>
                  patchExtraction(idx, { variable: e.target.value })
                }
              />
              <button
                className="fs-btn-icon sm"
                onClick={() =>
                  onUpdateRequest({
                    ...request,
                    extractions: request.extractions.filter(
                      (x) => x.id !== ext.id
                    ),
                  })
                }
              >
                <Trash2 size={11} />
              </button>
            </div>
          ))
        )}

        {(request.assertions.some(
          (a) => a.kind === "jsonPathEquals" || a.kind === "jsonPathExists"
        ) ||
          request.extractions.length > 0) && (
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t(
              "用点分隔 JSON 键和从 0 开始的数组下标，例如 users.0.id。$ 表示整个正文。"
            )}
          </div>
        )}
      </div>
    );
  }

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 10,
        maxWidth: 380,
      }}
    >
      <div className="fs-form-grid">
        <span>{t("超时")}</span>
        <WorkbenchDropdown
          ariaLabel={t("超时")}
          value={String(request.timeoutSec)}
          onChange={(val) =>
            onUpdateRequest({
              ...request,
              timeoutSec: Number(val) || 30,
            })
          }
          choices={[5, 15, 30, 60, 120].map((s) => ({
            value: String(s),
            label: `${s} ${t("秒")}`,
          }))}
        />
      </div>
      <WorkbenchCheckbox
        checked={request.followsRedirects}
        onChange={(followsRedirects) =>
          onUpdateRequest({ ...request, followsRedirects })
        }
        label={t("跟随同源重定向")}
      />
    </div>
  );
};
