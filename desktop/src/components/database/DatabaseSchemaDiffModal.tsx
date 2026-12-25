import React, { useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { ArrowRightLeft, Copy, Play, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  DbSchemaDiffResult,
  DbSessionSummary,
} from "../../types";
import {
  type DropdownChoice,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../common/WorkbenchControls";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";

export const DatabaseSchemaDiffModal: React.FC<{
  open: boolean;
  currentProfile: ConnectionProfile;
  session: DbSessionSummary;
  allDbProfiles: ConnectionProfile[];
  onOpenSqlInEditor?: (sql: string) => void;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}> = ({
  open,
  currentProfile,
  session,
  allDbProfiles,
  onOpenSqlInEditor,
  onClose,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const candidates = useMemo(() => {
    const list = allDbProfiles.filter((p) => p.kind === "database");
    return list.some((p) => p.id === currentProfile.id)
      ? list
      : [currentProfile, ...list];
  }, [allDbProfiles, currentProfile]);

  const [sourceProfileId, setSourceProfileId] = useState(currentProfile.id);
  const [sourceDb, setSourceDb] = useState(
    session.database || currentProfile.database || ""
  );
  const [targetProfileId, setTargetProfileId] = useState(
    () =>
      candidates.find((p) => p.id !== currentProfile.id)?.id ||
      currentProfile.id
  );
  const [targetDb, setTargetDb] = useState(
    () =>
      candidates.find((p) => p.id !== currentProfile.id)?.database ||
      session.database ||
      ""
  );
  const [busy, setBusy] = useState(false);
  const [diffResult, setDiffResult] = useState<DbSchemaDiffResult | null>(null);
  const [activeTab, setActiveTab] = useState<"diff" | "forward" | "rollback">(
    "diff"
  );
  const [err, setErr] = useState<string | null>(null);

  if (!open) return null;

  const profileChoices: DropdownChoice<string>[] = candidates.map((p) => ({
    value: p.id,
    label: `${p.name} (${p.engine.toUpperCase()})`,
  }));

  const runDiff = async () => {
    if (!sourceDb.trim() || !targetDb.trim() || busy) return;
    setBusy(true);
    setErr(null);
    try {
      const res = await Backend.dbDiffSchemas({
        sourceProfileId,
        sourceDatabase: sourceDb.trim(),
        targetProfileId,
        targetDatabase: targetDb.trim(),
      });
      setDiffResult(res);
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 720,
          maxHeight: "86vh",
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 11,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong style={{ fontSize: 15 }}>{t("db.schemaDiffTitle")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <div
          style={{
            display: "grid",
            gridTemplateColumns: "1fr 1fr",
            gap: 10,
            padding: 10,
            borderRadius: 6,
            background: "var(--fs-listing)",
            fontSize: 11.5,
          }}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
            <strong style={{ color: "var(--fs-good)" }}>
              {t("db.schemaDiffSource")}
            </strong>
            <WorkbenchDropdown
              value={sourceProfileId}
              choices={profileChoices}
              onChange={(pid) => {
                setSourceProfileId(pid);
                const found = candidates.find((p) => p.id === pid);
                if (found?.database) setSourceDb(found.database);
              }}
            />
            <input
              className="fs-input"
              placeholder="Database / Catalog"
              value={sourceDb}
              onChange={(e) => setSourceDb(e.target.value)}
            />
          </div>

          <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
            <strong style={{ color: "var(--fs-copper, #F39C75)" }}>
              {t("db.schemaDiffTarget")}
            </strong>
            <WorkbenchDropdown
              value={targetProfileId}
              choices={profileChoices}
              onChange={(pid) => {
                setTargetProfileId(pid);
                const found = candidates.find((p) => p.id === pid);
                if (found?.database) setTargetDb(found.database);
              }}
            />
            <input
              className="fs-input"
              placeholder="Database / Catalog"
              value={targetDb}
              onChange={(e) => setTargetDb(e.target.value)}
            />
          </div>
        </div>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <WorkbenchSegmented
            value={activeTab}
            onChange={setActiveTab}
            options={[
              { value: "diff", label: "Visual Diff" },
              { value: "forward", label: t("db.schemaDiffForwardSql") },
              { value: "rollback", label: t("db.schemaDiffRollbackSql") },
            ]}
          />
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={busy || !sourceDb.trim() || !targetDb.trim()}
            onClick={() => void runDiff()}
          >
            <ArrowRightLeft size={12} />
            <span>{busy ? t("处理中…") : t("db.schemaDiffRun")}</span>
          </button>
        </div>

        {err && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>
        )}

        <div
          style={{
            flex: 1,
            minHeight: 230,
            maxHeight: 380,
            overflowY: "auto",
            borderRadius: 6,
            background: "var(--fs-listing)",
            padding: 10,
            display: "flex",
            flexDirection: "column",
            gap: 6,
          }}
        >
          {!diffResult ? (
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
              {t("db.schemaDiffRun")}
            </div>
          ) : activeTab === "diff" ? (
            diffResult.tables.map((tbl) => {
              const color =
                tbl.status === "onlyInSource"
                  ? "var(--fs-good)"
                  : tbl.status === "onlyInTarget"
                  ? "var(--fs-error)"
                  : tbl.status === "modified"
                  ? "var(--fs-warning)"
                  : "var(--fs-muted)";
              return (
                <div
                  key={tbl.tableName}
                  style={{
                    padding: "7px 10px",
                    borderRadius: 5,
                    background: "var(--fs-surface)",
                    borderLeft: `3px solid ${color}`,
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      justifyContent: "space-between",
                      fontSize: 12,
                    }}
                  >
                    <strong>{tbl.tableName}</strong>
                    <span className="fs-mono" style={{ color, fontSize: 11 }}>
                      {tbl.status === "onlyInSource"
                        ? "+ CREATE"
                        : tbl.status === "onlyInTarget"
                        ? "- EXTRA IN TARGET"
                        : tbl.status.toUpperCase()}
                    </span>
                  </div>
                  {[...tbl.columnDiffs, ...tbl.indexDiffs].map((line, i) => (
                    <div
                      key={i}
                      className="fs-mono"
                      style={{
                        fontSize: 11,
                        color: line.startsWith("+")
                          ? "var(--fs-good)"
                          : line.startsWith("-")
                          ? "var(--fs-error)"
                          : "var(--fs-muted)",
                      }}
                    >
                      {line}
                    </div>
                  ))}
                </div>
              );
            })
          ) : (
            <SyntaxCodeEditor
              language="sql"
              readOnly
              value={
                activeTab === "forward"
                  ? diffResult.forwardSql
                  : diffResult.rollbackSql
              }
              onChange={() => {}}
              style={{ flex: 1, minHeight: 200 }}
            />
          )}
        </div>

        {diffResult && (
          <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
            <button
              type="button"
              className="fs-btn compact"
              onClick={async () => {
                const sql =
                  activeTab === "rollback"
                    ? diffResult.rollbackSql
                    : diffResult.forwardSql;
                await writeText(sql);
                onStatusMessage(t("common.copied"));
              }}
            >
              <Copy size={11} />
              <span>{t("common.copy")}</span>
            </button>
            {onOpenSqlInEditor && (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                onClick={() => {
                  onOpenSqlInEditor(
                    activeTab === "rollback"
                      ? diffResult.rollbackSql
                      : diffResult.forwardSql
                  );
                  onClose();
                }}
              >
                <Play size={11} />
                <span>{t("db.newQuery")}</span>
              </button>
            )}
          </div>
        )}
      </div>
    </div>,
    document.body
  );
};
