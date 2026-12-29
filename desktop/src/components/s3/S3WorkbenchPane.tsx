import React, { useCallback, useEffect, useMemo, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import {
  FilePlus2,
  HardDrive,
  Loader2,
  Pin,
  RefreshCw,
  Server,
  Trash2,
  Upload,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiRequestModel,
  ConnectionProfile,
  S3BucketItem,
  S3ObjectItem,
  S3ObjectPreviewResult,
  WorkspaceTab,
} from "../../types";
import { createEmptyApiRequest } from "../api/apiModels";
import { WorkbenchConfirmAlert } from "../common/WorkbenchControls";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import { S3ObjectTable } from "./S3ObjectTable";
import {
  S3NewTextObjectModal,
  S3ObjectPreviewDrawer,
  S3SftpDirectTransferModal,
} from "./S3TransferAndPreviewModals";

export const S3WorkbenchPane: React.FC<{
  profile: ConnectionProfile;
  activeSshTabs?: WorkspaceTab[];
  onOpenApiRequest?: (req: ApiRequestModel) => void;
  onToast: (msg: string) => void;
}> = ({ profile, activeSshTabs = [], onOpenApiRequest, onToast }) => {
  const { t } = useI18n();
  const [buckets, setBuckets] = useState<S3BucketItem[]>(
    profile.database ? [{ name: profile.database }] : []
  );
  const [activeBucket, setActiveBucket] = useState<string>(
    profile.database || ""
  );
  const [prefix, setPrefix] = useState<string>("");
  const [objects, setObjects] = useState<S3ObjectItem[]>([]);
  const [nextContinuationToken, setNextContinuationToken] = useState<
    string | null
  >(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const [selectedKeys, setSelectedKeys] = useState<Set<string>>(new Set());
  const [preview, setPreview] = useState<S3ObjectPreviewResult | null>(null);
  const [loading, setLoading] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const [sftpModalOpen, setSftpModalOpen] = useState(false);
  const [newTextModalOpen, setNewTextModalOpen] = useState(false);
  const [confirmDeleteOpen, setConfirmDeleteOpen] = useState(false);

  const loadBuckets = useCallback(async () => {
    setErr(null);
    try {
      const list = await Backend.s3ListBuckets({ profileId: profile.id });
      if (list.length > 0) {
        setBuckets(list);
        if (!activeBucket || !list.some((b) => b.name === activeBucket)) {
          setActiveBucket(list[0].name);
        }
      }
    } catch (e) {
      setErr(String(e));
    }
  }, [profile.id, activeBucket]);

  const loadObjects = useCallback(async () => {
    if (!activeBucket) return;
    setLoading(true);
    setErr(null);
    try {
      const res = await Backend.s3ListObjects({
        profileId: profile.id,
        bucket: activeBucket,
        prefix,
      });
      setObjects(res.items || []);
      setNextContinuationToken(res.nextContinuationToken ?? null);
      setSelectedKeys(new Set());
    } catch (e) {
      setErr(String(e));
    } finally {
      setLoading(false);
    }
  }, [profile.id, activeBucket, prefix]);

  const loadMoreObjects = useCallback(async () => {
    if (!activeBucket || !nextContinuationToken || loadingMore) return;
    setLoadingMore(true);
    setErr(null);
    try {
      const res = await Backend.s3ListObjects({
        profileId: profile.id,
        bucket: activeBucket,
        prefix,
        continuationToken: nextContinuationToken,
      });
      setObjects((prev) => {
        const seen = new Set(prev.map((o) => o.key));
        const nextItems = (res.items || []).filter((o) => !seen.has(o.key));
        return [...prev, ...nextItems];
      });
      setNextContinuationToken(res.nextContinuationToken ?? null);
    } catch (e) {
      setErr(String(e));
    } finally {
      setLoadingMore(false);
    }
  }, [profile.id, activeBucket, prefix, nextContinuationToken, loadingMore]);

  useEffect(() => {
    void loadBuckets();
  }, [profile.id]);

  useEffect(() => {
    void loadObjects();
  }, [loadObjects]);

  const breadcrumbs = useMemo(() => {
    const parts = prefix.split("/").filter(Boolean);
    const crumbs: Array<{ label: string; targetPrefix: string }> = [];
    let acc = "";
    for (const p of parts) {
      acc += `${p}/`;
      crumbs.push({ label: p, targetPrefix: acc });
    }
    return crumbs;
  }, [prefix]);

  const handleCopyPresignUrl = async (key: string) => {
    try {
      const url = await Backend.s3PresignUrl({
        profileId: profile.id,
        bucket: activeBucket,
        key,
        method: "GET",
        expiresSeconds: 3600,
      });
      await writeText(url);
      onToast(t("common.copied"));
    } catch (e) {
      setErr(String(e));
    }
  };

  const handlePresignToApi = async (key: string) => {
    try {
      const url = await Backend.s3PresignUrl({
        profileId: profile.id,
        bucket: activeBucket,
        key,
        method: "GET",
        expiresSeconds: 3600,
      });
      const req = {
        ...createEmptyApiRequest(`S3 · ${key.split("/").pop() || key}`),
        method: "GET",
        url,
      };
      if (onOpenApiRequest) {
        onOpenApiRequest(req);
      }
      onToast(t("s3.presignToApi"));
    } catch (e) {
      setErr(String(e));
    }
  };

  return (
    <div
      style={{
        flex: 1,
        minWidth: 0,
        minHeight: 0,
        display: "flex",
        background: "var(--fs-surface)",
      }}
      onDragOver={(e) => e.preventDefault()}
      onDrop={async (e) => {
        e.preventDefault();
        if (!activeBucket) return;
        for (const f of Array.from(e.dataTransfer.files || [])) {
          const anyF = f as File & { path?: string };
          if (anyF.path) {
            await Backend.s3PutObject({
              profileId: profile.id,
              bucket: activeBucket,
              key: `${prefix}${f.name}`,
              localPath: anyF.path,
            });
          }
        }
        void loadObjects();
      }}
    >
      {/* Left Buckets Sidebar */}
      <div
        style={{
          width: 195,
          borderRight: "1px solid var(--fs-track)",
          background: "var(--fs-listing)",
          display: "flex",
          flexDirection: "column",
        }}
      >
        <div
          style={{
            padding: "8px 10px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <strong style={{ fontSize: 11.5 }}>{t("s3.bucketsHeader")}</strong>
          <button
            type="button"
            className="fs-btn-icon sm"
            onClick={() => void loadBuckets()}
          >
            <RefreshCw size={11} />
          </button>
        </div>
        <div style={{ flex: 1, overflowY: "auto", padding: 6, display: "flex", flexDirection: "column", gap: 3 }}>
          {buckets.map((b) => (
            <button
              key={b.name}
              type="button"
              className={`fs-pill ${b.name === activeBucket ? "active" : ""}`}
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                justifyContent: "flex-start",
              }}
              onClick={() => {
                setActiveBucket(b.name);
                setPrefix("");
                setPreview(null);
              }}
            >
              <HardDrive size={12} />
              <span
                style={{
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {b.name}
              </span>
            </button>
          ))}
        </div>
      </div>

      {/* Center Object Browser */}
      <div style={{ flex: 1, minWidth: 0, minHeight: 0, display: "flex", flexDirection: "column" }}>
        <div
          style={{
            height: 38,
            minHeight: 38,
            padding: "0 10px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 6,
          }}
        >
          <button
            type="button"
            className="fs-pill"
            onClick={() => setPrefix("")}
          >
            {activeBucket || t("s3.rootPrefix")}
          </button>
          {breadcrumbs.map((bc) => (
            <React.Fragment key={bc.targetPrefix}>
              <span style={{ color: "var(--fs-muted)" }}>/</span>
              <button
                type="button"
                className="fs-pill"
                onClick={() => setPrefix(bc.targetPrefix)}
              >
                {bc.label}
              </button>
            </React.Fragment>
          ))}
          <div style={{ flex: 1 }} />
          <button
            type="button"
            className="fs-btn compact"
            disabled={!activeBucket}
            onClick={async () => {
              const picked = await openFileDialog({ multiple: true });
              const list = Array.isArray(picked)
                ? picked
                : typeof picked === "string"
                ? [picked]
                : [];
              for (const lp of list) {
                const base = lp.split(/[\\/]/).pop() || "upload.bin";
                await Backend.s3PutObject({
                  profileId: profile.id,
                  bucket: activeBucket,
                  key: `${prefix}${base}`,
                  localPath: lp,
                });
              }
              if (list.length > 0) void loadObjects();
            }}
          >
            <Upload size={11} />
            <span>{t("s3.uploadBtn")}</span>
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={!activeBucket}
            onClick={() => setNewTextModalOpen(true)}
          >
            <FilePlus2 size={11} />
            <span>{t("s3.newTextObjBtn")}</span>
          </button>
          <button
            type="button"
            className="fs-btn compact"
            disabled={!activeBucket}
            onClick={() => setSftpModalOpen(true)}
          >
            <Server size={11} />
            <span>{t("s3.importFromSftp")}</span>
          </button>
          {selectedKeys.size > 0 && (
            <button
              type="button"
              className="fs-btn fs-btn-danger compact"
              onClick={() => setConfirmDeleteOpen(true)}
            >
              <Trash2 size={11} />
              <span>{t("s3.deleteSelectedBtn", selectedKeys.size)}</span>
            </button>
          )}
          <button
            type="button"
            className="fs-btn compact"
            title={t("inc.pinToIncidentBtn")}
            onClick={() => {
              const summary = objects
                .slice(0, 15)
                .map((o) =>
                  o.isPrefix
                    ? `[DIR] ${o.key}`
                    : `${o.key} (${o.sizeBytes} B${
                        o.lastModified ? ` · ${o.lastModified}` : ""
                      })`
                )
                .join("\n");
              pinIncidentEvidence({
                kind: "s3",
                title: `S3 · s3://${activeBucket}/${prefix}`,
                sourceLabel: profile.name,
                content: preview
                  ? `Key: s3://${activeBucket}/${preview.key}\nContentType: ${preview.contentType} (${preview.sizeBytes} B)\n\n${
                      preview.text || summary
                    }`
                  : summary || `Bucket: s3://${activeBucket}/${prefix}`,
              });
              onToast(t("inc.pinnedToast"));
            }}
          >
            <Pin size={11} />
          </button>
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => void loadObjects()}
          >
            {loading ? <Loader2 size={11} className="fs-spin" /> : <RefreshCw size={11} />}
          </button>
        </div>

        {err && (
          <div style={{ padding: "5px 10px", color: "var(--fs-error)", fontSize: 11.5 }}>
            {err}
          </div>
        )}

        <div style={{ flex: 1, minHeight: 0, overflow: "auto" }}>
          <S3ObjectTable
            profileId={profile.id}
            activeBucket={activeBucket}
            objects={objects}
            selectedKeys={selectedKeys}
            onToggleKey={(key, on) =>
              setSelectedKeys((prev) => {
                const copy = new Set(prev);
                if (on) copy.add(key);
                else copy.delete(key);
                return copy;
              })
            }
            onEnterPrefix={setPrefix}
            onPreview={setPreview}
            onCopyPresignUrl={(key) => void handleCopyPresignUrl(key)}
            onPresignToApi={(key) => void handlePresignToApi(key)}
            onToast={onToast}
          />
          {nextContinuationToken && (
            <div
              style={{
                padding: "10px 12px",
                display: "flex",
                justifyContent: "center",
                borderTop: "1px solid var(--fs-track)",
              }}
            >
              <button
                type="button"
                className="fs-btn compact"
                disabled={loadingMore}
                onClick={() => void loadMoreObjects()}
              >
                {loadingMore && <Loader2 size={11} className="fs-spin" />}
                <span>
                  {t("redis.loadMoreAppend")} ({objects.length}+)
                </span>
              </button>
            </div>
          )}
        </div>
      </div>

      <S3ObjectPreviewDrawer
        preview={preview}
        onCopyPresignUrl={(key) => void handleCopyPresignUrl(key)}
        onPresignToApi={(key) => void handlePresignToApi(key)}
        onClose={() => setPreview(null)}
      />

      <S3SftpDirectTransferModal
        open={sftpModalOpen}
        s3ProfileId={profile.id}
        bucket={activeBucket}
        currentPrefix={prefix}
        activeSshTabs={activeSshTabs}
        onClose={() => setSftpModalOpen(false)}
        onTransferred={() => void loadObjects()}
        onToast={onToast}
      />

      <S3NewTextObjectModal
        open={newTextModalOpen}
        s3ProfileId={profile.id}
        bucket={activeBucket}
        currentPrefix={prefix}
        onClose={() => setNewTextModalOpen(false)}
        onCreated={() => void loadObjects()}
      />

      {confirmDeleteOpen && (
        <WorkbenchConfirmAlert
          title={t("s3.deleteConfirmTitle", selectedKeys.size)}
          message={Array.from(selectedKeys).slice(0, 5).join(", ")}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setConfirmDeleteOpen(false)}
          onConfirm={async () => {
            setConfirmDeleteOpen(false);
            await Backend.s3DeleteObjects({
              profileId: profile.id,
              bucket: activeBucket,
              keys: Array.from(selectedKeys),
            });
            void loadObjects();
          }}
        />
      )}
    </div>
  );
};
