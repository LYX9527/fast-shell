import React, { useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { ArrowRight, Plus, Trash2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiAssertionRule,
  ApiBodyKind,
  ApiExtractionRule,
  ApiFieldRow,
  ApiRequestModel,
  ConnectionProfile,
} from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchDisclosure,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import { K8sTunnelSelectorCard } from "../k8s/K8sTunnelSelectorCard";
import type { ApiRequestSection } from "./apiModels";

export interface ApiRulesAndBodyEditorsProps {
  section: Extract<ApiRequestSection, "body" | "rules" | "options">;
  request: ApiRequestModel;
  sshProfiles?: ConnectionProfile[];
  allProfiles?: ConnectionProfile[];
  bodyFormatErr: string | null;
  onSetBodyFormatErr: (err: string | null) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onToast?: (msg: string) => void;
  renderFormTable: (
    rows: ApiFieldRow[],
    files: boolean,
    onChange: (next: ApiFieldRow[]) => void
  ) => React.ReactNode;
}

export const ApiRulesAndBodyEditors: React.FC<ApiRulesAndBodyEditorsProps> = ({
  section,
  request,
  sshProfiles = [],
  allProfiles = [],
  bodyFormatErr,
  onSetBodyFormatErr,
  onUpdateRequest,
  onToast,
  renderFormTable,
}) => {
  const { lang, t } = useI18n();
  const isGrpcMode = request.protocolMode === "grpc";
  const [gqlVarsFormatErr, setGqlVarsFormatErr] = useState<string | null>(null);
  const [caDisclosureOpen, setCaDisclosureOpen] = useState<boolean>(
    Boolean(request.caPem?.trim())
  );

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
                <svg
                  width="11"
                  height="11"
                  viewBox="0 0 12 12"
                  fill="none"
                  aria-hidden="true"
                >
                  <circle
                    cx="6"
                    cy="6"
                    r="4.75"
                    stroke="currentColor"
                    strokeWidth="1.4"
                  />
                  {selected && (
                    <circle cx="6" cy="6" r="2.6" fill="currentColor" />
                  )}
                </svg>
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
                    expected: isGrpcMode ? "0" : "200",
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
            const isSqlAssert =
              rule.kind === "sqlEquals" || rule.kind === "sqlContains";
            const isRedisAssert =
              rule.kind === "redisExists" || rule.kind === "redisEquals";
            const dbProfiles = allProfiles.filter((p) => p.kind === "database");
            const redisProfiles = allProfiles.filter((p) => p.kind === "redis");

            return (
              <div
                key={rule.id}
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  flexWrap: "wrap",
                }}
              >
                <WorkbenchCheckbox
                  checked={rule.enabled}
                  onChange={(enabled) => patchRule(idx, { enabled })}
                />
                <WorkbenchDropdown
                  ariaLabel={t("断言类型")}
                  width={168}
                  value={rule.kind}
                  onChange={(kind) => {
                    const k = kind as ApiAssertionRule["kind"];
                    const defaultProfId =
                      k === "sqlEquals" || k === "sqlContains"
                        ? dbProfiles[0]?.id || ""
                        : k === "redisExists" || k === "redisEquals"
                        ? redisProfiles[0]?.id || ""
                        : rule.profileId;
                    patchRule(idx, {
                      kind: k,
                      profileId: defaultProfId,
                      expected:
                        k === "status"
                          ? isGrpcMode
                            ? "0"
                            : "200"
                          : k === "maxDurationMs"
                          ? "1000"
                          : rule.expected,
                    });
                  }}
                  choices={[
                    {
                      value: "status",
                      label: isGrpcMode
                        ? `gRPC ${t("状态码等于")}`
                        : t("状态码等于"),
                    },
                    { value: "maxDurationMs", label: t("响应耗时 (ms) <") },
                    { value: "bodyContains", label: t("正文包含") },
                    { value: "jsonPathEquals", label: t("JSON 路径等于") },
                    { value: "jsonPathExists", label: t("JSON 路径存在") },
                    { value: "headerContains", label: t("响应头包含") },
                    { value: "headerEquals", label: t("响应头等于") },
                    {
                      value: "sqlEquals",
                      label: t("api.assertSqlEquals"),
                      separatorBefore: true,
                    },
                    { value: "sqlContains", label: t("api.assertSqlContains") },
                    { value: "redisExists", label: t("api.assertRedisExists") },
                    { value: "redisEquals", label: t("api.assertRedisEquals") },
                  ]}
                />
                {(isSqlAssert || isRedisAssert) && (
                  <WorkbenchDropdown
                    width={150}
                    placeholder={t("api.pickAssertConn")}
                    value={rule.profileId || ""}
                    onChange={(profileId) => patchRule(idx, { profileId })}
                    choices={(isSqlAssert ? dbProfiles : redisProfiles).map(
                      (p) => ({ value: p.id, label: p.name })
                    )}
                  />
                )}
                {(needsHeaderName ||
                  needsJsonPath ||
                  isSqlAssert ||
                  isRedisAssert) && (
                  <input
                    className="fs-input fs-mono"
                    style={{
                      width: isSqlAssert ? 220 : 155,
                    }}
                    placeholder={
                      isSqlAssert
                        ? "SELECT status FROM orders WHERE id = 1"
                        : isRedisAssert
                        ? "order:1"
                        : needsHeaderName
                        ? "Content-Type"
                        : "users.0.id"
                    }
                    value={rule.target}
                    onChange={(e) =>
                      patchRule(idx, { target: e.target.value })
                    }
                  />
                )}
                {rule.kind !== "jsonPathExists" &&
                  rule.kind !== "redisExists" && (
                    <input
                      className="fs-input fs-mono"
                      style={{ flex: 1, minWidth: 96 }}
                      placeholder={
                        rule.kind === "maxDurationMs"
                          ? "1000"
                          : rule.kind === "status"
                          ? isGrpcMode
                            ? "0"
                            : "200"
                          : t("期望值")
                      }
                      value={rule.expected}
                      onChange={(e) =>
                        patchRule(idx, { expected: e.target.value })
                      }
                    />
                  )}
                {(isSqlAssert || isRedisAssert) && (
                  <label
                    style={{
                      display: "inline-flex",
                      alignItems: "center",
                      gap: 4,
                      fontSize: 11,
                      color: "var(--fs-muted)",
                    }}
                    title={
                      lang === "en"
                        ? "Retry timeout (0-10000 ms, polls every ~250ms until matched)"
                        : "重试超时 (0~10000 ms，未命中时按 ~250ms 间隔退避轮询)"
                    }
                  >
                    <span>{lang === "en" ? "Retry" : "重试"}</span>
                    <input
                      type="number"
                      min={0}
                      max={10000}
                      step={250}
                      className="fs-input fs-mono"
                      style={{ width: 68 }}
                      placeholder="0"
                      value={rule.retryMs ?? 0}
                      onChange={(e) => {
                        const raw = e.target.value;
                        const clamped =
                          raw === ""
                            ? 0
                            : Math.max(
                                0,
                                Math.min(10000, Math.floor(Number(raw) || 0))
                              );
                        patchRule(idx, { retryMs: clamped });
                      }}
                    />
                    <span>ms</span>
                  </label>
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
        maxWidth: 460,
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

        <span>{t("api.routeViaSsh")}</span>
        <WorkbenchDropdown
          ariaLabel={t("api.routeViaSsh")}
          value={request.sshTunnelProfileId || ""}
          onChange={(val) =>
            onUpdateRequest({
              ...request,
              sshTunnelProfileId: val || undefined,
            })
          }
          choices={[
            { value: "", label: t("不使用（直连）") },
            ...sshProfiles.map((sp) => ({
              value: sp.id,
              label: `${sp.name} (${sp.user ? `${sp.user}@` : ""}${sp.host})`,
            })),
          ]}
        />
      </div>

      {request.sshTunnelProfileId && (
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("api.routeViaSshHint")}
        </div>
      )}

      <K8sTunnelSelectorCard
        spec={request.k8sTunnelSpec || null}
        k8sProfiles={allProfiles.filter((p) => p.kind === "kubernetes")}
        defaultRemotePort={8080}
        onChange={(k8sTunnelSpec) =>
          onUpdateRequest({ ...request, k8sTunnelSpec })
        }
      />

      <WorkbenchCheckbox
        checked={request.followsRedirects}
        onChange={(followsRedirects) =>
          onUpdateRequest({ ...request, followsRedirects })
        }
        label={t("跟随同源重定向")}
      />

      <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
        <WorkbenchCheckbox
          checked={Boolean(request.keepCookies)}
          onChange={(keepCookies) =>
            onUpdateRequest({
              ...request,
              keepCookies,
              cookieSessionId:
                request.cookieSessionId || `ck-${request.id}`,
            })
          }
          label={t("api.keepCookies")}
        />
        {request.keepCookies && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={async () => {
              await Backend.apiClearCookieJar(
                request.cookieSessionId || request.id
              ).catch(() => {});
              onToast?.(t("api.cookiesClearedToast"));
            }}
          >
            {t("api.clearCookies")}
          </button>
        )}
      </div>

      <WorkbenchCheckbox
        checked={Boolean(request.insecureSkipVerify)}
        onChange={(insecureSkipVerify) =>
          onUpdateRequest({ ...request, insecureSkipVerify })
        }
        label={t("api.insecureSkipVerify")}
      />

      {request.insecureSkipVerify && (
        <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>
          {t("api.insecureSkipVerifyWarn")}
        </div>
      )}

      <WorkbenchDisclosure
        open={caDisclosureOpen || Boolean(request.caPem?.trim())}
        onToggle={() => setCaDisclosureOpen((v) => !v)}
        title={t("api.customCaPem")}
      >
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 6,
            paddingTop: 4,
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            <button
              type="button"
              className="fs-btn compact"
              onClick={async () => {
                const picked = await openFileDialog({
                  multiple: false,
                  filters: [
                    { name: "CA Certificate", extensions: ["pem", "crt", "cer"] },
                  ],
                });
                if (typeof picked === "string" && picked) {
                  const pem = await Backend.readLocalTextFile(picked);
                  onUpdateRequest({ ...request, caPem: pem });
                  setCaDisclosureOpen(true);
                }
              }}
            >
              {t("api.importPemFile")}
            </button>
            {request.caPem && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => onUpdateRequest({ ...request, caPem: "" })}
              >
                {t("清除")}
              </button>
            )}
          </div>
          <textarea
            className="fs-input fs-mono"
            rows={4}
            style={{
              height: "auto",
              padding: "6px 8px",
              resize: "vertical",
              fontSize: 11,
            }}
            placeholder={t("api.customCaPemPlaceholder")}
            value={request.caPem || ""}
            onChange={(e) =>
              onUpdateRequest({ ...request, caPem: e.target.value })
            }
          />
        </div>
      </WorkbenchDisclosure>
    </div>
  );
};
