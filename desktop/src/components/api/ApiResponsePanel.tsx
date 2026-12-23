import React, { useMemo, useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { CheckCircle2, XCircle } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import { LineNumberedCodeEditor, WorkbenchDropdown } from "../WorkbenchChrome";
import type { ApiResponseData, ApiResponseTab } from "./apiModels";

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
  onToast: (msg: string) => void;
}> = ({
  running,
  notice,
  response,
  ctxMenu,
  onSetCtxMenu,
  onCrossPaneFilterSql,
  onCrossPaneLocateRedis,
  onToast,
}) => {
  const { t } = useI18n();
  const [responseTab, setResponseTab] = useState<ApiResponseTab>("body");
  const [previewStyle, setPreviewStyle] = useState<"formatted" | "raw">(
    "formatted"
  );
  const [responseSearch, setResponseSearch] = useState("");

  const formattedResponseBody = useMemo(() => {
    if (!response) return "";
    let content = response.body;
    if (previewStyle === "formatted") {
      try {
        content = JSON.stringify(JSON.parse(response.body), null, 2);
      } catch {
        content = response.body;
      }
    }
    if (!responseSearch.trim()) return content;
    const term = responseSearch.trim().toLowerCase();
    return content
      .split("\n")
      .filter((l) => l.toLowerCase().includes(term))
      .join("\n");
  }, [response, previewStyle, responseSearch]);

  return (
    <>
      {/* Response Editor (APIWorkbench.swift:346-448) */}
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
              <span
                style={{
                  color:
                    response.status >= 400
                      ? "var(--fs-error)"
                      : "var(--fs-good)",
                  fontWeight: 600,
                }}
              >
                ● {response.status} {response.statusText}
              </span>
              <span
                className="fs-mono"
                style={{ fontSize: 11, color: "var(--fs-muted)" }}
              >
                {response.elapsedMs} ms ·{" "}
                {response.sizeBytes >= 1024
                  ? `${(response.sizeBytes / 1024).toFixed(1)} KB`
                  : `${response.sizeBytes} B`}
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
            }}
          >
            {notice}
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
                  { id: "headers", label: t("响应头") },
                  { id: "cookies", label: "Cookie" },
                  { id: "checks", label: t("检查结果") },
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
                  }}
                >
                  <input
                    className="fs-input"
                    style={{ maxWidth: 200, height: 24 }}
                    placeholder={t("搜索正文")}
                    value={responseSearch}
                    onChange={(e) => setResponseSearch(e.target.value)}
                  />
                  <WorkbenchDropdown
                    ariaLabel={t("视图样式")}
                    compact
                    width={112}
                    value={previewStyle}
                    onChange={(v) => setPreviewStyle(v as "formatted" | "raw")}
                    choices={[
                      { value: "formatted", label: t("格式化视图") },
                      { value: "raw", label: t("原文") },
                    ]}
                  />
                  <button
                    className="fs-btn compact"
                    onClick={async () => {
                      await writeText(response.body);
                      onToast(t("common.copied"));
                    }}
                  >
                    {t("common.copy")}
                  </button>
                  <button
                    className="fs-btn compact"
                    onClick={async () => {
                      const out = await saveFileDialog({
                        defaultPath: "response.json",
                      });
                      if (out) {
                        await Backend.writeLocalTextFile(out, response.body);
                        onToast(t("已保存响应文件"));
                      }
                    }}
                  >
                    {t("另存…")}
                  </button>
                </div>

                <LineNumberedCodeEditor
                  readOnly
                  value={formattedResponseBody}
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
                {response.headers
                  .filter(([k]) => k.toLowerCase() !== "set-cookie")
                  .map(([k, v], idx) => (
                    <div key={idx} style={{ padding: "2px 0" }}>
                      <span style={{ color: "var(--fs-accent)" }}>{k}:</span>{" "}
                      {v}
                    </div>
                  ))}
              </div>
            )}

            {responseTab === "cookies" && (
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
                {response.headers.filter(
                  ([k]) => k.toLowerCase() === "set-cookie"
                ).length === 0 ? (
                  <span style={{ color: "var(--fs-muted)" }}>
                    {t("没有可显示的条目。")}
                  </span>
                ) : (
                  response.headers
                    .filter(([k]) => k.toLowerCase() === "set-cookie")
                    .map(([k, v], idx) => (
                      <div key={idx} style={{ padding: "2px 0" }}>
                        {k}: {v}
                      </div>
                    ))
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
                  gap: 5,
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

      {/* Cross-Pane Context Menu on Response Body */}
      {ctxMenu && (
        <div
          className="fs-ctx-menu"
          style={{ left: ctxMenu.x, top: ctxMenu.y }}
          onClick={(e) => e.stopPropagation()}
        >
          <button
            className="fs-ctx-item"
            onClick={() => {
              void writeText(ctxMenu.text);
              onSetCtxMenu(null);
            }}
          >
            {t("common.copy")}
          </button>
          {onCrossPaneFilterSql && (
            <button
              className="fs-ctx-item"
              onClick={() => {
                onCrossPaneFilterSql(ctxMenu.text);
                onSetCtxMenu(null);
              }}
            >
              {t("term.filterInSql")}
            </button>
          )}
          {onCrossPaneLocateRedis && (
            <button
              className="fs-ctx-item"
              onClick={() => {
                onCrossPaneLocateRedis(ctxMenu.text);
                onSetCtxMenu(null);
              }}
            >
              {t("term.locateInRedis")}
            </button>
          )}
        </div>
      )}
    </>
  );
};
