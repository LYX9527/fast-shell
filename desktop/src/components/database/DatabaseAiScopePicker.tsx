import React from "react";
import { Loader2, Search, Table as TableIcon } from "lucide-react";
import { useI18n } from "../../i18n";
import type { DbColumnInfo, DbObjectEntry } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import {
  AiProviderBrandIcon,
  resolveAiProviderIconKey,
} from "../common/VendorBrandIcons";
import { isWriteOrDdlSqlBatch } from "./sqlStatementSplitter";

export { AiProviderBrandIcon };

export function inferProviderFromEndpoint(
  endpoint: string,
  providerHint?: string
): string {
  const key = resolveAiProviderIconKey(providerHint, endpoint);
  switch (key) {
    case "anthropic":
      return "anthropic";
    case "gemini":
      return "gemini";
    case "ollama":
      return "ollama";
    case "deepSeek":
      return "deepseek";
    case "moonshot":
      return "moonshot";
    case "glm":
      return "glm";
    case "openAI":
      return "openai";
    case "siliconFlow":
      return "siliconflow";
    case "dashScope":
      return "dashscope";
    default:
      return "compatible";
  }
}

export function extractSqlFromModelOutput(raw: string): string {
  const trimmed = raw.trim();
  const fenced = trimmed.match(
    /```(?:sql|postgresql|mysql|sqlite)?\s*([\s\S]*?)```/i
  );
  return fenced && fenced[1] ? fenced[1].trim() : trimmed;
}

export function containsWriteDmlOrDdl(sql: string): boolean {
  return isWriteOrDdlSqlBatch(sql);
}

export function formatAiSchemaContextLines(
  chosenObjects: DbObjectEntry[],
  colsMap: Record<number, DbColumnInfo[]>,
  selectedColsByHandle: Record<number, Set<string>>,
  includeComments: boolean
): string[] {
  const schemaLines: string[] = [];
  for (const obj of chosenObjects) {
    const qualName = obj.schema ? `${obj.schema}.${obj.name}` : obj.name;
    const kindTag = obj.objectType.toUpperCase().includes("VIEW")
      ? "VIEW"
      : "TABLE";
    const tblComment =
      includeComments && obj.comment ? ` -- ${obj.comment}` : "";
    const rawCols = colsMap[obj.handle] || [];
    const subset = selectedColsByHandle[obj.handle];
    const effectiveCols = subset
      ? rawCols.filter((c) => subset.has(c.name))
      : rawCols;
    if (effectiveCols.length === 0) {
      schemaLines.push(`${kindTag} ${qualName}${tblComment}`);
    } else {
      const colDefs = effectiveCols.map((c) => {
        const nullPart = c.nullable ? "NULL" : "NOT NULL";
        const cmtPart =
          includeComments && c.comment ? ` /* ${c.comment} */` : "";
        return `  ${c.name} ${c.dataType} ${nullPart}${cmtPart}`;
      });
      schemaLines.push(
        `${kindTag} ${qualName} (\n${colDefs.join(",\n")}\n)${tblComment}`
      );
    }
  }
  return schemaLines;
}

export interface DatabaseAiScopePickerProps {
  running: boolean;
  objects: DbObjectEntry[];
  filteredObjects: DbObjectEntry[];
  tableSearch: string;
  setTableSearch: (v: string) => void;
  selectedHandles: Set<number>;
  setSelectedHandles: (next: Set<number>) => void;
  focusedHandle: number | null;
  setFocusedHandle: (h: number | null) => void;
  focusedObject: DbObjectEntry | null;
  focusedColumns: DbColumnInfo[];
  loadingColsHandle: number | null;
  selectedColsByHandle: Record<number, Set<string>>;
  setSelectedColsByHandle: React.Dispatch<
    React.SetStateAction<Record<number, Set<string>>>
  >;
}

/**
 * Searchable Table & Column Scope Picker for "数据库助手" (DatabaseAISQLPanel.swift:388-575)
 */
export const DatabaseAiScopePicker: React.FC<DatabaseAiScopePickerProps> = ({
  running,
  objects,
  filteredObjects,
  tableSearch,
  setTableSearch,
  selectedHandles,
  setSelectedHandles,
  focusedHandle,
  setFocusedHandle,
  focusedObject,
  focusedColumns,
  loadingColsHandle,
  selectedColsByHandle,
  setSelectedColsByHandle,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        border: "1px solid var(--fs-track)",
        borderRadius: 6,
        background: "var(--fs-listing)",
        padding: 9,
        display: "flex",
        flexDirection: "column",
        gap: 7,
      }}
    >
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 8,
        }}
      >
        <span style={{ fontSize: 11.5, fontWeight: 600 }}>
          {t("表与字段结构范围")}
          <span
            className="fs-mono"
            style={{
              marginLeft: 6,
              fontWeight: 400,
              color: "var(--fs-muted)",
            }}
          >
            ({selectedHandles.size}/{objects.length})
          </span>
        </span>
        <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
          <button
            type="button"
            disabled={running || filteredObjects.length === 0}
            className="fs-btn compact"
            onClick={() => {
              const next = new Set(selectedHandles);
              filteredObjects.forEach((o) => next.add(o.handle));
              setSelectedHandles(next);
            }}
          >
            {t("全选")}
          </button>
          <button
            type="button"
            disabled={running || selectedHandles.size === 0}
            className="fs-btn compact"
            onClick={() => setSelectedHandles(new Set())}
          >
            {t("清空")}
          </button>
        </div>
      </div>

      <div className="fs-field-box" style={{ height: 26 }}>
        <Search size={12} color="var(--fs-muted)" />
        <input
          disabled={running}
          placeholder={t("搜索表名或备注…")}
          value={tableSearch}
          onChange={(e) => setTableSearch(e.target.value)}
        />
      </div>

      <div
        style={{
          display: "grid",
          gridTemplateColumns: "1.15fr 1fr",
          gap: 8,
          height: 132,
        }}
      >
        {/* Left: Tables & Views Checklist */}
        <div
          style={{
            border: "1px solid var(--fs-track)",
            borderRadius: 5,
            background: "var(--fs-surface)",
            overflowY: "auto",
            padding: 4,
            display: "flex",
            flexDirection: "column",
            gap: 1,
          }}
        >
          {filteredObjects.length === 0 ? (
            <div
              style={{
                padding: 10,
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              {t("没有匹配的数据表")}
            </div>
          ) : (
            filteredObjects.map((obj) => {
              const checked = selectedHandles.has(obj.handle);
              const focused = focusedHandle === obj.handle;
              return (
                <div
                  key={obj.handle}
                  onClick={() => setFocusedHandle(obj.handle)}
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 6,
                    padding: "3px 6px",
                    borderRadius: 4,
                    background: focused ? "var(--fs-selected)" : "transparent",
                    cursor: "pointer",
                  }}
                >
                  <WorkbenchCheckbox
                    disabled={running}
                    checked={checked}
                    onChange={(on) => {
                      const next = new Set(selectedHandles);
                      if (on) next.add(obj.handle);
                      else next.delete(obj.handle);
                      setSelectedHandles(next);
                      setFocusedHandle(obj.handle);
                    }}
                  />
                  <TableIcon
                    size={11}
                    color={checked ? "var(--fs-accent)" : "var(--fs-muted)"}
                  />
                  <span
                    className="fs-mono"
                    style={{
                      flex: 1,
                      fontSize: 11,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {obj.schema ? `${obj.schema}.${obj.name}` : obj.name}
                  </span>
                </div>
              );
            })
          )}
        </div>

        {/* Right: Focused Table Columns Scope */}
        <div
          style={{
            border: "1px solid var(--fs-track)",
            borderRadius: 5,
            background: "var(--fs-surface)",
            overflowY: "auto",
            padding: "4px 6px",
            display: "flex",
            flexDirection: "column",
            gap: 3,
          }}
        >
          {!focusedObject ? (
            <div
              style={{
                padding: 8,
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              {t("点击左侧表名查看或筛选字段范围")}
            </div>
          ) : loadingColsHandle === focusedObject.handle ? (
            <div
              style={{
                padding: 8,
                fontSize: 11,
                color: "var(--fs-muted)",
                display: "flex",
                alignItems: "center",
                gap: 6,
              }}
            >
              <Loader2 size={12} />
              <span>{t("正在读取字段定义…")}</span>
            </div>
          ) : (
            <>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "space-between",
                  fontSize: 10.5,
                  color: "var(--fs-muted)",
                  paddingBottom: 2,
                  borderBottom: "1px solid var(--fs-track)",
                }}
              >
                <span
                  className="fs-mono"
                  style={{
                    fontWeight: 600,
                    color: "var(--fs-ink)",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {focusedObject.name}
                </span>
                {selectedColsByHandle[focusedObject.handle] && (
                  <button
                    type="button"
                    className="fs-pill"
                    style={{ height: 18, fontSize: 10, padding: "0 5px" }}
                    onClick={() => {
                      const next = { ...selectedColsByHandle };
                      delete next[focusedObject.handle];
                      setSelectedColsByHandle(next);
                    }}
                  >
                    {t("全选列")}
                  </button>
                )}
              </div>
              {focusedColumns.map((col) => {
                const subset = selectedColsByHandle[focusedObject.handle];
                const colChecked = subset ? subset.has(col.name) : true;
                return (
                  <div
                    key={col.name}
                    style={{
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                      gap: 6,
                      minHeight: 20,
                    }}
                  >
                    <WorkbenchCheckbox
                      disabled={running}
                      checked={colChecked}
                      onChange={(on) => {
                        const base = subset
                          ? new Set(subset)
                          : new Set(focusedColumns.map((c) => c.name));
                        if (on) base.add(col.name);
                        else base.delete(col.name);
                        setSelectedColsByHandle({
                          ...selectedColsByHandle,
                          [focusedObject.handle]: base,
                        });
                        if (on && !selectedHandles.has(focusedObject.handle)) {
                          const nextH = new Set(selectedHandles);
                          nextH.add(focusedObject.handle);
                          setSelectedHandles(nextH);
                        }
                      }}
                      label={
                        <span className="fs-mono" style={{ fontSize: 11 }}>
                          {col.name}
                        </span>
                      }
                    />
                    <span
                      className="fs-mono"
                      style={{
                        fontSize: 10,
                        color: "var(--fs-accent)",
                        flexShrink: 0,
                      }}
                    >
                      {col.dataType}
                    </span>
                  </div>
                );
              })}
            </>
          )}
        </div>
      </div>
    </div>
  );
};
