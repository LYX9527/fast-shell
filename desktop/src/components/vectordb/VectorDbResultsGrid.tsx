import React, { useMemo, useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  ChevronDown,
  ChevronRight,
  Copy,
  HardDriveDownload,
  HardDriveUpload,
  Plus,
  Search,
  Trash2,
} from "lucide-react";
import { useI18n } from "../../i18n";
import {
  SyntaxCodeEditor,
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import {
  generateUnitNormalizedVector,
  inspectJsonVectorDimensions,
  type VectorPointRecord,
} from "./vdbSchemaHelpers";

export const VectorDbResultsGrid: React.FC<{
  engineKey: string;
  busy: boolean;
  failure: string | null;
  activeDocKind: "collection" | "search";
  activeCollection: string;
  collections: { name: string }[];
  onSwitchSearchCollection: (col: string) => void;
  vectorInput: string;
  setVectorInput: (val: string) => void;
  expectedSearchDim?: number;
  filterJson: string;
  setFilterJson: (val: string) => void;
  topK: string;
  setTopK: (val: string) => void;
  onRunSearch: () => void;
  onOpenInsertModal: () => void;
  onMilvusMemory: (action: "load" | "release") => void;
  points: VectorPointRecord[];
  selectedPointIdx: number | null;
  onSelectPointIdx: (idx: number) => void;
  checkedRowIds: Set<string>;
  setCheckedRowIds: React.Dispatch<React.SetStateAction<Set<string>>>;
  onRequestDeleteIds: (ids: string[]) => void;
  executedQuery: string;
  onStatusMessage: (msg: string) => void;
}> = ({
  engineKey,
  busy,
  failure,
  activeDocKind,
  activeCollection,
  collections,
  onSwitchSearchCollection,
  vectorInput,
  setVectorInput,
  expectedSearchDim,
  filterJson,
  setFilterJson,
  topK,
  setTopK,
  onRunSearch,
  onOpenInsertModal,
  onMilvusMemory,
  points,
  selectedPointIdx,
  onSelectPointIdx,
  checkedRowIds,
  setCheckedRowIds,
  onRequestDeleteIds,
  executedQuery,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [showExecutedStrip, setShowExecutedStrip] = useState(false);

  const actualQueryDim = useMemo(
    () => inspectJsonVectorDimensions(vectorInput),
    [vectorInput]
  );

  const selectableRowIds = useMemo(
    () => points.map((p) => p.id).filter((id) => id.length > 0),
    [points]
  );
  const allRowsChecked =
    selectableRowIds.length > 0 &&
    selectableRowIds.every((id) => checkedRowIds.has(id));

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 6,
          padding: "7px 9px",
          borderBottom: "1px solid var(--fs-track)",
          background: "var(--fs-surface)",
          flexWrap: "wrap",
        }}
      >
        {activeDocKind === "search" && (
          <WorkbenchDropdown
            ariaLabel="Collection"
            compact
            width={145}
            value={activeCollection}
            onChange={onSwitchSearchCollection}
            choices={collections.map((c) => ({
              value: c.name,
              label: c.name,
            }))}
          />
        )}

        <input
          className="fs-input fs-mono"
          style={{ flex: 1, minWidth: 190 }}
          placeholder={t(
            "查询向量 JSON（如 [0.12, -0.34, …]），留空浏览记录"
          )}
          value={vectorInput}
          onChange={(e) => setVectorInput(e.target.value)}
        />

        {expectedSearchDim && (
          <button
            type="button"
            className="fs-btn compact"
            title={t("生成单位归一化随机向量")}
            onClick={() =>
              setVectorInput(
                `[${generateUnitNormalizedVector(expectedSearchDim).join(", ")}]`
              )
            }
          >
            {t("随机")} {expectedSearchDim}D
          </button>
        )}

        {actualQueryDim !== null && (
          <span
            className="fs-mono"
            style={{
              fontSize: 10.5,
              color:
                !expectedSearchDim || actualQueryDim === expectedSearchDim
                  ? "var(--fs-good)"
                  : "var(--fs-warning)",
            }}
          >
            {expectedSearchDim
              ? `${actualQueryDim}/${expectedSearchDim}D`
              : `${actualQueryDim}D`}
          </span>
        )}

        <input
          className="fs-input fs-mono"
          style={{ width: 165 }}
          placeholder={t("过滤条件 JSON（选填）")}
          value={filterJson}
          onChange={(e) => setFilterJson(e.target.value)}
        />
        <WorkbenchDropdown
          ariaLabel="Top K"
          compact
          width={84}
          value={topK}
          onChange={setTopK}
          choices={["10", "20", "50", "100"].map((k) => ({
            value: k,
            label: `Top ${k}`,
          }))}
        />
        <button
          className="fs-btn fs-btn-primary compact"
          disabled={busy}
          onClick={onRunSearch}
        >
          <Search size={11} /> {t("向量检索")}
        </button>

        {activeCollection && (
          <button
            className="fs-btn compact"
            disabled={busy}
            onClick={onOpenInsertModal}
          >
            <Plus size={11} /> {t("插入数据…")}
          </button>
        )}

        {checkedRowIds.size > 0 && (
          <button
            type="button"
            className="fs-btn fs-btn-danger compact"
            disabled={busy}
            onClick={() => onRequestDeleteIds(Array.from(checkedRowIds))}
          >
            <Trash2 size={11} /> {`${t("删除选中")} (${checkedRowIds.size})…`}
          </button>
        )}

        {engineKey === "milvus" && activeCollection && (
          <>
            <button
              type="button"
              className="fs-btn compact"
              disabled={busy}
              onClick={() => onMilvusMemory("load")}
            >
              <HardDriveUpload size={11} /> {t("加载到内存")}
            </button>
            <button
              type="button"
              className="fs-btn compact"
              disabled={busy}
              onClick={() => onMilvusMemory("release")}
            >
              <HardDriveDownload size={11} /> {t("释放内存")}
            </button>
          </>
        )}
      </div>

      {failure && (
        <div
          style={{
            padding: "6px 9px",
            fontSize: 11,
            color: "var(--fs-error)",
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          {failure}
        </div>
      )}

      <div className="fs-grid-container" style={{ flex: 1 }}>
        <table className="fs-grid-table">
          <thead>
            <tr>
              <th style={{ width: 32, textAlign: "center" }}>
                <WorkbenchCheckbox
                  checked={allRowsChecked}
                  disabled={selectableRowIds.length === 0}
                  onChange={(checked) =>
                    setCheckedRowIds(
                      checked ? new Set(selectableRowIds) : new Set()
                    )
                  }
                />
              </th>
              <th style={{ width: 120 }}>ID</th>
              <th style={{ width: 105 }}>{t("相似度 / 距离")}</th>
              <th>Payload</th>
              <th style={{ width: 200 }}>{t("向量预览")}</th>
            </tr>
          </thead>
          <tbody>
            {points.length === 0 ? (
              <tr>
                <td
                  colSpan={5}
                  style={{
                    padding: 16,
                    textAlign: "center",
                    color: "var(--fs-muted)",
                  }}
                >
                  {t("没有可显示的数据。")}
                </td>
              </tr>
            ) : (
              points.map((pt, i) => {
                const rowChecked = checkedRowIds.has(pt.id);
                return (
                  <tr
                    key={`${pt.id}-${i}`}
                    className={selectedPointIdx === i ? "selected-row" : ""}
                    onClick={() => onSelectPointIdx(i)}
                  >
                    <td
                      style={{ textAlign: "center" }}
                      onClick={(e) => e.stopPropagation()}
                    >
                      <WorkbenchCheckbox
                        checked={rowChecked}
                        disabled={!pt.id}
                        onChange={(next) =>
                          setCheckedRowIds((prev) => {
                            const copy = new Set(prev);
                            if (next) copy.add(pt.id);
                            else copy.delete(pt.id);
                            return copy;
                          })
                        }
                      />
                    </td>
                    <td className="fs-mono">{pt.id}</td>
                    <td className="num-cell">
                      {pt.score != null ? pt.score.toFixed(6) : "—"}
                    </td>
                    <td
                      className="fs-mono"
                      style={{
                        maxWidth: 420,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {pt.payloadJson}
                    </td>
                    <td
                      className="fs-mono"
                      style={{ color: "var(--fs-muted)" }}
                    >
                      {pt.vectorPreview || "—"}
                    </td>
                  </tr>
                );
              })
            )}
          </tbody>
        </table>
      </div>

      {executedQuery && (
        <div
          style={{
            borderTop: "1px solid var(--fs-track)",
            background: "var(--fs-surface)",
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 6,
              padding: "5px 9px",
              cursor: "pointer",
              fontSize: 11.5,
            }}
            onClick={() => setShowExecutedStrip((v) => !v)}
          >
            {showExecutedStrip ? (
              <ChevronDown size={12} color="var(--fs-muted)" />
            ) : (
              <ChevronRight size={12} color="var(--fs-muted)" />
            )}
            <strong>{t("已执行请求")}</strong>
            <span
              className="fs-mono"
              style={{
                flex: 1,
                fontSize: 11,
                color: "var(--fs-muted)",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {executedQuery.replace(/\s+/g, " ").slice(0, 120)}
            </span>
            <button
              type="button"
              className="fs-btn compact"
              onClick={async (e) => {
                e.stopPropagation();
                await writeText(executedQuery);
                onStatusMessage(t("common.copied"));
              }}
            >
              <Copy size={10} /> {t("common.copy")}
            </button>
          </div>
          {showExecutedStrip && (
            <div style={{ padding: "0 9px 8px" }}>
              <SyntaxCodeEditor
                readOnly
                language="json"
                minHeight={90}
                maxHeight={185}
                value={executedQuery}
              />
            </div>
          )}
        </div>
      )}
    </div>
  );
};
