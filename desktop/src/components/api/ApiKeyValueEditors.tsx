import React from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { Check, KeyRound, Paperclip, Plus, Trash2, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiAuthKind,
  ApiCollectionModel,
  ApiFieldRow,
  ApiRequestModel,
  ConnectionProfile,
} from "../../types";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import {
  type ApiRequestSection,
  applyQueryRowsToUrl,
  resolveInheritedAuth,
} from "./apiModels";
import { ApiRulesAndBodyEditors } from "./ApiRulesAndBodyEditors";

const CELL_BORDER_STYLE: React.CSSProperties = {
  padding: "0 7px",
  borderLeft: "1px solid var(--fs-track)",
};

const CENTER_CELL_STYLE: React.CSSProperties = {
  display: "flex",
  alignItems: "center",
  justifyContent: "center",
};

const GRID_ROW_STYLE: React.CSSProperties = {
  display: "grid",
  gridTemplateColumns: "28px 1fr 1fr 1fr 28px",
  height: 28,
  alignItems: "center",
  borderBottom: "1px solid var(--fs-track)",
};

const CELL_INPUT_STYLE: React.CSSProperties = {
  border: "none",
  borderLeft: "1px solid var(--fs-track)",
  background: "transparent",
  color: "var(--fs-ink)",
  padding: "0 7px",
  height: "100%",
  outline: "none",
  fontSize: 12,
};

const MUTED_CELL_INPUT_STYLE: React.CSSProperties = {
  ...CELL_INPUT_STYLE,
  color: "var(--fs-muted)",
};

const BARE_FLEX_INPUT_STYLE: React.CSSProperties = {
  border: "none",
  background: "transparent",
  color: "var(--fs-ink)",
  flex: 1,
  minWidth: 0,
  outline: "none",
  fontSize: 12,
};

export const ApiFieldTable: React.FC<{
  title: string;
  rows: ApiFieldRow[];
  onChangeRows: (next: ApiFieldRow[]) => void;
  files?: boolean;
  autoRows?: [string, string][];
  showAutoHeaders?: boolean;
  onToggleAutoHeaders?: () => void;
}> = ({
  title,
  rows,
  onChangeRows,
  files = false,
  autoRows,
  showAutoHeaders = true,
  onToggleAutoHeaders,
}) => {
  const { t } = useI18n();

  const updateRow = (idx: number, patch: Partial<ApiFieldRow>) => {
    const copy = [...rows];
    copy[idx] = { ...copy[idx], ...patch };
    onChangeRows(copy);
  };

  const appendDraft = (patch: Partial<ApiFieldRow>) => {
    onChangeRows([
      ...rows,
      {
        id: `fld-${Date.now()}-${Math.random()}`,
        enabled: true,
        key: patch.key ?? "",
        value: patch.value ?? "",
        note: patch.note ?? "",
        filePath: patch.filePath,
      },
    ]);
  };

  const pickRowFile = async (idx: number) => {
    const chosen = await openFileDialog({ multiple: false });
    if (typeof chosen === "string" && chosen) {
      updateRow(idx, { filePath: chosen, enabled: true });
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
        }}
      >
        <strong style={{ fontSize: 12 }}>{title}</strong>
        {autoRows && autoRows.length > 0 && onToggleAutoHeaders && (
          <button className="fs-btn compact" onClick={onToggleAutoHeaders}>
            {showAutoHeaders
              ? t("隐藏自动请求头")
              : `${t("显示自动请求头")} (${autoRows.length})`}
          </button>
        )}
      </div>

      <div
        style={{
          border: "1px solid var(--fs-track)",
          borderRadius: 5,
          overflow: "hidden",
          background: "var(--fs-listing)",
        }}
      >
        <div
          style={{
            ...GRID_ROW_STYLE,
            background: "var(--fs-surface)",
            color: "var(--fs-muted)",
            fontSize: 11.5,
            fontWeight: 500,
          }}
        >
          <span />
          <span style={CELL_BORDER_STYLE}>{t("名称")}</span>
          <span style={CELL_BORDER_STYLE}>{t("值")}</span>
          <span style={CELL_BORDER_STYLE}>{t("说明")}</span>
          <span />
        </div>

        {autoRows &&
          showAutoHeaders &&
          autoRows.map(([ak, av]) => (
            <div
              key={ak}
              style={{
                ...GRID_ROW_STYLE,
                height: 27,
                color: "var(--fs-muted)",
                fontSize: 11.5,
              }}
            >
              <span style={CENTER_CELL_STYLE}>
                <Check size={11} />
              </span>
              <span className="fs-mono" style={CELL_BORDER_STYLE}>
                {ak}
              </span>
              <span
                style={{
                  ...CELL_BORDER_STYLE,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {av}
              </span>
              <span style={CELL_BORDER_STYLE}>{t("自动生成")}</span>
              <span />
            </div>
          ))}

        {rows.map((row, idx) => (
          <div key={row.id} style={GRID_ROW_STYLE}>
            <span style={CENTER_CELL_STYLE}>
              <WorkbenchCheckbox
                checked={row.enabled}
                onChange={(v) => updateRow(idx, { enabled: v })}
              />
            </span>
            <input
              style={CELL_INPUT_STYLE}
              placeholder={t("名称")}
              value={row.key}
              onChange={(e) => updateRow(idx, { key: e.target.value })}
            />
            {files ? (
              <div
                style={{
                  ...CELL_BORDER_STYLE,
                  height: "100%",
                  display: "flex",
                  alignItems: "center",
                  gap: 4,
                  minWidth: 0,
                }}
              >
                {row.filePath ? (
                  <>
                    <Paperclip
                      size={11}
                      color="var(--fs-accent)"
                      style={{ flexShrink: 0 }}
                    />
                    <span
                      className="fs-mono"
                      title={row.filePath}
                      style={{
                        flex: 1,
                        fontSize: 11.5,
                        color: "var(--fs-accent)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {row.filePath.split(/[\\/]/).pop()}
                    </span>
                    <button
                      type="button"
                      className="fs-btn-icon sm"
                      style={{ width: 18, height: 18 }}
                      title={t("移除文件")}
                      onClick={() => updateRow(idx, { filePath: undefined })}
                    >
                      <X size={11} />
                    </button>
                  </>
                ) : (
                  <>
                    <input
                      style={BARE_FLEX_INPUT_STYLE}
                      placeholder={t("值")}
                      value={row.value}
                      onChange={(e) => updateRow(idx, { value: e.target.value })}
                    />
                    <button
                      type="button"
                      className="fs-btn compact"
                      style={{ height: 21, padding: "0 6px", fontSize: 11 }}
                      onClick={() => void pickRowFile(idx)}
                    >
                      <Paperclip size={10} /> {t("选择文件…")}
                    </button>
                  </>
                )}
              </div>
            ) : (
              <input
                style={CELL_INPUT_STYLE}
                placeholder={t("值")}
                value={row.value}
                onChange={(e) => updateRow(idx, { value: e.target.value })}
              />
            )}
            <input
              style={MUTED_CELL_INPUT_STYLE}
              placeholder={t("说明")}
              value={row.note || ""}
              onChange={(e) => updateRow(idx, { note: e.target.value })}
            />
            <button
              className="fs-btn-icon sm"
              style={{ margin: "0 auto" }}
              onClick={() => onChangeRows(rows.filter((x) => x.id !== row.id))}
            >
              <Trash2 size={11} />
            </button>
          </div>
        ))}

        {/* Trailing '+' draft row */}
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "28px 1fr 1fr 1fr 28px",
            height: 28,
            alignItems: "center",
          }}
        >
          <span style={{ ...CENTER_CELL_STYLE, color: "var(--fs-muted)" }}>
            <Plus size={11} />
          </span>
          <input
            style={CELL_INPUT_STYLE}
            placeholder={t("名称")}
            value=""
            onChange={(e) => appendDraft({ key: e.target.value })}
          />
          <div
            style={{
              ...CELL_BORDER_STYLE,
              height: "100%",
              display: "flex",
              alignItems: "center",
              gap: 4,
            }}
          >
            <input
              style={BARE_FLEX_INPUT_STYLE}
              placeholder={t("值")}
              value=""
              onChange={(e) => appendDraft({ value: e.target.value })}
            />
            {files && (
              <button
                type="button"
                className="fs-btn compact"
                style={{ height: 21, padding: "0 6px", fontSize: 11 }}
                onClick={async () => {
                  const chosen = await openFileDialog({ multiple: false });
                  if (typeof chosen === "string" && chosen) {
                    const base = chosen.split(/[\\/]/).pop() || "file";
                    appendDraft({ key: base, filePath: chosen });
                  }
                }}
              >
                <Paperclip size={10} /> {t("选择文件…")}
              </button>
            )}
          </div>
          <input
            style={MUTED_CELL_INPUT_STYLE}
            placeholder={t("说明")}
            value=""
            onChange={(e) => appendDraft({ note: e.target.value })}
          />
          <span />
        </div>
      </div>
    </div>
  );
};

export const ApiRequestSectionEditors: React.FC<{
  section: ApiRequestSection;
  request: ApiRequestModel;
  collections: ApiCollectionModel[];
  sshProfiles?: ConnectionProfile[];
  allProfiles?: ConnectionProfile[];
  automaticHeaders: [string, string][];
  showAutoHeaders: boolean;
  onToggleAutoHeaders: () => void;
  bodyFormatErr: string | null;
  onSetBodyFormatErr: (err: string | null) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onOpenRequestCredential: () => void;
  onOpenOAuthModal: () => void;
  onToast?: (msg: string) => void;
}> = ({
  section,
  request,
  collections,
  sshProfiles,
  allProfiles,
  automaticHeaders,
  showAutoHeaders,
  onToggleAutoHeaders,
  bodyFormatErr,
  onSetBodyFormatErr,
  onUpdateRequest,
  onOpenRequestCredential,
  onOpenOAuthModal,
  onToast,
}) => {
  const { t } = useI18n();

  if (section === "query") {
    return (
      <ApiFieldTable
        title={t("查询参数")}
        rows={request.query}
        onChangeRows={(query) =>
          onUpdateRequest({
            ...request,
            query,
            url: applyQueryRowsToUrl(request.url, query),
          })
        }
      />
    );
  }

  if (section === "headers") {
    return (
      <ApiFieldTable
        title={t("请求头")}
        rows={request.headers}
        onChangeRows={(headers) => onUpdateRequest({ ...request, headers })}
        autoRows={automaticHeaders}
        showAutoHeaders={showAutoHeaders}
        onToggleAutoHeaders={onToggleAutoHeaders}
      />
    );
  }

  if (section === "auth") {
    const inherited =
      request.auth.kind === "inherit"
        ? resolveInheritedAuth(request.id, collections)
        : null;

    return (
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          gap: 8,
          maxWidth: 450,
        }}
      >
        <WorkbenchDropdown
          ariaLabel={t("认证")}
          value={request.auth.kind}
          onChange={(kind) =>
            onUpdateRequest({
              ...request,
              auth: { ...request.auth, kind: kind as ApiAuthKind },
            })
          }
          choices={[
            { value: "inherit", label: t("继承集合") },
            { value: "none", label: t("无认证") },
            { value: "bearer", label: "Bearer Token" },
            { value: "basic", label: "Basic Auth" },
            { value: "apiKey", label: "API Key" },
          ]}
        />

        {request.auth.kind === "inherit" && (
          <div
            style={{
              padding: "6px 8px",
              borderRadius: 4,
              background: "var(--fs-surface)",
              border: "1px solid var(--fs-track)",
              fontSize: 11.5,
              color: "var(--fs-muted)",
            }}
          >
            {inherited?.sourceName
              ? `${t("继承自集合")}「${inherited.sourceName}」(${
                  inherited.auth.kind === "none"
                    ? t("无认证")
                    : inherited.auth.kind
                })`
              : t("保存请求到集合后，将自动继承所在集合或文件夹的默认认证。")}
          </div>
        )}

        {request.auth.kind === "basic" && (
          <input
            className="fs-input"
            placeholder={t("Basic 用户名")}
            value={request.auth.username}
            onChange={(e) =>
              onUpdateRequest({
                ...request,
                auth: { ...request.auth, username: e.target.value },
              })
            }
          />
        )}

        {request.auth.kind === "apiKey" && (
          <div style={{ display: "flex", gap: 6 }}>
            <input
              className="fs-input"
              style={{ flex: 1 }}
              placeholder={t("如 X-API-Key")}
              value={request.auth.key}
              onChange={(e) =>
                onUpdateRequest({
                  ...request,
                  auth: { ...request.auth, key: e.target.value },
                })
              }
            />
            <WorkbenchDropdown
              ariaLabel={t("API Key 位置")}
              width={136}
              value={request.auth.inQuery ? "query" : "header"}
              onChange={(loc) =>
                onUpdateRequest({
                  ...request,
                  auth: { ...request.auth, inQuery: loc === "query" },
                })
              }
              choices={[
                { value: "header", label: t("请求头") },
                { value: "query", label: t("查询参数") },
              ]}
            />
          </div>
        )}

        <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
          {request.auth.kind !== "none" && request.auth.kind !== "inherit" && (
            <button className="fs-btn compact" onClick={onOpenRequestCredential}>
              {request.auth.secretId ? t("管理凭据…") : t("设置凭据…")}
            </button>
          )}
          <button className="fs-btn compact" onClick={onOpenOAuthModal}>
            <KeyRound size={11} /> OAuth 2.0 / PKCE…
          </button>
        </div>

        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t(
            "认证值仅保存在系统凭据库，不会以明文导出。OAuth 授权完成后作为 Bearer 使用。"
          )}
        </div>
      </div>
    );
  }

  return (
    <ApiRulesAndBodyEditors
      section={section}
      request={request}
      sshProfiles={sshProfiles}
      allProfiles={allProfiles}
      bodyFormatErr={bodyFormatErr}
      onSetBodyFormatErr={onSetBodyFormatErr}
      onUpdateRequest={onUpdateRequest}
      onToast={onToast}
      renderFormTable={(rows, files, onChangeRows) => (
        <ApiFieldTable
          title={t("表单字段")}
          files={files}
          rows={rows}
          onChangeRows={onChangeRows}
        />
      )}
    />
  );
};
