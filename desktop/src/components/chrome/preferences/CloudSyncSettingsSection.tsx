import React, { useEffect, useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import {
  Cloud,
  CloudDownload,
  CloudUpload,
  FolderOpen,
  KeyRound,
  Lock,
  Save,
  ShieldCheck,
} from "lucide-react";
import { Backend, isTauriRuntime } from "../../../api";
import { useI18n } from "../../../i18n";
import type { E2eeSyncConfig, WorkbenchSettings } from "../../../types";
import { SshKeyVaultModal } from "../../terminal/SshKeyVaultModal";
import {
  cacheSessionSyncMasterPassword,
  type ExtendedE2eeSyncConfig,
  getCachedSessionSyncMasterPassword,
  LEGACY_SYNC_CONFIG_KV_KEY,
  loadStoredSyncConfig,
  SYNC_CONFIG_KV_KEY,
} from "../../workbench/useCloudAutoSync";
import {
  applyExtraWorkspaceStateJson,
  collectExtraWorkspaceStateJson,
} from "../EncryptedBackupPanel";
import {
  WorkbenchCheckbox,
  WorkbenchSegmented,
  WorkbenchSwitch,
} from "../WorkbenchControls";

const DEFAULT_SYNC_CONFIG: ExtendedE2eeSyncConfig = {
  provider: "folder",
  folderPath: "",
  endpoint: "",
  username: "",
  password: "",
  bucket: "",
  region: "auto",
  objectKey: "fastshell-sync.fsbackup",
  accessKey: "",
  secretKey: "",
  lastSyncedAt: 0,
  autoPullOnStartup: false,
  autoPushOnChange: false,
};

export const SecuritySshVaultSettingsSection: React.FC = () => {
  const { t } = useI18n();
  const [vaultOpen, setVaultOpen] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 12 }}>
      <div
        style={{
          padding: 14,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 9,
        }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
          <KeyRound size={15} color="var(--fs-accent)" />
          <strong style={{ fontSize: 13.5 }}>
            {t("sec.sshVaultCardTitle")}
          </strong>
        </div>
        <div
          style={{
            fontSize: 11.5,
            color: "var(--fs-muted)",
            lineHeight: 1.45,
          }}
        >
          {t("sec.sshVaultCardDesc")}
        </div>
        <div>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => setVaultOpen(true)}
          >
            <KeyRound size={12} />
            <span>{t("sshVault.openBtn")}</span>
          </button>
        </div>
        {notice && (
          <div style={{ fontSize: 11.5, color: "var(--fs-good)" }}>{notice}</div>
        )}
      </div>

      <SshKeyVaultModal
        open={vaultOpen}
        onClose={() => setVaultOpen(false)}
        onStatusMessage={(msg) => setNotice(msg)}
      />
    </div>
  );
};

export const CloudSyncSettingsSection: React.FC = () => {
  const { t, lang } = useI18n();
  const [cfg, setCfg] = useState<ExtendedE2eeSyncConfig>(DEFAULT_SYNC_CONFIG);
  const [webdavSecret, setWebdavSecret] = useState("");
  const [s3Secret, setS3Secret] = useState("");
  const [masterPw, setMasterPw] = useState(() =>
    getCachedSessionSyncMasterPassword()
  );
  const [rememberPw, setRememberPw] = useState(true);
  const [sessionUnlocked, setSessionUnlocked] = useState(() =>
    Boolean(getCachedSessionSyncMasterPassword())
  );
  const [busy, setBusy] = useState<"save" | "push" | "pull" | null>(null);
  const [feedback, setFeedback] = useState<{ ok: boolean; text: string } | null>(
    null
  );

  useEffect(() => {
    void (async () => {
      try {
        const loaded = await loadStoredSyncConfig();
        if (loaded) {
          setCfg((prev) => ({ ...prev, ...loaded }));
        }
        if (isTauriRuntime()) {
          const [savedMaster, savedWebdavPw, savedS3Sk, diskSettings] =
            await Promise.all([
              Backend.getApiSecret("e2ee_sync_master_pw").catch(() => null),
              Backend.getApiSecret("sync_webdav_password").catch(() => null),
              Backend.getApiSecret("sync_s3_secret_key").catch(() => null),
              Backend.reloadSettingsFromDisk().catch(() => null),
            ]);
          if (savedWebdavPw) setWebdavSecret(savedWebdavPw);
          if (savedS3Sk) setS3Secret(savedS3Sk);
          if (diskSettings) {
            const ds = diskSettings as WorkbenchSettings & {
              syncAutoPullOnStartup?: boolean;
              syncAutoPushOnChange?: boolean;
            };
            setCfg((prev) => ({
              ...prev,
              autoPullOnStartup:
                loaded?.autoPullOnStartup ??
                Boolean(ds.syncAutoPullOnStartup),
              autoPushOnChange:
                loaded?.autoPushOnChange ??
                Boolean(ds.syncAutoPushOnChange),
            }));
          }
          if (savedMaster) {
            setMasterPw(savedMaster);
            cacheSessionSyncMasterPassword(savedMaster);
            setSessionUnlocked(true);
          } else {
            const cached = getCachedSessionSyncMasterPassword();
            if (cached) {
              setMasterPw(cached);
              setSessionUnlocked(true);
            } else {
              setRememberPw(false);
            }
          }
        }
      } catch {
        // ignore initial load error
      }
    })();
  }, []);

  const persistConfig = async (nextCfg: ExtendedE2eeSyncConfig) => {
    // Store WebDAV password and S3 secretKey exclusively inside encrypted `SecretVault`,
    // NEVER writing plaintext secrets into `desktop_kv.sqlite3`!
    if (isTauriRuntime()) {
      await Promise.all([
        Backend.setApiSecret("sync_webdav_password", webdavSecret).catch(
          () => {}
        ),
        Backend.setApiSecret("sync_s3_secret_key", s3Secret).catch(() => {}),
        Backend.setApiSecret(
          "e2ee_sync_master_pw",
          rememberPw ? masterPw : ""
        ).catch(() => {}),
      ]);
      const diskSettings = await Backend.reloadSettingsFromDisk().catch(
        () => null
      );
      if (diskSettings) {
        await Backend.saveSettings({
          ...diskSettings,
          ...({
            syncAutoPullOnStartup: Boolean(nextCfg.autoPullOnStartup),
            syncAutoPushOnChange: Boolean(nextCfg.autoPushOnChange),
          } as Partial<WorkbenchSettings>),
        }).catch(() => {});
      }
    }

    const sanitizedForKv: ExtendedE2eeSyncConfig = {
      ...nextCfg,
      password: "",
      secretKey: "",
    };
    const jsonStr = JSON.stringify(sanitizedForKv);
    await Backend.kvSet(SYNC_CONFIG_KV_KEY, jsonStr);
    await Backend.kvSet(LEGACY_SYNC_CONFIG_KV_KEY, jsonStr);

    cacheSessionSyncMasterPassword(masterPw);
    setSessionUnlocked(Boolean(masterPw));
    window.dispatchEvent(new CustomEvent("fastshell:sync-config-updated"));
  };

  const buildRuntimeConfigForRpc = (
    base: ExtendedE2eeSyncConfig
  ): E2eeSyncConfig => ({
    ...base,
    password: "",
    secretKey: "",
  });

  const handleSaveConfig = async () => {
    setBusy("save");
    setFeedback(null);
    try {
      await persistConfig(cfg);
      setFeedback({ ok: true, text: t("common.saved") });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(null);
    }
  };

  const handlePush = async () => {
    if (!masterPw) return;
    setBusy("push");
    setFeedback(null);
    try {
      await persistConfig(cfg);
      const extraStateJson = await collectExtraWorkspaceStateJson();
      await Backend.syncE2eePush({
        config: buildRuntimeConfigForRpc(cfg),
        masterPassword: masterPw,
        extraStateJson,
      });
      const updated = { ...cfg, lastSyncedAt: Date.now() };
      setCfg(updated);
      await persistConfig(updated);
      setFeedback({ ok: true, text: t("sync.pushSuccess") });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(null);
    }
  };

  const handlePull = async () => {
    if (!masterPw) return;
    setBusy("pull");
    setFeedback(null);
    try {
      await persistConfig(cfg);
      const res = await Backend.syncE2eePull({
        config: buildRuntimeConfigForRpc(cfg),
        masterPassword: masterPw,
      });
      await applyExtraWorkspaceStateJson(res.extraStateJson);
      const updated = { ...cfg, lastSyncedAt: Date.now() };
      setCfg(updated);
      await persistConfig(updated);
      window.dispatchEvent(new CustomEvent("fastshell:profiles-mutated"));
      setFeedback({ ok: true, text: t("sync.pullSuccess") });
    } catch (e) {
      setFeedback({ ok: false, text: String(e) });
    } finally {
      setBusy(null);
    }
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 11 }}>
      <div style={{ display: "flex", alignItems: "flex-start", gap: 8 }}>
        <ShieldCheck
          size={16}
          color="var(--fs-good)"
          style={{ flexShrink: 0, marginTop: 1 }}
        />
        <span style={{ fontSize: 11.5, color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("sync.desc")}
        </span>
      </div>

      <WorkbenchSegmented
        value={cfg.provider}
        onChange={(provider) => setCfg({ ...cfg, provider })}
        options={[
          { value: "folder", label: t("sync.providerFolder") },
          { value: "webdav", label: t("sync.providerWebdav") },
          { value: "s3", label: t("sync.providerS3") },
        ]}
      />

      <div
        style={{
          padding: 12,
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "grid",
          gridTemplateColumns: "128px 1fr",
          alignItems: "center",
          gap: "8px 10px",
          fontSize: 12,
        }}
      >
        {cfg.provider === "folder" && (
          <>
            <span>{t("sync.folderPath")}</span>
            <div style={{ display: "flex", gap: 6 }}>
              <input
                className="fs-input fs-mono"
                style={{ flex: 1 }}
                placeholder="~/Library/Mobile Documents / OneDrive / Git"
                value={cfg.folderPath || ""}
                onChange={(e) => setCfg({ ...cfg, folderPath: e.target.value })}
              />
              <button
                type="button"
                className="fs-btn compact"
                onClick={async () => {
                  const dir = await openFileDialog({
                    directory: true,
                    multiple: false,
                  });
                  if (typeof dir === "string") {
                    setCfg({ ...cfg, folderPath: dir });
                  }
                }}
              >
                <FolderOpen size={12} />
                <span>{t("sync.pickFolder")}</span>
              </button>
            </div>
          </>
        )}

        {cfg.provider === "webdav" && (
          <>
            <span>{t("sync.endpoint")}</span>
            <input
              className="fs-input fs-mono"
              placeholder="https://dav.example.com/dav/"
              value={cfg.endpoint || ""}
              onChange={(e) => setCfg({ ...cfg, endpoint: e.target.value })}
            />
            <span>{t("用户名")}</span>
            <input
              className="fs-input fs-mono"
              value={cfg.username || ""}
              onChange={(e) => setCfg({ ...cfg, username: e.target.value })}
            />
            <span>{t("密码")}</span>
            <input
              type="password"
              className="fs-input"
              value={webdavSecret}
              onChange={(e) => setWebdavSecret(e.target.value)}
            />
            <span>{t("sync.objectKey")}</span>
            <input
              className="fs-input fs-mono"
              placeholder="fastshell-sync.fsbackup"
              value={cfg.objectKey || ""}
              onChange={(e) => setCfg({ ...cfg, objectKey: e.target.value })}
            />
          </>
        )}

        {cfg.provider === "s3" && (
          <>
            <span>{t("sync.endpoint")}</span>
            <input
              className="fs-input fs-mono"
              placeholder="https://<account>.r2.cloudflarestorage.com"
              value={cfg.endpoint || ""}
              onChange={(e) => setCfg({ ...cfg, endpoint: e.target.value })}
            />
            <span>{t("sync.bucket")}</span>
            <input
              className="fs-input fs-mono"
              placeholder="fastshell-vault"
              value={cfg.bucket || ""}
              onChange={(e) => setCfg({ ...cfg, bucket: e.target.value })}
            />
            <span>{t("sync.region")}</span>
            <input
              className="fs-input fs-mono"
              placeholder="auto / us-east-1 / ap-shanghai"
              value={cfg.region || ""}
              onChange={(e) => setCfg({ ...cfg, region: e.target.value })}
            />
            <span>{t("sync.objectKey")}</span>
            <input
              className="fs-input fs-mono"
              placeholder="fastshell-sync.fsbackup"
              value={cfg.objectKey || ""}
              onChange={(e) => setCfg({ ...cfg, objectKey: e.target.value })}
            />
            <span>{t("sync.accessKey")}</span>
            <input
              className="fs-input fs-mono"
              value={cfg.accessKey || ""}
              onChange={(e) => setCfg({ ...cfg, accessKey: e.target.value })}
            />
            <span>{t("sync.secretKey")}</span>
            <input
              type="password"
              className="fs-input"
              value={s3Secret}
              onChange={(e) => setS3Secret(e.target.value)}
            />
          </>
        )}

        <span>{t("sync.masterPw")}</span>
        <div className="fs-field-box">
          <Lock size={12} color="var(--fs-accent)" />
          <input
            type="password"
            placeholder="••••••••••••"
            value={masterPw}
            onChange={(e) => setMasterPw(e.target.value)}
          />
        </div>
      </div>

      <div
        style={{
          padding: "10px 12px",
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 8,
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
          }}
        >
          <WorkbenchCheckbox
            checked={rememberPw}
            onChange={setRememberPw}
            label={t("sync.rememberMasterPw")}
          />
          <span
            className={`fs-badge ${
              sessionUnlocked ? "fs-badge-good" : "fs-badge-selected"
            }`}
          >
            {sessionUnlocked
              ? lang === "en"
                ? "Session Auto-Sync Unlocked"
                : "当前会话自动同步已解锁"
              : lang === "en"
              ? "Session Locked (save master password to unlock)"
              : "会话未解锁（输入主密码并保存即可解锁）"}
          </span>
        </div>
        <WorkbenchSwitch
          checked={Boolean(cfg.autoPullOnStartup)}
          onChange={(next) => setCfg({ ...cfg, autoPullOnStartup: next })}
          label={
            lang === "en"
              ? "Auto-pull and merge cloud snapshot on startup"
              : "启动应用时自动从云端拉取并合并配置"
          }
        />
        <WorkbenchSwitch
          checked={Boolean(cfg.autoPushOnChange)}
          onChange={(next) => setCfg({ ...cfg, autoPushOnChange: next })}
          label={
            lang === "en"
              ? "Auto-push encrypted snapshot on configuration changes (15s debounce)"
              : "连接或配置变更后自动加密推送到云端（15 秒防抖）"
          }
        />
      </div>

      {busy && <div className="fs-activity-line" />}

      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 8,
          flexWrap: "wrap",
        }}
      >
        <button
          type="button"
          className="fs-btn"
          disabled={busy !== null}
          onClick={() => void handleSaveConfig()}
        >
          <Save size={12} />
          <span>{t("sync.saveConfig")}</span>
        </button>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          disabled={busy !== null || !masterPw}
          onClick={() => void handlePush()}
        >
          <CloudUpload size={12} />
          <span>{t("sync.pushBtn")}</span>
        </button>
        <button
          type="button"
          className="fs-btn"
          disabled={busy !== null || !masterPw}
          onClick={() => void handlePull()}
        >
          <CloudDownload size={12} />
          <span>{t("sync.pullBtn")}</span>
        </button>
        <div style={{ flex: 1 }} />
        <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
          <Cloud size={11} style={{ marginRight: 4, verticalAlign: "-1px" }} />
          {cfg.lastSyncedAt
            ? t("sync.lastSynced", new Date(cfg.lastSyncedAt).toLocaleString())
            : t("sync.neverSynced")}
        </span>
      </div>

      {feedback && (
        <div
          style={{
            fontSize: 11.5,
            color: feedback.ok ? "var(--fs-good)" : "var(--fs-error)",
          }}
        >
          {feedback.text}
        </div>
      )}
    </div>
  );
};
