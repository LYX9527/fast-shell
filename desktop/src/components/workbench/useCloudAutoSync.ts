import React, { useCallback, useEffect, useRef, useState } from "react";
import { AlertCircle, Cloud, CloudOff, RefreshCw } from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type { CloudSyncStatusInfo, E2eeSyncConfig } from "../../types";
import { applyExtraWorkspaceStateJson } from "../chrome/EncryptedBackupPanel";

export const SYNC_CONFIG_KV_KEY = "e2ee_sync_config_v1";
export const LEGACY_SYNC_CONFIG_KV_KEY = "e2ee_sync_config";
export const SYNC_AUTOPUSH_PASSWORD_SESSION_KEY =
  "fastshell.session.syncMasterPass";
const AUTO_PUSH_DEBOUNCE_MS = 15_000;

export interface ExtendedE2eeSyncConfig extends E2eeSyncConfig {
  autoPullOnStartup?: boolean;
  autoPushOnChange?: boolean;
}

export function cacheSessionSyncMasterPassword(pw: string): void {
  if (typeof window === "undefined") return;
  try {
    if (pw) {
      window.sessionStorage.setItem(SYNC_AUTOPUSH_PASSWORD_SESSION_KEY, pw);
    } else {
      window.sessionStorage.removeItem(SYNC_AUTOPUSH_PASSWORD_SESSION_KEY);
    }
  } catch {
    // ignore storage errors
  }
}

export function getCachedSessionSyncMasterPassword(): string {
  if (typeof window === "undefined") return "";
  try {
    return (
      window.sessionStorage.getItem(SYNC_AUTOPUSH_PASSWORD_SESSION_KEY) || ""
    );
  } catch {
    return "";
  }
}

export async function resolveUnlockedSyncMasterPassword(): Promise<string> {
  const sessionPw = getCachedSessionSyncMasterPassword();
  if (sessionPw) return sessionPw;
  if (isTauriRuntime()) {
    const saved = await Backend.getApiSecret("e2ee_sync_master_pw").catch(
      () => null
    );
    if (saved) {
      cacheSessionSyncMasterPassword(saved);
      return saved;
    }
  }
  return "";
}

/**
 * Reads `e2ee_sync_config_v1` (with backward-compatible fallback to legacy `e2ee_sync_config`),
 * migrating any legacy plaintext WebDAV/S3 secrets into `SecretVault`.
 */
export async function loadStoredSyncConfig(): Promise<ExtendedE2eeSyncConfig | null> {
  let raw = await Backend.kvGet(SYNC_CONFIG_KV_KEY).catch(() => null);
  let fromLegacyOnly = false;
  if (!raw) {
    raw = await Backend.kvGet(LEGACY_SYNC_CONFIG_KV_KEY).catch(() => null);
    fromLegacyOnly = Boolean(raw);
  }
  if (!raw) return null;
  const parsed = JSON.parse(raw) as ExtendedE2eeSyncConfig;
  let hadPlaintextSecrets = false;

  if (parsed.password) {
    hadPlaintextSecrets = true;
    if (isTauriRuntime()) {
      await Backend.setApiSecret("sync_webdav_password", parsed.password).catch(
        () => {}
      );
    }
  }
  if (parsed.secretKey) {
    hadPlaintextSecrets = true;
    if (isTauriRuntime()) {
      await Backend.setApiSecret("sync_s3_secret_key", parsed.secretKey).catch(
        () => {}
      );
    }
  }

  const sanitized: ExtendedE2eeSyncConfig = {
    ...parsed,
    password: "",
    secretKey: "",
  };
  if (fromLegacyOnly || hadPlaintextSecrets) {
    const cleanJson = JSON.stringify(sanitized);
    await Backend.kvSet(SYNC_CONFIG_KV_KEY, cleanJson).catch(() => {});
    await Backend.kvSet(LEGACY_SYNC_CONFIG_KV_KEY, cleanJson).catch(() => {});
  }
  return sanitized;
}

export function isSyncDestinationConfigured(
  cfg: Partial<E2eeSyncConfig> | null | undefined
): boolean {
  if (!cfg) return false;
  if (cfg.provider === "folder") return Boolean(cfg.folderPath?.trim());
  if (cfg.provider === "webdav") return Boolean(cfg.endpoint?.trim());
  if (cfg.provider === "s3") return Boolean(cfg.bucket?.trim());
  return Boolean(cfg.folderPath || cfg.endpoint || cfg.bucket);
}

export function useCloudAutoSync(params: {
  mutationFingerprint: string;
  buildExtraStateJson?: () => string;
  onPulledState?: () => void;
}) {
  const { mutationFingerprint, buildExtraStateJson, onPulledState } = params;
  const [syncState, setSyncState] = useState<CloudSyncStatusInfo>({
    configured: false,
    status: "idle",
  });
  const didStartupCheckRef = useRef(false);
  const initialFingerprintRef = useRef<string | null>(null);

  const refreshSyncStatus = useCallback(async () => {
    if (!isTauriRuntime()) return;
    try {
      const [status, parsed] = await Promise.all([
        Backend.getSyncStatus().catch(() => null),
        loadStoredSyncConfig().catch(() => null),
      ]);
      const configured =
        isSyncDestinationConfigured(parsed) || Boolean(status?.configured);
      setSyncState((prev) => ({
        ...(status || prev),
        configured,
        provider: parsed?.provider || status?.provider || prev.provider,
        lastSyncedAt:
          parsed?.lastSyncedAt ?? status?.lastSyncedAt ?? prev.lastSyncedAt,
        status:
          status?.status === "error"
            ? "error"
            : configured
            ? "ok"
            : "idle",
      }));
    } catch {
      // ignore
    }
  }, []);

  useEffect(() => {
    if (typeof window === "undefined") return;
    const onSyncCfgChanged = () => {
      void refreshSyncStatus();
    };
    window.addEventListener("fastshell:sync-config-updated", onSyncCfgChanged);
    return () =>
      window.removeEventListener(
        "fastshell:sync-config-updated",
        onSyncCfgChanged
      );
  }, [refreshSyncStatus]);

  // Startup status check + auto-pull when session master password or unlocked vault is ready
  useEffect(() => {
    if (!isTauriRuntime() || didStartupCheckRef.current) return;
    didStartupCheckRef.current = true;
    void (async () => {
      await refreshSyncStatus();
      try {
        const [cfg, pw, backendStatus] = await Promise.all([
          loadStoredSyncConfig(),
          resolveUnlockedSyncMasterPassword(),
          Backend.getSyncStatus().catch(() => null),
        ]);
        if (!cfg || !pw || !isSyncDestinationConfigured(cfg)) return;
        const autoPullEnabled =
          cfg.autoPullOnStartup ??
          (
            backendStatus as
              | (CloudSyncStatusInfo & { autoPullOnStartup?: boolean })
              | null
          )?.autoPullOnStartup ??
          false;
        if (!autoPullEnabled) return;

        setSyncState((prev) => ({ ...prev, configured: true, status: "syncing" }));
        const res = await Backend.syncE2eePull({
          config: cfg,
          masterPassword: pw,
        });
        await applyExtraWorkspaceStateJson(res.extraStateJson);
        window.dispatchEvent(new CustomEvent("fastshell:profiles-mutated"));
        setSyncState((prev) => ({
          ...prev,
          configured: true,
          status: "ok",
          lastSyncedAt: Date.now(),
        }));
        onPulledState?.();
      } catch {
        setSyncState((prev) => ({
          ...prev,
          status: prev.configured ? "ok" : "idle",
        }));
      }
    })();
  }, [onPulledState, refreshSyncStatus]);

  // 15-second debounced auto-push on configuration mutations
  useEffect(() => {
    if (!isTauriRuntime()) return;
    if (initialFingerprintRef.current === null) {
      initialFingerprintRef.current = mutationFingerprint;
      return;
    }
    if (initialFingerprintRef.current === mutationFingerprint) return;
    initialFingerprintRef.current = mutationFingerprint;

    const timer = setTimeout(() => {
      void (async () => {
        try {
          const [cfg, pw, backendStatus] = await Promise.all([
            loadStoredSyncConfig(),
            resolveUnlockedSyncMasterPassword(),
            Backend.getSyncStatus().catch(() => null),
          ]);
          if (!cfg || !pw || !isSyncDestinationConfigured(cfg)) return;
          const autoPushEnabled =
            cfg.autoPushOnChange ??
            (
              backendStatus as
                | (CloudSyncStatusInfo & { autoPushOnChange?: boolean })
                | null
            )?.autoPushOnChange ??
            false;
          if (!autoPushEnabled) return;

          setSyncState((prev) => ({ ...prev, status: "syncing" }));
          await Backend.syncE2eePush({
            config: cfg,
            masterPassword: pw,
            extraStateJson: buildExtraStateJson ? buildExtraStateJson() : null,
          });
          setSyncState((prev) => ({
            ...prev,
            configured: true,
            status: "ok",
            lastSyncedAt: Date.now(),
          }));
        } catch (err) {
          setSyncState((prev) => ({
            ...prev,
            status: "error",
            lastError: String(err),
          }));
        }
      })();
    }, AUTO_PUSH_DEBOUNCE_MS);

    return () => clearTimeout(timer);
  }, [mutationFingerprint, buildExtraStateJson]);

  return { syncState, refreshSyncStatus };
}

export const CloudSyncStatusCapsule: React.FC<{
  syncState: CloudSyncStatusInfo;
  onClick: () => void;
}> = ({ syncState, onClick }) => {
  const { t } = useI18n();
  const isSyncing = syncState.status === "syncing";
  const isError = syncState.status === "error";
  const isConfigured = syncState.configured;

  const label = isSyncing
    ? t("sync.capsuleSyncing")
    : isError
    ? t("sync.capsuleError")
    : isConfigured
    ? t("sync.capsuleSynced")
    : t("sync.capsuleIdle");

  const iconEl = isSyncing
    ? React.createElement(RefreshCw, { size: 10 })
    : isError
    ? React.createElement(AlertCircle, { size: 10 })
    : isConfigured
    ? React.createElement(Cloud, { size: 10 })
    : React.createElement(CloudOff, { size: 10 });

  return React.createElement(
    "button",
    {
      type: "button",
      onClick,
      title: syncState.lastError || label,
      style: {
        display: "inline-flex",
        alignItems: "center",
        gap: 4,
        padding: "1px 7px",
        borderRadius: 999,
        border: "1px solid var(--fs-track)",
        background: "var(--fs-field)",
        color: isError
          ? "var(--fs-error)"
          : isConfigured
          ? "var(--fs-accent)"
          : "var(--fs-muted)",
        fontSize: 10.5,
        cursor: "pointer",
      },
    },
    iconEl,
    React.createElement("span", null, label)
  );
};
