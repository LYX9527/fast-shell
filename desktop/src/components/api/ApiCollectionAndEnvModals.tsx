import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiAuthKind,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiLibraryState,
  ApiRequestModel,
} from "../../types";
import {
  WorkbenchCheckbox,
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
} from "../WorkbenchChrome";
import {
  ApiSheetFrame,
  type CollectionModalState,
  type ConfirmRemovalState,
  type CredentialModalState,
} from "./apiModels";

export const ApiCollectionAndEnvModals: React.FC<{
  request: ApiRequestModel;
  library: ApiLibraryState;
  collectionModal: CollectionModalState | null;
  setCollectionModal: React.Dispatch<
    React.SetStateAction<CollectionModalState | null>
  >;
  credentialModal: CredentialModalState | null;
  setCredentialModal: React.Dispatch<
    React.SetStateAction<CredentialModalState | null>
  >;
  envModal: boolean;
  setEnvModal: React.Dispatch<React.SetStateAction<boolean>>;
  envSelectedId: string;
  setEnvSelectedId: React.Dispatch<React.SetStateAction<string>>;
  envDraft: ApiEnvironmentModel;
  setEnvDraft: React.Dispatch<React.SetStateAction<ApiEnvironmentModel>>;
  envPendingSecrets: Record<string, string>;
  setEnvPendingSecrets: React.Dispatch<
    React.SetStateAction<Record<string, string>>
  >;
  envFailure: string | null;
  setEnvFailure: React.Dispatch<React.SetStateAction<string | null>>;
  confirmRemoval: ConfirmRemovalState | null;
  setConfirmRemoval: React.Dispatch<
    React.SetStateAction<ConfirmRemovalState | null>
  >;
  onUpdateRequest: (next: ApiRequestModel) => void;
  onUpdateLibrary: (next: ApiLibraryState) => void;
  onToast: (msg: string) => void;
}> = ({
  request,
  library,
  collectionModal,
  setCollectionModal,
  credentialModal,
  setCredentialModal,
  envModal,
  setEnvModal,
  envSelectedId,
  setEnvSelectedId,
  envDraft,
  setEnvDraft,
  envPendingSecrets,
  setEnvPendingSecrets,
  envFailure,
  setEnvFailure,
  confirmRemoval,
  setConfirmRemoval,
  onUpdateRequest,
  onUpdateLibrary,
  onToast,
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* 3. Create / Edit Collection Sheet (`APICollectionSheet` — 455px, `APILibraryViews.swift:382-418`) */}
      {collectionModal && (
        <ApiSheetFrame
          title={
            collectionModal.existing ? t("集合与文件夹") : t("新建 API 集合")
          }
          note={t("请求选择继承时，使用所在集合或文件夹的默认认证。")}
          width={455}
          onClose={() => setCollectionModal(null)}
          actions={
            <>
              <button
                className="fs-btn"
                onClick={() => setCollectionModal(null)}
              >
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                disabled={!collectionModal.name.trim()}
                onClick={() => {
                  const sub: ApiCollectionModel[] =
                    collectionModal.subfolder.trim()
                      ? [
                          {
                            id: `col-${Date.now()}-sub`,
                            name: collectionModal.subfolder.trim(),
                            auth: {
                              kind: "inherit",
                              username: "",
                              key: "",
                              inQuery: false,
                            },
                            requests: [],
                            folders: [],
                          },
                        ]
                      : [];
                  if (collectionModal.existing) {
                    const targetId = collectionModal.existing.id;
                    const patchCols = (
                      list: ApiCollectionModel[]
                    ): ApiCollectionModel[] =>
                      list.map((c) =>
                        c.id === targetId
                          ? {
                              ...c,
                              name: collectionModal.name.trim(),
                              auth: collectionModal.auth,
                              folders: [...c.folders, ...sub],
                            }
                          : { ...c, folders: patchCols(c.folders) }
                      );
                    onUpdateLibrary({
                      ...library,
                      collections: patchCols(library.collections),
                    });
                  } else {
                    onUpdateLibrary({
                      ...library,
                      collections: [
                        ...library.collections,
                        {
                          id: `col-${Date.now()}`,
                          name: collectionModal.name.trim(),
                          auth: collectionModal.auth,
                          requests: [],
                          folders: sub,
                        },
                      ],
                    });
                  }
                  setCollectionModal(null);
                }}
              >
                {t("common.save")}
              </button>
            </>
          }
        >
          <input
            autoFocus
            className="fs-input"
            placeholder={t("例如 订单服务")}
            value={collectionModal.name}
            onChange={(e) =>
              setCollectionModal({
                ...collectionModal,
                name: e.target.value,
              })
            }
          />
          <input
            className="fs-input"
            placeholder={t("可选，例如 订单查询")}
            value={collectionModal.subfolder}
            onChange={(e) =>
              setCollectionModal({
                ...collectionModal,
                subfolder: e.target.value,
              })
            }
          />
          <WorkbenchDropdown
            ariaLabel={t("默认认证")}
            value={collectionModal.auth.kind}
            onChange={(kind) =>
              setCollectionModal({
                ...collectionModal,
                auth: {
                  ...collectionModal.auth,
                  kind: kind as ApiAuthKind,
                },
              })
            }
            choices={[
              { value: "none", label: t("无认证") },
              { value: "bearer", label: "Bearer Token" },
              { value: "basic", label: "Basic Auth" },
              { value: "apiKey", label: "API Key" },
            ]}
          />
          {collectionModal.auth.kind === "basic" && (
            <input
              className="fs-input"
              placeholder={t("Basic 用户名")}
              value={collectionModal.auth.username}
              onChange={(e) =>
                setCollectionModal({
                  ...collectionModal,
                  auth: {
                    ...collectionModal.auth,
                    username: e.target.value,
                  },
                })
              }
            />
          )}
          {collectionModal.auth.kind === "apiKey" && (
            <>
              <input
                className="fs-input"
                placeholder={t("如 X-API-Key")}
                value={collectionModal.auth.key}
                onChange={(e) =>
                  setCollectionModal({
                    ...collectionModal,
                    auth: { ...collectionModal.auth, key: e.target.value },
                  })
                }
              />
              <WorkbenchDropdown
                ariaLabel={t("API Key 位置")}
                value={collectionModal.auth.inQuery ? "query" : "header"}
                onChange={(loc) =>
                  setCollectionModal({
                    ...collectionModal,
                    auth: {
                      ...collectionModal.auth,
                      inQuery: loc === "query",
                    },
                  })
                }
                choices={[
                  { value: "header", label: t("请求头") },
                  { value: "query", label: t("查询参数") },
                ]}
              />
            </>
          )}
          {(collectionModal.auth.kind === "basic" ||
            collectionModal.auth.kind === "bearer" ||
            collectionModal.auth.kind === "apiKey") && (
            <div>
              <button
                className="fs-btn compact"
                onClick={() =>
                  setCredentialModal({
                    target: "collection",
                    secretId: collectionModal.auth.secretId || null,
                    value: "",
                    copied: false,
                    failure: null,
                  })
                }
              >
                {t("管理凭据…")}
              </button>
            </div>
          )}
        </ApiSheetFrame>
      )}

      {/* 4. Credential Vault Sheet (`APICredentialSheet` — 430px, `APILibraryViews.swift:421-450`) */}
      {credentialModal && (
        <ApiSheetFrame
          title={t("API 凭据")}
          note={t("保存在系统加密凭据库中，不随集合或请求历史明文导出。")}
          width={430}
          onClose={() => setCredentialModal(null)}
          actions={
            <>
              {credentialModal.secretId && (
                <button
                  className="fs-btn compact"
                  onClick={async () => {
                    try {
                      const sec = await Backend.getApiSecret(
                        credentialModal.secretId!
                      );
                      if (!sec) {
                        setCredentialModal({
                          ...credentialModal,
                          failure: t("此凭据不在系统凭据库中。"),
                        });
                        return;
                      }
                      await writeText(sec);
                      setCredentialModal({
                        ...credentialModal,
                        copied: true,
                        failure: null,
                      });
                    } catch (e) {
                      setCredentialModal({
                        ...credentialModal,
                        failure: String(e),
                      });
                    }
                  }}
                >
                  {t("复制已保存凭据")}
                </button>
              )}
              <button
                className="fs-btn"
                onClick={() => setCredentialModal(null)}
              >
                {t("common.close")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                disabled={!credentialModal.value}
                onClick={async () => {
                  const id =
                    credentialModal.secretId || `apisec-${Date.now()}`;
                  await Backend.setApiSecret(id, credentialModal.value);
                  if (credentialModal.target === "collection") {
                    setCollectionModal((prev) =>
                      prev
                        ? { ...prev, auth: { ...prev.auth, secretId: id } }
                        : null
                    );
                  } else {
                    onUpdateRequest({
                      ...request,
                      auth: { ...request.auth, secretId: id },
                    });
                  }
                  setCredentialModal(null);
                  onToast(t("已保存凭据"));
                }}
              >
                {t("common.save")}
              </button>
            </>
          }
        >
          <input
            autoFocus
            type="password"
            className="fs-input"
            placeholder={t("输入新凭据")}
            value={credentialModal.value}
            onChange={(e) =>
              setCredentialModal({
                ...credentialModal,
                value: e.target.value,
                copied: false,
              })
            }
          />
          {credentialModal.failure && (
            <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
              {credentialModal.failure}
            </div>
          )}
          {credentialModal.copied && (
            <div style={{ fontSize: 11.5, color: "var(--fs-good)" }}>
              {t("已复制到剪贴板。")}
            </div>
          )}
        </ApiSheetFrame>
      )}

      {/* 5. API Environments Sheet (`APIEnvironmentSheet` — 545px, `APILibraryViews.swift:453-504`) */}
      {envModal && (
        <ApiSheetFrame
          title={t("API 环境")}
          note={t(
            "用 {{变量}} 引用值。勾选密钥后，值只写入系统凭据库；留空保留已有密钥。"
          )}
          width={545}
          onClose={() => setEnvModal(false)}
          actions={
            <>
              <button className="fs-btn" onClick={() => setEnvModal(false)}>
                {t("common.close")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                disabled={!envDraft.name.trim()}
                onClick={async () => {
                  const activeNames = envDraft.variables
                    .filter((v) => v.enabled && v.key.trim())
                    .map((v) => v.key.trim());
                  const unique = new Set(activeNames);
                  if (
                    unique.size !== activeNames.length ||
                    !activeNames.every((n) =>
                      /^[A-Za-z_][A-Za-z0-9_.-]{0,63}$/.test(n)
                    )
                  ) {
                    setEnvFailure(
                      t(
                        "请填写不重复的变量名（字母或下划线开头，最多 64 字符）。"
                      )
                    );
                    return;
                  }
                  for (const item of envDraft.variables) {
                    if (item.secret && envPendingSecrets[item.id]) {
                      await Backend.setApiSecret(
                        item.id,
                        envPendingSecrets[item.id]
                      );
                    }
                  }
                  const cleaned: ApiEnvironmentModel = {
                    ...envDraft,
                    name: envDraft.name.trim().slice(0, 100),
                    variables: envDraft.variables.map((v) =>
                      v.secret ? { ...v, value: "" } : v
                    ),
                  };
                  const others = library.environments.filter(
                    (e) => e.id !== cleaned.id
                  );
                  onUpdateLibrary({
                    ...library,
                    environments: [...others, cleaned],
                  });
                  onUpdateRequest({ ...request, environmentId: cleaned.id });
                  setEnvModal(false);
                }}
              >
                {t("保存并选择")}
              </button>
            </>
          }
        >
          <WorkbenchDropdown
            ariaLabel={t("编辑环境")}
            value={envSelectedId}
            onChange={(id) => {
              setEnvSelectedId(id);
              const found = library.environments.find((e) => e.id === id);
              setEnvDraft(
                found
                  ? {
                      ...found,
                      variables: found.variables.map((v) => ({ ...v })),
                    }
                  : {
                      id: `env-${Date.now()}`,
                      name: "",
                      variables: [],
                    }
              );
              setEnvPendingSecrets({});
              setEnvFailure(null);
            }}
            choices={[
              { value: "", label: t("新建环境") },
              ...library.environments.map((e) => ({
                value: e.id,
                label: e.name,
              })),
            ]}
          />
          <input
            className="fs-input"
            placeholder={t("例如 本机")}
            value={envDraft.name}
            onChange={(e) => setEnvDraft({ ...envDraft, name: e.target.value })}
          />
          <div
            style={{
              height: 180,
              overflowY: "auto",
              display: "flex",
              flexDirection: "column",
              gap: 5,
              padding: "2px 0",
            }}
          >
            {envDraft.variables.map((v, idx) => (
              <div
                key={v.id}
                style={{ display: "flex", alignItems: "center", gap: 6 }}
              >
                <WorkbenchCheckbox
                  checked={v.enabled}
                  onChange={(enabled) => {
                    const next = [...envDraft.variables];
                    next[idx] = { ...v, enabled };
                    setEnvDraft({ ...envDraft, variables: next });
                  }}
                />
                <input
                  className="fs-input fs-mono"
                  style={{ flex: 1 }}
                  placeholder="base_url"
                  value={v.key}
                  onChange={(e) => {
                    const next = [...envDraft.variables];
                    next[idx] = { ...v, key: e.target.value };
                    setEnvDraft({ ...envDraft, variables: next });
                  }}
                />
                {v.secret ? (
                  <input
                    type="password"
                    className="fs-input fs-mono"
                    style={{ flex: 1 }}
                    placeholder={t("留空不更换")}
                    value={envPendingSecrets[v.id] || ""}
                    onChange={(e) =>
                      setEnvPendingSecrets({
                        ...envPendingSecrets,
                        [v.id]: e.target.value,
                      })
                    }
                  />
                ) : (
                  <input
                    className="fs-input fs-mono"
                    style={{ flex: 1 }}
                    placeholder={t("变量值")}
                    value={v.value}
                    onChange={(e) => {
                      const next = [...envDraft.variables];
                      next[idx] = { ...v, value: e.target.value };
                      setEnvDraft({ ...envDraft, variables: next });
                    }}
                  />
                )}
                <WorkbenchCheckbox
                  checked={v.secret}
                  onChange={(secret) => {
                    if (secret && v.value) {
                      setEnvPendingSecrets({
                        ...envPendingSecrets,
                        [v.id]: v.value,
                      });
                    }
                    const next = [...envDraft.variables];
                    next[idx] = { ...v, secret, value: secret ? "" : v.value };
                    setEnvDraft({ ...envDraft, variables: next });
                  }}
                  label={t("密钥")}
                />
                <button
                  className="fs-btn-icon sm"
                  title={t("移除变量")}
                  onClick={() =>
                    setEnvDraft({
                      ...envDraft,
                      variables: envDraft.variables.filter(
                        (x) => x.id !== v.id
                      ),
                    })
                  }
                >
                  <X size={12} />
                </button>
              </div>
            ))}
          </div>
          <div>
            <button
              className="fs-btn compact"
              disabled={envDraft.variables.length >= 100}
              onClick={() =>
                setEnvDraft({
                  ...envDraft,
                  variables: [
                    ...envDraft.variables,
                    {
                      id: `v-${Date.now()}-${Math.floor(Math.random() * 1000)}`,
                      enabled: true,
                      key: "",
                      value: "",
                      secret: false,
                    },
                  ],
                })
              }
            >
              {t("添加变量")}
            </button>
          </div>
          {envFailure && (
            <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
              {envFailure}
            </div>
          )}
        </ApiSheetFrame>
      )}

      {/* Confirm Removal Alerts */}
      {confirmRemoval && (
        <WorkbenchConfirmAlert
          title={
            confirmRemoval.kind === "clearHistory"
              ? t("清空本地 API 历史？")
              : confirmRemoval.kind === "request"
              ? t("确定删除此已保存请求？")
              : `${t("common.delete")}「${confirmRemoval.col.name}」${t("整组？")}`
          }
          message={
            confirmRemoval.kind === "group"
              ? t(
                  "将删除此组内的所有已保存请求和子文件夹。已打开的标签和 API 历史不会被清除。"
                )
              : undefined
          }
          confirmLabel={
            confirmRemoval.kind === "clearHistory"
              ? t("清空")
              : t("common.delete")
          }
          danger
          onCancel={() => setConfirmRemoval(null)}
          onConfirm={() => {
            if (confirmRemoval.kind === "clearHistory") {
              onUpdateLibrary({ ...library, history: [] });
            } else if (confirmRemoval.kind === "request") {
              const rid = confirmRemoval.req.id;
              const pruneReq = (
                cols: ApiCollectionModel[]
              ): ApiCollectionModel[] =>
                cols.map((c) => ({
                  ...c,
                  requests: c.requests.filter((r) => r.id !== rid),
                  folders: pruneReq(c.folders),
                }));
              onUpdateLibrary({
                ...library,
                collections: pruneReq(library.collections),
              });
            } else {
              const cid = confirmRemoval.col.id;
              const pruneCol = (
                cols: ApiCollectionModel[]
              ): ApiCollectionModel[] =>
                cols
                  .filter((c) => c.id !== cid)
                  .map((c) => ({ ...c, folders: pruneCol(c.folders) }));
              onUpdateLibrary({
                ...library,
                collections: pruneCol(library.collections),
              });
            }
            setConfirmRemoval(null);
          }}
        />
      )}
    </>
  );
};
