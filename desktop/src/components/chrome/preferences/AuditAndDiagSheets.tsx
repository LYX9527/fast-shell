import React, { useCallback, useEffect, useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ChevronDown,
  ChevronRight,
  Download,
  Search,
  Trash2,
} from "lucide-react";
import { Backend, callBackend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  SystemEnvironmentInfo,
  TerminalAuditRecord,
} from "../../../types";
import {
  WorkbenchCheckbox,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
} from "../WorkbenchControls";

function formatAuditTimestamp(ms: number): string {
  if (!ms) return "—";
  const d = new Date(ms);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(
    d.getHours()
  )}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

function resolveAuditDirFromSettingsPath(
  settingsPath: string | undefined,
  platform: string
): string | null {
  if (!settingsPath) return null;
  const sep = platform === "windows" || settingsPath.includes("\\") ? "\\" : "/";
  const idx = Math.max(
    settingsPath.lastIndexOf("/"),
    settingsPath.lastIndexOf("\\")
  );
  if (idx <= 0) return null;
  return `${settingsPath.slice(0, idx)}${sep}TerminalCommandAudit-v1`;
}

export const CommandAuditSettingsSection: React.FC<{
  envInfo: SystemEnvironmentInfo | null;
}> = ({ envInfo }) => {
  const { t, platform } = useI18n();
  const [keyword, setKeyword] = useState("");
  const [decision, setDecision] = useState("all");
  const [useDateFilter, setUseDateFilter] = useState(false);
  const [sinceDateStr, setSinceDateStr] = useState(() =>
    new Date().toISOString().slice(0, 10)
  );
  const [records, setRecords] = useState<TerminalAuditRecord[]>([]);
  const [expandedIds, setExpandedIds] = useState<Record<string, boolean>>({});
  const [loading, setLoading] = useState(false);
  const [confirmClear, setConfirmClear] = useState(false);
  const [notice, setNotice] = useState<{ ok: boolean; text: string } | null>(
    null
  );

  const computeSinceEpochMs = useCallback((): number | null => {
    if (!useDateFilter || !sinceDateStr) return null;
    const parsed = Date.parse(`${sinceDateStr}T00:00:00`);
    return Number.isFinite(parsed) ? parsed : null;
  }, [useDateFilter, sinceDateStr]);

  const runSearch = useCallback(async () => {
    if (!isTauriRuntime()) return;
    setLoading(true);
    setNotice(null);
    try {
      const list = await Backend.auditSearch(
        keyword,
        decision,
        computeSinceEpochMs()
      );
      setRecords(list);
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    } finally {
      setLoading(false);
    }
  }, [keyword, decision, computeSinceEpochMs]);

  useEffect(() => {
    void runSearch();
  }, [runSearch]);

  const handleExport = async () => {
    setNotice(null);
    try {
      const out = await saveFileDialog({
        defaultPath: "FastShell-CommandAudit.json",
        filters: [{ name: "JSON", extensions: ["json"] }],
      });
      if (!out || typeof out !== "string") return;
      const count = await Backend.auditExport(
        keyword,
        decision,
        out,
        computeSinceEpochMs()
      );
      setNotice({
        ok: true,
        text: `${t("已导出审计记录")}（${count} ${t("条")}）`,
      });
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    }
  };

  const handleClearAudit = async () => {
    setConfirmClear(false);
    setNotice(null);
    setLoading(true);
    try {
      let cleared = false;
      try {
        await callBackend("audit_clear");
        cleared = true;
      } catch {
        // Fallback: remove TerminalCommandAudit-v1 directory via localAgentExec
      }
      if (!cleared && isTauriRuntime()) {
        const auditDir = resolveAuditDirFromSettingsPath(
          envInfo?.settingsPath,
          platform
        );
        if (auditDir) {
          if (platform === "windows") {
            await Backend.localAgentExec(["cmd", "/C", "rmdir", "/S", "/Q", auditDir]);
          } else {
            await Backend.localAgentExec(["/bin/rm", "-rf", auditDir]);
          }
        }
      }
      setRecords([]);
      setExpandedIds({});
      setNotice({ ok: true, text: t("已清空终端命令审计记录。") });
    } catch (e) {
      setNotice({ ok: false, text: String(e) });
    } finally {
      setLoading(false);
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 11 }}>
      <div>
        <div style={{ fontSize: 13, fontWeight: 600 }}>
          {t("终端命令审计")} (TerminalCommandAudit-v1)
        </div>
        <div style={{ fontSize: 11, color: "var(--fs-muted)", marginTop: 3 }}>
          {t(
            "终端助手的命令、送审信息和标准输出/错误摘要按捕获范围保存在本机。点击任意记录可展开查看 stdout / stderr。"
          )}
        </div>
      </div>

      {/* Filter Bar */}
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          gap: 8,
          padding: 9,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
        }}
      >
        <div className="fs-field-box">
          <Search size={13} color="var(--fs-accent)" />
          <input
            placeholder={t("按命令、用途或作用域关键词筛选…")}
            value={keyword}
            onChange={(e) => setKeyword(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") void runSearch();
            }}
          />
        </div>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            flexWrap: "wrap",
          }}
        >
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("审查结论")}
          </span>
          <WorkbenchDropdown
            value={decision}
            compact
            choices={[
              { value: "all", label: t("全部") },
              { value: "allow", label: "allow" },
              { value: "ask", label: "ask" },
              { value: "deny", label: "deny" },
            ]}
            onChange={setDecision}
            style={{ width: 116 }}
          />
          <WorkbenchCheckbox
            checked={useDateFilter}
            onChange={setUseDateFilter}
            label={t("起始日期")}
          />
          {useDateFilter && (
            <input
              type="date"
              className="fs-input fs-mono"
              style={{ width: 136, height: 24, fontSize: 11 }}
              value={sinceDateStr}
              onChange={(e) => setSinceDateStr(e.target.value)}
            />
          )}
          <div style={{ flex: 1 }} />
          <button
            type="button"
            className="fs-btn compact"
            disabled={loading}
            onClick={() => void runSearch()}
          >
            {t("检索")}
          </button>
        </div>
      </div>

      {loading && <div className="fs-activity-line" />}

      {/* Audit Records List with Expandable stdout / stderr Excerpts */}
      <div
        style={{
          minHeight: 175,
          maxHeight: 245,
          overflowY: "auto",
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          padding: 6,
          display: "flex",
          flexDirection: "column",
          gap: 5,
        }}
      >
        {records.length === 0 ? (
          <div
            style={{
              padding: 12,
              fontSize: 11,
              color: "var(--fs-muted)",
              textAlign: "center",
            }}
          >
            {t("没有匹配的审计命令记录。")}
          </div>
        ) : (
          records.map((rec) => {
            const expanded = Boolean(expandedIds[rec.id]);
            const badgeClass =
              rec.decision === "allow"
                ? "fs-badge-good"
                : rec.decision === "deny"
                ? ""
                : "fs-badge-selected";
            return (
              <div
                key={rec.id}
                style={{
                  borderRadius: 5,
                  background: "var(--fs-surface)",
                  border: "1px solid var(--fs-track)",
                  overflow: "hidden",
                }}
              >
                <button
                  type="button"
                  onClick={() =>
                    setExpandedIds((prev) => ({
                      ...prev,
                      [rec.id]: !prev[rec.id],
                    }))
                  }
                  style={{
                    width: "100%",
                    padding: "7px 9px",
                    border: "none",
                    background: "transparent",
                    color: "var(--fs-ink)",
                    display: "flex",
                    alignItems: "center",
                    gap: 7,
                    cursor: "pointer",
                    textAlign: "left",
                  }}
                >
                  {expanded ? (
                    <ChevronDown size={12} color="var(--fs-muted)" />
                  ) : (
                    <ChevronRight size={12} color="var(--fs-muted)" />
                  )}
                  <span
                    className="fs-mono"
                    style={{
                      flex: 1,
                      fontSize: 11.5,
                      fontWeight: 600,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {rec.command}
                  </span>
                  <span
                    className={`fs-badge ${badgeClass}`}
                    style={
                      rec.decision === "deny"
                        ? {
                            background: "rgba(246, 164, 156, 0.16)",
                            color: "var(--fs-error)",
                          }
                        : undefined
                    }
                  >
                    {rec.decision}
                  </span>
                  {rec.exitCode !== null && rec.exitCode !== undefined && (
                    <span
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        color:
                          rec.exitCode === 0
                            ? "var(--fs-good)"
                            : "var(--fs-error)",
                      }}
                    >
                      exit {rec.exitCode}
                    </span>
                  )}
                  <span
                    className="fs-mono"
                    style={{ fontSize: 10, color: "var(--fs-muted)" }}
                  >
                    {formatAuditTimestamp(rec.timestampMs)}
                  </span>
                </button>

                {expanded && (
                  <div
                    style={{
                      padding: "6px 10px 9px 26px",
                      borderTop: "1px solid var(--fs-track)",
                      display: "flex",
                      flexDirection: "column",
                      gap: 6,
                      fontSize: 11,
                      userSelect: "text",
                    }}
                  >
                    <div
                      style={{
                        display: "flex",
                        gap: 12,
                        flexWrap: "wrap",
                        color: "var(--fs-muted)",
                      }}
                    >
                      <span>
                        {t("作用域")}：{rec.scope || "local"}
                      </span>
                      {rec.risk && (
                        <span>
                          {t("风险级别")}：{rec.risk}
                        </span>
                      )}
                      {rec.elapsedMs != null && (
                        <span>
                          {t("耗时")}：{rec.elapsedMs} ms
                        </span>
                      )}
                    </div>
                    {rec.purpose && (
                      <div style={{ color: "var(--fs-ink)" }}>
                        {t("用途")}：{rec.purpose}
                      </div>
                    )}

                    <div>
                      <div
                        style={{
                          fontSize: 10,
                          color: "var(--fs-muted)",
                          marginBottom: 2,
                        }}
                      >
                        stdout
                      </div>
                      <pre
                        className="fs-mono"
                        style={{
                          margin: 0,
                          padding: 6,
                          borderRadius: 4,
                          background: "var(--fs-listing)",
                          maxHeight: 96,
                          overflow: "auto",
                          whiteSpace: "pre-wrap",
                          wordBreak: "break-word",
                          fontSize: 10.5,
                        }}
                      >
                        {rec.stdoutPreview || "（无 stdout 输出）"}
                      </pre>
                    </div>

                    {rec.stderrPreview && (
                      <div>
                        <div
                          style={{
                            fontSize: 10,
                            color: "var(--fs-error)",
                            marginBottom: 2,
                          }}
                        >
                          stderr
                        </div>
                        <pre
                          className="fs-mono"
                          style={{
                            margin: 0,
                            padding: 6,
                            borderRadius: 4,
                            background: "var(--fs-listing)",
                            color: "var(--fs-error)",
                            maxHeight: 96,
                            overflow: "auto",
                            whiteSpace: "pre-wrap",
                            wordBreak: "break-word",
                            fontSize: 10.5,
                          }}
                        >
                          {rec.stderrPreview}
                        </pre>
                      </div>
                    )}
                  </div>
                )}
              </div>
            );
          })
        )}
      </div>

      {/* Actions Row */}
      <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={records.length === 0 || loading}
          onClick={() => void handleExport()}
        >
          <Download size={11} />
          <span>{t("导出审计 JSON…")}</span>
        </button>
        <button
          type="button"
          className="fs-btn fs-btn-danger compact"
          disabled={loading}
          onClick={() => setConfirmClear(true)}
        >
          <Trash2 size={11} />
          <span>{t("清空审计记录…")}</span>
        </button>
        <div style={{ flex: 1 }} />
        <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {`${records.length} ${t("条记录")}`}
        </span>
      </div>

      {notice && (
        <div
          style={{
            fontSize: 11,
            color: notice.ok ? "var(--fs-good)" : "var(--fs-warning)",
          }}
        >
          {notice.text}
        </div>
      )}

      {confirmClear && (
        <WorkbenchConfirmAlert
          title={t("清空全部终端命令审计记录？")}
          message={t("将永久移除本机保存的所有终端命令审计 JSON 文件，不可撤销。")}
          confirmLabel={t("清空记录")}
          danger
          onCancel={() => setConfirmClear(false)}
          onConfirm={() => void handleClearAudit()}
        />
      )}
    </div>
  );
};
