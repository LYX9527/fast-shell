import React, { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import { ChevronLeft, Cloud, Database, Folder, Loader2, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  FileSqlTableMeta,
  S3BucketItem,
  S3ObjectItem,
} from "../../types";
import { WorkbenchDropdown } from "../common/WorkbenchControls";
import {
  callFederatedSqlOp,
  DEFAULT_FEDERATED_SESSION_ID,
  isS3KeyFederatedQueryable,
} from "./federatedSqlBus";

export const FileSqlS3PullModal: React.FC<{
  open: boolean;
  sessionId?: string;
  s3Profiles: ConnectionProfile[];
  onMounted: (meta: FileSqlTableMeta) => void;
  onError: (msg: string) => void;
  onClose: () => void;
}> = ({
  open,
  sessionId = DEFAULT_FEDERATED_SESSION_ID,
  s3Profiles,
  onMounted,
  onError,
  onClose,
}) => {
  const { t } = useI18n();
  const [resolvedProfiles, setResolvedProfiles] =
    useState<ConnectionProfile[]>(s3Profiles);
  const [profileId, setProfileId] = useState<string>(s3Profiles[0]?.id || "");
  const [buckets, setBuckets] = useState<S3BucketItem[]>([]);
  const [bucket, setBucket] = useState<string>("");
  const [prefix, setPrefix] = useState<string>("");
  const [items, setItems] = useState<S3ObjectItem[]>([]);
  const [busy, setBusy] = useState(false);
  const [localErr, setLocalErr] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    if (s3Profiles.length > 0) {
      setResolvedProfiles(s3Profiles);
      if (!profileId) setProfileId(s3Profiles[0].id);
      return;
    }
    void Backend.bootstrap()
      .then((boot) => {
        const list = (boot.profiles || []).filter((p) => p.kind === "s3");
        setResolvedProfiles(list);
        if (list.length > 0 && !profileId) {
          setProfileId(list[0].id);
        }
      })
      .catch(() => {});
  }, [open, profileId, s3Profiles]);

  useEffect(() => {
    if (!open || !profileId) return;
    let cancelled = false;
    setBusy(true);
    setLocalErr(null);
    setBuckets([]);
    setItems([]);
    setPrefix("");
    void Backend.s3ListBuckets({ profileId })
      .then((list) => {
        if (cancelled) return;
        setBuckets(list);
        const prof = resolvedProfiles.find((p) => p.id === profileId);
        const initial =
          (prof?.database && list.some((b) => b.name === prof.database)
            ? prof.database
            : list[0]?.name) ||
          prof?.database ||
          "";
        setBucket(initial);
      })
      .catch((e) => {
        if (!cancelled) setLocalErr(String(e));
      })
      .finally(() => {
        if (!cancelled) setBusy(false);
      });
    return () => {
      cancelled = true;
    };
  }, [open, profileId, resolvedProfiles]);

  useEffect(() => {
    if (!open || !profileId || !bucket) return;
    let cancelled = false;
    setBusy(true);
    setLocalErr(null);
    void Backend.s3ListObjects({ profileId, bucket, prefix })
      .then((res) => {
        if (!cancelled) setItems(res.items || []);
      })
      .catch((e) => {
        if (!cancelled) setLocalErr(String(e));
      })
      .finally(() => {
        if (!cancelled) setBusy(false);
      });
    return () => {
      cancelled = true;
    };
  }, [open, profileId, bucket, prefix]);

  if (!open) return null;

  const goParentPrefix = () => {
    const parts = prefix.split("/").filter(Boolean);
    setPrefix(parts.length >= 2 ? `${parts.slice(0, -1).join("/")}/` : "");
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 640, maxHeight: 520, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
            <Cloud size={15} color="var(--fs-accent)" />
            <strong style={{ fontSize: 13.5 }}>
              {t("从 S3 / OSS 对象存储挂载至联邦 SQL (DuckDB)")}
            </strong>
          </div>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        {resolvedProfiles.length === 0 ? (
          <div style={{ fontSize: 12, color: "var(--fs-muted)", padding: "18px 0" }}>
            {t("尚未配置 S3 / 阿里云 OSS / 腾讯云 COS / MinIO 连接。请先在左侧连接栏添加对象存储连接。")}
          </div>
        ) : (
          <>
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <div style={{ width: 210 }}>
                <WorkbenchDropdown
                  value={profileId}
                  onChange={setProfileId}
                  choices={resolvedProfiles.map((p) => ({
                    value: p.id,
                    label: p.name,
                  }))}
                />
              </div>
              <div style={{ width: 190 }}>
                <WorkbenchDropdown
                  value={bucket}
                  onChange={(b) => {
                    setBucket(b);
                    setPrefix("");
                  }}
                  choices={
                    buckets.length > 0
                      ? buckets.map((b) => ({ value: b.name, label: b.name }))
                      : [{ value: "", label: "Bucket…" }]
                  }
                />
              </div>
              {prefix && (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={goParentPrefix}
                >
                  <ChevronLeft size={12} />
                  <span>{t("上级")}</span>
                </button>
              )}
              <span
                className="fs-mono"
                style={{
                  fontSize: 11,
                  color: "var(--fs-muted)",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                  flex: 1,
                }}
              >
                /{prefix}
              </span>
              {busy && <Loader2 size={13} className="fs-spin" />}
            </div>

            {localErr && (
              <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
                {localErr}
              </div>
            )}

            <div
              style={{
                flex: 1,
                minHeight: 240,
                maxHeight: 340,
                overflowY: "auto",
                border: "1px solid var(--fs-track)",
                borderRadius: 6,
                background: "var(--fs-listing)",
              }}
            >
              <table className="fs-grid-table">
                <thead>
                  <tr>
                    <th>Key / Folder</th>
                    <th style={{ width: 95 }}>Size</th>
                    <th style={{ width: 150, textAlign: "right" }}>Action</th>
                  </tr>
                </thead>
                <tbody>
                  {items.map((item) => {
                    const queryable =
                      !item.isPrefix && isS3KeyFederatedQueryable(item.key);
                    return (
                      <tr key={item.key}>
                        <td className="fs-mono">
                          {item.isPrefix ? (
                            <button
                              type="button"
                              className="fs-btn compact"
                              onClick={() => setPrefix(item.key)}
                            >
                              <Folder size={11} color="var(--fs-accent)" />
                              <span>{item.name || item.key}</span>
                            </button>
                          ) : (
                            <span>{item.name || item.key}</span>
                          )}
                        </td>
                        <td className="fs-mono">
                          {item.isPrefix ? "—" : `${item.sizeBytes} B`}
                        </td>
                        <td style={{ textAlign: "right" }}>
                          {!item.isPrefix && (
                            <button
                              type="button"
                              className={`fs-btn compact ${
                                queryable ? "fs-btn-primary" : ""
                              }`}
                              disabled={busy}
                              onClick={async () => {
                                setBusy(true);
                                setLocalErr(null);
                                try {
                                  const meta =
                                    await callFederatedSqlOp<FileSqlTableMeta>({
                                      op: "mountS3Object",
                                      sessionId,
                                      profileId,
                                      bucket,
                                      key: item.key,
                                    });
                                  onMounted(meta);
                                  onClose();
                                } catch (e) {
                                  setLocalErr(String(e));
                                  onError(String(e));
                                } finally {
                                  setBusy(false);
                                }
                              }}
                            >
                              <Database size={11} />
                              <span>{t("挂载至 DuckDB")}</span>
                            </button>
                          )}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>

            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button type="button" className="fs-btn" onClick={onClose}>
                {t("common.cancel")}
              </button>
            </div>
          </>
        )}
      </div>
    </div>,
    document.body
  );
};
