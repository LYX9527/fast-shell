import React, { useCallback, useEffect, useState } from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import {
  ArrowUpCircle,
  CheckCircle2,
  ChevronLeft,
  ChevronRight,
  Download,
  ExternalLink,
  Monitor,
  Package,
  RefreshCw,
  Save,
  ShieldCheck,
  Tag,
} from "lucide-react";
import { Backend, isTauriRuntime, onBackendEvent } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  AppUpdateProgressPayload,
  SoftwareUpdateStatus,
  WorkbenchSettings,
} from "../../../types";
import { WorkbenchSwitch } from "../WorkbenchControls";
import { RELEASE_HISTORY_META } from "./preferencesData";

function formatMegabytes(bytes: number): string {
  return (Math.max(0, bytes) / (1024 * 1024)).toFixed(1);
}

export const SoftwareUpdateSettingsSection: React.FC<{
  draft: WorkbenchSettings;
  setDraft: React.Dispatch<React.SetStateAction<WorkbenchSettings>>;
  onChange: (next: WorkbenchSettings) => void;
  onSave: (next: WorkbenchSettings, apiKey?: string) => Promise<void>;
}> = ({ draft, setDraft, onChange, onSave }) => {
  const { t, platform } = useI18n();
  const [status, setStatus] = useState<SoftwareUpdateStatus>({
    currentVersion: RELEASE_HISTORY_META.currentVersion,
    latestVersion: RELEASE_HISTORY_META.currentVersion,
    updateAvailable: false,
    canInAppUpdate: false,
    installerAssetName: null,
    installerSizeBytes: null,
    page: 1,
    hasMore: false,
    releases: [],
  });
  const [checking, setChecking] = useState(false);
  const [updatingAction, setUpdatingAction] = useState<
    "install" | "save" | null
  >(null);
  const [progress, setProgress] = useState<AppUpdateProgressPayload | null>(
    null
  );
  const [checkedAt, setCheckedAt] = useState<string>("—");
  const [err, setErr] = useState<string | null>(null);
  const [successMsg, setSuccessMsg] = useState<string | null>(null);
  const [expandedTag, setExpandedTag] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    let unlisten: (() => void) | null = null;
    void onBackendEvent<AppUpdateProgressPayload>(
      "app-update-progress",
      (payload) => {
        if (active) {
          setProgress(payload);
        }
      }
    ).then((fn) => {
      if (active) {
        unlisten = fn;
      } else {
        fn();
      }
    });
    return () => {
      active = false;
      if (unlisten) unlisten();
    };
  }, []);

  const checkUpdates = useCallback(async (page = 1) => {
    if (!isTauriRuntime()) return;
    setChecking(true);
    setErr(null);
    try {
      const res = await Backend.checkSoftwareUpdates(page);
      setStatus(res);
      setCheckedAt(new Date().toISOString().slice(0, 16).replace("T", " "));
      if (page === 1 && res.releases[0]) {
        setExpandedTag((prev) => prev ?? res.releases[0].tagName);
      }
    } catch (e) {
      setErr(String(e));
    } finally {
      setChecking(false);
    }
  }, []);

  useEffect(() => {
    if (draft.autoUpdateCheck !== false) {
      void checkUpdates(1);
    }
  }, []);

  const latestRelease = status.releases[0];
  const downloadUrl =
    latestRelease?.htmlUrl || RELEASE_HISTORY_META.releasesUrl;
  const busy = checking || updatingAction !== null;

  const openExternal = (url: string) => {
    if (isTauriRuntime()) {
      void Backend.openSystemTarget(url);
    } else {
      window.open(url, "_blank");
    }
  };

  const handleDownloadAndInstall = async () => {
    if (!isTauriRuntime()) return;
    setUpdatingAction("install");
    setErr(null);
    setSuccessMsg(null);
    setProgress({
      phase: "manifest",
      downloadedBytes: 0,
      totalBytes: status.installerSizeBytes ?? 0,
      percent: 0,
      version: status.latestVersion,
    });
    try {
      const installerPath = await Backend.downloadAndInstallAppUpdate();
      setSuccessMsg(
        platform === "windows"
          ? t("update.installLaunchedWin")
          : t("update.installLaunchedMac", installerPath)
      );
    } catch (e) {
      setErr(String(e));
      setProgress(null);
    } finally {
      setUpdatingAction(null);
    }
  };

  const handleSaveInstallerAs = async () => {
    if (!isTauriRuntime()) return;
    setErr(null);
    setSuccessMsg(null);
    const defaultName =
      status.installerAssetName ||
      (platform === "macos"
        ? `FastShell-${status.latestVersion}-macos.dmg`
        : `FastShell_${status.latestVersion}_x64-setup.exe`);
    const ext = defaultName.endsWith(".dmg") ? "dmg" : "exe";
    try {
      const dest = await saveFileDialog({
        defaultPath: defaultName,
        filters: [{ name: "FastShell Installer", extensions: [ext] }],
      });
      if (!dest || typeof dest !== "string") return;
      setUpdatingAction("save");
      setProgress({
        phase: "manifest",
        downloadedBytes: 0,
        totalBytes: status.installerSizeBytes ?? 0,
        percent: 0,
        version: status.latestVersion,
      });
      const savedPath = await Backend.saveAppUpdateInstaller(dest);
      setSuccessMsg(t("update.installerSaved", savedPath));
    } catch (e) {
      setErr(String(e));
      setProgress(null);
    } finally {
      setUpdatingAction(null);
    }
  };

  const phaseLabel = progress
    ? progress.phase === "manifest"
      ? t("update.phaseManifest")
      : progress.phase === "verifying"
      ? t("update.phaseVerifying")
      : progress.phase === "installing"
      ? t("update.phaseInstalling")
      : t("update.phaseDownloading", progress.version || status.latestVersion)
    : "";

  const totalBytes =
    progress?.totalBytes || status.installerSizeBytes || 0;
  const downloadedBytes = progress?.downloadedBytes || 0;
  const pct = Math.min(100, Math.max(0, progress?.percent ?? 0));

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 15 }}>
      <div
        style={{
          borderRadius: 8,
          border: "1px solid var(--fs-track)",
          background: "var(--fs-listing)",
          overflow: "hidden",
        }}
      >
        <div style={{ display: "flex" }}>
          <div
            style={{
              flex: 1,
              padding: 13,
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                color: "var(--fs-muted)",
                fontWeight: 600,
              }}
            >
              <Monitor size={13} color="var(--fs-accent)" />
              <span>{t("本机运行版本")}</span>
            </div>
            <div className="fs-mono" style={{ fontSize: 24, fontWeight: 600 }}>
              v{status.currentVersion}
            </div>
          </div>

          <div style={{ width: 1, background: "var(--fs-track)" }} />

          <div
            style={{
              flex: 1,
              padding: 13,
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                color: "var(--fs-muted)",
                fontWeight: 600,
              }}
            >
              <Package size={13} color="var(--fs-accent)" />
              <span>{t("线上最新版本")}</span>
            </div>
            <div className="fs-mono" style={{ fontSize: 24, fontWeight: 600 }}>
              {checking ? t("正在检查…") : `v${status.latestVersion}`}
            </div>
          </div>
        </div>

        <div className="fs-rule" />

        <div
          style={{
            padding: 12,
            background: "var(--fs-surface)",
            display: "flex",
            flexDirection: "column",
            gap: 9,
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
              gap: 10,
              flexWrap: "wrap",
            }}
          >
            <div style={{ display: "flex", flexDirection: "column", gap: 3 }}>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 7,
                  color: status.updateAvailable
                    ? "var(--fs-accent)"
                    : "var(--fs-good)",
                  fontWeight: 600,
                }}
              >
                {status.updateAvailable ? (
                  <>
                    <ArrowUpCircle size={15} />
                    <span>{`${t("发现新版本")} v${status.latestVersion}`}</span>
                  </>
                ) : (
                  <>
                    <CheckCircle2 size={15} />
                    <span>{t("已是最新版本")}</span>
                  </>
                )}
              </div>
              {status.updateAvailable &&
                status.canInAppUpdate &&
                status.installerAssetName && (
                  <div
                    style={{
                      fontSize: 11,
                      color: "var(--fs-muted)",
                      display: "flex",
                      alignItems: "center",
                      gap: 5,
                    }}
                  >
                    <ShieldCheck size={12} color="var(--fs-good)" />
                    <span>
                      {t("update.assetInfo", status.installerAssetName)}
                      {status.installerSizeBytes
                        ? ` (${formatMegabytes(status.installerSizeBytes)} MB)`
                        : ""}
                    </span>
                  </div>
                )}
            </div>

            <div style={{ display: "flex", gap: 7, flexWrap: "wrap" }}>
              {status.updateAvailable && status.canInAppUpdate ? (
                <>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary"
                    disabled={busy}
                    onClick={() => void handleDownloadAndInstall()}
                  >
                    <Download size={12} />
                    <span>{t("update.downloadAndInstall")}</span>
                  </button>
                  <button
                    type="button"
                    className="fs-btn"
                    disabled={busy}
                    onClick={() => void handleSaveInstallerAs()}
                  >
                    <Save size={12} />
                    <span>{t("update.saveInstallerAs")}</span>
                  </button>
                  <button
                    type="button"
                    className="fs-btn"
                    disabled={busy}
                    onClick={() => void checkUpdates(1)}
                  >
                    <RefreshCw size={12} />
                    <span>{t("检查更新")}</span>
                  </button>
                  <button
                    type="button"
                    className="fs-btn"
                    onClick={() => openExternal(downloadUrl)}
                  >
                    <ExternalLink size={12} />
                    <span>{t("查看 GitHub 发布")}</span>
                  </button>
                </>
              ) : (
                <>
                  <button
                    type="button"
                    className="fs-btn"
                    disabled={busy}
                    onClick={() => void checkUpdates(1)}
                  >
                    <RefreshCw size={12} />
                    <span>{t("检查更新")}</span>
                  </button>
                  <button
                    type="button"
                    className={`fs-btn ${
                      status.updateAvailable ? "fs-btn-primary" : ""
                    }`}
                    onClick={() => openExternal(downloadUrl)}
                  >
                    <ExternalLink size={12} />
                    <span>
                      {status.updateAvailable
                        ? t("前往下载")
                        : t("查看 GitHub 发布")}
                    </span>
                  </button>
                </>
              )}
            </div>
          </div>

          {updatingAction !== null && progress && (
            <div
              style={{
                display: "flex",
                flexDirection: "column",
                gap: 6,
                paddingTop: 4,
              }}
            >
              <div
                style={{
                  display: "flex",
                  justifyContent: "space-between",
                  alignItems: "center",
                  fontSize: 11,
                }}
              >
                <span style={{ color: "var(--fs-accent)", fontWeight: 500 }}>
                  {phaseLabel}
                </span>
                <span className="fs-mono" style={{ color: "var(--fs-muted)" }}>
                  {totalBytes > 0
                    ? `${formatMegabytes(downloadedBytes)} MB / ${formatMegabytes(
                        totalBytes
                      )} MB (${Math.round(pct)}%)`
                    : `${formatMegabytes(downloadedBytes)} MB`}
                </span>
              </div>
              <div
                style={{
                  width: "100%",
                  height: 6,
                  borderRadius: 999,
                  background: "var(--fs-track)",
                  overflow: "hidden",
                }}
              >
                <div
                  style={{
                    width: `${pct.toFixed(1)}%`,
                    height: "100%",
                    borderRadius: 999,
                    background: "var(--fs-accent)",
                    transition: "width 120ms linear",
                  }}
                />
              </div>
            </div>
          )}
        </div>
      </div>

      {checking && <div className="fs-activity-line" />}
      {err && (
        <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>{err}</div>
      )}
      {successMsg && (
        <div style={{ fontSize: 11, color: "var(--fs-good)" }}>
          {successMsg}
        </div>
      )}

      <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
        <WorkbenchSwitch
          checked={Boolean(draft.autoUpdateCheck ?? true)}
          onChange={(autoUpdateCheck) => {
            const next = { ...draft, autoUpdateCheck };
            setDraft(next);
            onChange(next);
            void onSave(next);
          }}
          label={t("自动检查更新")}
        />
        <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          {t("发现新版本时仅提醒，不会自动下载或覆盖安装。")}
        </div>
      </div>

      <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
        <div
          style={{
            display: "flex",
            justifyContent: "space-between",
            alignItems: "center",
          }}
        >
          <span style={{ fontSize: 13, fontWeight: 600 }}>
            {t("发布记录")} ({t("第")} {status.page} {t("页")})
          </span>
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {`${t("上次检查")}：${checkedAt}`}
            </span>
            <button
              type="button"
              className="fs-btn-icon sm"
              disabled={checking || status.page <= 1}
              title={t("上一页")}
              onClick={() => void checkUpdates(Math.max(1, status.page - 1))}
            >
              <ChevronLeft size={13} />
            </button>
            <button
              type="button"
              className="fs-btn-icon sm"
              disabled={checking || !status.hasMore}
              title={t("下一页")}
              onClick={() => void checkUpdates(status.page + 1)}
            >
              <ChevronRight size={13} />
            </button>
          </div>
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
          {status.releases.length === 0 ? (
            <div
              style={{
                padding: 10,
                borderRadius: 6,
                border: "1px solid var(--fs-track)",
                background: "var(--fs-listing)",
                fontSize: 11,
                color: "var(--fs-muted)",
              }}
            >
              {t("点击「检查更新」从 GitHub Releases 获取版本与更新日志。")}
            </div>
          ) : (
            status.releases.map((rel) => {
              const isCurrent = rel.version === status.currentVersion;
              const isExpanded = expandedTag === rel.tagName;
              return (
                <div
                  key={rel.tagName}
                  style={{
                    borderRadius: 6,
                    border: "1px solid var(--fs-track)",
                    background: "var(--fs-listing)",
                    overflow: "hidden",
                  }}
                >
                  <div
                    style={{
                      padding: "8px 11px",
                      display: "flex",
                      alignItems: "center",
                      gap: 9,
                      cursor: "pointer",
                    }}
                    onClick={() =>
                      setExpandedTag(isExpanded ? null : rel.tagName)
                    }
                  >
                    <Tag size={12} color="var(--fs-accent)" />
                    <div style={{ flex: 1, minWidth: 0 }}>
                      <div
                        style={{
                          display: "flex",
                          alignItems: "center",
                          gap: 6,
                          flexWrap: "wrap",
                        }}
                      >
                        <span
                          className="fs-mono"
                          style={{ fontSize: 12, fontWeight: 600 }}
                        >
                          {rel.tagName || `v${rel.version}`}
                        </span>
                        {rel.name && rel.name !== rel.tagName && (
                          <span style={{ fontSize: 11.5 }}>{rel.name}</span>
                        )}
                        {isCurrent && (
                          <span className="fs-badge fs-badge-good">
                            {t("本机版本")}
                          </span>
                        )}
                        {rel.prerelease && (
                          <span className="fs-badge fs-badge-selected">
                            Pre-release
                          </span>
                        )}
                      </div>
                      {rel.publishedAt && (
                        <div
                          style={{
                            fontSize: 10.5,
                            color: "var(--fs-muted)",
                            marginTop: 2,
                          }}
                        >
                          {rel.publishedAt.slice(0, 10)}
                        </div>
                      )}
                    </div>
                    <button
                      type="button"
                      className="fs-btn compact"
                      onClick={(e) => {
                        e.stopPropagation();
                        openExternal(rel.htmlUrl);
                      }}
                    >
                      <ExternalLink size={11} />
                      <span>{t("前往下载")}</span>
                    </button>
                  </div>

                  {isExpanded && rel.body && (
                    <pre
                      style={{
                        margin: 0,
                        padding: "8px 12px 10px",
                        borderTop: "1px solid var(--fs-track)",
                        background: "var(--fs-surface)",
                        fontSize: 11,
                        whiteSpace: "pre-wrap",
                        wordBreak: "break-word",
                        maxHeight: 150,
                        overflowY: "auto",
                        userSelect: "text",
                        fontFamily: "inherit",
                      }}
                    >
                      {rel.body}
                    </pre>
                  )}
                </div>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
};
