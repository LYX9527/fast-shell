import React from "react";
import { ChevronDown, ChevronRight } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchDisclosure,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import type {
  RedisEditActionKind,
  RedisEditSheetState,
} from "./ServicePageHeader";

export interface RedisOverviewAndConsoleProps {
  sessionId: number;
  dbIndex: string;
  showOverview: boolean;
  setShowOverview: React.Dispatch<React.SetStateAction<boolean>>;
  infoMetrics: Record<string, string>;
  loadInfoOverview: (sid: number) => Promise<void>;
  showConsole: boolean;
  setShowConsole: React.Dispatch<React.SetStateAction<boolean>>;
  cliInput: string;
  setCliInput: (val: string) => void;
  cliOutput: string;
  runCliCommand: (cmd: string, confirmed?: boolean) => Promise<void>;
}

export const RedisOverviewAndConsole: React.FC<
  RedisOverviewAndConsoleProps
> = ({
  sessionId,
  dbIndex,
  showOverview,
  setShowOverview,
  infoMetrics,
  loadInfoOverview,
  showConsole,
  setShowConsole,
  cliInput,
  setCliInput,
  cliOutput,
  runCliCommand,
}) => {
  const { t } = useI18n();

  return (
    <>
      <div className="fs-rule" />

      {/* 3. `实例概览` (`RedisWorkbench.swift:388-452`) */}
      <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <button
            type="button"
            onClick={() => setShowOverview((v) => !v)}
            style={{
              background: "transparent",
              border: "none",
              color: "var(--fs-ink)",
              display: "inline-flex",
              alignItems: "center",
              gap: 5,
              fontSize: 13,
              fontWeight: 600,
              cursor: "pointer",
              padding: 0,
            }}
          >
            {showOverview ? (
              <ChevronDown size={13} />
            ) : (
              <ChevronRight size={13} />
            )}
            <span>{t("实例概览")}</span>
          </button>
          <button
            className="fs-btn compact"
            onClick={() => void loadInfoOverview(sessionId)}
          >
            {t("db.refresh")}
          </button>
        </div>

        {showOverview && (
          <div
            style={{
              display: "grid",
              gridTemplateColumns: "repeat(3, minmax(0, 1fr))",
              gap: 12,
            }}
          >
            {[
              {
                title: t("服务器"),
                rows: [
                  [t("Redis 版本"), infoMetrics.redis_version || "—"],
                  [t("操作系统"), infoMetrics.os || "—"],
                  [t("架构位数"), infoMetrics.arch_bits || "—"],
                  [t("进程 ID"), infoMetrics.process_id || "—"],
                  [
                    t("运行时间"),
                    infoMetrics.uptime_in_seconds
                      ? `${infoMetrics.uptime_in_seconds} ${t("秒")}`
                      : "—",
                  ],
                ],
              },
              {
                title: t("内存"),
                rows: [
                  [t("当前使用"), infoMetrics.used_memory_human || "—"],
                  [t("峰值"), infoMetrics.used_memory_peak_human || "—"],
                  [t("常驻内存"), infoMetrics.used_memory_rss_human || "—"],
                  [t("Lua 内存"), infoMetrics.used_memory_lua_human || "—"],
                ],
              },
              {
                title: t("状态"),
                rows: [
                  [t("当前客户端"), infoMetrics.connected_clients || "—"],
                  [
                    t("累计连接"),
                    infoMetrics.total_connections_received || "—",
                  ],
                  [t("累计命令"), infoMetrics.total_commands_processed || "—"],
                  [
                    t("每秒命令"),
                    infoMetrics.instantaneous_ops_per_sec || "—",
                  ],
                ],
              },
            ].map((card) => (
              <div
                key={card.title}
                style={{
                  padding: 10,
                  borderRadius: 5,
                  background: "var(--fs-listing)",
                  display: "flex",
                  flexDirection: "column",
                  gap: 7,
                }}
              >
                <strong style={{ fontSize: 13 }}>{card.title}</strong>
                <div className="fs-rule" />
                {card.rows.map(([lbl, val]) => (
                  <div
                    key={lbl}
                    style={{
                      display: "flex",
                      justifyContent: "space-between",
                      gap: 6,
                      fontSize: 11.5,
                    }}
                  >
                    <span style={{ color: "var(--fs-muted)" }}>{lbl}</span>
                    <span
                      className="fs-mono"
                      style={{
                        textAlign: "right",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {val}
                    </span>
                  </div>
                ))}
              </div>
            ))}
          </div>
        )}
      </div>

      <div className="fs-rule" />

      {/* 4. `命令控制台` (`RedisWorkbench.swift:460-479`) */}
      <WorkbenchDisclosure
        title={t("命令控制台")}
        open={showConsole}
        onToggle={() => setShowConsole((v) => !v)}
      >
        <RedisCliConsoleBody
          cliInput={cliInput}
          setCliInput={setCliInput}
          cliOutput={cliOutput}
          dbIndex={dbIndex}
          runCliCommand={runCliCommand}
        />
      </WorkbenchDisclosure>
    </>
  );
};

const RedisCliConsoleBody: React.FC<{
  cliInput: string;
  setCliInput: (val: string) => void;
  cliOutput: string;
  dbIndex: string;
  runCliCommand: (cmd: string) => Promise<void>;
}> = ({ cliInput, setCliInput, cliOutput, dbIndex, runCliCommand }) => {
  const { t } = useI18n();
  const [history, setHistory] = React.useState<string[]>([]);
  const [histCursor, setHistCursor] = React.useState<number>(-1);

  const submitCmd = () => {
    const trimmed = cliInput.trim();
    if (!trimmed) return;
    setHistory((prev) =>
      prev[0] === trimmed ? prev : [trimmed, ...prev.slice(0, 99)]
    );
    setHistCursor(-1);
    void runCliCommand(trimmed);
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <div style={{ display: "flex", gap: 6 }}>
        <input
          className="fs-input fs-mono"
          style={{ flex: 1 }}
          placeholder={t('例如 GET "demo key"')}
          value={cliInput}
          onChange={(e) => {
            setCliInput(e.target.value);
            setHistCursor(-1);
          }}
          onKeyDown={(e) => {
            if (e.key === "Enter" && cliInput.trim()) {
              submitCmd();
            } else if (e.key === "ArrowUp" && history.length > 0) {
              e.preventDefault();
              const next = Math.min(history.length - 1, histCursor + 1);
              setHistCursor(next);
              setCliInput(history[next]);
            } else if (e.key === "ArrowDown") {
              e.preventDefault();
              if (histCursor <= 0) {
                setHistCursor(-1);
                setCliInput("");
              } else {
                const next = histCursor - 1;
                setHistCursor(next);
                setCliInput(history[next]);
              }
            }
          }}
        />
        <button className="fs-btn compact" onClick={submitCmd}>
          {t("运行")}
        </button>
      </div>
      <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
        {t(
          "在 DB %@ 执行一条数据或诊断命令。带空格的参数用双引号；写入需确认。",
          dbIndex
        )}
      </div>
      {cliOutput && (
        <pre
          className="fs-mono"
          style={{
            margin: 0,
            height: 150,
            overflow: "auto",
            padding: 8,
            borderRadius: 5,
            background: "var(--fs-listing)",
            fontSize: 11,
            userSelect: "text",
          }}
        >
          {cliOutput}
        </pre>
      )}
    </div>
  );
};

export interface RedisModalsProps {
  profile: ConnectionProfile;
  sessionId: number | null;
  dbIndex: string;
  editSheet: RedisEditSheetState | null;
  setEditSheet: (next: RedisEditSheetState | null) => void;
  editSheetTitle: (action: RedisEditActionKind, kType: string) => string;
  reviewEditSheet: () => void;
  executeEditSheet: () => Promise<void>;
  pendingWriteCmd: string | null;
  setPendingWriteCmd: (cmd: string | null) => void;
  runCliCommand: (cmd: string, confirmed?: boolean) => Promise<void>;
}

export const RedisModals: React.FC<RedisModalsProps> = ({
  profile,
  sessionId,
  dbIndex,
  editSheet,
  setEditSheet,
  editSheetTitle,
  reviewEditSheet,
  executeEditSheet,
  pendingWriteCmd,
  setPendingWriteCmd,
  runCliCommand,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* 1:1 `RedisEditSheet` (`450px` 2-step confirmation modal, `RedisWorkbench.swift:565-667`) */}
      {editSheet && sessionId != null && (
        <div className="fs-modal-backdrop" onClick={() => setEditSheet(null)}>
          <div
            className="fs-modal"
            style={{
              width: 450,
              background: "var(--fs-surface)",
              padding: 16,
              gap: 10,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div style={{ fontSize: 17, fontWeight: 600 }}>
              {editSheetTitle(editSheet.action, editSheet.keyType)}
            </div>
            <div style={{ fontSize: 12, color: "var(--fs-muted)" }}>
              {profile.name} / DB {dbIndex}
            </div>

            {editSheet.pendingSummary ? (
              <>
                <pre
                  className="fs-mono"
                  style={{
                    margin: 0,
                    padding: 8,
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-word",
                    fontSize: 11.5,
                  }}
                >
                  {editSheet.pendingSummary}
                </pre>
                <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
                  {t("确认后仅发送一次操作。Redis 不会保留撤销记录。")}
                </div>
                <div
                  style={{
                    display: "flex",
                    justifyContent: "flex-end",
                    gap: 8,
                  }}
                >
                  <button
                    className="fs-btn"
                    onClick={() =>
                      setEditSheet({ ...editSheet, pendingSummary: null })
                    }
                  >
                    {t("返回编辑")}
                  </button>
                  <button
                    className={`fs-btn ${
                      editSheet.action === "delete"
                        ? "fs-btn-danger"
                        : "fs-btn-primary"
                    }`}
                    onClick={() => void executeEditSheet()}
                  >
                    {t("确认")}
                    {editSheetTitle(editSheet.action, editSheet.keyType)}
                  </button>
                </div>
              </>
            ) : (
              <>
                {editSheet.action !== "create" && (
                  <div className="fs-mono" style={{ fontSize: 12 }}>
                    {t("目标键")}：{editSheet.targetKey}
                  </div>
                )}

                {(editSheet.action === "create" ||
                  editSheet.action === "put" ||
                  editSheet.action === "lset" ||
                  editSheet.action === "rename") && (
                  <div style={{ maxWidth: 180 }}>
                    <WorkbenchSegmented
                      value={editSheet.encoding}
                      onChange={(encoding) =>
                        setEditSheet({ ...editSheet, encoding })
                      }
                      items={[
                        { value: "UTF-8", label: "UTF-8" },
                        { value: "Base64", label: "Base64" },
                      ]}
                    />
                  </div>
                )}

                {editSheet.action === "create" && (
                  <>
                    <input
                      autoFocus
                      className="fs-input fs-mono"
                      placeholder={t("键名")}
                      value={editSheet.keyName}
                      onChange={(e) =>
                        setEditSheet({ ...editSheet, keyName: e.target.value })
                      }
                    />
                    <WorkbenchSegmented
                      value={editSheet.keyType}
                      onChange={(keyType) =>
                        setEditSheet({ ...editSheet, keyType })
                      }
                      items={[
                        { value: "string", label: "string" },
                        { value: "hash", label: "hash" },
                        { value: "list", label: "list" },
                        { value: "set", label: "set" },
                        { value: "zset", label: "zset" },
                        { value: "stream", label: "stream" },
                      ]}
                    />
                  </>
                )}

                {editSheet.action === "lset" && (
                  <>
                    <div className="fs-mono" style={{ fontSize: 11.5 }}>
                      {t("列表下标 (Index)")}：{editSheet.fieldOrScore}
                    </div>
                    <textarea
                      autoFocus
                      className="fs-textarea fs-mono"
                      style={{ height: 80 }}
                      value={editSheet.value}
                      onChange={(e) =>
                        setEditSheet({ ...editSheet, value: e.target.value })
                      }
                    />
                  </>
                )}

                {(editSheet.action === "create" ||
                  editSheet.action === "put") && (
                  <>
                    {(editSheet.keyType === "hash" ||
                      editSheet.keyType === "stream") && (
                      <input
                        className="fs-input fs-mono"
                        placeholder={
                          editSheet.keyType === "stream"
                            ? t("Stream 字段名（默认 payload）")
                            : t("字段（可为空）")
                        }
                        value={editSheet.fieldOrScore}
                        onChange={(e) =>
                          setEditSheet({
                            ...editSheet,
                            fieldOrScore: e.target.value,
                          })
                        }
                      />
                    )}
                    <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
                      {editSheet.keyType === "set" ||
                      editSheet.keyType === "zset"
                        ? t("成员（可为空）")
                        : t("值（可为空）")}
                    </div>
                    <textarea
                      className="fs-textarea fs-mono"
                      style={{ height: 74 }}
                      value={editSheet.value}
                      onChange={(e) =>
                        setEditSheet({ ...editSheet, value: e.target.value })
                      }
                    />
                    {editSheet.keyType === "zset" && (
                      <input
                        className="fs-input fs-mono"
                        placeholder={t("分数（如 1.5）")}
                        value={editSheet.fieldOrScore}
                        onChange={(e) =>
                          setEditSheet({
                            ...editSheet,
                            fieldOrScore: e.target.value,
                          })
                        }
                      />
                    )}
                  </>
                )}

                {editSheet.action === "rename" && (
                  <input
                    autoFocus
                    className="fs-input fs-mono"
                    placeholder={t("新键名（不覆盖现有键）")}
                    value={editSheet.keyName}
                    onChange={(e) =>
                      setEditSheet({ ...editSheet, keyName: e.target.value })
                    }
                  />
                )}

                {editSheet.action === "expire" && (
                  <input
                    autoFocus
                    className="fs-input fs-mono"
                    placeholder={t("有效期（秒，最多一年）")}
                    value={editSheet.ttlSeconds}
                    onChange={(e) =>
                      setEditSheet({
                        ...editSheet,
                        ttlSeconds: e.target.value,
                      })
                    }
                  />
                )}

                {editSheet.action === "delete" && (
                  <div>{t("将删除整个键及其所有内容。")}</div>
                )}

                {editSheet.action === "persist" && (
                  <div>{t("此键将不再自动过期。")}</div>
                )}

                {editSheet.error && (
                  <div style={{ color: "var(--fs-error)", fontSize: 11.5 }}>
                    {editSheet.error}
                  </div>
                )}

                <div
                  style={{
                    display: "flex",
                    justifyContent: "flex-end",
                    gap: 8,
                  }}
                >
                  <button
                    className="fs-btn"
                    onClick={() => setEditSheet(null)}
                  >
                    {t("common.cancel")}
                  </button>
                  <button
                    className="fs-btn fs-btn-primary"
                    onClick={reviewEditSheet}
                  >
                    {t("查看确认")}
                  </button>
                </div>
              </>
            )}
          </div>
        </div>
      )}

      {pendingWriteCmd && (
        <WorkbenchConfirmAlert
          title={t("执行 Redis 写入？")}
          message={`${t("目标")}：${profile.name} (${profile.host}:${
            profile.port
          }) / DB ${dbIndex}\n${t("命令")}：${pendingWriteCmd}\n${t(
            "此命令会更改数据，执行后不会自动撤销或重试。"
          )}`}
          confirmLabel={t("执行写入")}
          danger
          onCancel={() => setPendingWriteCmd(null)}
          onConfirm={() => {
            const cmd = pendingWriteCmd;
            setPendingWriteCmd(null);
            void runCliCommand(cmd, true);
          }}
        />
      )}
    </>
  );
};
