import React from "react";
import {
  ChevronDown,
  KeyRound,
  RotateCcw,
  Trash2,
  X,
} from "lucide-react";
import { useI18n } from "../../i18n";
import { WorkbenchMenuButton } from "../WorkbenchChrome";
import {
  type ColumnCellField,
  type InlineColumnDraftItem,
  isColumnDraftModified,
  isColumnFieldModified,
  makeColumnDraftFromExisting,
} from "./tableStructureDdlHelpers";

export interface TableColumnsDesignerGridProps {
  colDrafts: InlineColumnDraftItem[];
  setColDrafts: React.Dispatch<React.SetStateAction<InlineColumnDraftItem[]>>;
  isNewTable: boolean;
  engine: string;
  canMutate: boolean;
  typeChoices: string[];
  focusedCell: { rowId: string; field: ColumnCellField } | null;
  setFocusedCell: React.Dispatch<
    React.SetStateAction<{ rowId: string; field: ColumnCellField } | null>
  >;
  nullableBtnRef: React.MutableRefObject<HTMLButtonElement | null>;
  onActivateField: (rowId: string, field: ColumnCellField) => void;
  onCancelCellEdit: (rowId: string) => void;
  onStepCellTab: (
    rowId: string,
    field: ColumnCellField,
    reverse: boolean
  ) => void;
}

export const TableColumnsDesignerGrid: React.FC<
  TableColumnsDesignerGridProps
> = ({
  colDrafts,
  setColDrafts,
  isNewTable,
  engine,
  canMutate,
  typeChoices,
  focusedCell,
  setFocusedCell,
  nullableBtnRef,
  onActivateField,
  onCancelCellEdit,
  onStepCellTab,
}) => {
  const { t } = useI18n();

  return (
    <table className="fs-grid-table">
      <thead>
        <tr>
          <th style={{ width: 48 }}>#</th>
          <th style={{ width: 170 }}>{t("字段名")}</th>
          <th style={{ width: 176 }}>{t("数据类型")}</th>
          <th style={{ width: 102 }}>键 / 属性</th>
          <th style={{ width: 64 }}>{t("可空")}</th>
          <th style={{ width: 152 }}>{t("默认值")}</th>
          <th>注释</th>
          {canMutate && <th style={{ width: 68 }}>{t("操作")}</th>}
        </tr>
      </thead>
      <tbody>
        {colDrafts.map((c, idx) => {
          const modified = isColumnDraftModified(c);
          const sqliteLocked = !isNewTable && !c.isNew && engine === "sqlite";
          const canDropThis =
            colDrafts.filter((x) => !x.markedForDrop).length > 1 &&
            (isNewTable || c.isNew || !c.primaryKey);

          const updateThis = (patch: Partial<InlineColumnDraftItem>) => {
            setColDrafts((prev) =>
              prev.map((item) =>
                item.id === c.id ? { ...item, ...patch } : item
              )
            );
          };

          const isEditingField = (field: ColumnCellField) =>
            focusedCell?.rowId === c.id && focusedCell?.field === field;

          return (
            <tr
              key={c.id}
              style={{
                background: c.markedForDrop
                  ? "rgba(235, 87, 87, 0.10)"
                  : c.isNew
                  ? "rgba(115, 218, 202, 0.09)"
                  : modified
                  ? "rgba(122, 162, 247, 0.09)"
                  : undefined,
                textDecoration: c.markedForDrop ? "line-through" : undefined,
              }}
            >
              {/* # / Draft Status */}
              <td className="fs-rownum">
                {c.markedForDrop ? (
                  <span
                    style={{
                      color: "var(--fs-error)",
                      fontWeight: 700,
                      fontSize: 9.5,
                    }}
                  >
                    DEL
                  </span>
                ) : c.isNew ? (
                  <span
                    style={{
                      color: "var(--fs-good)",
                      fontWeight: 700,
                      fontSize: 9.5,
                    }}
                  >
                    NEW
                  </span>
                ) : modified ? (
                  <span
                    style={{
                      color: "var(--fs-accent)",
                      fontWeight: 700,
                      fontSize: 9.5,
                    }}
                  >
                    MOD
                  </span>
                ) : (
                  idx + 1
                )}
              </td>

              {/* 字段名 (Inline Click-to-Edit) */}
              <td
                className="fs-mono"
                style={{
                  fontWeight: c.primaryKey ? 600 : 500,
                  cursor: canMutate && !c.markedForDrop ? "text" : "default",
                  background:
                    !c.isNew && isColumnFieldModified(c, "name")
                      ? "rgba(122, 162, 247, 0.16)"
                      : undefined,
                }}
                onClick={() => onActivateField(c.id, "name")}
              >
                {isEditingField("name") ? (
                  <input
                    autoFocus
                    className="fs-input fs-mono"
                    style={{
                      height: 22,
                      padding: "0 4px",
                      width: "100%",
                      borderColor: "var(--fs-accent)",
                    }}
                    placeholder="输入字段名"
                    value={c.name}
                    onChange={(e) => updateThis({ name: e.target.value })}
                    onBlur={() => {
                      if (isEditingField("name")) setFocusedCell(null);
                    }}
                    onKeyDown={(e) => {
                      e.stopPropagation();
                      if (e.nativeEvent.isComposing) return;
                      if (e.key === "Enter") {
                        e.preventDefault();
                        setFocusedCell(null);
                      } else if (e.key === "Escape") {
                        e.preventDefault();
                        onCancelCellEdit(c.id);
                      } else if (e.key === "Tab") {
                        e.preventDefault();
                        onStepCellTab(c.id, "name", e.shiftKey);
                      }
                    }}
                  />
                ) : (
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 5,
                    }}
                  >
                    {c.primaryKey && (
                      <KeyRound size={11} color="var(--fs-warning)" />
                    )}
                    <span
                      style={{
                        color: c.name.trim() ? undefined : "var(--fs-muted)",
                      }}
                    >
                      {c.name.trim() || "输入字段名"}
                    </span>
                  </div>
                )}
              </td>

              {/* 数据类型 + 常用类型下拉 */}
              <td
                className="fs-mono"
                style={{
                  color: "var(--fs-accent)",
                  cursor:
                    canMutate && !c.markedForDrop && !sqliteLocked
                      ? "text"
                      : "default",
                  background:
                    !c.isNew && isColumnFieldModified(c, "dataType")
                      ? "rgba(122, 162, 247, 0.16)"
                      : undefined,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 3,
                  }}
                >
                  <div
                    style={{ flex: 1, minWidth: 0 }}
                    onClick={() => onActivateField(c.id, "dataType")}
                  >
                    {isEditingField("dataType") ? (
                      <input
                        autoFocus
                        className="fs-input fs-mono"
                        style={{
                          height: 22,
                          padding: "0 4px",
                          width: "100%",
                          borderColor: "var(--fs-accent)",
                        }}
                        value={c.dataType}
                        onChange={(e) =>
                          updateThis({ dataType: e.target.value })
                        }
                        onBlur={() => {
                          if (isEditingField("dataType")) setFocusedCell(null);
                        }}
                        onKeyDown={(e) => {
                          e.stopPropagation();
                          if (e.nativeEvent.isComposing) return;
                          if (e.key === "Enter") {
                            e.preventDefault();
                            setFocusedCell(null);
                          } else if (e.key === "Escape") {
                            e.preventDefault();
                            onCancelCellEdit(c.id);
                          } else if (e.key === "Tab") {
                            e.preventDefault();
                            onStepCellTab(c.id, "dataType", e.shiftKey);
                          }
                        }}
                      />
                    ) : (
                      <span>{c.dataType}</span>
                    )}
                  </div>
                  {canMutate && !c.markedForDrop && !sqliteLocked && (
                    <WorkbenchMenuButton
                      ariaLabel="常用数据类型"
                      items={typeChoices.map((tp) => ({
                        label: tp,
                        checked: c.dataType.toLowerCase() === tp.toLowerCase(),
                        onClick: () => updateThis({ dataType: tp }),
                      }))}
                    >
                      <ChevronDown size={10} />
                    </WorkbenchMenuButton>
                  )}
                </div>
              </td>

              {/* 键 / 属性 (PK / AUTO 胶囊) */}
              <td>
                <div style={{ display: "flex", gap: 4 }}>
                  {(isNewTable || c.isNew) && canMutate && !c.markedForDrop ? (
                    <button
                      type="button"
                      className="fs-btn compact fs-mono"
                      style={{
                        height: 19,
                        padding: "0 5px",
                        fontSize: 9.5,
                        fontWeight: 700,
                        color: c.primaryKey
                          ? "var(--fs-warning)"
                          : "var(--fs-muted)",
                        borderColor: c.primaryKey
                          ? "rgba(251, 191, 36, 0.5)"
                          : "var(--fs-track)",
                      }}
                      onClick={() =>
                        updateThis({
                          primaryKey: !c.primaryKey,
                          nullable: !c.primaryKey ? false : c.nullable,
                        })
                      }
                    >
                      PK
                    </button>
                  ) : c.primaryKey ? (
                    <span
                      className="fs-badge"
                      style={{
                        color: "var(--fs-warning)",
                        fontSize: 9.5,
                      }}
                    >
                      PK
                    </span>
                  ) : null}

                  {canMutate &&
                  !c.markedForDrop &&
                  engine !== "clickhouse" &&
                  (isNewTable ||
                    c.isNew ||
                    ["mysql", "mariadb"].includes(engine)) ? (
                    <button
                      type="button"
                      className="fs-btn compact fs-mono"
                      style={{
                        height: 19,
                        padding: "0 5px",
                        fontSize: 9.5,
                        fontWeight: 700,
                        color: c.autoIncrement
                          ? "var(--fs-accent)"
                          : "var(--fs-muted)",
                        borderColor: c.autoIncrement
                          ? "var(--fs-accent)"
                          : "var(--fs-track)",
                      }}
                      onClick={() =>
                        updateThis({ autoIncrement: !c.autoIncrement })
                      }
                    >
                      AUTO
                    </button>
                  ) : c.autoIncrement ? (
                    <span className="fs-badge fs-badge-selected">AUTO</span>
                  ) : null}
                </div>
              </td>

              {/* 可空 (一键切换 YES / NO，支持 Tab 聚焦与空格切换) */}
              <td
                style={{
                  background:
                    !c.isNew && isColumnFieldModified(c, "nullable")
                      ? "rgba(122, 162, 247, 0.16)"
                      : undefined,
                }}
              >
                <button
                  ref={isEditingField("nullable") ? nullableBtnRef : undefined}
                  type="button"
                  className="fs-btn compact fs-mono"
                  disabled={
                    !canMutate || c.markedForDrop || c.primaryKey || sqliteLocked
                  }
                  style={{
                    height: 20,
                    padding: "0 7px",
                    fontSize: 10,
                    fontWeight: c.nullable ? 500 : 700,
                    color: c.nullable ? "var(--fs-muted)" : "var(--fs-ink)",
                    outline: isEditingField("nullable")
                      ? "1.5px solid var(--fs-accent)"
                      : undefined,
                  }}
                  onClick={() => updateThis({ nullable: !c.nullable })}
                  onKeyDown={(e) => {
                    if (!isEditingField("nullable")) return;
                    e.stopPropagation();
                    if (e.key === " ") {
                      e.preventDefault();
                      updateThis({ nullable: !c.nullable });
                    } else if (e.key === "Enter") {
                      e.preventDefault();
                      setFocusedCell(null);
                    } else if (e.key === "Escape") {
                      e.preventDefault();
                      onCancelCellEdit(c.id);
                    } else if (e.key === "Tab") {
                      e.preventDefault();
                      onStepCellTab(c.id, "nullable", e.shiftKey);
                    }
                  }}
                >
                  {c.nullable ? "YES" : "NO"}
                </button>
              </td>

              {/* 默认值 (原位输入 + 快捷菜单) */}
              <td
                className="fs-mono"
                style={{
                  cursor:
                    canMutate && !c.markedForDrop && !sqliteLocked
                      ? "text"
                      : "default",
                  background:
                    !c.isNew && isColumnFieldModified(c, "defaultValue")
                      ? "rgba(122, 162, 247, 0.16)"
                      : undefined,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 3,
                  }}
                >
                  <div
                    style={{ flex: 1, minWidth: 0 }}
                    onClick={() => onActivateField(c.id, "defaultValue")}
                  >
                    {isEditingField("defaultValue") ? (
                      <input
                        autoFocus
                        className="fs-input fs-mono"
                        style={{
                          height: 22,
                          padding: "0 4px",
                          width: "100%",
                          borderColor: "var(--fs-accent)",
                        }}
                        placeholder="无默认值"
                        value={c.defaultValue}
                        onChange={(e) =>
                          updateThis({ defaultValue: e.target.value })
                        }
                        onBlur={() => {
                          if (isEditingField("defaultValue"))
                            setFocusedCell(null);
                        }}
                        onKeyDown={(e) => {
                          e.stopPropagation();
                          if (e.nativeEvent.isComposing) return;
                          if (e.key === "Enter") {
                            e.preventDefault();
                            setFocusedCell(null);
                          } else if (e.key === "Escape") {
                            e.preventDefault();
                            onCancelCellEdit(c.id);
                          } else if (e.key === "Tab") {
                            e.preventDefault();
                            onStepCellTab(c.id, "defaultValue", e.shiftKey);
                          }
                        }}
                      />
                    ) : (
                      <span
                        style={{
                          color: c.defaultValue.trim()
                            ? "var(--fs-ink)"
                            : "var(--fs-muted)",
                        }}
                      >
                        {c.defaultValue.trim() || "—"}
                      </span>
                    )}
                  </div>
                  {canMutate && !c.markedForDrop && !sqliteLocked && (
                    <WorkbenchMenuButton
                      ariaLabel="默认值快捷预设"
                      items={[
                        {
                          label: "无默认值（置空）",
                          onClick: () => updateThis({ defaultValue: "" }),
                        },
                        {
                          label: "NULL",
                          onClick: () => updateThis({ defaultValue: "NULL" }),
                        },
                        {
                          label: "CURRENT_TIMESTAMP",
                          onClick: () =>
                            updateThis({
                              defaultValue: "CURRENT_TIMESTAMP",
                            }),
                        },
                        {
                          label: "0",
                          onClick: () => updateThis({ defaultValue: "0" }),
                        },
                        {
                          label: "'' (空字符串)",
                          onClick: () => updateThis({ defaultValue: "''" }),
                        },
                      ]}
                    >
                      <ChevronDown size={10} />
                    </WorkbenchMenuButton>
                  )}
                </div>
              </td>

              {/* 注释 (全单元格点击直接原位输入) */}
              <td
                style={{
                  cursor:
                    canMutate &&
                    !c.markedForDrop &&
                    !sqliteLocked &&
                    engine !== "sqlserver"
                      ? "text"
                      : "default",
                  background:
                    !c.isNew && isColumnFieldModified(c, "comment")
                      ? "rgba(122, 162, 247, 0.16)"
                      : undefined,
                }}
                onClick={() => onActivateField(c.id, "comment")}
              >
                {isEditingField("comment") ? (
                  <input
                    autoFocus
                    className="fs-input"
                    style={{
                      height: 22,
                      padding: "0 5px",
                      width: "100%",
                      borderColor: "var(--fs-accent)",
                    }}
                    placeholder="输入字段注释…"
                    value={c.comment}
                    onChange={(e) => updateThis({ comment: e.target.value })}
                    onBlur={() => {
                      if (isEditingField("comment")) setFocusedCell(null);
                    }}
                    onKeyDown={(e) => {
                      e.stopPropagation();
                      if (e.nativeEvent.isComposing) return;
                      if (e.key === "Enter") {
                        e.preventDefault();
                        setFocusedCell(null);
                      } else if (e.key === "Escape") {
                        e.preventDefault();
                        onCancelCellEdit(c.id);
                      } else if (e.key === "Tab") {
                        e.preventDefault();
                        onStepCellTab(c.id, "comment", e.shiftKey);
                      }
                    }}
                  />
                ) : (
                  <span
                    style={{
                      display: "block",
                      width: "100%",
                      minHeight: 18,
                      color: c.comment ? "var(--fs-ink)" : "var(--fs-muted)",
                      opacity: c.comment ? 1 : 0.65,
                    }}
                  >
                    {c.comment || "点击添加注释…"}
                  </span>
                )}
              </td>

              {/* 操作列：轻量 还原 / 标记删除 */}
              {canMutate && (
                <td>
                  <div style={{ display: "flex", gap: 4 }}>
                    {!c.isNew && modified && (
                      <button
                        type="button"
                        className="fs-btn-icon sm"
                        title="还原该行修改"
                        onClick={() => {
                          if (c.original) {
                            setColDrafts((prev) =>
                              prev.map((item, i) =>
                                item.id === c.id
                                  ? makeColumnDraftFromExisting(c.original!, i)
                                  : item
                              )
                            );
                          }
                        }}
                      >
                        <RotateCcw size={11} />
                      </button>
                    )}
                    {c.isNew ? (
                      (!isNewTable || canDropThis) && (
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          title="移除新增字段草稿"
                          onClick={() =>
                            setColDrafts((prev) =>
                              prev.filter((item) => item.id !== c.id)
                            )
                          }
                        >
                          <X size={11} />
                        </button>
                      )
                    ) : (
                      canDropThis &&
                      !c.markedForDrop && (
                        <button
                          type="button"
                          className="fs-btn-icon sm"
                          title="标记删除字段"
                          onClick={() => updateThis({ markedForDrop: true })}
                        >
                          <Trash2 size={11} />
                        </button>
                      )
                    )}
                  </div>
                </td>
              )}
            </tr>
          );
        })}
      </tbody>
    </table>
  );
};
