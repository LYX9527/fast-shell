import React, { useCallback, useEffect, useRef, useState } from "react";
import { AlertCircle, Cloud, CloudOff, RefreshCw } from "lucide-react";
import { Backend, isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";
import type { CloudSyncStatusInfo, E2eeSyncConfig } from "../../types";

const SYNC_CONFIG_KV_KEY = "e2ee_sync_config_v1";
const SYNC_AUTOPUSH_PASSWORD_SESSION_KEY = "fastshell.session.syncMasterPass";
const AUTO_PUSH_DEBOUNCE_MS = 15_000;

export function cacheSessionSyncMasterPassword(pw: string): void {
  if (typeof window === "undefined") return;
  try {
    if (pw) {
      window.sessionStorage.setItem(SYNC_AUTOPUSH_PASSWORD_SESSION_KEY, pw);
    }
  } catch {
    // ignore storage errors
  }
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
      const status = await Backend.getSyncStatus();
      setSyncState(status);
      return;
    } catch {
      // Fallback to kvGet check if backend get_sync_status is initializing
      try {
        const raw = await Backend.kvGet(SYNC_CONFIG_KV_KEY);
        if (raw) {
          const parsed = JSON.parse(raw) as E2eeSyncConfig;
          const configured = Boolean(
            parsed.folderPath || parsed.endpoint || parsed.bucket
          );
          setSyncState((prev) => ({
            ...prev,
            configured,
            provider: parsed.provider,
            lastSyncedAt: parsed.lastSyncedAt ?? prev.lastSyncedAt,
            status: configured ? "ok" : "idle",
          }));
        }
      } catch {
        // ignore
      }
    }
  }, []);

  // Startup status check + auto-pull when session master password or unlocked vault is ready
  useEffect(() => {
    if (!isTauriRuntime() || didStartupCheckRef.current) return;
    didStartupCheckRef.current = true;
    void (async () => {
      await refreshSyncStatus();
      try {
        const rawCfg = await Backend.kvGet(SYNC_CONFIG_KV_KEY);
        const pw =
          window.sessionStorage.getItem(SYNC_AUTOPUSH_PASSWORD_SESSION_KEY) ||
          "";
        if (!rawCfg || !pw) return;
        const cfg = JSON.parse(rawCfg) as E2eeSyncConfig;
        if (!cfg.folderPath && !cfg.endpoint && !cfg.bucket) return;
        setSyncState((prev) => ({ ...prev, configured: true, status: "syncing" }));
        await Backend.syncE2eePull({ config: cfg, masterPassword: pw });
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
          const rawCfg = await Backend.kvGet(SYNC_CONFIG_KV_KEY);
          const pw =
            window.sessionStorage.getItem(SYNC_AUTOPUSH_PASSWORD_SESSION_KEY) ||
            "";
          if (!rawCfg || !pw) return;
          const cfg = JSON.parse(rawCfg) as E2eeSyncConfig;
          if (!cfg.folderPath && !cfg.endpoint && !cfg.bucket) return;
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
