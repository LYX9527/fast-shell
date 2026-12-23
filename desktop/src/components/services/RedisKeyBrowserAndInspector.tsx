import React from "react";
import { ChevronDown } from "lucide-react";
import { useI18n } from "../../i18n";
import {
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import type {
  RedisEditActionKind,
  RedisKeyDetail,
  RedisKeySummary,
} from "./ServicePageHeader";

export interface RedisKeyBrowserAndInspectorProps {
  sessionId: number;
  dbIndex: string;
  showDbInput: boolean;
  setShowDbInput: React.Dispatch<React.SetStateAction<boolean>>;
  customDbInput: string;
  setCustomDbInput: (val: string) => void;
  infoMetrics: Record<string, string>;
  switchRedisDatabase: (nextDb: string) => Promise<void>;
  pattern: string;
  setPattern: (val: string) => void;
  patternEncoding: "UTF-8" | "Base64";
  setPatternEncoding: (enc: "UTF-8" | "Base64") => void;
  nextCursor: string;
  keys: RedisKeySummary[];
  selectedKey: RedisKeyDetail | null;
  viewBase64: boolean;
  setViewBase64: (v: boolean) => void;
  scanKeys: (sid: number, matchPattern: string, cursor?: string) => Promise<void>;
  inspectKey: (sid: number, key: string) => Promise<void>;
  openEditSheet: (action: RedisEditActionKind) => void;
  editSheetTitle: (action: RedisEditActionKind, kType: string) => string;
}

export const RedisKeyBrowserAndInspector: React.FC<
  RedisKeyBrowserAndInspectorProps
> = ({
  sessionId,
  dbIndex,
  showDbInput,
  setShowDbInput,
  customDbInput,
  setCustomDbInput,
  infoMetrics,
  switchRedisDatabase,
  pattern,
  setPattern,
  patternEncoding,
  setPatternEncoding,
  nextCursor,
  keys,
  selectedKey,
  viewBase64,
  setViewBase64,
  scanKeys,
  inspectKey,
  openEditSheet,
  editSheetTitle,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* 1. Database Selector Toolbar (`RedisWorkbench.swift:124-151`) */}
      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <strong style={{ fontSize: 13 }}>{t("数据库")}</strong>
          <WorkbenchDropdown
            ariaLabel={t("当前 Redis 数据库")}
            width={162}
            value={dbIndex}
            onChange={(v) => void switchRedisDatabase(v)}
            choices={Array.from({ length: 16 }, (_, i) => {
              const dbKey = infoMetrics[`db${i}`];
              const keysMatch = dbKey?.match(/keys=(\d+)/);
              const countCaption = keysMatch
                ? `${keysMatch[1]} ${t("个键")}`
                : "";
              return {
                value: String(i),
                label: countCaption ? `DB ${i}   ${countCaption}` : `DB ${i}`,
              };
            })}
          />
          <button
            className="fs-btn compact"
            onClick={() => setShowDbInput((v) => !v)}
          >
            {showDbInput ? t("收起") : t("按编号选择")}
          </button>
        </div>
        {showDbInput && (
          <div style={{ display: "flex", gap: 6, maxWidth: 260 }}>
            <input
              className="fs-input fs-mono"
              placeholder={t("数据库编号，例如 2")}
              value={customDbInput}
              onChange={(e) => setCustomDbInput(e.target.value)}
            />
            <button
              className="fs-btn compact"
              onClick={() => {
                if (/^\d+$/.test(customDbInput.trim())) {
                  void switchRedisDatabase(customDbInput.trim());
                }
              }}
            >
              {t("切换")}
            </button>
          </div>
        )}
      </div>

      {/* 2. Key Browser & Key Inspector (`RedisWorkbench.swift:173-311`) */}
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "325px 1fr",
          gap: 12,
          alignItems: "start",
        }}
      >
        {/* Left Key Browser */}
        <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
            }}
          >
            <strong style={{ fontSize: 13 }}>{t("键浏览")}</strong>
            <button
              className="fs-btn compact"
              onClick={() => openEditSheet("create")}
            >
              {t("新建键")}
            </button>
          </div>

          <div style={{ display: "flex", gap: 6 }}>
            <input
              className="fs-input fs-mono"
              style={{ flex: 1 }}
              placeholder={t("键名或 MATCH 模式（如 cache:*）")}
              value={pattern}
              onChange={(e) => setPattern(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter") void scanKeys(sessionId, pattern);
              }}
            />
            <WorkbenchDropdown
              ariaLabel={t("键编码")}
              width={94}
              value={patternEncoding}
              onChange={(v) => setPatternEncoding(v as "UTF-8" | "Base64")}
              choices={[
                { value: "UTF-8", label: "UTF-8" },
                { value: "Base64", label: "Base64" },
              ]}
            />
          </div>

          <div style={{ display: "flex", gap: 6 }}>
            <button
              className="fs-btn fs-btn-primary compact"
              onClick={() => void scanKeys(sessionId, pattern, "0")}
            >
              {t("开始扫描")}
            </button>
            <button
              className="fs-btn compact"
              disabled={!pattern.trim()}
              onClick={() => void inspectKey(sessionId, pattern.trim())}
            >
              {t("读取确切键")}
            </button>
            {nextCursor !== "0" && (
              <button
                className="fs-btn compact"
                onClick={() => void scanKeys(sessionId, pattern, nextCursor)}
              >
                {t("下一批")}
              </button>
            )}
          </div>

          <div
            className="fs-mono"
            style={{ fontSize: 11, color: "var(--fs-muted)" }}
          >
            {nextCursor === "0"
              ? `${keys.length} ${t("个键")} · ${t("游标归零")}`
              : `${keys.length} ${t("个键")} · ${t("游标")} ${nextCursor}`}
          </div>

          <div
            style={{
              maxHeight: 262,
              overflowY: "auto",
              padding: 4,
              borderRadius: 5,
              background: "var(--fs-listing)",
            }}
          >
            {keys.length === 0 ? (
              <div
                style={{
                  padding: 6,
                  fontSize: 11,
                  color: "var(--fs-muted)",
                }}
              >
                {t("本批没有匹配键。")}
              </div>
            ) : (
              keys.map((k) => (
                <div
                  key={k.key}
                  className={`fs-tree-row ${
                    selectedKey?.key === k.key ? "selected" : ""
                  }`}
                  onClick={() => void inspectKey(sessionId, k.key)}
                >
                  <span
                    className="fs-mono"
                    style={{
                      fontSize: 9.5,
                      color: "var(--fs-accent)",
                      textTransform: "uppercase",
                      width: 44,
                    }}
                  >
                    {k.keyType}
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
                    {k.key}
                  </span>
                </div>
              ))
            )}
          </div>

          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("扫描不是快照；不同批次可能重复或漏掉正在变化的键。")}
          </div>
        </div>

        {/* Right `键检查` Card (`RedisWorkbench.swift:228-311`) */}
        <div
          style={{
            padding: 10,
            borderRadius: 5,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
            }}
          >
            <strong style={{ fontSize: 13 }}>{t("键检查")}</strong>
            {selectedKey && (
              <button
                className="fs-btn compact"
                onClick={() => void inspectKey(sessionId, selectedKey.key)}
              >
                {t("重新读取")}
              </button>
            )}
          </div>

          {selectedKey ? (
            <>
              <div
                className="fs-mono"
                style={{
                  fontSize: 12,
                  fontWeight: 500,
                  userSelect: "text",
                }}
              >
                {selectedKey.key}
              </div>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 10,
                  fontSize: 11.5,
                  color: "var(--fs-muted)",
                }}
              >
                <span
                  className="fs-mono"
                  style={{
                    color: "var(--fs-accent)",
                    fontWeight: 600,
                  }}
                >
                  {selectedKey.keyType}
                </span>
                <span>
                  {selectedKey.ttl < 0
                    ? t("永久")
                    : `${t("有效期")} ${selectedKey.ttl} ${t("秒")}`}
                </span>
                {selectedKey.keyType === "string" && (
                  <span>
                    {new TextEncoder().encode(selectedKey.stringValue || "").length}{" "}
                    {t("字节")}
                  </span>
                )}
              </div>

              <div>
                <WorkbenchMenuButton
                  ariaLabel={t("管理键…")}
                  className="fs-btn compact"
                  items={[
                    {
                      label: `${editSheetTitle("put", selectedKey.keyType)}…`,
                      onClick: () => openEditSheet("put"),
                    },
                    {
                      label: t("重命名…"),
                      separatorBefore: true,
                      onClick: () => openEditSheet("rename"),
                    },
                    {
                      label: t("设置有效期…"),
                      onClick: () => openEditSheet("expire"),
                    },
                    ...(selectedKey.ttl >= 0
                      ? [
                          {
                            label: t("移除有效期…"),
                            onClick: () => openEditSheet("persist"),
                          },
                        ]
                      : []),
                    {
                      label: t("删除键…"),
                      danger: true,
                      separatorBefore: true,
                      onClick: () => openEditSheet("delete"),
                    },
                  ]}
                >
                  <span>{t("管理键…")}</span>
                  <ChevronDown size={11} />
                </WorkbenchMenuButton>
              </div>

              {selectedKey.keyType === "string" ? (
                <div
                  style={{
                    display: "flex",
                    flexDirection: "column",
                    gap: 5,
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                      color: "var(--fs-muted)",
                      fontSize: 11,
                    }}
                  >
                    <span>
                      {
                        new TextEncoder().encode(selectedKey.stringValue || "")
                          .length
                      }{" "}
                      {t("字节")}
                    </span>
                    <WorkbenchCheckbox
                      checked={viewBase64}
                      onChange={setViewBase64}
                      label="Base64"
                    />
                  </div>
                  <pre
                    className="fs-mono"
                    style={{
                      margin: 0,
                      padding: 8,
                      minHeight: 84,
                      maxHeight: 160,
                      overflow: "auto",
                      borderRadius: 4,
                      background: "var(--fs-surface)",
                      border: "1px solid var(--fs-track)",
                      fontSize: 11.5,
                      whiteSpace: "pre-wrap",
                      wordBreak: "break-word",
                      userSelect: "text",
                    }}
                  >
                    {viewBase64
                      ? btoa(
                          unescape(
                            encodeURIComponent(selectedKey.stringValue || "")
                          )
                        )
                      : selectedKey.stringValue || ""}
                  </pre>
                </div>
              ) : (
                <table className="fs-grid-table">
                  <thead>
                    <tr>
                      <th>{t("字段 / 序号")}</th>
                      <th>{t("值")}</th>
                    </tr>
                  </thead>
                  <tbody>
                    {selectedKey.entries.map(([f, v], idx) => (
                      <tr key={idx}>
                        <td>{f}</td>
                        <td>{v}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )}
            </>
          ) : (
            <div style={{ color: "var(--fs-muted)" }}>
              {t("选择键后查看类型、有效期与内容。")}
            </div>
          )}
        </div>
      </div>
    </>
  );
};
