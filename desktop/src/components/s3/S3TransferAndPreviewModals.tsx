import React, { useState } from "react";
import { createPortal } from "react-dom";
import { ExternalLink, Link2, Loader2, Server, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { S3ObjectPreviewResult, WorkspaceTab } from "../../types";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import { WorkbenchDropdown } from "../common/WorkbenchControls";

export const S3ObjectPreviewDrawer: React.FC<{
  preview: S3ObjectPreviewResult | null;
  onCopyPresignUrl?: (key: string) => void;
  onPresignToApi: (key: string) => void;
  onClose: () => void;
}> = ({ preview, onCopyPresignUrl, onPresignToApi, onClose }) => {
  const { t } = useI18n();
  if (!preview) return null;

  return (
    <div
      style={{
        width: 390,
        borderLeft: "1px solid var(--fs-track)",
        background: "var(--fs-listing)",
        display: "flex",
        flexDirection: "column",
        minHeight: 0,
      }}
    >
      <div
        style={{
          padding: "8px 10px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          gap: 6,
        }}
      >
        <strong
          className="fs-mono"
          style={{
            fontSize: 12,
            overflow: "hidden",
            textOverflow: "ellipsis",
            whiteSpace: "nowrap",
          }}
        >
          {preview.key}
        </strong>
        <button type="button" className="fs-btn-icon sm" onClick={onClose}>
          <X size={13} />
        </button>
      </div>

      <div
        style={{
          padding: "6px 10px",
          borderBottom: "1px solid var(--fs-track)",
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          fontSize: 11,
          color: "var(--fs-muted)",
        }}
      >
        <span>
          {preview.contentType} · {preview.sizeBytes} B
        </span>
        <div style={{ display: "flex", gap: 4 }}>
          {onCopyPresignUrl && (
            <button
              type="button"
              className="fs-btn compact"
              title={t("复制预签名 URL")}
              onClick={() => onCopyPresignUrl(preview.key)}
            >
              <Link2 size={11} />
              <span>{t("复制 URL")}</span>
            </button>
          )}
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => onPresignToApi(preview.key)}
          >
            <ExternalLink size={11} />
            <span>{t("s3.presignToApi")}</span>
          </button>
        </div>
      </div>

      <div style={{ flex: 1, minHeight: 0, overflow: "auto", padding: 10 }}>
        {preview.kind === "image" && preview.base64 ? (
          <img
            src={`data:${preview.contentType || "image/png"};base64,${preview.base64}`}
            alt={preview.key}
            style={{ maxWidth: "100%", borderRadius: 6 }}
          />
        ) : preview.kind === "json" || preview.kind === "text" ? (
          <SyntaxCodeEditor
            readOnly
            language={preview.kind === "json" ? "json" : "plain"}
            minHeight={260}
            value={preview.text || ""}
          />
        ) : (
          <div style={{ color: "var(--fs-muted)", fontSize: 12 }}>
            Binary object ({preview.sizeBytes} B)
          </div>
        )}
      </div>
    </div>
  );
};

export const S3SftpDirectTransferModal: React.FC<{
  open: boolean;
  s3ProfileId: string;
  bucket: string;
  currentPrefix: string;
  activeSshTabs: WorkspaceTab[];
  onClose: () => void;
  onTransferred: () => void;
  onToast: (msg: string) => void;
}> = ({
  open,
  s3ProfileId,
  bucket,
  currentPrefix,
  activeSshTabs,
  onClose,
  onTransferred,
  onToast,
}) => {
  const { t } = useI18n();
  const [sshSessionId, setSshSessionId] = useState<string>(
    activeSshTabs[0]?.terminalSessionId
      ? String(activeSshTabs[0].terminalSessionId)
      : ""
  );
  const [remotePath, setRemotePath] = useState("");
  const [targetKey, setTargetKey] = useState(currentPrefix);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 480, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 14 }}>
            <Server size={13} style={{ marginRight: 6 }} />
            {t("s3.sftpTransferTitle")} → s3://{bucket}
          </strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <WorkbenchDropdown
          value={sshSessionId}
          onChange={setSshSessionId}
          choices={[
            { value: "", label: t("netdiag.selectSshSession") },
            ...activeSshTabs
              .filter((tb) => tb.terminalSessionId)
              .map((tb) => ({
                value: String(tb.terminalSessionId),
                label: `${tb.title} (#${tb.terminalSessionId})`,
              })),
          ]}
        />

        <input
          className="fs-input fs-mono"
          placeholder={t("s3.remotePathPlaceholder")}
          value={remotePath}
          onChange={(e) => {
            const val = e.target.value;
            setRemotePath(val);
            const base = val.split("/").pop() || "";
            if (base && (!targetKey || targetKey === currentPrefix)) {
              setTargetKey(`${currentPrefix}${base}`);
            }
          }}
        />

        <input
          className="fs-input fs-mono"
          placeholder={t("s3.targetKeyPlaceholder")}
          value={targetKey}
          onChange={(e) => setTargetKey(e.target.value)}
        />

        {err && <div style={{ color: "var(--fs-error)", fontSize: 11.5 }}>{err}</div>}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy || !sshSessionId || !remotePath.trim() || !targetKey.trim()}
            onClick={async () => {
              setBusy(true);
              setErr(null);
              try {
                await Backend.s3TransferFromSftp({
                  sshSessionId: Number(sshSessionId),
                  remotePath: remotePath.trim(),
                  s3ProfileId,
                  bucket,
                  key: targetKey.trim(),
                });
                onToast(`s3://${bucket}/${targetKey.trim()}`);
                onTransferred();
                onClose();
              } catch (e) {
                setErr(String(e));
              } finally {
                setBusy(false);
              }
            }}
          >
            {busy && <Loader2 size={12} className="fs-spin" />}
            <span>{t("s3.startTransferBtn")}</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const S3NewTextObjectModal: React.FC<{
  open: boolean;
  s3ProfileId: string;
  bucket: string;
  currentPrefix: string;
  onClose: () => void;
  onCreated: () => void;
}> = ({ open, s3ProfileId, bucket, currentPrefix, onClose, onCreated }) => {
  const { t } = useI18n();
  const [key, setKey] = useState(`${currentPrefix}config.json`);
  const [text, setText] = useState("{\n  \n}");
  const [busy, setBusy] = useState(false);

  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 540, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 14 }}>{t("s3.newTextObjBtn")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>
        <input
          className="fs-input fs-mono"
          value={key}
          onChange={(e) => setKey(e.target.value)}
        />
        <SyntaxCodeEditor
          language={key.endsWith(".json") ? "json" : "plain"}
          minHeight={200}
          maxHeight={300}
          value={text}
          onChange={setText}
        />
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={busy || !key.trim()}
            onClick={async () => {
              setBusy(true);
              try {
                await Backend.s3PutObject({
                  profileId: s3ProfileId,
                  bucket,
                  key: key.trim(),
                  inlineText: text,
                  contentType: key.endsWith(".json")
                    ? "application/json"
                    : "text/plain",
                });
                onCreated();
                onClose();
              } finally {
                setBusy(false);
              }
            }}
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
