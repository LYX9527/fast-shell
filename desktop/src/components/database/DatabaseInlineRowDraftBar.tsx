import React, { useCallback, useEffect, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Check, Copy, Eye, Layers, RotateCcw } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  BatchCellEditItem,
  DbObjectEntry,
  DbSessionSummary,
  DbTablePage,
  InsertColumnAssignment,
} from "../../types";
import type {
  ActiveCellEditState,
  StagedGridBatchEditState,
  StagedInsertRowItem,
} from "./dbUtils";

export interface DatabaseInlineRowDraftBarProps {
  session: DbSessionSummary;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage;
  inlineEdit?: ActiveCellEditState | null;
  stagedBatchEdit: StagedGridBatchEditState | null;
  stagedInsertRows: StagedInsertRowItem[];
  stagedDeletedRows: number[];
  busy: boolean;
  onCommitAll: () => Promise<void>;
  onDiscardAll: () => void;
  onStatusMessage: (msg: string) => void;
}

/**
 * Unified Staged Changeset Bar for Table Data Grid:
 * Displays `待提交变更：修改 X 处 · 新增 Y 行 · 删除 Z 行` + `[提交更改 (⌘S)]` · `[预览 SQL]` · `[撤销全部]`
 */
export const DatabaseInlineRowDraftBar: React.FC<
  DatabaseInlineRowDraftBarProps
> = ({
  session,
  activeObject,
  tablePage,
  inlineEdit,
  stagedBatchEdit,
  stagedInsertRows,
  stagedDeletedRows,
  busy,
  onCommitAll,
  onDiscardAll,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [showPreview, setShowPreview] = useState(false);
  const [previewSql, setPreviewSql] = useState("");
  const [loadingPreview, setLoadingPreview] = useState(false);

  const deletedSet = new Set(stagedDeletedRows);
  const stagedCoords = (stagedBatchEdit?.coords ?? []).filter(
    (pt) => !deletedSet.has(pt.r)
  );
  const hasExtraActiveCell =
    inlineEdit != null &&
    !deletedSet.has(inlineEdit.r) &&
    !stagedCoords.some((pt) => pt.r === inlineEdit.r && pt.c === inlineEdit.c);

  const modifiedCount = stagedCoords.length + (hasExtraActiveCell ? 1 : 0);
  const insertedCount = stagedInsertRows.length;
  const deletedCount = stagedDeletedRows.length;

  const generatePreviewSql = useCallback(async () => {
    setLoadingPreview(true);
    try {
      const blocks: string[] = [];

      const edits: BatchCellEditItem[] = stagedCoords.map((coord) => {
        const ov = stagedBatchEdit?.cellOverrides?.[`${coord.r}-${coord.c}`];
        const isNull = ov ? ov.isNull : Boolean(stagedBatchEdit?.isNull);
        const value = isNull
          ? ""
          : ov
          ? ov.value
          : stagedBatchEdit?.value ?? "";
        return {
          rowIndex: coord.r,
          colIndex: coord.c,
          isNull,
          value,
        };
      });
      if (hasExtraActiveCell && inlineEdit) {
        edits.push({
          rowIndex: inlineEdit.r,
          colIndex: inlineEdit.c,
          isNull: inlineEdit.isNull,
          value: inlineEdit.isNull ? "" : inlineEdit.val,
        });
      }

      if (edits.length === 1) {
        const [sql] = await Backend.dbMutateCell({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          rowIndex: edits[0].rowIndex,
          colIndex: edits[0].colIndex,
          isNull: edits[0].isNull,
          value: edits[0].value,
          apply: false,
        });
        if (sql) blocks.push(sql);
      } else if (edits.length > 1) {
        const [sql] = await Backend.dbMutateBatchEdit({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          edits,
          apply: false,
        });
        if (sql) blocks.push(sql);
      }

      if (stagedInsertRows.length > 0) {
        const rowsPayload: InsertColumnAssignment[][] = stagedInsertRows.map(
          (row) =>
            Object.entries(row.fields)
              .filter(([, f]) => f.mode !== "default")
              .map(([idxStr, f]) => ({
                colIndex: Number(idxStr),
                isNull: f.mode === "null",
                value: f.mode === "null" ? "" : f.val,
              }))
        );
        if (rowsPayload.length === 1) {
          const [sql] = await Backend.dbMutateInsert({
            sessionId: session.sessionId,
            handle: activeObject.handle,
            cols: rowsPayload[0],
            apply: false,
          });
          if (sql) blocks.push(sql);
        } else {
          const [sql] = await Backend.dbMutateBatchInsert({
            sessionId: session.sessionId,
            handle: activeObject.handle,
            rows: rowsPayload,
            apply: false,
          });
          if (sql) blocks.push(sql);
        }
      }

      if (stagedDeletedRows.length > 0) {
        const [sql] = await Backend.dbMutateDelete({
          sessionId: session.sessionId,
          snapshotId: tablePage.snapshotId,
          rowIndices: [...stagedDeletedRows].sort((a, b) => a - b),
          apply: false,
        });
        if (sql) blocks.push(sql);
      }

      setPreviewSql(blocks.join("\n") || "-- 当前没有待提交的变更");
    } catch (err) {
      setPreviewSql(`-- SQL 预览生成失败: ${String(err)}`);
    } finally {
      setLoadingPreview(false);
    }
  }, [
    stagedCoords,
    stagedBatchEdit,
    hasExtraActiveCell,
    inlineEdit,
    stagedInsertRows,
    stagedDeletedRows,
    session.sessionId,
    tablePage.snapshotId,
    activeObject.handle,
  ]);

  useEffect(() => {
    if (showPreview) {
      void generatePreviewSql();
    }
  }, [
    showPreview,
    modifiedCount,
    insertedCount,
    deletedCount,
    stagedBatchEdit,
    stagedInsertRows,
  ]);

  if (modifiedCount === 0 && insertedCount === 0 && deletedCount === 0) {
    return null;
  }

  return (
    <div
      style={{
        borderBottom: "1px solid var(--fs-track)",
        background: "var(--fs-selected)",
        display: "flex",
        flexDirection: "column",
        fontSize: 11.5,
      }}
    >
      <div
        style={{
          padding: "6px 10px",
          display: "flex",
          alignItems: "center",
          gap: 8,
        }}
      >
        <Layers size={12} color="var(--fs-accent)" />
        <strong style={{ color: "var(--fs-ink)" }}>
          {`待提交变更：修改 ${modifiedCount} 处 · 新增 ${insertedCount} 行 · 删除 ${deletedCount} 行`}
        </strong>

        <div style={{ flex: 1 }} />

        <button
          type="button"
          className="fs-btn fs-btn-primary compact"
          disabled={busy}
          onClick={() => void onCommitAll()}
        >
          <Check size={11} />
          <span>{busy ? "正在提交…" : "提交更改 (⌘S)"}</span>
        </button>

        <button
          type="button"
          className="fs-btn compact"
          disabled={busy}
          onClick={() => setShowPreview((v) => !v)}
        >
          <Eye size={11} />
          <span>{showPreview ? "收起 SQL" : "预览 SQL"}</span>
        </button>

        <button
          type="button"
          className="fs-btn compact"
          disabled={busy}
          onClick={() => {
            setShowPreview(false);
            onDiscardAll();
          }}
        >
          <RotateCcw size={11} />
          <span>撤销全部</span>
        </button>
      </div>

      {showPreview && (
        <div
          style={{
            borderTop: "1px solid var(--fs-track)",
            background: "var(--fs-listing)",
            padding: "6px 10px",
            display: "flex",
            flexDirection: "column",
            gap: 4,
          }}
        >
          <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
            <span style={{ fontSize: 10.5, fontWeight: 600, color: "var(--fs-muted)" }}>
              {loadingPreview ? "正在生成预览 SQL…" : "即将执行的事务 SQL 预览"}
            </span>
            <button
              type="button"
              className="fs-btn compact"
              style={{ height: 20 }}
              disabled={!previewSql}
              onClick={async () => {
                await writeText(previewSql);
                onStatusMessage(t("common.copied"));
              }}
            >
              <Copy size={10} />
              <span>复制 SQL</span>
            </button>
          </div>
          <pre
            className="fs-mono"
            style={{
              margin: 0,
              color: "var(--fs-accent)",
              fontSize: 11,
              maxHeight: 96,
              overflow: "auto",
              whiteSpace: "pre-wrap",
              wordBreak: "break-word",
            }}
          >
            {previewSql || "--"}
          </pre>
        </div>
      )}
    </div>
  );
};
