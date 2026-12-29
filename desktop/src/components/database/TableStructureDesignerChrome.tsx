import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  Check,
  Copy,
  Eye,
  Layers,
  Plus,
  RefreshCw,
  RotateCcw,
} from "lucide-react";
import { useI18n } from "../../i18n";
import type { CreateTableDraft } from "../../types";
import { SyntaxCodeEditor, WorkbenchSegmented } from "../WorkbenchChrome";
import type { ExistingTableStagedPlan } from "./tableStructureDdlHelpers";

export type DesignerSubTab = "columns" | "indexes" | "foreignKeys" | "ddl";

export const TableDesignerTopToolbar: React.FC<{
  isNewTable: boolean;
  qualifiedTarget: string;
  subTab: DesignerSubTab;
  onChangeSubTab: (next: DesignerSubTab) => void;
  activeColCount: number;
  activeIdxCount: number;
  foreignKeyCount: number;
  canMutate: boolean;
  readOnlyLocked: boolean;
  engine: string;
  loading: boolean;
  saving: boolean;
  onAppendNewColumn: () => void;
  onAppendNewIndex: () => void;
  onStartAddFk: () => void;
  onRefresh: () => void;
}> = ({
  isNewTable,
  qualifiedTarget,
  subTab,
  onChangeSubTab,
  activeColCount,
  activeIdxCount,
  foreignKeyCount,
  canMutate,
  readOnlyLocked,
  engine,
  loading,
  saving,
  onAppendNewColumn,
  onAppendNewIndex,
  onStartAddFk,
  onRefresh,
}) => {
  const { t } = useI18n();
  return (
    <div
      className="fs-pane-bar"
      style={{ height: 36, minHeight: 36, gap: 10 }}
    >
      <strong style={{ fontSize: 12.5 }}>
        {isNewTable
          ? `${t("新建数据表")} · ${qualifiedTarget}`
          : `${t("db.designTable")} · ${qualifiedTarget}`}
      </strong>
      <WorkbenchSegmented
        value={subTab}
        onChange={onChangeSubTab}
        items={[
          {
            value: "columns",
            label: `${t("db.tabColumns")} (${activeColCount})`,
          },
          {
            value: "indexes",
            label: `${t("db.tabIndexes")} (${activeIdxCount})`,
          },
          ...(!isNewTable
            ? [
                {
                  value: "foreignKeys" as const,
                  label: `${t("db.tabForeignKeys")} (${foreignKeyCount})`,
                },
              ]
            : []),
          { value: "ddl", label: t("db.tabDdl") },
        ]}
      />
      <div style={{ flex: 1 }} />
      {subTab === "columns" && (
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={!canMutate}
          onClick={onAppendNewColumn}
        >
          <Plus size={11} />
          <span>新增字段</span>
        </button>
      )}
      {subTab === "indexes" && (
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={!canMutate}
          onClick={onAppendNewIndex}
        >
          <Plus size={11} />
          <span>新增索引</span>
        </button>
      )}
      {subTab === "foreignKeys" && !isNewTable && engine !== "clickhouse" && (
        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={readOnlyLocked}
          onClick={onStartAddFk}
        >
          <Plus size={11} />
          <span>新增外键</span>
        </button>
      )}
      {!isNewTable && (
        <button
          type="button"
          className="fs-btn compact"
          disabled={loading || saving}
          onClick={onRefresh}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
      )}
    </div>
  );
};

export const NewTableMetadataStrip: React.FC<{
  engine: string;
  newTableSchema: string;
  onChangeSchema: (next: string) => void;
  newTableName: string;
  onChangeName: (next: string) => void;
  newTableComment: string;
  onChangeComment: (next: string) => void;
}> = ({
  engine,
  newTableSchema,
  onChangeSchema,
  newTableName,
  onChangeName,
  newTableComment,
  onChangeComment,
}) => {
  const { t } = useI18n();
  return (
    <div
      style={{
        padding: "7px 12px",
        borderBottom: "1px solid var(--fs-track)",
        background: "var(--fs-listing)",
        display: "flex",
        alignItems: "center",
        gap: 10,
        fontSize: 11.5,
      }}
    >
      {["postgres", "kingbase", "sqlserver"].includes(engine) && (
        <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
          <span style={{ color: "var(--fs-muted)" }}>Schema</span>
          <input
            className="fs-input fs-mono"
            style={{ width: 104, height: 25 }}
            placeholder="public"
            value={newTableSchema}
            onChange={(e) => onChangeSchema(e.target.value)}
          />
        </div>
      )}
      <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
        <strong>{t("表名")}</strong>
        <input
          autoFocus
          className="fs-input fs-mono"
          style={{ width: 210, height: 25 }}
          placeholder="例如 user_orders"
          value={newTableName}
          onChange={(e) => onChangeName(e.target.value)}
        />
      </div>
      {engine !== "sqlite" && engine !== "sqlserver" && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 5,
            flex: 1,
            maxWidth: 320,
          }}
        >
          <span style={{ color: "var(--fs-muted)", whiteSpace: "nowrap" }}>
            表注释
          </span>
          <input
            className="fs-input"
            style={{ flex: 1, height: 25 }}
            placeholder="选填表用途说明"
            value={newTableComment}
            onChange={(e) => onChangeComment(e.target.value)}
          />
        </div>
      )}
    </div>
  );
};

export const TableStructureStagedCommitBar: React.FC<{
  isNewTable: boolean;
  activeColCount: number;
  existingTablePlan: ExistingTableStagedPlan;
  newTableCreateDraft: { draft: CreateTableDraft | null; ddl: string | null };
  canMutate: boolean;
  saving: boolean;
  showDdlPreview: boolean;
  onToggleDdlPreview: () => void;
  onApply: () => void;
  onDiscard: () => void;
}> = ({
  isNewTable,
  activeColCount,
  existingTablePlan,
  newTableCreateDraft,
  canMutate,
  saving,
  showDdlPreview,
  onToggleDdlPreview,
  onApply,
  onDiscard,
}) => (
  <div
    style={{
      borderBottom: "1px solid var(--fs-track)",
      background: "var(--fs-selected)",
      display: "flex",
      flexDirection: "column",
    }}
  >
    <div
      style={{
        padding: "6px 12px",
        display: "flex",
        alignItems: "center",
        gap: 8,
        fontSize: 11.5,
      }}
    >
      <Layers size={12} color="var(--fs-accent)" />
      <strong style={{ color: "var(--fs-ink)" }}>
        {isNewTable
          ? `新建表草稿 · ${activeColCount} 个字段`
          : `已暂存 ${existingTablePlan.changeCount} 项结构变更`}
      </strong>
      {!isNewTable && existingTablePlan.hasInvalid && (
        <span style={{ color: "var(--fs-warning)", fontSize: 11 }}>
          （请补全新增字段或索引名称）
        </span>
      )}
      <div style={{ flex: 1 }} />
      <button
        type="button"
        className="fs-btn fs-btn-primary compact"
        disabled={
          !canMutate ||
          (isNewTable
            ? !newTableCreateDraft.draft
            : existingTablePlan.hasInvalid ||
              existingTablePlan.previewLines.length === 0)
        }
        onClick={onApply}
      >
        <Check size={11} />
        <span>
          {saving
            ? "正在保存…"
            : isNewTable
            ? "创建数据表 (⌘S)"
            : "保存修改 (⌘S)"}
        </span>
      </button>
      <button
        type="button"
        className="fs-btn compact"
        onClick={onToggleDdlPreview}
      >
        <Eye size={11} />
        <span>{showDdlPreview ? "收起 DDL" : "预览 DDL"}</span>
      </button>
      <button
        type="button"
        className="fs-btn compact"
        disabled={saving}
        onClick={onDiscard}
      >
        <RotateCcw size={11} />
        <span>{isNewTable ? "重置" : "放弃修改"}</span>
      </button>
    </div>

    {showDdlPreview && (
      <pre
        className="fs-mono"
        style={{
          margin: 0,
          padding: "8px 12px",
          borderTop: "1px solid var(--fs-track)",
          background: "var(--fs-listing)",
          color: "var(--fs-accent)",
          fontSize: 11,
          maxHeight: 112,
          overflow: "auto",
        }}
      >
        {isNewTable
          ? newTableCreateDraft.ddl || "-- 请先填写有效表名与字段定义"
          : existingTablePlan.previewLines.map((s) => `${s};`).join("\n")}
      </pre>
    )}
  </div>
);

export const TableDdlPreviewTab: React.FC<{
  isNewTable: boolean;
  newTableDdl: string | null;
  ddlText: string;
  onStatusMessage: (msg: string) => void;
}> = ({ isNewTable, newTableDdl, ddlText, onStatusMessage }) => {
  const { t } = useI18n();
  const activeSql = isNewTable ? newTableDdl : ddlText;
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 8,
        flex: 1,
        minHeight: 0,
      }}
    >
      <div style={{ display: "flex", justifyContent: "flex-end" }}>
        <button
          type="button"
          className="fs-btn compact"
          disabled={!activeSql}
          onClick={async () => {
            const text = activeSql || "";
            if (text) {
              await writeText(text);
              onStatusMessage(t("common.copied"));
            }
          }}
        >
          <Copy size={11} />
          <span>{t("复制 SQL")}</span>
        </button>
      </div>
      <SyntaxCodeEditor
        readOnly
        language="sql"
        value={
          isNewTable
            ? newTableDdl || "-- 请先填写有效表名与字段定义"
            : ddlText || "--"
        }
        style={{ flex: 1, minHeight: 240 }}
      />
    </div>
  );
};
