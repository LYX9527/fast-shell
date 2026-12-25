import React from "react";
import { Copy, Trash2 } from "lucide-react";
import { ConnectionEnvTierRow } from "./ConnectionEnvTierRow";
import type { ConnectionFormSharedProps } from "./connectionFormTypes";

export const ConnectionModalFooter: React.FC<{
  shared: ConnectionFormSharedProps;
  t: (key: string, ...args: Array<string | number>) => string;
  testAction?: {
    disabled?: boolean;
    onTest: () => void;
  };
}> = ({ shared, t, testAction }) => {
  const {
    initial,
    draft,
    setOpt,
    busy,
    hasSavedSecret,
    onCopySavedSecret,
    onRequestRemoveSavedSecret,
    onClose,
    onSubmit,
  } = shared;

  const canHaveSavedSecret =
    Boolean(initial) &&
    hasSavedSecret &&
    draft.kind !== "serial" &&
    !(draft.kind === "database" && draft.engine === "sqlite");

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 8,
        paddingTop: 2,
      }}
    >
      <ConnectionEnvTierRow draft={draft} setOpt={setOpt} disabled={busy} />

      {canHaveSavedSecret && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            flexWrap: "wrap",
          }}
        >
          <button
            type="button"
            className="fs-btn compact"
            disabled={busy}
            onClick={() => void onCopySavedSecret()}
          >
            <Copy size={11} />
            <span>{t("复制已保存密码")}</span>
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-danger compact"
            disabled={busy}
            onClick={onRequestRemoveSavedSecret}
          >
            <Trash2 size={11} />
            <span>{t("移除已保存密码…")}</span>
          </button>
        </div>
      )}

      <div
        style={{
          display: "flex",
          justifyContent: "flex-end",
          alignItems: "center",
          gap: 8,
          flexWrap: "wrap",
        }}
      >
        {testAction && (
          <button
            type="button"
            className="fs-btn"
            disabled={busy || Boolean(testAction.disabled)}
            onClick={testAction.onTest}
          >
            {t("测试连接")}
          </button>
        )}
        <div style={{ flex: 1 }} />
        <button
          type="button"
          className="fs-btn"
          disabled={busy}
          onClick={onClose}
        >
          {t("common.cancel")}
        </button>
        {!initial && (
          <button
            type="button"
            className="fs-btn"
            disabled={busy}
            onClick={() => void onSubmit(true)}
          >
            {t("保存并连接")}
          </button>
        )}
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          disabled={busy}
          onClick={() => void onSubmit(false)}
        >
          {t("common.save")}
        </button>
      </div>
    </div>
  );
};
