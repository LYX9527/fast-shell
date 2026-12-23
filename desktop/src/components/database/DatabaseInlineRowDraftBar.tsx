import React from "react";
import { Plus, Trash2, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  DbObjectEntry,
  DbSessionSummary,
  DbTablePage,
  InsertColumnAssignment,
} from "../../types";
import { type DropdownChoice, WorkbenchDropdown } from "../WorkbenchChrome";
import type { InlineRowDraftState } from "./dbUtils";

export interface DatabaseInlineRowDraftBarProps {
  session: DbSessionSummary;
  activeObject: DbObjectEntry;
  tablePage: DbTablePage;
  pageOffset: number;
  inlineRowDraft: InlineRowDraftState;
  setInlineRowDraft: (next: InlineRowDraftState | null) => void;
  loadActiveTablePage: () => Promise<void>;
  onStatusMessage: (msg: string) => void;
}

export const DatabaseInlineRowDraftBar: React.FC<
  DatabaseInlineRowDraftBarProps
> = ({
  session,
  activeObject,
  tablePage,
  pageOffset,
  inlineRowDraft,
  setInlineRowDraft,
  loadActiveTablePage,
  onStatusMessage,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        padding: "6px 9px",
        borderTop: "1px solid var(--fs-track)",
        background: "var(--fs-surface)",
        display: "flex",
        flexDirection: "column",
        gap: 6,
        fontSize: 11,
      }}
    >
      {inlineRowDraft.kind === "insert" ? (
        <>
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 7,
            }}
          >
            <Plus size={12} color="var(--fs-accent)" />
            <span style={{ color: "var(--fs-accent)", fontWeight: 600 }}>
              {t("新增一行")}
            </span>
            <div style={{ flex: 1 }} />
            {inlineRowDraft.previewSql ? (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                onClick={async () => {
                  const cols: InsertColumnAssignment[] = Object.entries(
                    inlineRowDraft.fields
                  )
                    .filter(([, f]) => f.mode !== "default")
                    .map(([idxStr, f]) => ({
                      colIndex: Number(idxStr),
                      isNull: f.mode === "null",
                      value: f.mode === "null" ? "" : f.val,
                    }));
                  try {
                    await Backend.dbMutateInsert({
                      sessionId: session.sessionId,
                      handle: activeObject.handle,
                      cols,
                      apply: true,
                    });
                    setInlineRowDraft(null);
                    await loadActiveTablePage();
                  } catch (err) {
                    onStatusMessage(String(err));
                  }
                }}
              >
                {t("确认新增 1 行")}
              </button>
            ) : (
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                onClick={async () => {
                  const cols: InsertColumnAssignment[] = Object.entries(
                    inlineRowDraft.fields
                  )
                    .filter(([, f]) => f.mode !== "default")
                    .map(([idxStr, f]) => ({
                      colIndex: Number(idxStr),
                      isNull: f.mode === "null",
                      value: f.mode === "null" ? "" : f.val,
                    }));
                  try {
                    const [sql] = await Backend.dbMutateInsert({
                      sessionId: session.sessionId,
                      handle: activeObject.handle,
                      cols,
                      apply: false,
                    });
                    setInlineRowDraft({
                      ...inlineRowDraft,
                      previewSql: sql,
                    });
                  } catch (err) {
                    onStatusMessage(String(err));
                  }
                }}
              >
                {t("查看新增语句")}
              </button>
            )}
            <button
              type="button"
              className="fs-btn-icon sm"
              onClick={() => setInlineRowDraft(null)}
            >
              <X size={12} />
            </button>
          </div>

          {/* Horizontal Column Cards */}
          <div
            style={{
              display: "flex",
              gap: 4,
              overflowX: "auto",
              paddingBottom: 2,
            }}
          >
            {tablePage.columns.map((colName, idx) => {
              const flags = tablePage.insertColumnFlags[idx] ?? 7;
              const writable = (flags & 1) !== 0;
              const nullable = (flags & 2) !== 0;
              const omittable = (flags & 4) !== 0;
              const field = inlineRowDraft.fields[idx] ?? {
                mode: omittable ? "default" : "value",
                val: "",
              };
              const modeChoices: DropdownChoice<
                "default" | "value" | "null"
              >[] = [];
              if (omittable)
                modeChoices.push({
                  value: "default",
                  label: t("数据库默认"),
                });
              if (writable)
                modeChoices.push({
                  value: "value",
                  label: t("输入值"),
                });
              if (writable && nullable)
                modeChoices.push({ value: "null", label: "NULL" });

              return (
                <div
                  key={idx}
                  style={{
                    width: 155,
                    flexShrink: 0,
                    padding: 6,
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <div
                    className="fs-mono"
                    style={{
                      fontSize: 11,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {omittable ? colName : `${colName} · ${t("必填")}`}
                  </div>
                  {!writable ? (
                    <span style={{ color: "var(--fs-muted)" }}>
                      {t("由数据库填充")}
                    </span>
                  ) : (
                    <>
                      {modeChoices.length > 1 && (
                        <WorkbenchDropdown
                          compact
                          value={field.mode}
                          choices={modeChoices}
                          onChange={(mode) =>
                            setInlineRowDraft({
                              ...inlineRowDraft,
                              previewSql: null,
                              fields: {
                                ...inlineRowDraft.fields,
                                [idx]: { ...field, mode },
                              },
                            })
                          }
                        />
                      )}
                      {field.mode === "value" && (
                        <input
                          className="fs-input fs-mono"
                          style={{ height: 24 }}
                          placeholder={t("输入值")}
                          value={field.val}
                          onChange={(e) =>
                            setInlineRowDraft({
                              ...inlineRowDraft,
                              previewSql: null,
                              fields: {
                                ...inlineRowDraft.fields,
                                [idx]: {
                                  mode: "value",
                                  val: e.target.value,
                                },
                              },
                            })
                          }
                        />
                      )}
                    </>
                  )}
                </div>
              );
            })}
          </div>
        </>
      ) : (
        /* Delete Selected Rows Inline Review Bar */
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 7,
          }}
        >
          <Trash2 size={12} color="var(--fs-error)" />
          <span style={{ color: "var(--fs-error)", fontWeight: 600 }}>
            {`${t("删除所选")} ${inlineRowDraft.rowIndices.length} ${t("行")}`}
          </span>
          <span style={{ color: "var(--fs-muted)" }}>
            {`${t("当前页行号")}：${inlineRowDraft.rowIndices
              .slice(0, 8)
              .map((r) => pageOffset + r + 1)
              .join(", ")}`}
          </span>
          <div style={{ flex: 1 }} />
          {inlineRowDraft.previewSql ? (
            <button
              type="button"
              className="fs-btn fs-btn-danger compact"
              onClick={async () => {
                try {
                  await Backend.dbMutateDelete({
                    sessionId: session.sessionId,
                    snapshotId: tablePage.snapshotId,
                    rowIndices: inlineRowDraft.rowIndices,
                    apply: true,
                  });
                  setInlineRowDraft(null);
                  await loadActiveTablePage();
                } catch (err) {
                  onStatusMessage(String(err));
                }
              }}
            >
              {`${t("确认删除")} ${inlineRowDraft.rowIndices.length} ${t(
                "行"
              )}`}
            </button>
          ) : (
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              onClick={async () => {
                try {
                  const [sql] = await Backend.dbMutateDelete({
                    sessionId: session.sessionId,
                    snapshotId: tablePage.snapshotId,
                    rowIndices: inlineRowDraft.rowIndices,
                    apply: false,
                  });
                  setInlineRowDraft({
                    ...inlineRowDraft,
                    previewSql: sql,
                  });
                } catch (err) {
                  onStatusMessage(String(err));
                }
              }}
            >
              {t("查看删除语句")}
            </button>
          )}
          <button
            type="button"
            className="fs-btn-icon sm"
            onClick={() => setInlineRowDraft(null)}
          >
            <X size={12} />
          </button>
        </div>
      )}

      {inlineRowDraft.previewSql && (
        <>
          <div
            className="fs-mono"
            style={{
              color: "var(--fs-accent)",
              overflowX: "auto",
              whiteSpace: "nowrap",
            }}
          >
            {inlineRowDraft.previewSql}
          </div>
          <div style={{ color: "var(--fs-muted)" }}>
            {t("确认后才执行。数据库触发器和级联规则仍会生效。")}
          </div>
        </>
      )}
    </div>
  );
};
