import React, { useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ChevronDown,
  ChevronRight,
  FolderPlus,
  MoreHorizontal,
  Pencil,
  Play,
  Plus,
  Search,
  Share,
  Trash2,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";
import {
  WorkbenchFloatingContextMenu,
  WorkbenchMenuButton,
} from "../WorkbenchChrome";
import {
  type CollectionModalState,
  type ConfirmRemovalState,
  createEmptyApiRequest,
} from "./apiModels";
import { serializeNestedPostmanCollection } from "./apiOpenApiAndCurlParsers";

export const ApiLibrarySidebar: React.FC<{
  showLibrary: boolean;
  request: ApiRequestModel;
  library: ApiLibraryState;
  reqCtxMenu: { x: number; y: number; req: ApiRequestModel } | null;
  onSetReqCtxMenu: React.Dispatch<
    React.SetStateAction<{ x: number; y: number; req: ApiRequestModel } | null>
  >;
  onOpenRequestInTab: (req: ApiRequestModel) => void;
  onOpenCollectionModal: (state: CollectionModalState) => void;
  onOpenRunnerModal: (collectionId: string) => void;
  onConfirmRemoval: (state: ConfirmRemovalState) => void;
  onToast: (msg: string) => void;
}> = ({
  showLibrary,
  request,
  library,
  reqCtxMenu,
  onSetReqCtxMenu,
  onOpenRequestInTab,
  onOpenCollectionModal,
  onOpenRunnerModal,
  onConfirmRemoval,
  onToast,
}) => {
  const { t } = useI18n();
  const [libraryMode, setLibraryMode] = useState<"collections" | "history">(
    "collections"
  );
  const [librarySearch, setLibrarySearch] = useState("");
  const [collapsedCols, setCollapsedCols] = useState<Record<string, boolean>>(
    {}
  );

  const exportPostmanCollection = async (target: ApiCollectionModel) => {
    const out = await saveFileDialog({
      defaultPath: `${target.name}.postman_collection.json`,
      filters: [{ name: "JSON", extensions: ["json"] }],
    });
    if (out) {
      const postman = serializeNestedPostmanCollection(target);
      await Backend.writeLocalTextFile(out, JSON.stringify(postman, null, 2));
      onToast(t("已导出 Postman 集合"));
    }
  };

  const renderCollectionNode = (
    col: ApiCollectionModel,
    depth: number
  ): React.ReactNode => {
    const q = librarySearch.trim().toLowerCase();
    const expanded = !collapsedCols[col.id] || q.length > 0;
    const filteredReqs = col.requests.filter(
      (r) =>
        !q ||
        r.name.toLowerCase().includes(q) ||
        r.method.toLowerCase().includes(q) ||
        r.url.toLowerCase().includes(q)
    );

    return (
      <React.Fragment key={col.id}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            height: 25,
            paddingLeft: 2 + depth * 7,
            paddingRight: 2,
            borderRadius: 4,
            cursor: "pointer",
            fontSize: 11.5,
            fontWeight: 600,
          }}
          onClick={() =>
            setCollapsedCols((prev) => ({
              ...prev,
              [col.id]: !prev[col.id],
            }))
          }
        >
          {expanded ? (
            <ChevronDown size={11} color="var(--fs-muted)" />
          ) : (
            <ChevronRight size={11} color="var(--fs-muted)" />
          )}
          <span
            style={{
              flex: 1,
              marginLeft: 4,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {col.name}
          </span>
          <div onClick={(e) => e.stopPropagation()}>
            <WorkbenchMenuButton
              ariaLabel={t("集合操作")}
              align="right"
              className="fs-btn-icon sm"
              style={{ width: 20, height: 20 }}
              items={[
                {
                  label: t("运行集合…"),
                  icon: <Play size={12} />,
                  onClick: () => onOpenRunnerModal(col.id),
                },
                {
                  label: t("名称、文件夹与认证…"),
                  icon: <Pencil size={12} />,
                  onClick: () =>
                    onOpenCollectionModal({
                      existing: col,
                      name: col.name,
                      subfolder: "",
                      auth: { ...col.auth },
                    }),
                },
                {
                  label: t("导出脱敏 Postman 集合…"),
                  icon: <Share size={12} />,
                  onClick: () => void exportPostmanCollection(col),
                },
                ...(library.collections.length > 1 || depth > 0
                  ? [
                      {
                        label: t("删除整组…"),
                        icon: <Trash2 size={12} />,
                        danger: true,
                        separatorBefore: true,
                        onClick: () => onConfirmRemoval({ kind: "group", col }),
                      },
                    ]
                  : []),
              ]}
            >
              <MoreHorizontal size={12} />
            </WorkbenchMenuButton>
          </div>
        </div>

        {expanded &&
          filteredReqs.map((reqItem) => {
            const active = reqItem.id === request.id;
            return (
              <div
                key={reqItem.id}
                onClick={() => onOpenRequestInTab(reqItem)}
                onContextMenu={(e) => {
                  e.preventDefault();
                  e.stopPropagation();
                  onSetReqCtxMenu({ x: e.clientX, y: e.clientY, req: reqItem });
                }}
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 4,
                  height: 25,
                  padding: "0 5px",
                  marginLeft: 2 + depth * 7,
                  borderRadius: 4,
                  background: active ? "var(--fs-selected)" : "transparent",
                  cursor: "pointer",
                }}
              >
                <span
                  className="fs-mono"
                  style={{
                    fontSize: 9,
                    fontWeight: 600,
                    color: "var(--fs-accent)",
                    width: 35,
                    flexShrink: 0,
                  }}
                >
                  {reqItem.method}
                </span>
                <span
                  style={{
                    flex: 1,
                    fontSize: 11.5,
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {reqItem.name || t("未命名请求")}
                </span>
              </div>
            );
          })}

        {expanded &&
          col.folders.map((sub) => renderCollectionNode(sub, depth + 1))}
      </React.Fragment>
    );
  };

  return (
    <>
      {showLibrary && (
        <div
          style={{
            width: 201,
            minWidth: 201,
            borderRight: "1px solid var(--fs-track)",
            padding: 7,
            display: "flex",
            flexDirection: "column",
            gap: 7,
            background: "var(--fs-surface)",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
            <button
              className={`fs-btn compact ${
                libraryMode === "collections" ? "fs-btn-primary" : ""
              }`}
              onClick={() => {
                setLibraryMode("collections");
                setLibrarySearch("");
              }}
            >
              {t("集合")}
            </button>
            <button
              className={`fs-btn compact ${
                libraryMode === "history" ? "fs-btn-primary" : ""
              }`}
              onClick={() => {
                setLibraryMode("history");
                setLibrarySearch("");
              }}
            >
              {t("历史")}
            </button>
            <div style={{ flex: 1 }} />
            {libraryMode === "collections" ? (
              <div style={{ display: "flex", alignItems: "center", gap: 4 }}>
                <button
                  className="fs-btn compact"
                  title={t("wb.newApiRequest")}
                  onClick={() =>
                    onOpenRequestInTab(createEmptyApiRequest(t("未命名请求")))
                  }
                >
                  <Plus size={12} />
                </button>
                <button
                  className="fs-btn compact"
                  title={t("新建 API 集合")}
                  onClick={() =>
                    onOpenCollectionModal({
                      name: "",
                      subfolder: "",
                      auth: {
                        kind: "none",
                        username: "",
                        key: "X-API-Key",
                        inQuery: false,
                        secretId: null,
                      },
                    })
                  }
                >
                  <FolderPlus size={12} />
                </button>
              </div>
            ) : (
              <button
                className="fs-btn compact"
                disabled={library.history.length === 0}
                onClick={() => onConfirmRemoval({ kind: "clearHistory" })}
              >
                {t("清空")}
              </button>
            )}
          </div>

          <div className="fs-field-box">
            <Search size={12} className="fs-field-lead-icon" />
            <input
              placeholder={
                libraryMode === "history"
                  ? t("搜索方法或主机")
                  : t("搜索请求")
              }
              value={librarySearch}
              onChange={(e) => setLibrarySearch(e.target.value)}
            />
          </div>

          <div
            style={{
              flex: 1,
              overflowY: "auto",
              display: "flex",
              flexDirection: "column",
              gap: 2,
            }}
          >
            {libraryMode === "collections" ? (
              library.collections.map((c) => renderCollectionNode(c, 0))
            ) : library.history.length === 0 ? (
              <div
                style={{
                  padding: 6,
                  fontSize: 11,
                  color: "var(--fs-muted)",
                }}
              >
                {t("没有匹配的历史记录。")}
              </div>
            ) : (
              library.history
                .filter(
                  (h) =>
                    !librarySearch.trim() ||
                    `${h.method} ${h.url} ${h.name}`
                      .toLowerCase()
                      .includes(librarySearch.trim().toLowerCase())
                )
                .map((h) => (
                  <button
                    key={h.id}
                    type="button"
                    onClick={() => {
                      if (h.snapshot) {
                        onOpenRequestInTab({
                          ...h.snapshot,
                          id: `req-${Date.now()}`,
                        });
                      }
                    }}
                    style={{
                      padding: 5,
                      borderRadius: 4,
                      border: "none",
                      background: "transparent",
                      color: "var(--fs-ink)",
                      textAlign: "left",
                      cursor: "pointer",
                    }}
                  >
                    <div
                      style={{
                        fontSize: 11.5,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      <span
                        className="fs-mono"
                        style={{ color: "var(--fs-accent)", marginRight: 5 }}
                      >
                        {h.method}
                      </span>
                      {h.name}
                    </div>
                    <div style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                      {h.status} · {h.elapsedMs} ms
                    </div>
                  </button>
                ))
            )}
          </div>
        </div>
      )}

      {/* Saved Request Right-Click Context Menu (`APILibraryViews.swift:184-187`) */}
      {reqCtxMenu && (
        <WorkbenchFloatingContextMenu
          x={reqCtxMenu.x}
          y={reqCtxMenu.y}
          onClose={() => onSetReqCtxMenu(null)}
        >
          <button
            className="fs-ctx-item"
            onClick={() => {
              onOpenRequestInTab(reqCtxMenu.req);
              onSetReqCtxMenu(null);
            }}
          >
            {t("打开请求")}
          </button>
          <button
            className="fs-ctx-item danger"
            onClick={() => {
              onConfirmRemoval({ kind: "request", req: reqCtxMenu.req });
              onSetReqCtxMenu(null);
            }}
          >
            {t("删除已保存请求…")}
          </button>
        </WorkbenchFloatingContextMenu>
      )}
    </>
  );
};
