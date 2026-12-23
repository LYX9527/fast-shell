import React, { useMemo } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  BatchCellEditItem,
  DbObjectEntry,
  DbSessionSummary,
  DbTablePage,
} from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import {
  analyzeClipboardPaste,
  type CellSelectionBox,
  type NormalizedSelectionBox,
} from "./dbUtils";

export interface BatchEditCellsModalProps {
  session: DbSessionSummary;
  tablePage: DbTablePage;
  selectedCellCoords: { r: number; c: number }[];
  selectedColumnNames: string[];
  batchValue: string;
  setBatchValue: (v: string) => void;
  batchIsNull: boolean;
  setBatchIsNull: (v: boolean) => void;
  batchPreviewSql: string;
  setBatchPreviewSql: (v: string) => void;
  batchError: string | null;
  setBatchError: (v: string | null) => void;
  setShowBatchModal: (v: boolean) => void;
  loadActiveTablePage: () => Promise<void>;
}

/**
 * MODAL 1: 1:1 DatabaseBatchEditSheet (width: 500px)
 * DatabaseBatchOperations.swift:114-199
 */
export const BatchEditCellsModal: React.FC<BatchEditCellsModalProps> = ({
  session,
  tablePage,
  selectedCellCoords,
  selectedColumnNames,
  batchValue,
  setBatchValue,
  batchIsNull,
  setBatchIsNull,
  batchPreviewSql,
  setBatchPreviewSql,
  batchError,
  setBatchError,
  setShowBatchModal,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();

  return (
    <div
      className="fs-modal-backdrop"
      onClick={() => setShowBatchModal(false)}
    >
      <div
        className="fs-modal"
        style={{
          width: 500,
          padding: 16,
          display: "flex",
          flexDirection: "column",
          gap: 12,
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <div style={{ fontSize: 15, fontWeight: 600 }}>
            {t("批量统一编辑单元格")}
          </div>
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {`${t("将选中的")} ${selectedCellCoords.length} ${t(
              "个可编辑单元格"
            )}（${t("涉及字段")}：${selectedColumnNames.join(", ")}）${t(
              "统一修改为同一值。"
            )}`}
          </div>
        </div>

        <WorkbenchCheckbox
          checked={batchIsNull}
          onChange={(next) => {
            setBatchIsNull(next);
            setBatchPreviewSql("");
          }}
          label={t("将所选单元格全部设为 NULL")}
        />

        {!batchIsNull && (
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("统一新值")}
            </span>
            <input
              autoFocus
              className="fs-input fs-mono"
              placeholder={t("输入要应用到全部选中单元格的值")}
              value={batchValue}
              onChange={(e) => {
                setBatchValue(e.target.value);
                setBatchPreviewSql("");
              }}
            />
          </div>
        )}

        {batchPreviewSql && (
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <span
              style={{
                fontSize: 11,
                fontWeight: 500,
                color: "var(--fs-muted)",
              }}
            >
              {t("将单事务执行的 SQL")}
            </span>
            <pre
              className="fs-mono"
              style={{
                margin: 0,
                padding: 8,
                borderRadius: 5,
                background: "var(--fs-listing)",
                color: "var(--fs-accent)",
                fontSize: 11,
                maxHeight: 150,
                overflow: "auto",
              }}
            >
              {batchPreviewSql}
            </pre>
          </div>
        )}

        {batchError && (
          <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
            {batchError}
          </div>
        )}

        <div
          style={{
            display: "flex",
            justifyContent: "flex-end",
            gap: 8,
            paddingTop: 2,
          }}
        >
          <button
            type="button"
            className="fs-btn"
            onClick={() => setShowBatchModal(false)}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn"
            onClick={async () => {
              const edits: BatchCellEditItem[] = selectedCellCoords.map(
                (pt) => ({
                  rowIndex: pt.r,
                  colIndex: pt.c,
                  isNull: batchIsNull,
                  value: batchIsNull ? "" : batchValue,
                })
              );
              try {
                const [sql] = await Backend.dbMutateBatchEdit({
                  sessionId: session.sessionId,
                  snapshotId: tablePage.snapshotId,
                  edits,
                  apply: false,
                });
                setBatchPreviewSql(sql);
                setBatchError(null);
              } catch (err) {
                setBatchError(String(err));
              }
            }}
          >
            {t("db.previewSql")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={async () => {
              const edits: BatchCellEditItem[] = selectedCellCoords.map(
                (pt) => ({
                  rowIndex: pt.r,
                  colIndex: pt.c,
                  isNull: batchIsNull,
                  value: batchIsNull ? "" : batchValue,
                })
              );
              try {
                await Backend.dbMutateBatchEdit({
                  sessionId: session.sessionId,
                  snapshotId: tablePage.snapshotId,
                  edits,
                  apply: true,
                });
                setShowBatchModal(false);
                await loadActiveTablePage();
              } catch (err) {
                setBatchError(String(err));
              }
            }}
          >
            {`${t("应用到")} ${selectedCellCoords.length} ${t("格")}`}
          </button>
        </div>
      </div>
    </div>
  );
};

export interface PasteRowsModalProps {
  session: DbSessionSummary;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage;
  selBox: CellSelectionBox | null;
  normalizedBox: NormalizedSelectionBox | null;
  pasteMode: "insertRows" | "overwriteSelection";
  setPasteMode: (m: "insertRows" | "overwriteSelection") => void;
  pasteRawText: string;
  setPasteRawText: (v: string) => void;
  showPasteTextEditor: boolean;
  setShowPasteTextEditor: React.Dispatch<React.SetStateAction<boolean>>;
  pasteHasHeader: boolean;
  setPasteHasHeader: (v: boolean) => void;
  pasteTreatNullToken: boolean;
  setPasteTreatNullToken: (v: boolean) => void;
  pasteOmitAutoPk: boolean;
  setPasteOmitAutoPk: (v: boolean) => void;
  pastePreviewSql: string;
  setPastePreviewSql: (v: string) => void;
  pasteError: string | null;
  setPasteError: (v: string | null) => void;
  setShowPasteModal: (v: boolean) => void;
  loadActiveTablePage: () => Promise<void>;
}

/**
 * MODAL 2: 1:1 DatabasePasteRowsSheet (width: 620px, with 8-row mapped table!)
 * DatabaseBatchOperations.swift:238-510
 */
export const PasteRowsModal: React.FC<PasteRowsModalProps> = ({
  session,
  activeObject,
  tablePage,
  selBox,
  normalizedBox,
  pasteMode,
  setPasteMode,
  pasteRawText,
  setPasteRawText,
  showPasteTextEditor,
  setShowPasteTextEditor,
  pasteHasHeader,
  setPasteHasHeader,
  pasteTreatNullToken,
  setPasteTreatNullToken,
  pasteOmitAutoPk,
  setPasteOmitAutoPk,
  pastePreviewSql,
  setPastePreviewSql,
  pasteError,
  setPasteError,
  setShowPasteModal,
  loadActiveTablePage,
}) => {
  const { t } = useI18n();

  const pasteAnalysis = useMemo(
    () =>
      analyzeClipboardPaste(
        pasteRawText,
        pasteMode,
        pasteHasHeader,
        pasteTreatNullToken,
        pasteOmitAutoPk,
        tablePage,
        normalizedBox
      ),
    [
      pasteRawText,
      pasteMode,
      pasteHasHeader,
      pasteTreatNullToken,
      pasteOmitAutoPk,
      tablePage,
      normalizedBox,
    ]
  );

  return (
    <div
      className="fs-modal-backdrop"
      onClick={() => setShowPasteModal(false)}
    >
      <div
        className="fs-modal"
        style={{
          width: 620,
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
            justifyContent: "space-between",
            alignItems: "flex-start",
            gap: 8,
          }}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <div style={{ fontSize: 15, fontWeight: 600 }}>
              {`${t("粘贴数据到")}「${activeObject.name}」`}
            </div>
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {`${t("已从剪贴板识别")} ${pasteAnalysis.dataRows.length} ${t(
                "行数据"
              )}（${pasteAnalysis.mapping.length} ${t("个目标字段映射")}）。${t(
                "整批操作将在同一数据库事务中执行，任一行失败会自动全部回滚。"
              )}`}
            </div>
          </div>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => setShowPasteTextEditor((v) => !v)}
          >
            {showPasteTextEditor ? t("收起原文本") : t("编辑原文本")}
          </button>
        </div>

        {showPasteTextEditor && (
          <textarea
            className="fs-textarea fs-mono"
            style={{ minHeight: 84, fontSize: 11 }}
            placeholder={t("db.pastePlaceholder")}
            value={pasteRawText}
            onChange={(e) => {
              setPasteRawText(e.target.value);
              setPastePreviewSql("");
            }}
          />
        )}

        {tablePage.canInsert && tablePage.snapshotId !== 0 && selBox && (
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("粘贴方式")}
            </span>
            <WorkbenchDropdown
              value={pasteMode}
              choices={[
                {
                  value: "insertRows",
                  label: t("粘贴为新增行（INSERT）"),
                },
                {
                  value: "overwriteSelection",
                  label: t("覆盖从所选格开始的现有数据（UPDATE）"),
                },
              ]}
              onChange={(m) => {
                setPasteMode(m);
                setPastePreviewSql("");
              }}
              style={{ width: 280 }}
            />
          </div>
        )}

        <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
          {pasteAnalysis.matrix.length > 1 && (
            <WorkbenchCheckbox
              checked={pasteHasHeader}
              onChange={(v) => {
                setPasteHasHeader(v);
                setPastePreviewSql("");
              }}
              label={t("剪贴板首行为字段名表头（按列名自动匹配）")}
            />
          )}
          <WorkbenchCheckbox
            checked={pasteTreatNullToken}
            onChange={(v) => {
              setPasteTreatNullToken(v);
              setPastePreviewSql("");
            }}
            label={t('将文本 "NULL" 或 \\N 识别为数据库空值 (NULL)')}
          />
          {pasteMode === "insertRows" && (
            <WorkbenchCheckbox
              checked={pasteOmitAutoPk}
              onChange={(v) => {
                setPasteOmitAutoPk(v);
                setPastePreviewSql("");
              }}
              label={t("忽略自增主键列（由数据库自动生成新主键值）")}
            />
          )}
        </div>

        {/* 1:1 Column Mapping & First 8 Rows Preview Table */}
        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <span
            style={{
              fontSize: 11,
              fontWeight: 500,
              color: "var(--fs-muted)",
            }}
          >
            {`${t("字段映射与前")} ${Math.min(
              pasteAnalysis.dataRows.length,
              8
            )} ${t("行预览")}`}
          </span>
          {pasteAnalysis.mapping.length === 0 ||
          pasteAnalysis.dataRows.length === 0 ? (
            <div
              style={{
                padding: 10,
                borderRadius: 5,
                background: "var(--fs-listing)",
                fontSize: 11,
                color: "var(--fs-warning)",
              }}
            >
              {t("剪贴板中没有可映射到当前表字段的数据。")}
            </div>
          ) : (
            <div
              style={{
                minHeight: 90,
                maxHeight: 175,
                overflow: "auto",
                borderRadius: 5,
                background: "var(--fs-listing)",
              }}
            >
              <div style={{ display: "inline-block", minWidth: "100%" }}>
                <div
                  style={{
                    display: "flex",
                    background: "var(--fs-selected)",
                  }}
                >
                  {pasteAnalysis.mapping.map((m) => (
                    <div
                      key={m.dstCol}
                      className="fs-mono"
                      style={{
                        width: 132,
                        height: 24,
                        padding: "0 8px",
                        display: "flex",
                        alignItems: "center",
                        fontSize: 11,
                        fontWeight: 600,
                        flexShrink: 0,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {tablePage.columns[m.dstCol]}
                    </div>
                  ))}
                </div>
                {pasteAnalysis.dataRows.slice(0, 8).map((row, rIdx) => (
                  <div
                    key={rIdx}
                    style={{
                      display: "flex",
                      background:
                        rIdx % 2 === 0
                          ? "var(--fs-listing)"
                          : "var(--fs-surface)",
                    }}
                  >
                    {pasteAnalysis.mapping.map((m) => {
                      const raw = row[m.srcIdx] ?? "";
                      const isNull =
                        pasteTreatNullToken &&
                        (raw === "NULL" || raw === "\\N");
                      return (
                        <div
                          key={m.dstCol}
                          className="fs-mono"
                          style={{
                            width: 132,
                            height: 22,
                            padding: "0 8px",
                            display: "flex",
                            alignItems: "center",
                            fontSize: 11,
                            fontStyle: isNull ? "italic" : "normal",
                            color: isNull
                              ? "var(--fs-muted)"
                              : "var(--fs-ink)",
                            flexShrink: 0,
                            overflow: "hidden",
                            textOverflow: "ellipsis",
                            whiteSpace: "nowrap",
                          }}
                        >
                          {isNull ? "NULL" : raw}
                        </div>
                      );
                    })}
                  </div>
                ))}
              </div>
            </div>
          )}
        </div>

        {pastePreviewSql && (
          <pre
            className="fs-mono"
            style={{
              margin: 0,
              padding: 8,
              borderRadius: 5,
              background: "var(--fs-listing)",
              color: "var(--fs-accent)",
              fontSize: 11,
              maxHeight: 110,
              overflow: "auto",
            }}
          >
            {pastePreviewSql}
          </pre>
        )}

        {pasteError && (
          <div style={{ fontSize: 11, color: "var(--fs-error)" }}>
            {pasteError}
          </div>
        )}

        <div
          style={{
            display: "flex",
            justifyContent: "flex-end",
            gap: 8,
            paddingTop: 2,
          }}
        >
          <button
            type="button"
            className="fs-btn"
            onClick={() => setShowPasteModal(false)}
          >
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn"
            disabled={
              pasteAnalysis.mapping.length === 0 ||
              pasteAnalysis.dataRows.length === 0
            }
            onClick={async () => {
              try {
                const [sql] =
                  pasteMode === "insertRows"
                    ? await Backend.dbMutateBatchInsert({
                        sessionId: session.sessionId,
                        handle: activeObject.handle,
                        rows: pasteAnalysis.insertBatch,
                        apply: false,
                      })
                    : await Backend.dbMutateBatchEdit({
                        sessionId: session.sessionId,
                        snapshotId: tablePage.snapshotId,
                        edits: pasteAnalysis.overwriteEdits,
                        apply: false,
                      });
                setPastePreviewSql(sql);
                setPasteError(null);
              } catch (err) {
                setPasteError(String(err));
              }
            }}
          >
            {t("db.previewSql")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={
              pasteAnalysis.mapping.length === 0 ||
              pasteAnalysis.dataRows.length === 0
            }
            onClick={async () => {
              try {
                if (pasteMode === "insertRows") {
                  await Backend.dbMutateBatchInsert({
                    sessionId: session.sessionId,
                    handle: activeObject.handle,
                    rows: pasteAnalysis.insertBatch,
                    apply: true,
                  });
                } else {
                  await Backend.dbMutateBatchEdit({
                    sessionId: session.sessionId,
                    snapshotId: tablePage.snapshotId,
                    edits: pasteAnalysis.overwriteEdits,
                    apply: true,
                  });
                }
                setShowPasteModal(false);
                await loadActiveTablePage();
              } catch (err) {
                setPasteError(String(err));
              }
            }}
          >
            {pasteMode === "insertRows"
              ? t("db.pasteInsertCount", pasteAnalysis.dataRows.length)
              : t("确认覆盖更新")}
          </button>
        </div>
      </div>
    </div>
  );
};
