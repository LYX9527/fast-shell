import React, { useState } from "react";
import {
  open as openFileDialog,
  save as saveFileDialog,
} from "@tauri-apps/plugin-dialog";
import { Download, Lock, ShieldCheck, Upload } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";

export interface ExtraWorkbenchBackupBundle {
  version: 1;
  workspacesJson: string | null;
  apiLibraryJson: string | null;
  savedSqlQueriesJson: string | null;
}

export async function collectExtraWorkspaceStateJson(): Promise<string> {
  let savedSqlQueriesJson: string | null = null;
  try {
    savedSqlQueriesJson = await Backend.kvGet("db_saved_queries");
  } catch {
    savedSqlQueriesJson = null;
  }
  const bundle: ExtraWorkbenchBackupBundle = {
    version: 1,
    workspacesJson: localStorage.getItem("fastshell.workspaces.v1"),
    apiLibraryJson: localStorage.getItem("fastshell.apiLibrary.v1"),
    savedSqlQueriesJson,
  };
  return JSON.stringify(bundle);
}

export async function applyExtraWorkspaceStateJson(
  rawJson?: string | null
): Promise<void> {
  if (!rawJson || !rawJson.trim()) return;
  try {
    const bundle = JSON.parse(rawJson) as Partial<ExtraWorkbenchBackupBundle>;
    if (bundle.workspacesJson) {
      localStorage.setItem("fastshell.workspaces.v1", bundle.workspacesJson);
    }
    if (bundle.apiLibraryJson) {
      localStorage.setItem("fastshell.apiLibrary.v1", bundle.apiLibraryJson);
    }
    if (bundle.savedSqlQueriesJson) {
      await Backend.kvSet("db_saved_queries", bundle.savedSqlQueriesJson);
      window.dispatchEvent(new CustomEvent("fastshell:db-queries-updated"));
    }
    window.dispatchEvent(new CustomEvent("fastshell:extra-state-restored"));
  } catch {
    // ignore malformed extra state payload
  }
}

export const EncryptedBackupPanel: React.FC<{
  onRestored: () => Promise<void>;
  onToast: (msg: string) => void;
}> = ({ onRestored, onToast }) => {
  const { t } = useI18n();
  const [masterPassword, setMasterPassword] = useState("");
  const [confirmPassword, setConfirmPassword] = useState("");
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  const handleExportBackup = async () => {
    setErr(null);
    if (!masterPassword) return;
    if (masterPassword !== confirmPassword) {
      setErr(t("mig.passwordMismatch"));
      return;
    }
    const dest = await saveFileDialog({
      defaultPath: `FastShell-Backup-${new Date()
        .toISOString()
        .slice(0, 10)}.fsbackup`,
      filters: [{ name: "FastShell Encrypted Backup", extensions: ["fsbackup"] }],
    });
    if (!dest) return;

    setBusy(true);
    try {
      const extraStateJson = await collectExtraWorkspaceStateJson();
      await Backend.exportEncryptedBackup({
        filePath: dest,
        masterPassword,
        extraStateJson,
      });
      onToast(t("mig.backupExportedToast"));
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  const handleImportBackup = async () => {
    setErr(null);
    if (!masterPassword) return;
    const picked = await openFileDialog({
      multiple: false,
      filters: [{ name: "FastShell Encrypted Backup", extensions: ["fsbackup"] }],
    });
    if (typeof picked !== "string") return;

    setBusy(true);
    try {
      const res = await Backend.importEncryptedBackup({
        filePath: picked,
        masterPassword,
      });
      await applyExtraWorkspaceStateJson(res.extraStateJson);
      await onRestored();
      onToast(t("mig.backupRestoredToast", res.profilesImported));
    } catch (e) {
      setErr(String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 12,
        padding: 12,
        borderRadius: 6,
        background: "var(--fs-listing)",
        border: "1px solid var(--fs-track)",
      }}
    >
      <div style={{ display: "flex", alignItems: "flex-start", gap: 8 }}>
        <ShieldCheck
          size={16}
          color="var(--fs-good)"
          style={{ flexShrink: 0, marginTop: 1 }}
        />
        <span style={{ fontSize: 11.5, color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("mig.backupDesc")}
        </span>
      </div>

      <div
        style={{
          display: "grid",
          gridTemplateColumns: "110px 1fr",
          alignItems: "center",
          gap: "8px 10px",
          fontSize: 12,
        }}
      >
        <span>{t("mig.masterPassword")}</span>
        <div className="fs-field-box">
          <Lock size={12} color="var(--fs-accent)" />
          <input
            type="password"
            placeholder="••••••••••••"
            value={masterPassword}
            onChange={(e) => setMasterPassword(e.target.value)}
          />
        </div>

        <span>{t("mig.confirmMasterPassword")}</span>
        <div className="fs-field-box">
          <Lock size={12} color="var(--fs-accent)" />
          <input
            type="password"
            placeholder={t("mig.confirmMasterPassword")}
            value={confirmPassword}
            onChange={(e) => setConfirmPassword(e.target.value)}
          />
        </div>
      </div>

      {busy && <div className="fs-activity-line" />}
      {err && <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{err}</div>}

      <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
        <button
          type="button"
          className="fs-btn fs-btn-primary"
          disabled={busy || !masterPassword || !confirmPassword}
          onClick={() => void handleExportBackup()}
        >
          <Download size={12} />
          <span>{t("mig.exportFsbackupBtn")}</span>
        </button>

        <button
          type="button"
          className="fs-btn"
          disabled={busy || !masterPassword}
          onClick={() => void handleImportBackup()}
        >
          <Upload size={12} />
          <span>{t("mig.importFsbackupBtn")}</span>
        </button>
      </div>
    </div>
  );
};
