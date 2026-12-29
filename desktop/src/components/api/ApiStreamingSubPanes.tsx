import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ChevronDown,
  ChevronRight,
  Copy,
  Send,
  Trash2,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { ApiRequestModel } from "../../types";
import {
  formatJsonLossless,
  SyntaxCodeEditor,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import { AiProviderBrandIcon } from "../common/VendorBrandIcons";
import type {
  ExtractedLlmDelta,
  SseHttpMethod,
  StreamLogEntry,
  WsComposerFormat,
} from "./apiStreamingLlmHelpers";

const SSE_LLM_PRESETS = [
  {
    id: "openai",
    label: "OpenAI",
    url: "https://api.openai.com/v1/chat/completions",
    model: "gpt-4o-mini",
  },
  {
    id: "deepseek",
    label: "DeepSeek",
    url: "https://api.deepseek.com/chat/completions",
    model: "deepseek-reasoner",
  },
  {
    id: "anthropic",
    label: "Anthropic",
    url: "https://api.anthropic.com/v1/messages",
    model: "claude-3-5-sonnet-latest",
  },
] as const;

export const ApiSseRequestBodyPanel: React.FC<{
  sseMethod: SseHttpMethod;
  isActive: boolean;
  request: ApiRequestModel;
  sseBodyErr: string | null;
  onSetSseBodyErr: (err: string | null) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
}> = ({
  sseMethod,
  isActive,
  request,
  sseBodyErr,
  onSetSseBodyErr,
  onUpdateRequest,
}) => {
  const { lang, t } = useI18n();
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 6,
        padding: 8,
        borderRadius: 5,
        border: "1px solid var(--fs-track)",
        background: "var(--fs-listing)",
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <strong style={{ fontSize: 11.5 }}>
          {sseMethod}{" "}
          {lang === "en" ? "Request Body (JSON)" : "请求体 (JSON / 流式负载)"}
        </strong>
        <button
          type="button"
          className="fs-btn compact"
          disabled={isActive || !request.body.trim()}
          onClick={() => {
            const res = formatJsonLossless(request.body);
            if (res.ok) {
              onUpdateRequest({ ...request, body: res.formatted });
              onSetSseBodyErr(null);
            } else {
              onSetSseBodyErr(`${t("JSON 格式错误")}：${res.error}`);
            }
          }}
        >
          {t("格式化")}
        </button>
        {!request.body.trim() && (
          <div style={{ display: "inline-flex", alignItems: "center", gap: 4 }}>
            {SSE_LLM_PRESETS.map((preset) => (
              <button
                key={preset.id}
                type="button"
                className="fs-btn compact"
                disabled={isActive}
                onClick={() =>
                  onUpdateRequest({
                    ...request,
                    url: request.url.trim() ? request.url : preset.url,
                    bodyKind: "json",
                    body: JSON.stringify(
                      preset.id === "anthropic"
                        ? {
                            model: preset.model,
                            max_tokens: 1024,
                            stream: true,
                            messages: [{ role: "user", content: "Hello!" }],
                          }
                        : {
                            model: preset.model,
                            stream: true,
                            messages: [{ role: "user", content: "Hello!" }],
                          },
                      null,
                      2
                    ),
                  })
                }
              >
                <AiProviderBrandIcon provider={preset.id} size={14} />
                <span>{preset.label}</span>
              </button>
            ))}
          </div>
        )}
        {sseBodyErr && (
          <span style={{ fontSize: 11, color: "var(--fs-warning)" }}>
            {sseBodyErr}
          </span>
        )}
      </div>
      <SyntaxCodeEditor
        readOnly={isActive}
        minHeight={68}
        maxHeight={126}
        language="json"
        value={request.body}
        onChange={(body) => {
          onSetSseBodyErr(null);
          onUpdateRequest({
            ...request,
            body,
            bodyKind: request.bodyKind === "none" ? "json" : request.bodyKind,
          });
        }}
      />
    </div>
  );
};

export const ApiLlmStreamAggregationCard: React.FC<{
  llmProvider: ExtractedLlmDelta["provider"] | null;
  endpointUrl: string;
  ttftMs: number | null;
  llmContent: string;
  llmReasoning: string;
  showLlmReasoning: boolean;
  onToggleReasoning: () => void;
  phase: "idle" | "connecting" | "connected" | "closed" | "error";
  onToast: (msg: string) => void;
}> = ({
  llmProvider,
  endpointUrl,
  ttftMs,
  llmContent,
  llmReasoning,
  showLlmReasoning,
  onToggleReasoning,
  phase,
  onToast,
}) => {
  const { lang, t } = useI18n();
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 6,
        padding: 9,
        borderRadius: 6,
        border: "1px solid var(--fs-accent)",
        background: "var(--fs-listing)",
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <AiProviderBrandIcon
          provider={llmProvider}
          endpoint={endpointUrl}
          size={17}
        />
        <strong style={{ fontSize: 12 }}>
          {lang === "en"
            ? `LLM Stream Aggregation (${llmProvider || "SSE"})`
            : `LLM 流式拼接预览 (${llmProvider || "SSE"})`}
        </strong>
        {ttftMs !== null && (
          <span
            className="fs-mono"
            style={{
              fontSize: 10.5,
              padding: "1px 6px",
              borderRadius: 4,
              color: "var(--fs-good)",
              border: "1px solid var(--fs-good)",
            }}
          >
            {lang === "en" ? `TTFT ${ttftMs} ms` : `首包 TTFT ${ttftMs} ms`}
          </span>
        )}
        {llmReasoning.length > 0 && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={onToggleReasoning}
          >
            {showLlmReasoning
              ? lang === "en"
                ? "Hide Reasoning"
                : "收起思考链"
              : lang === "en"
              ? "Show Reasoning"
              : "展开思考链"}
          </button>
        )}
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn compact"
          disabled={!llmContent && !llmReasoning}
          onClick={async () => {
            const full =
              llmReasoning && showLlmReasoning
                ? `<think>\n${llmReasoning}\n</think>\n\n${llmContent}`
                : llmContent || llmReasoning;
            await writeText(full);
            onToast(t("common.copied"));
          }}
        >
          <Copy size={11} />{" "}
          <span>{lang === "en" ? "Copy Full Reply" : "复制完整回复"}</span>
        </button>
      </div>

      {llmReasoning.length > 0 && showLlmReasoning && (
        <div
          className="fs-mono"
          style={{
            maxHeight: 84,
            overflowY: "auto",
            padding: "6px 8px",
            borderRadius: 4,
            background: "var(--fs-surface)",
            borderLeft: "2px solid var(--fs-muted)",
            color: "var(--fs-muted)",
            fontSize: 11,
            whiteSpace: "pre-wrap",
            userSelect: "text",
          }}
        >
          {llmReasoning}
        </div>
      )}

      <div
        style={{
          maxHeight: 150,
          overflowY: "auto",
          padding: "7px 9px",
          borderRadius: 4,
          background: "var(--fs-surface)",
          color: "var(--fs-ink)",
          fontSize: 12,
          lineHeight: 1.55,
          whiteSpace: "pre-wrap",
          wordBreak: "break-word",
          userSelect: "text",
        }}
      >
        {llmContent ||
          (phase === "connected"
            ? lang === "en"
              ? "Waiting for delta content…"
              : "正在接收流式增量内容…"
            : "—")}
      </div>
    </div>
  );
};

export const ApiWsComposerPanel: React.FC<{
  composerFormat: WsComposerFormat;
  onChangeFormat: (next: WsComposerFormat) => void;
  composerDraft: string;
  onChangeDraft: (next: string) => void;
  composerErr: string | null;
  onSetComposerErr: (err: string | null) => void;
  canSend: boolean;
  onSend: () => void;
}> = ({
  composerFormat,
  onChangeFormat,
  composerDraft,
  onChangeDraft,
  composerErr,
  onSetComposerErr,
  canSend,
  onSend,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 6,
        padding: 8,
        borderRadius: 5,
        border: "1px solid var(--fs-track)",
        background: "var(--fs-listing)",
      }}
    >
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <div style={{ width: 256 }}>
          <WorkbenchSegmented
            value={composerFormat}
            onChange={(v) => {
              onChangeFormat(v as WsComposerFormat);
              onSetComposerErr(null);
            }}
            items={[
              { value: "UTF-8", label: "UTF-8" },
              { value: "JSON", label: "JSON" },
              { value: "Hex", label: "Hex" },
              { value: "Base64", label: "Base64" },
            ]}
          />
        </div>
        {composerFormat === "JSON" && (
          <button
            type="button"
            className="fs-btn compact"
            disabled={!composerDraft.trim()}
            onClick={() => {
              const res = formatJsonLossless(composerDraft);
              if (res.ok) {
                onChangeDraft(res.formatted);
                onSetComposerErr(null);
              } else {
                onSetComposerErr(`${t("JSON 格式错误")}：${res.error}`);
              }
            }}
          >
            {t("格式化")}
          </button>
        )}
        {composerErr && (
          <span style={{ fontSize: 11, color: "var(--fs-warning)" }}>
            {composerErr}
          </span>
        )}
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={!canSend}
          onClick={onSend}
        >
          <Send size={11} /> {t("发送")}
        </button>
      </div>
      <SyntaxCodeEditor
        minHeight={72}
        maxHeight={116}
        language={composerFormat === "JSON" ? "json" : "plain"}
        value={composerDraft}
        onChange={(v) => {
          onChangeDraft(v);
          onSetComposerErr(null);
        }}
      />
    </div>
  );
};

export const ApiStreamLogListPanel: React.FC<{
  mode: "ws" | "sse";
  phase: "idle" | "connecting" | "connected" | "closed" | "error";
  entriesCount: number;
  filteredEntries: StreamLogEntry[];
  filterText: string;
  onChangeFilterText: (next: string) => void;
  expandedIds: Record<string, boolean>;
  onToggleExpand: (id: string, nextVal: boolean) => void;
  canClear: boolean;
  onClear: () => void;
  onToast: (msg: string) => void;
}> = ({
  mode,
  phase,
  entriesCount,
  filteredEntries,
  filterText,
  onChangeFilterText,
  expandedIds,
  onToggleExpand,
  canClear,
  onClear,
  onToast,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        flex: 1,
        minHeight: 120,
        display: "flex",
        flexDirection: "column",
        borderRadius: 6,
        border: "1px solid var(--fs-track)",
        background: "var(--fs-listing)",
        overflow: "hidden",
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 8,
          padding: "6px 9px",
          borderBottom: "1px solid var(--fs-track)",
          background: "var(--fs-surface)",
        }}
      >
        <strong style={{ fontSize: 12 }}>
          {mode === "ws" ? t("消息记录") : t("事件记录")}
        </strong>
        <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {filteredEntries.length} / {entriesCount} {t("条")}
        </span>
        <div style={{ flex: 1 }} />
        <input
          className="fs-input"
          style={{ width: 180, height: 23 }}
          placeholder={t("筛选…")}
          value={filterText}
          onChange={(e) => onChangeFilterText(e.target.value)}
        />
        <button
          type="button"
          className="fs-btn compact"
          disabled={!canClear}
          onClick={onClear}
        >
          <Trash2 size={11} /> {t("清空")}
        </button>
      </div>

      <div style={{ flex: 1, overflowY: "auto" }}>
        {filteredEntries.length === 0 ? (
          <div
            style={{
              padding: 16,
              textAlign: "center",
              fontSize: 12,
              color: "var(--fs-muted)",
            }}
          >
            {phase === "connected"
              ? t("等待消息或事件…")
              : t("连接后，消息或事件将显示在这里。")}
          </div>
        ) : (
          filteredEntries.map((item) => {
            const formattedJson =
              item.direction !== "sys" &&
              (item.text.trimStart().startsWith("{") ||
                item.text.trimStart().startsWith("["))
                ? formatJsonLossless(item.text)
                : null;
            const isJson = Boolean(formattedJson && formattedJson.ok);
            const exp = expandedIds[item.id] ?? (mode === "sse" && isJson);
            const dirBadge =
              item.direction === "out"
                ? `↑ ${t("发送")}`
                : item.direction === "in"
                ? mode === "sse"
                  ? `↓ ${item.eventName || "message"}`
                  : `↓ ${t("接收")}`
                : t("系统");
            const dirColor =
              item.direction === "out"
                ? "var(--fs-accent)"
                : item.direction === "in"
                ? "var(--fs-good)"
                : "var(--fs-muted)";

            return (
              <div
                key={item.id}
                style={{
                  padding: "7px 9px",
                  borderBottom: "1px solid var(--fs-track)",
                  display: "flex",
                  flexDirection: "column",
                  gap: 5,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    fontSize: 11,
                  }}
                >
                  {item.direction !== "sys" && (
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      style={{ width: 16, height: 16 }}
                      onClick={() => onToggleExpand(item.id, !exp)}
                    >
                      {exp ? (
                        <ChevronDown size={11} />
                      ) : (
                        <ChevronRight size={11} />
                      )}
                    </button>
                  )}
                  <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                    {new Date(item.timestampMs).toLocaleTimeString()}
                  </span>
                  <span style={{ color: dirColor, fontWeight: 600 }}>
                    {dirBadge}
                  </span>
                  {item.eventId && (
                    <span
                      className="fs-mono"
                      style={{ color: "var(--fs-muted)" }}
                    >
                      id={item.eventId}
                    </span>
                  )}
                  {item.byteSize > 0 && (
                    <span
                      className="fs-mono"
                      style={{ color: "var(--fs-muted)" }}
                    >
                      {item.byteSize} B
                    </span>
                  )}
                  {isJson && (
                    <span
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        color: "var(--fs-accent)",
                        padding: "1px 4px",
                        borderRadius: 3,
                        background: "var(--fs-selected)",
                      }}
                    >
                      JSON
                    </span>
                  )}
                  <div style={{ flex: 1 }} />
                  {item.text && (
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      style={{ width: 18, height: 18 }}
                      title={t("common.copy")}
                      onClick={async () => {
                        await writeText(
                          isJson && formattedJson?.ok
                            ? formattedJson.formatted
                            : item.text
                        );
                        onToast(t("common.copied"));
                      }}
                    >
                      <Copy size={10} />
                    </button>
                  )}
                </div>

                {exp && isJson && formattedJson?.ok ? (
                  <SyntaxCodeEditor
                    readOnly
                    enableFolding
                    language="json"
                    minHeight={56}
                    maxHeight={210}
                    value={formattedJson.formatted}
                  />
                ) : (
                  <div
                    className="fs-mono"
                    style={{
                      fontSize: 11.5,
                      whiteSpace: exp ? "pre-wrap" : "nowrap",
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      wordBreak: "break-word",
                      userSelect: "text",
                    }}
                  >
                    {item.text || t("（空文本）")}
                  </div>
                )}
              </div>
            );
          })
        )}
      </div>
    </div>
  );
};
