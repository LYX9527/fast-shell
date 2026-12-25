import React, { useEffect, useState } from "react";
import { Link2, Trash2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbObjectEntry,
  DbTableForeignKeyItem,
  DbTableIndexItem,
  DbTableStructureColumn,
} from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";

const FK_RULE_ACTIONS = ["NO ACTION", "RESTRICT", "CASCADE", "SET NULL"];

export const TableIndexesTabContent: React.FC<{
  cols: DbTableStructureColumn[];
  indexes: DbTableIndexItem[];
  addingIndex: boolean;
  setAddingIndex: (v: boolean) => void;
  defaultIndexName: string;
  readOnlyLocked: boolean;
  onCreateIndex: (params: {
    name: string;
    columns: string[];
    unique: boolean;
    indexType: string;
  }) => Promise<void>;
  onRequestDropIndex: (name: string) => void;
}> = ({
  cols,
  indexes,
  addingIndex,
  setAddingIndex,
  defaultIndexName,
  readOnlyLocked,
  onCreateIndex,
  onRequestDropIndex,
}) => {
  const { t } = useI18n();
  const [idxName, setIdxName] = useState(defaultIndexName);
  const [idxCols, setIdxCols] = useState<string[]>([]);
  const [idxUnique, setIdxUnique] = useState(false);
  const [idxMethod, setIdxMethod] = useState("BTREE");

  useEffect(() => {
    if (addingIndex) {
      setIdxName(defaultIndexName);
      setIdxCols([]);
      setIdxUnique(false);
    }
  }, [addingIndex, defaultIndexName]);

  return (
    <>
      {addingIndex && (
        <div
          style={{
            padding: 12,
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-accent)",
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          <div style={{ display: "flex", gap: 10, alignItems: "center" }}>
            <input
              className="fs-input fs-mono"
              style={{ width: 220 }}
              placeholder={t("db.indexName")}
              value={idxName}
              onChange={(e) => setIdxName(e.target.value)}
            />
            <WorkbenchDropdown
              width={120}
              value={idxMethod}
              onChange={setIdxMethod}
              choices={[
                { value: "BTREE", label: "BTREE" },
                { value: "HASH", label: "HASH" },
              ]}
            />
            <WorkbenchCheckbox
              checked={idxUnique}
              onChange={setIdxUnique}
              label={t("db.indexUnique")}
            />
          </div>
          <div
            style={{
              display: "flex",
              flexWrap: "wrap",
              gap: 10,
              padding: "6px 8px",
              borderRadius: 4,
              background: "var(--fs-surface)",
            }}
          >
            {cols.map((c) => (
              <WorkbenchCheckbox
                key={c.name}
                checked={idxCols.includes(c.name)}
                onChange={(chk) =>
                  setIdxCols((prev) =>
                    chk ? [...prev, c.name] : prev.filter((x) => x !== c.name)
                  )
                }
                label={c.name}
              />
            ))}
          </div>
          <div style={{ display: "flex", justifyContent: "flex-end", gap: 6 }}>
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => setAddingIndex(false)}
            >
              {t("common.cancel")}
            </button>
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={!idxName.trim() || idxCols.length === 0}
              onClick={() =>
                void onCreateIndex({
                  name: idxName.trim(),
                  columns: idxCols,
                  unique: idxUnique,
                  indexType: idxMethod,
                })
              }
            >
              {t("common.create")}
            </button>
          </div>
        </div>
      )}

      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>{t("db.indexName")}</th>
            <th>{t("db.indexColumns")}</th>
            <th style={{ width: 96 }}>Unique</th>
            <th style={{ width: 100 }}>{t("索引类型")}</th>
            <th style={{ width: 72 }}>{t("操作")}</th>
          </tr>
        </thead>
        <tbody>
          {indexes.length === 0 ? (
            <tr>
              <td
                colSpan={5}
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
            indexes.map((ix) => (
              <tr key={ix.name}>
                <td className="fs-mono" style={{ fontWeight: 600 }}>
                  {ix.name}
                </td>
                <td className="fs-mono">{(ix.columns || []).join(", ")}</td>
                <td>{ix.primary ? "PRIMARY" : ix.unique ? "UNIQUE" : "—"}</td>
                <td className="fs-mono">{ix.indexType || "BTREE"}</td>
                <td>
                  {!ix.primary && (
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      disabled={readOnlyLocked}
                      title={t("db.dropIndex")}
                      onClick={() => onRequestDropIndex(ix.name)}
                    >
                      <Trash2 size={11} />
                    </button>
                  )}
                </td>
              </tr>
            ))
          )}
        </tbody>
      </table>
    </>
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
    <>
      {addingFk && (
        <div
          style={{
            padding: 12,
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-accent)",
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          <div
            style={{
              display: "grid",
              gridTemplateColumns: "1fr 1fr 1fr 1fr",
              gap: 8,
            }}
          >
            <input
              className="fs-input fs-mono"
              placeholder={t("db.fkName")}
              value={fkName}
              onChange={(e) => setFkName(e.target.value)}
            />
            <WorkbenchDropdown
              value={fkLocalCol}
              onChange={setFkLocalCol}
              choices={cols.map((c) => ({ value: c.name, label: c.name }))}
            />
            <WorkbenchDropdown
              value={fkRefTable}
              onChange={setFkRefTable}
              choices={tableChoices}
            />
            <WorkbenchDropdown
              value={fkRefCol}
              onChange={setFkRefCol}
              choices={fkRefColsList.map((c) => ({ value: c, label: c }))}
            />
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("db.fkOnDelete")}
            </span>
            <WorkbenchDropdown
              width={136}
              value={fkOnDelete}
              onChange={setFkOnDelete}
              choices={FK_RULE_ACTIONS.map((a) => ({ value: a, label: a }))}
            />
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("db.fkOnUpdate")}
            </span>
            <WorkbenchDropdown
              width={136}
              value={fkOnUpdate}
              onChange={setFkOnUpdate}
              choices={FK_RULE_ACTIONS.map((a) => ({ value: a, label: a }))}
            />
            <div style={{ flex: 1 }} />
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => setAddingFk(false)}
            >
              {t("common.cancel")}
            </button>
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={!fkName.trim() || !fkLocalCol || !fkRefTable || !fkRefCol}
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
              {t("common.create")}
            </button>
          </div>
        </div>
      )}

      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>{t("db.fkName")}</th>
            <th>{t("db.fkLocalCol")}</th>
            <th>{t("db.fkRefTable")}</th>
            <th style={{ width: 110 }}>ON DELETE</th>
            <th style={{ width: 110 }}>ON UPDATE</th>
            <th style={{ width: 72 }}>{t("操作")}</th>
          </tr>
        </thead>
        <tbody>
          {foreignKeys.length === 0 ? (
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
        </tbody>
      </table>
    </>
  );
};
