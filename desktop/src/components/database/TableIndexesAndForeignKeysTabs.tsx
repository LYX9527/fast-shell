import React, { useEffect, useState } from "react";
import { Check, Link2, RotateCcw, Trash2, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbObjectEntry,
  DbTableForeignKeyItem,
  DbTableIndexItem,
  DbTableStructureColumn,
} from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";

const FK_RULE_ACTIONS = ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"];

export interface InlineIndexDraftItem {
  id: string;
  isNew: boolean;
  markedForDrop: boolean;
  primary: boolean;
  name: string;
  columns: string[];
  unique: boolean;
  indexType: string;
}

export interface InlineForeignKeyDraftItem {
  id: string;
  isNew: boolean;
  markedForDrop: boolean;
  name: string;
  columns: string[];
  refSchema: string;
  refTable: string;
  refColumns: string[];
  onDelete: string;
  onUpdate: string;
}

export const TableIndexesTabContent: React.FC<{
  availableColumns: string[];
  indexDrafts: InlineIndexDraftItem[];
  setIndexDrafts: React.Dispatch<React.SetStateAction<InlineIndexDraftItem[]>>;
  focusedIndexId: string | null;
  setFocusedIndexId: (id: string | null) => void;
  readOnlyLocked: boolean;
}> = ({
  availableColumns,
  indexDrafts,
  setIndexDrafts,
  focusedIndexId,
  setFocusedIndexId,
  readOnlyLocked,
}) => {
  const { t } = useI18n();

  const updateRow = (
    id: string,
    patch: Partial<InlineIndexDraftItem>
  ) => {
    setIndexDrafts((prev) =>
      prev.map((ix) => (ix.id === id ? { ...ix, ...patch } : ix))
    );
  };

  return (
    <table className="fs-grid-table">
      <thead>
        <tr>
          <th style={{ width: 52 }}>#</th>
          <th style={{ width: 200 }}>{t("db.indexName")}</th>
          <th style={{ width: 100 }}>类型</th>
          <th style={{ width: 104 }}>{t("索引类型")}</th>
          <th>{t("db.indexColumns")}（点击按序勾选组合）</th>
          <th style={{ width: 68 }}>{t("操作")}</th>
        </tr>
      </thead>
      <tbody>
        {indexDrafts.length === 0 ? (
          <tr>
            <td
              colSpan={6}
              style={{
                padding: 16,
                textAlign: "center",
                color: "var(--fs-muted)",
              }}
            >
              {t("db.noIndexes")}
            </td>
          </tr>
        ) : (
          indexDrafts.map((ix, idx) => (
            <tr
              key={ix.id}
              style={{
                background: ix.markedForDrop
                  ? "rgba(235, 87, 87, 0.10)"
                  : ix.isNew
                  ? "rgba(115, 218, 202, 0.10)"
                  : undefined,
                textDecoration: ix.markedForDrop ? "line-through" : undefined,
              }}
            >
              <td className="fs-rownum">
                {ix.markedForDrop ? (
                  <span style={{ color: "var(--fs-error)", fontWeight: 700, fontSize: 9.5 }}>
                    DEL
                  </span>
                ) : ix.isNew ? (
                  <span style={{ color: "var(--fs-good)", fontWeight: 700, fontSize: 9.5 }}>
                    NEW
                  </span>
                ) : (
                  idx + 1
                )}
              </td>

              <td className="fs-mono" style={{ fontWeight: 600 }}>
                {ix.isNew && !readOnlyLocked ? (
                  <input
                    autoFocus={focusedIndexId === ix.id}
                    className="fs-input fs-mono"
                    style={{
                      height: 22,
                      padding: "0 5px",
                      width: "100%",
                      border:
                        focusedIndexId === ix.id
                          ? "1px solid var(--fs-accent)"
                          : "1px solid transparent",
                      background:
                        focusedIndexId === ix.id
                          ? "var(--fs-surface)"
                          : "transparent",
                    }}
                    placeholder="idx_table_col"
                    value={ix.name}
                    onFocus={() => setFocusedIndexId(ix.id)}
                    onBlur={() => {
                      if (focusedIndexId === ix.id) setFocusedIndexId(null);
                    }}
                    onChange={(e) => updateRow(ix.id, { name: e.target.value })}
                    onKeyDown={(e) => {
                      if (e.key === "Enter") {
                        e.preventDefault();
                        setFocusedIndexId(null);
                      } else if (e.key === "Escape") {
                        e.preventDefault();
                        if (!ix.name.trim() && ix.columns.length === 0) {
                          setIndexDrafts((prev) =>
                            prev.filter((item) => item.id !== ix.id)
                          );
                        }
                        setFocusedIndexId(null);
                      }
                    }}
                  />
                ) : (
                  <span>{ix.name}</span>
                )}
              </td>

              <td>
                {ix.primary ? (
                  <span className="fs-badge fs-badge-selected">PRIMARY</span>
                ) : ix.isNew && !readOnlyLocked ? (
                  <button
                    type="button"
                    className="fs-btn compact"
                    style={{
                      height: 20,
                      padding: "0 7px",
                      fontSize: 10,
                      fontWeight: 700,
                      color: ix.unique ? "var(--fs-good)" : "var(--fs-muted)",
                      borderColor: ix.unique
                        ? "rgba(115, 218, 202, 0.45)"
                        : "var(--fs-track)",
                    }}
                    onClick={() => updateRow(ix.id, { unique: !ix.unique })}
                  >
                    {ix.unique ? "UNIQUE" : "NORMAL"}
                  </button>
                ) : (
                  <span style={{ fontSize: 11, color: ix.unique ? "var(--fs-good)" : "var(--fs-muted)" }}>
                    {ix.unique ? "UNIQUE" : "NORMAL"}
                  </span>
                )}
              </td>

              <td className="fs-mono">
                {ix.isNew && !readOnlyLocked ? (
                  <WorkbenchDropdown
                    compact
                    value={ix.indexType || "BTREE"}
                    onChange={(val) => updateRow(ix.id, { indexType: val })}
                    choices={[
                      { value: "BTREE", label: "BTREE" },
                      { value: "HASH", label: "HASH" },
                    ]}
                  />
                ) : (
                  ix.indexType || "BTREE"
                )}
              </td>

              <td>
                {ix.isNew && !readOnlyLocked ? (
                  <div style={{ display: "flex", flexWrap: "wrap", gap: 5 }}>
                    {availableColumns.map((colName) => {
                      const pos = ix.columns.indexOf(colName);
                      const active = pos >= 0;
                      return (
                        <button
                          key={colName}
                          type="button"
                          className="fs-btn compact fs-mono"
                          style={{
                            height: 21,
                            padding: "0 6px",
                            fontSize: 10.5,
                            color: active
                              ? "var(--fs-accent)"
                              : "var(--fs-muted)",
                            background: active
                              ? "var(--fs-selected)"
                              : "var(--fs-surface)",
                            borderColor: active
                              ? "var(--fs-accent)"
                              : "var(--fs-track)",
                          }}
                          onClick={() => {
                            const nextCols = active
                              ? ix.columns.filter((c) => c !== colName)
                              : [...ix.columns, colName];
                            updateRow(ix.id, { columns: nextCols });
                          }}
                        >
                          {active && <Check size={10} />}
                          <span>{colName}</span>
                          {active && (
                            <strong style={{ fontSize: 9.5 }}>#{pos + 1}</strong>
                          )}
                        </button>
                      );
                    })}
                  </div>
                ) : (
                  <span className="fs-mono">{(ix.columns || []).join(", ")}</span>
                )}
              </td>

              <td>
                {!readOnlyLocked && (
                  <div style={{ display: "flex", gap: 4 }}>
                    {ix.isNew ? (
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        title="移除新增索引草稿"
                        onClick={() =>
                          setIndexDrafts((prev) =>
                            prev.filter((item) => item.id !== ix.id)
                          )
                        }
                      >
                        <X size={11} />
                      </button>
                    ) : !ix.primary ? (
                      ix.markedForDrop ? (
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          title="撤销删除标记"
                          onClick={() =>
                            updateRow(ix.id, { markedForDrop: false })
                          }
                        >
                          <RotateCcw size={11} />
                        </button>
                      ) : (
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          title={t("db.dropIndex")}
                          onClick={() =>
                            updateRow(ix.id, { markedForDrop: true })
                          }
                        >
                          <Trash2 size={11} />
                        </button>
                      )
                    ) : null}
                  </div>
                )}
              </td>
            </tr>
          ))
        )}
      </tbody>
    </table>
  );
};

export const TableForeignKeysTabContent: React.FC<{
  sessionId: number;
  cols: DbTableStructureColumn[];
  foreignKeys: DbTableForeignKeyItem[];
  allObjects: DbObjectEntry[];
  addingFk: boolean;
  setAddingFk: (v: boolean) => void;
  defaultFkName: string;
  readOnlyLocked: boolean;
  onCreateFk: (params: {
    name: string;
    localCol: string;
    refTable: string;
    refCol: string;
    onDelete: string;
    onUpdate: string;
  }) => Promise<void>;
  onRequestDropFk: (name: string) => void;
}> = ({
  sessionId,
  cols,
  foreignKeys,
  allObjects,
  addingFk,
  setAddingFk,
  defaultFkName,
  readOnlyLocked,
  onCreateFk,
  onRequestDropFk,
}) => {
  const { t } = useI18n();
  const tableChoices = allObjects
    .filter((o) => !o.objectType.toUpperCase().includes("VIEW"))
    .map((o) => ({ value: o.name, label: o.name }));

  const [fkName, setFkName] = useState(defaultFkName);
  const [fkLocalCol, setFkLocalCol] = useState(cols[0]?.name || "");
  const [fkRefTable, setFkRefTable] = useState(tableChoices[0]?.value || "");
  const [fkRefColsList, setFkRefColsList] = useState<string[]>([]);
  const [fkRefCol, setFkRefCol] = useState("");
  const [fkOnDelete, setFkOnDelete] = useState("NO ACTION");
  const [fkOnUpdate, setFkOnUpdate] = useState("NO ACTION");

  useEffect(() => {
    if (addingFk) {
      setFkName(defaultFkName);
      if (!fkLocalCol && cols[0]) setFkLocalCol(cols[0].name);
      if (!fkRefTable && tableChoices[0]) setFkRefTable(tableChoices[0].value);
    }
  }, [addingFk, defaultFkName, cols]);

  useEffect(() => {
    if (!fkRefTable) return;
    const refObj = allObjects.find((o) => o.name === fkRefTable);
    if (!refObj) return;
    void Backend.dbGetColumns(sessionId, refObj.handle)
      .then((list) => {
        const names = list.map((c) => c.name);
        setFkRefColsList(names);
        if (names.length > 0) {
          setFkRefCol(names.find((n) => n.toLowerCase() === "id") || names[0]);
        }
      })
      .catch(() => {});
  }, [fkRefTable, allObjects, sessionId]);

  return (
    <table className="fs-grid-table">
      <thead>
        <tr>
          <th>{t("db.fkName")}</th>
          <th>{t("db.fkLocalCol")}</th>
          <th>{t("db.fkRefTable")}</th>
          <th style={{ width: 132 }}>ON DELETE</th>
          <th style={{ width: 132 }}>ON UPDATE</th>
          <th style={{ width: 88 }}>{t("操作")}</th>
        </tr>
      </thead>
      <tbody>
        {foreignKeys.length === 0 && !addingFk ? (
          <tr>
            <td
              colSpan={6}
              style={{
                padding: 16,
                textAlign: "center",
                color: "var(--fs-muted)",
              }}
            >
              {t("db.noForeignKeys")}
            </td>
          </tr>
        ) : (
          foreignKeys.map((fk) => {
            const rTbl = fk.refTable || fk.referencedTable || "";
            const rCols = fk.refColumns || fk.referencedColumns || [];
            return (
              <tr key={fk.name}>
                <td className="fs-mono" style={{ fontWeight: 600 }}>
                  {fk.name}
                </td>
                <td className="fs-mono">{(fk.columns || []).join(", ")}</td>
                <td className="fs-mono" style={{ color: "var(--fs-accent)" }}>
                  <Link2 size={11} style={{ marginRight: 4 }} />
                  {`${rTbl}(${rCols.join(", ")})`}
                </td>
                <td className="fs-mono">{fk.onDelete || "NO ACTION"}</td>
                <td className="fs-mono">{fk.onUpdate || "NO ACTION"}</td>
                <td>
                  <button
                    type="button"
                    className="fs-btn-icon sm"
                    disabled={readOnlyLocked}
                    title={t("db.dropForeignKey")}
                    onClick={() => onRequestDropFk(fk.name)}
                  >
                    <Trash2 size={11} />
                  </button>
                </td>
              </tr>
            );
          })
        )}

        {addingFk && (
          <tr style={{ background: "rgba(115, 218, 202, 0.10)" }}>
            <td>
              <input
                autoFocus
                className="fs-input fs-mono"
                style={{ height: 23, width: "100%" }}
                placeholder={t("db.fkName")}
                value={fkName}
                onChange={(e) => setFkName(e.target.value)}
              />
            </td>
            <td>
              <WorkbenchDropdown
                compact
                value={fkLocalCol}
                onChange={setFkLocalCol}
                choices={cols.map((c) => ({ value: c.name, label: c.name }))}
              />
            </td>
            <td>
              <div style={{ display: "flex", gap: 4 }}>
                <WorkbenchDropdown
                  compact
                  value={fkRefTable}
                  onChange={setFkRefTable}
                  choices={tableChoices}
                />
                <WorkbenchDropdown
                  compact
                  value={fkRefCol}
                  onChange={setFkRefCol}
                  choices={fkRefColsList.map((c) => ({ value: c, label: c }))}
                />
              </div>
            </td>
            <td>
              <WorkbenchDropdown
                compact
                value={fkOnDelete}
                onChange={setFkOnDelete}
                choices={FK_RULE_ACTIONS.map((a) => ({ value: a, label: a }))}
              />
            </td>
            <td>
              <WorkbenchDropdown
                compact
                value={fkOnUpdate}
                onChange={setFkOnUpdate}
                choices={FK_RULE_ACTIONS.map((a) => ({ value: a, label: a }))}
              />
            </td>
            <td>
              <div style={{ display: "flex", gap: 4 }}>
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  style={{ height: 22, padding: "0 7px" }}
                  disabled={
                    !fkName.trim() || !fkLocalCol || !fkRefTable || !fkRefCol
                  }
                  onClick={() =>
                    void onCreateFk({
                      name: fkName.trim(),
                      localCol: fkLocalCol,
                      refTable: fkRefTable,
                      refCol: fkRefCol,
                      onDelete: fkOnDelete,
                      onUpdate: fkOnUpdate,
                    })
                  }
                >
                  <Check size={11} />
                </button>
                <button
                  type="button"
                  className="fs-btn-icon sm"
                  onClick={() => setAddingFk(false)}
                >
                  <X size={11} />
                </button>
              </div>
            </td>
          </tr>
        )}
      </tbody>
    </table>
  );
};

// Re-export legacy helper compatibility
export type { DbTableIndexItem };
