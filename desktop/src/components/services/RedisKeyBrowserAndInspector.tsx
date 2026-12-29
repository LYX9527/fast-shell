import React, { useEffect, useMemo, useState } from "react";
import { ChevronDown, Pencil, Plus, Trash2 } from "lucide-react";
import { base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import { RedisKeyTreeBrowser } from "./RedisKeyTreeBrowser";
import { RedisValueDetailViewer } from "./RedisValueDetailViewer";
import type {
  RedisEditActionKind,
  RedisKeyDetail,
  RedisKeySummary,
} from "./ServicePageHeader";

export interface RedisKeyBrowserAndInspectorProps {
  tabId?: string;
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
  scanKeys: (
    sid: number,
    matchPattern: string,
    cursor?: string,
    append?: boolean
  ) => Promise<void>;
  inspectKey: (
    sid: number,
    key: string,
    cursor?: string | null,
    append?: boolean
  ) => Promise<void>;
  openEditSheet: (
    action: RedisEditActionKind,
    prefill?: { fieldOrScore?: string; value?: string }
  ) => void;
  mutateEntry: (
    action: "hdel" | "srem" | "zrem" | "lset" | "rpop" | "xdel",
    target: string,
    value?: string
  ) => Promise<void>;
  editSheetTitle: (action: RedisEditActionKind, kType: string) => string;
  onStatusMessage: (msg: string) => void;
}

export const RedisKeyBrowserAndInspector: React.FC<
  RedisKeyBrowserAndInspectorProps
> = ({
  tabId,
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
  scanKeys,
  inspectKey,
  openEditSheet,
  mutateEntry,
  editSheetTitle,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [selectedEntryIdx, setSelectedEntryIdx] = useState<number>(0);
  const [confirmEntryDelete, setConfirmEntryDelete] = useState<{
    action: "hdel" | "srem" | "zrem" | "rpop" | "xdel";
    target: string;
    summary: string;
  } | null>(null);

  useEffect(() => {
    setSelectedEntryIdx(0);
  }, [selectedKey?.key, selectedKey?.keyType]);

  const kType = (selectedKey?.keyType || "").toLowerCase();
  const isScalarOrJsonKey =
    kType === "string" || kType === "rejson-rl" || kType === "json";

  const inspectedRawValue = useMemo(() => {
    if (!selectedKey) return "";
    if (isScalarOrJsonKey) return selectedKey.stringValue || "";
    const entry = selectedKey.entries[selectedEntryIdx];
    if (!entry) return "";
    if (kType === "zset" || kType === "set") {
      return kType === "zset" ? entry[0] : entry[1];
    }
    return entry[1];
  }, [selectedKey, kType, isScalarOrJsonKey, selectedEntryIdx]);

  const pttlLabel = useMemo(() => {
    if (!selectedKey) return "";
    const pttl = selectedKey.pttlMs;
    if (pttl != null) {
      if (pttl < 0) return t("永久");
      return `PTTL ${pttl.toLocaleString()} ms (${(pttl / 1000).toFixed(2)} s)`;
    }
    return selectedKey.ttl < 0
      ? t("永久")
      : `${t("有效期")} ${selectedKey.ttl} ${t("秒")}`;
  }, [selectedKey, t]);

  return (
    <>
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

      <div
        style={{
          display: "grid",
          gridTemplateColumns: "310px 1fr",
          gap: 12,
          alignItems: "start",
        }}
      >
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
              <Plus size={11} /> {t("新建键")}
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
                onClick={() => void scanKeys(sessionId, pattern, nextCursor, false)}
              >
                {t("下一批")}
              </button>
            )}
          </div>

          <RedisKeyTreeBrowser
            sessionId={sessionId}
            keys={keys}
            selectedKeyName={selectedKey?.key}
            nextCursor={nextCursor}
            onSelectKey={(key) => void inspectKey(sessionId, key)}
            onLoadMoreAppend={() =>
              void scanKeys(sessionId, pattern, nextCursor, true)
            }
            onRescan={() => void scanKeys(sessionId, pattern, "0")}
            onStatusMessage={onStatusMessage}
          />

          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("扫描不是快照；不同批次可能重复或漏掉正在变化的键。")}
          </div>
        </div>

        <div
          style={{
            padding: 10,
            borderRadius: 5,
            background: "var(--fs-listing)",
            display: "flex",
            flexDirection: "column",
            gap: 8,
            minWidth: 0,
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
              <div style={{ display: "flex", gap: 6 }}>
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() => openEditSheet("rename")}
                >
                  <Pencil size={11} />
                  <span>{t("重命名…")}</span>
                </button>
                <button
                  className="fs-btn compact"
                  onClick={() => void inspectKey(sessionId, selectedKey.key)}
                >
                  {t("重新读取")}
                </button>
              </div>
            )}
          </div>

          {selectedKey ? (
            <>
              <div
                className="fs-mono"
                style={{
                  fontSize: 12,
                  fontWeight: 600,
                  userSelect: "text",
                  wordBreak: "break-all",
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
                  flexWrap: "wrap",
                }}
              >
                <span
                  className="fs-mono"
                  style={{
                    color: "var(--fs-accent)",
                    fontWeight: 600,
                    textTransform: "uppercase",
                  }}
                >
                  {selectedKey.keyType}
                </span>
                <span className="fs-mono">{pttlLabel}</span>
                <span>
                  {isScalarOrJsonKey
                    ? `${
                        selectedKey.rawBase64
                          ? (() => {
                              try {
                                return base64ToUint8Array(selectedKey.rawBase64)
                                  .length;
                              } catch {
                                return new TextEncoder().encode(
                                  selectedKey.stringValue || ""
                                ).length;
                              }
                            })()
                          : new TextEncoder().encode(
                              selectedKey.stringValue || ""
                            ).length
                      } ${t("字节")}`
                    : `${selectedKey.entries.length} ${t("项")}`}
                </span>
              </div>

              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 6,
                  flexWrap: "wrap",
                }}
              >
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  onClick={() => openEditSheet("put")}
                >
                  <Plus size={11} />{" "}
                  {kType === "hash"
                    ? t("新增/修改字段")
                    : kType === "set"
                    ? t("新增成员")
                    : kType === "zset"
                    ? t("新增/修改分值")
                    : kType === "list"
                    ? t("追加")
                    : kType === "stream"
                    ? t("新增条目")
                    : t("替换值")}
                </button>

                {kType === "list" && selectedKey.entries.length > 0 && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() =>
                      setConfirmEntryDelete({
                        action: "rpop",
                        target: "",
                        summary: `RPOP "${selectedKey.key}"`,
                      })
                    }
                  >
                    {t("尾部弹出")} (RPOP)
                  </button>
                )}

                {Boolean(selectedKey.nextCursor) && (
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() =>
                      void inspectKey(
                        sessionId,
                        selectedKey.key,
                        selectedKey.nextCursor,
                        true
                      )
                    }
                  >
                    {t("加载下一批")}
                  </button>
                )}

                <WorkbenchMenuButton
                  ariaLabel={t("管理键…")}
                  className="fs-btn compact"
                  items={[
                    {
                      label: `${editSheetTitle("put", kType)}…`,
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
                    ...(selectedKey.ttl >= 0 ||
                    (selectedKey.pttlMs != null && selectedKey.pttlMs >= 0)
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

              {!isScalarOrJsonKey && (
                <div
                  style={{
                    maxHeight: 205,
                    overflowY: "auto",
                    border: "1px solid var(--fs-track)",
                    borderRadius: 4,
                    background: "var(--fs-surface)",
                  }}
                >
                  <table className="fs-grid-table">
                    <thead>
                      <tr>
                        <th style={{ width: kType === "stream" ? 150 : 120 }}>
                          {kType === "hash"
                            ? t("字段")
                            : kType === "list"
                            ? t("序号")
                            : kType === "set"
                            ? "#"
                            : kType === "zset"
                            ? t("成员")
                            : "Entry ID"}
                        </th>
                        <th>
                          {kType === "zset"
                            ? "Score"
                            : kType === "stream"
                            ? t("字段 / 值 JSON")
                            : t("值")}
                        </th>
                        <th style={{ width: 72 }}>{t("操作")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      {selectedKey.entries.length === 0 ? (
                        <tr>
                          <td
                            colSpan={3}
                            style={{
                              padding: 10,
                              textAlign: "center",
                              color: "var(--fs-muted)",
                            }}
                          >
                            {t("本批没有条目。")}
                          </td>
                        </tr>
                      ) : (
                        selectedKey.entries.map(([first, second], idx) => {
                          const isSel = selectedEntryIdx === idx;
                          return (
                            <tr
                              key={`${first}-${idx}`}
                              className={isSel ? "selected-row" : ""}
                              onClick={() => setSelectedEntryIdx(idx)}
                            >
                              <td className="fs-mono">{first}</td>
                              <td
                                className="fs-mono"
                                style={{
                                  maxWidth: 320,
                                  overflow: "hidden",
                                  textOverflow: "ellipsis",
                                  whiteSpace: "nowrap",
                                }}
                              >
                                {second}
                              </td>
                              <td onClick={(e) => e.stopPropagation()}>
                                <div
                                  style={{
                                    display: "flex",
                                    alignItems: "center",
                                    gap: 4,
                                  }}
                                >
                                  {(kType === "hash" ||
                                    kType === "zset" ||
                                    kType === "list") && (
                                    <button
                                      type="button"
                                      className="fs-btn-icon sm"
                                      title={
                                        kType === "list"
                                          ? `${t("修改元素")} (LSET)`
                                          : t("common.edit")
                                      }
                                      onClick={() => {
                                        if (kType === "list") {
                                          openEditSheet("lset", {
                                            fieldOrScore: first,
                                            value: second,
                                          });
                                        } else if (kType === "hash") {
                                          openEditSheet("put", {
                                            fieldOrScore: first,
                                            value: second,
                                          });
                                        } else if (kType === "zset") {
                                          openEditSheet("put", {
                                            fieldOrScore: second,
                                            value: first,
                                          });
                                        }
                                      }}
                                    >
                                      <Pencil size={11} />
                                    </button>
                                  )}
                                  {(kType === "hash" ||
                                    kType === "set" ||
                                    kType === "zset" ||
                                    kType === "stream") && (
                                    <button
                                      type="button"
                                      className="fs-btn-icon sm"
                                      title={t("common.delete")}
                                      onClick={() => {
                                        const delTarget =
                                          kType === "set" ? second : first;
                                        const act =
                                          kType === "hash"
                                            ? "hdel"
                                            : kType === "set"
                                            ? "srem"
                                            : kType === "zset"
                                            ? "zrem"
                                            : "xdel";
                                        setConfirmEntryDelete({
                                          action: act,
                                          target: delTarget,
                                          summary: `${act.toUpperCase()} "${
                                            selectedKey.key
                                          }" "${delTarget}"`,
                                        });
                                      }}
                                    >
                                      <Trash2 size={11} />
                                    </button>
                                  )}
                                </div>
                              </td>
                            </tr>
                          );
                        })
                      )}
                    </tbody>
                  </table>
                </div>
              )}

              {(isScalarOrJsonKey || selectedKey.entries.length > 0) && (
                <RedisValueDetailViewer
                  title={
                    isScalarOrJsonKey
                      ? t("键值内容")
                      : `${t("所选条目值")} (${
                          selectedKey.entries[selectedEntryIdx]?.[0] || ""
                        })`
                  }
                  rawValue={inspectedRawValue}
                  rawBase64={
                    isScalarOrJsonKey ? selectedKey.rawBase64 : undefined
                  }
                  decompressedText={
                    isScalarOrJsonKey
                      ? selectedKey.decompressedText
                      : undefined
                  }
                  compressionFormat={
                    isScalarOrJsonKey
                      ? selectedKey.compressionFormat
                      : undefined
                  }
                  keyType={
                    kType === "rejson-rl" || kType === "json" ? "stream" : kType
                  }
                  fieldHint={
                    kType === "hash"
                      ? selectedKey.entries[selectedEntryIdx]?.[0] ||
                        selectedKey.key
                      : selectedKey.key
                  }
                  sourceTabId={tabId}
                  onStatusMessage={onStatusMessage}
                />
              )}
            </>
          ) : (
            <div style={{ color: "var(--fs-muted)" }}>
              {t("选择键后查看类型、有效期与内容。")}
            </div>
          )}
        </div>
      </div>

      {confirmEntryDelete && (
        <WorkbenchConfirmAlert
          title={t("确认移除条目？")}
          message={`${confirmEntryDelete.summary}\n${t(
            "确认后仅发送一次操作。Redis 不会保留撤销记录。"
          )}`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setConfirmEntryDelete(null)}
          onConfirm={() => {
            const pending = confirmEntryDelete;
            setConfirmEntryDelete(null);
            void mutateEntry(pending.action, pending.target);
          }}
        />
      )}
    </>
  );
};
