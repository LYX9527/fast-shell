import React from "react";
import { Check, Plus, Trash2 } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiAssertionRule,
  ApiAuthKind,
  ApiBodyKind,
  ApiFieldRow,
  ApiRequestModel,
} from "../../types";
import {
  LineNumberedCodeEditor,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import type { ApiRequestSection } from "./apiModels";

const CELL_BORDER_STYLE: React.CSSProperties = {
  padding: "0 7px",
  borderLeft: "1px solid var(--fs-track)",
};

const CENTER_CELL_STYLE: React.CSSProperties = {
  display: "flex",
  alignItems: "center",
  justifyContent: "center",
};

const GRID_ROW_STYLE: React.CSSProperties = {
  display: "grid",
  gridTemplateColumns: "28px 1fr 1fr 1fr 28px",
  height: 28,
  alignItems: "center",
  borderBottom: "1px solid var(--fs-track)",
};

const CELL_INPUT_STYLE: React.CSSProperties = {
  border: "none",
  borderLeft: "1px solid var(--fs-track)",
  background: "transparent",
  color: "var(--fs-ink)",
  padding: "0 7px",
  height: "100%",
  outline: "none",
  fontSize: 12,
};

const MUTED_CELL_INPUT_STYLE: React.CSSProperties = {
  ...CELL_INPUT_STYLE,
  color: "var(--fs-muted)",
};

export const ApiFieldTable: React.FC<{
  title: string;
  rows: ApiFieldRow[];
  onChangeRows: (next: ApiFieldRow[]) => void;
  autoRows?: [string, string][];
  showAutoHeaders?: boolean;
  onToggleAutoHeaders?: () => void;
}> = ({
  title,
  rows,
  onChangeRows,
  autoRows,
  showAutoHeaders = true,
  onToggleAutoHeaders,
}) => {
  const { t } = useI18n();

  const updateRow = (idx: number, patch: Partial<ApiFieldRow>) => {
    const copy = [...rows];
    copy[idx] = { ...copy[idx], ...patch };
    onChangeRows(copy);
  };

  const appendDraft = (patch: Partial<ApiFieldRow>) => {
    onChangeRows([
      ...rows,
      {
        id: `fld-${Date.now()}-${Math.random()}`,
        enabled: true,
        key: patch.key ?? "",
        value: patch.value ?? "",
        note: patch.note ?? "",
      },
    ]);
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
        }}
      >
        <strong style={{ fontSize: 12 }}>{title}</strong>
        {autoRows && autoRows.length > 0 && onToggleAutoHeaders && (
          <button className="fs-btn compact" onClick={onToggleAutoHeaders}>
            {showAutoHeaders
              ? t("隐藏自动请求头")
              : `${t("显示自动请求头")} (${autoRows.length})`}
          </button>
        )}
      </div>

      <div
        style={{
          border: "1px solid var(--fs-track)",
          borderRadius: 5,
          overflow: "hidden",
          background: "var(--fs-listing)",
        }}
      >
        {/* Table Header (APIWorkbenchEditors.swift:265-276) */}
        <div
          style={{
            ...GRID_ROW_STYLE,
            background: "var(--fs-surface)",
            color: "var(--fs-muted)",
            fontSize: 11.5,
            fontWeight: 500,
          }}
        >
          <span />
          <span style={CELL_BORDER_STYLE}>{t("名称")}</span>
          <span style={CELL_BORDER_STYLE}>{t("值")}</span>
          <span style={CELL_BORDER_STYLE}>{t("说明")}</span>
          <span />
        </div>

        {autoRows &&
          showAutoHeaders &&
          autoRows.map(([ak, av]) => (
            <div
              key={ak}
              style={{
                ...GRID_ROW_STYLE,
                height: 27,
                color: "var(--fs-muted)",
                fontSize: 11.5,
              }}
            >
              <span style={CENTER_CELL_STYLE}>
                <Check size={11} />
              </span>
              <span className="fs-mono" style={CELL_BORDER_STYLE}>
                {ak}
              </span>
              <span
                style={{
                  ...CELL_BORDER_STYLE,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {av}
              </span>
              <span style={CELL_BORDER_STYLE}>{t("自动生成")}</span>
              <span />
            </div>
          ))}

        {rows.map((row, idx) => (
          <div key={row.id} style={GRID_ROW_STYLE}>
            <span style={CENTER_CELL_STYLE}>
              <WorkbenchCheckbox
                checked={row.enabled}
                onChange={(v) => updateRow(idx, { enabled: v })}
              />
            </span>
            <input
              style={CELL_INPUT_STYLE}
              placeholder={t("名称")}
              value={row.key}
              onChange={(e) => updateRow(idx, { key: e.target.value })}
            />
            <input
              style={CELL_INPUT_STYLE}
              placeholder={t("值")}
              value={row.value}
              onChange={(e) => updateRow(idx, { value: e.target.value })}
            />
            <input
              style={MUTED_CELL_INPUT_STYLE}
              placeholder={t("说明")}
              value={row.note || ""}
              onChange={(e) => updateRow(idx, { note: e.target.value })}
            />
            <button
              className="fs-btn-icon sm"
              style={{ margin: "0 auto" }}
              onClick={() => onChangeRows(rows.filter((x) => x.id !== row.id))}
            >
              <Trash2 size={11} />
            </button>
          </div>
        ))}

        {/* Trailing '+' draft row */}
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "28px 1fr 1fr 1fr 28px",
            height: 28,
            alignItems: "center",
          }}
        >
          <span style={{ ...CENTER_CELL_STYLE, color: "var(--fs-muted)" }}>
            <Plus size={11} />
          </span>
          <input
            style={CELL_INPUT_STYLE}
            placeholder={t("名称")}
            value=""
            onChange={(e) => appendDraft({ key: e.target.value })}
          />
          <input
            style={CELL_INPUT_STYLE}
            placeholder={t("值")}
            value=""
            onChange={(e) => appendDraft({ value: e.target.value })}
          />
          <input
            style={MUTED_CELL_INPUT_STYLE}
            placeholder={t("说明")}
            value=""
            onChange={(e) => appendDraft({ note: e.target.value })}
          />
          <span />
        </div>
      </div>
    </div>
  );
};

export const ApiRequestSectionEditors: React.FC<{
  section: ApiRequestSection;
  request: ApiRequestModel;
  automaticHeaders: [string, string][];
  showAutoHeaders: boolean;
  onToggleAutoHeaders: () => void;
  bodyFormatErr: string | null;
  onSetBodyFormatErr: (err: string | null) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onOpenRequestCredential: () => void;
}> = ({
  section,
  request,
  automaticHeaders,
  showAutoHeaders,
  onToggleAutoHeaders,
  bodyFormatErr,
  onSetBodyFormatErr,
  onUpdateRequest,
  onOpenRequestCredential,
}) => {
  const { t } = useI18n();

  if (section === "query") {
    return (
      <ApiFieldTable
        title={t("查询参数")}
        rows={request.query}
        onChangeRows={(query) => onUpdateRequest({ ...request, query })}
      />
    );
  }

  if (section === "headers") {
    return (
      <ApiFieldTable
        title={t("请求头")}
        rows={request.headers}
        onChangeRows={(headers) => onUpdateRequest({ ...request, headers })}
        autoRows={automaticHeaders}
        showAutoHeaders={showAutoHeaders}
        onToggleAutoHeaders={onToggleAutoHeaders}
      />
    );
  }

  if (section === "auth") {
    return (
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          gap: 8,
          maxWidth: 420,
        }}
      >
        <WorkbenchDropdown
          ariaLabel={t("认证")}
          value={request.auth.kind}
          onChange={(kind) =>
            onUpdateRequest({
              ...request,
              auth: {
                ...request.auth,
                kind: kind as ApiAuthKind,
              },
            })
          }
          choices={[
            { value: "none", label: t("无认证") },
            { value: "bearer", label: "Bearer Token" },
            { value: "basic", label: "Basic Auth" },
            { value: "apiKey", label: "API Key" },
          ]}
        />

        {request.auth.kind === "basic" && (
          <input
            className="fs-input"
            placeholder={t("Basic 用户名")}
            value={request.auth.username}
            onChange={(e) =>
              onUpdateRequest({
                ...request,
                auth: {
                  ...request.auth,
                  username: e.target.value,
                },
              })
            }
          />
        )}

        {request.auth.kind === "apiKey" && (
          <div style={{ display: "flex", gap: 6 }}>
            <input
              className="fs-input"
              style={{ flex: 1 }}
              placeholder={t("如 X-API-Key")}
              value={request.auth.key}
              onChange={(e) =>
                onUpdateRequest({
                  ...request,
                  auth: { ...request.auth, key: e.target.value },
                })
              }
            />
            <WorkbenchDropdown
              ariaLabel={t("API Key 位置")}
              width={136}
              value={request.auth.inQuery ? "query" : "header"}
              onChange={(loc) =>
                onUpdateRequest({
                  ...request,
                  auth: {
                    ...request.auth,
                    inQuery: loc === "query",
                  },
                })
              }
              choices={[
                { value: "header", label: t("请求头") },
                { value: "query", label: t("查询参数") },
              ]}
            />
          </div>
        )}

        {request.auth.kind !== "none" && (
          <div>
            <button className="fs-btn compact" onClick={onOpenRequestCredential}>
              {request.auth.secretId ? t("管理凭据…") : t("设置凭据…")}
            </button>
          </div>
        )}

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("认证值仅保存在系统凭据库，不会以明文导出。")}
        </div>
      </div>
    );
  }

  if (section === "body") {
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
        {/* Radio Body Kind Strip (APIWorkbench.swift:264-282) */}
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
          <ApiFieldTable
            title={t("表单字段")}
            rows={request.form}
            onChangeRows={(form) => onUpdateRequest({ ...request, form })}
          />
        ) : request.bodyKind === "json" ? (
          <>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
              }}
            >
              <span style={{ color: "var(--fs-muted)" }}>{t("JSON 正文")}</span>
              {bodyFormatErr && (
                <span style={{ color: "var(--fs-warning)" }}>
                  {bodyFormatErr}
                </span>
              )}
              <div style={{ flex: 1 }} />
              <button
                className="fs-btn compact"
                disabled={!request.body.trim()}
                onClick={() => {
                  try {
                    const pretty = JSON.stringify(
                      JSON.parse(request.body),
                      null,
                      2
                    );
                    onUpdateRequest({ ...request, body: pretty });
                    onSetBodyFormatErr(null);
                  } catch (e) {
                    onSetBodyFormatErr(String(e));
                  }
                }}
              >
                {t("格式化")}
              </button>
            </div>
            <LineNumberedCodeEditor
              value={request.body}
              onChange={(body) => onUpdateRequest({ ...request, body })}
            />
          </>
        ) : request.bodyKind === "text" ? (
          <LineNumberedCodeEditor
            value={request.body}
            onChange={(body) => onUpdateRequest({ ...request, body })}
          />
        ) : (
          <>
            <span style={{ color: "var(--fs-muted)" }}>
              {t("GraphQL 查询")}
            </span>
            <LineNumberedCodeEditor
              minHeight={90}
              value={request.body}
              onChange={(body) => onUpdateRequest({ ...request, body })}
            />
            <span style={{ color: "var(--fs-muted)" }}>{t("JSON 变量")}</span>
            <LineNumberedCodeEditor
              minHeight={72}
              value={request.graphQLVariables}
              onChange={(graphQLVariables) =>
                onUpdateRequest({ ...request, graphQLVariables })
              }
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

    return (
      <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong>{t("断言")}</strong>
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
          request.assertions.map((rule, idx) => (
            <div
              key={rule.id}
              style={{ display: "flex", alignItems: "center", gap: 6 }}
            >
              <WorkbenchCheckbox
                checked={rule.enabled}
                onChange={(enabled) => patchRule(idx, { enabled })}
              />
              <WorkbenchDropdown
                ariaLabel={t("断言")}
                width={156}
                value={rule.kind}
                onChange={(kind) =>
                  patchRule(idx, { kind: kind as ApiAssertionRule["kind"] })
                }
                choices={[
                  { value: "status", label: t("状态码等于") },
                  { value: "bodyContains", label: t("正文包含") },
                  { value: "headerContains", label: t("响应头包含") },
                ]}
              />
              {rule.kind === "headerContains" && (
                <input
                  className="fs-input"
                  style={{ width: 140 }}
                  placeholder={t("响应头名称")}
                  value={rule.target}
                  onChange={(e) => patchRule(idx, { target: e.target.value })}
                />
              )}
              <input
                className="fs-input"
                style={{ flex: 1 }}
                placeholder={t("期望值")}
                value={rule.expected}
                onChange={(e) => patchRule(idx, { expected: e.target.value })}
              />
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
          ))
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
