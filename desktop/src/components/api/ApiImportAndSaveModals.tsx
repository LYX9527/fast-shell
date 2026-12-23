import React from "react";
import { readText } from "@tauri-apps/plugin-clipboard-manager";
import { AlertCircle } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiCollectionModel,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import {
  ApiSheetFrame,
  flattenCollectionChoices,
  type PastePreviewModel,
  type PasteSheetState,
  type SaveModalState,
} from "./apiModels";

export const ApiImportAndSaveModals: React.FC<{
  request: ApiRequestModel;
  library: ApiLibraryState;
  pasteSheet: PasteSheetState | null;
  setPasteSheet: React.Dispatch<React.SetStateAction<PasteSheetState | null>>;
  saveModal: SaveModalState | null;
  setSaveModal: React.Dispatch<React.SetStateAction<SaveModalState | null>>;
  onParsePasteInput: (rawText: string, fromFile?: boolean) => Promise<void>;
  onAcceptPastePreview: (preview: PastePreviewModel) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onUpdateLibrary: (next: ApiLibraryState) => void;
  onToast: (msg: string) => void;
}> = ({
  request,
  library,
  pasteSheet,
  setPasteSheet,
  saveModal,
  setSaveModal,
  onParsePasteInput,
  onAcceptPastePreview,
  onUpdateRequest,
  onUpdateLibrary,
  onToast,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* 1. Paste Import Sheet (`APIPasteSheet` — 530px, `APILibraryViews.swift:223-325`) */}
      {pasteSheet && (
        <ApiSheetFrame
          title={t("导入 API 请求")}
          note={
            pasteSheet.fromFile
              ? t("请核对集合预览。确认后保存到本机，不会发送任何请求。")
              : t(
                  "在浏览器网络面板复制为 cURL，或粘贴 Postman Collection v2.1 JSON。导入不会执行命令或发送请求。"
                )
          }
          width={530}
          onClose={() => setPasteSheet(null)}
          actions={
            <>
              <button className="fs-btn" onClick={() => setPasteSheet(null)}>
                {t("common.cancel")}
              </button>
              {pasteSheet.preview ? (
                <>
                  {!pasteSheet.fromFile && (
                    <button
                      className="fs-btn"
                      onClick={() =>
                        setPasteSheet({
                          ...pasteSheet,
                          preview: null,
                          failure: null,
                          text: "",
                        })
                      }
                    >
                      {t("重新粘贴")}
                    </button>
                  )}
                  <button
                    className="fs-btn fs-btn-primary"
                    onClick={() => onAcceptPastePreview(pasteSheet.preview!)}
                  >
                    {pasteSheet.preview.isCollection
                      ? t("导入集合")
                      : t("打开请求")}
                  </button>
                </>
              ) : (
                <>
                  <button
                    className="fs-btn"
                    disabled={!pasteSheet.text.trim()}
                    onClick={() =>
                      void onParsePasteInput(
                        pasteSheet.text,
                        pasteSheet.fromFile
                      )
                    }
                  >
                    {t("解析输入")}
                  </button>
                  <button
                    className="fs-btn fs-btn-primary"
                    onClick={async () => {
                      let clip = "";
                      try {
                        clip = (await readText()) || "";
                      } catch {
                        clip = "";
                      }
                      if (!clip.trim()) {
                        setPasteSheet({
                          ...pasteSheet,
                          failure: t("剪贴板中没有文本。"),
                        });
                        return;
                      }
                      await onParsePasteInput(clip, false);
                    }}
                  >
                    {t("从剪贴板解析")}
                  </button>
                </>
              )}
            </>
          }
        >
          {pasteSheet.preview ? (
            <>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  justifyContent: "space-between",
                }}
              >
                <strong>{pasteSheet.preview.collectionName}</strong>
                <span style={{ color: "var(--fs-muted)", fontSize: 11.5 }}>
                  {pasteSheet.preview.requests.length} {t("个请求")}
                </span>
              </div>

              {pasteSheet.preview.isCollection &&
                pasteSheet.preview.requests.length > 0 && (
                  <div
                    style={{
                      display: "flex",
                      alignItems: "flex-start",
                      gap: 6,
                      fontSize: 11,
                      color: "var(--fs-warning)",
                    }}
                  >
                    <AlertCircle
                      size={13}
                      style={{ flexShrink: 0, marginTop: 1 }}
                    />
                    <span>
                      {t(
                        "受支持的请求头、参数和正文会保留原值。导入后将在本机保存，其中可能含有凭据。"
                      )}
                    </span>
                  </div>
                )}

              {pasteSheet.preview.isCurl &&
                pasteSheet.preview.requests[0] &&
                pasteSheet.preview.requests[0].headers.length > 0 && (
                  <>
                    <WorkbenchCheckbox
                      checked={pasteSheet.revealHeaders}
                      onChange={(revealHeaders) =>
                        setPasteSheet({ ...pasteSheet, revealHeaders })
                      }
                      label={t(
                        "显示 %@ 条请求头的原始值",
                        pasteSheet.preview.requests[0].headers.length
                      )}
                    />
                    <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t(
                        "请求头已保留在草稿中，其中可能包含凭据。请在发送或复制前检查。"
                      )}
                    </div>
                  </>
                )}

              <div
                style={{
                  height: 163,
                  overflowY: "auto",
                  padding: 8,
                  borderRadius: 5,
                  border: "1px solid var(--fs-track)",
                  background: "var(--fs-listing)",
                  display: "flex",
                  flexDirection: "column",
                  gap: 6,
                }}
              >
                {pasteSheet.preview.requests.slice(0, 12).map((r) => (
                  <div
                    key={r.id}
                    style={{ display: "flex", alignItems: "center", gap: 7 }}
                  >
                    <span
                      className="fs-mono"
                      style={{ color: "var(--fs-accent)", fontWeight: 600 }}
                    >
                      {r.method}
                    </span>
                    <span
                      className="fs-mono"
                      style={{
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {r.url}
                    </span>
                  </div>
                ))}
                {pasteSheet.preview.isCurl &&
                  pasteSheet.preview.requests[0]?.headers.map((hdr) => (
                    <div
                      key={hdr.id}
                      style={{ display: "flex", gap: 6, fontSize: 11.5 }}
                    >
                      <strong>{hdr.key}</strong>
                      {pasteSheet.revealHeaders && (
                        <span
                          className="fs-mono"
                          style={{ color: "var(--fs-muted)" }}
                        >
                          {hdr.value}
                        </span>
                      )}
                    </div>
                  ))}
              </div>
            </>
          ) : (
            <textarea
              autoFocus
              className="fs-textarea fs-mono"
              style={{ height: 165 }}
              placeholder={t("粘贴命令或集合 JSON")}
              value={pasteSheet.text}
              onChange={(e) =>
                setPasteSheet({ ...pasteSheet, text: e.target.value })
              }
            />
          )}
          {pasteSheet.failure && (
            <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
              {pasteSheet.failure}
            </div>
          )}
        </ApiSheetFrame>
      )}

      {/* 2. Save Request Sheet (`APISaveSheet` — 440px, `APILibraryViews.swift:328-379`) */}
      {saveModal && (
        <ApiSheetFrame
          title={t("保存请求")}
          note={t("wb.saveApiNoteWin")}
          width={440}
          onClose={() => setSaveModal(null)}
          actions={
            <>
              <button className="fs-btn" onClick={() => setSaveModal(null)}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={() => {
                  const finalName = saveModal.name.trim() || t("未命名请求");
                  const savedReq: ApiRequestModel = {
                    ...request,
                    name: finalName,
                    environmentId: saveModal.environmentId || null,
                  };
                  onUpdateRequest(savedReq);

                  const upsertInCols = (
                    cols: ApiCollectionModel[]
                  ): ApiCollectionModel[] =>
                    cols.map((c) => {
                      const filtered = c.requests.filter(
                        (r) => r.id !== savedReq.id
                      );
                      return {
                        ...c,
                        requests:
                          c.id === saveModal.collectionId
                            ? [...filtered, savedReq]
                            : filtered,
                        folders: upsertInCols(c.folders),
                      };
                    });

                  onUpdateLibrary({
                    ...library,
                    collections: upsertInCols(library.collections),
                  });
                  setSaveModal(null);
                  onToast(t("已保存 API 请求"));
                }}
              >
                {t("common.save")}
              </button>
            </>
          }
        >
          <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("请求名称")}
          </div>
          <input
            autoFocus
            className="fs-input"
            placeholder={t("未命名请求")}
            value={saveModal.name}
            onChange={(e) =>
              setSaveModal({ ...saveModal, name: e.target.value })
            }
          />
          <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("保存位置")}
          </div>
          <WorkbenchDropdown
            ariaLabel={t("保存位置")}
            value={saveModal.collectionId}
            onChange={(collectionId) =>
              setSaveModal({ ...saveModal, collectionId })
            }
            choices={flattenCollectionChoices(library.collections)}
          />
          <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("请求环境")}
          </div>
          <WorkbenchDropdown
            ariaLabel={t("请求环境")}
            value={saveModal.environmentId}
            onChange={(environmentId) =>
              setSaveModal({ ...saveModal, environmentId })
            }
            choices={[
              { value: "", label: t("无环境") },
              ...library.environments.map((env) => ({
                value: env.id,
                label: env.name,
              })),
            ]}
          />
        </ApiSheetFrame>
      )}
    </>
  );
};
