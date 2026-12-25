import React, { useCallback, useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { FolderOpen, KeyRound, Plus, Upload, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  SshVaultKeyItem,
  WorkspaceTab,
} from "../../types";
import {
  WorkbenchConfirmAlert,
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../WorkbenchChrome";
import { SshKeyVaultKeyList } from "./SshKeyVaultKeyList";

export interface SshKeyVaultModalProps {
  open: boolean;
  profiles?: ConnectionProfile[];
  openTabs?: WorkspaceTab[];
  onSelectPrivateKey?: (privateKeyPath: string) => void;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
}

export const SshKeyVaultModal: React.FC<SshKeyVaultModalProps> = ({
  open,
  profiles = [],
  openTabs = [],
  onSelectPrivateKey,
  onClose,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [keys, setKeys] = useState<SshVaultKeyItem[]>([]);
  const [loading, setLoading] = useState(false);
  const [creatorTab, setCreatorTab] = useState<"generate" | "import">(
    "generate"
  );

  // Generate form
  const [genName, setGenName] = useState("fastshell_ed25519");
  const [genAlgo, setGenAlgo] = useState<"ed25519" | "rsa">("ed25519");
  const [genPassphrase, setGenPassphrase] = useState("");

  // Import form
  const [impName, setImpName] = useState("");
  const [impSource, setImpSource] = useState("");
  const [impPassphrase, setImpPassphrase] = useState("");

  // Deploy state (`ssh-copy-id`)
  const [deployingKeyId, setDeployingKeyId] = useState<string | null>(null);
  const [deployTargetValue, setDeployTargetValue] = useState<string>("");
  const [deployBusy, setDeployBusy] = useState(false);

  const [deleteTarget, setDeleteTarget] = useState<SshVaultKeyItem | null>(
    null
  );
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  const loadKeys = useCallback(async () => {
    setLoading(true);
    setErrorMsg(null);
    try {
      const list = await Backend.sshKeyVaultList();
      setKeys(Array.isArray(list) ? list : []);
    } catch (err) {
      setErrorMsg(String(err));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    if (open) {
      void loadKeys();
    }
  }, [open, loadKeys]);

  const deployTargets = useMemo(() => {
    const out: { value: string; label: string }[] = [];
    for (const tab of openTabs) {
      if (tab.kind === "ssh" && tab.connected && tab.terminalSessionId) {
        out.push({
          value: `session:${tab.terminalSessionId}`,
          label: `● ${tab.title} (#${tab.terminalSessionId})`,
        });
      }
    }
    for (const p of profiles) {
      if (p.kind === "ssh") {
        out.push({
          value: `profile:${p.id}`,
          label: `${p.name} (${p.user}@${p.host}:${p.port || 22})`,
        });
      }
    }
    return out;
  }, [openTabs, profiles]);

  useEffect(() => {
    if (!deployTargetValue && deployTargets[0]) {
      setDeployTargetValue(deployTargets[0].value);
    }
  }, [deployTargets, deployTargetValue]);

  if (!open) return null;

  const handleGenerate = async () => {
    if (!genName.trim() || loading) return;
    setLoading(true);
    setErrorMsg(null);
    try {
      const created = await Backend.sshKeyVaultGenerate({
        name: genName.trim(),
        algorithm: genAlgo,
        passphrase: genPassphrase || undefined,
      });
      setKeys((prev) => [created, ...prev.filter((k) => k.id !== created.id)]);
      setGenPassphrase("");
      onStatusMessage(t("common.done"));
    } catch (err) {
      setErrorMsg(String(err));
    } finally {
      setLoading(false);
    }
  };

  const handleImport = async () => {
    if (!impName.trim() || !impSource.trim() || loading) return;
    setLoading(true);
    setErrorMsg(null);
    try {
      const imported = await Backend.sshKeyVaultImport({
        name: impName.trim(),
        contentOrPath: impSource.trim(),
        passphrase: impPassphrase || undefined,
      });
      setKeys((prev) => [
        imported,
        ...prev.filter((k) => k.id !== imported.id),
      ]);
      setImpName("");
      setImpSource("");
      setImpPassphrase("");
      onStatusMessage(t("common.done"));
    } catch (err) {
      setErrorMsg(String(err));
    } finally {
      setLoading(false);
    }
  };

  const handleDeployPublicKey = async (keyItem: SshVaultKeyItem) => {
    if (!deployTargetValue || deployBusy) return;
    setDeployBusy(true);
    setErrorMsg(null);
    try {
      const isSession = deployTargetValue.startsWith("session:");
      const rawId = deployTargetValue.replace(/^(session|profile):/, "");
      const msg = await Backend.sshDeployPublicKey({
        sessionId: isSession ? Number(rawId) : null,
        profileId: !isSession ? rawId : null,
        publicKey: keyItem.publicKey,
      });
      setDeployingKeyId(null);
      onStatusMessage(msg || t("sshVault.deploySuccess"));
    } catch (err) {
      setErrorMsg(String(err));
    } finally {
      setDeployBusy(false);
    }
  };

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 360 }}
      onClick={onClose}
    >
      <div
        className="fs-modal"
        style={{ width: 650, maxHeight: "86vh", padding: 16, gap: 12 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <KeyRound size={16} color="var(--fs-accent)" />
            <div>
              <strong style={{ fontSize: 15 }}>{t("sshVault.title")}</strong>
              <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                {t("sshVault.subtitle")}
              </div>
            </div>
          </div>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <WorkbenchSegmented
          value={creatorTab}
          onChange={setCreatorTab}
          options={[
            {
              value: "generate",
              label: t("sshVault.generateTab"),
              icon: <Plus size={12} />,
            },
            {
              value: "import",
              label: t("sshVault.importTab"),
              icon: <Upload size={12} />,
            },
          ]}
        />

        {creatorTab === "generate" ? (
          <div
            style={{
              padding: 12,
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              display: "grid",
              gridTemplateColumns: "1fr 140px 1fr auto",
              gap: 8,
              alignItems: "center",
            }}
          >
            <input
              className="fs-input"
              placeholder={t("sshVault.keyName")}
              value={genName}
              onChange={(e) => setGenName(e.target.value)}
            />
            <WorkbenchDropdown
              value={genAlgo}
              onChange={(next) => {
                setGenAlgo(next);
                if (genName === "fastshell_ed25519" || genName === "fastshell_rsa") {
                  setGenName(`fastshell_${next}`);
                }
              }}
              choices={[
                { value: "ed25519", label: "Ed25519" },
                { value: "rsa", label: "RSA 4096" },
              ]}
            />
            <input
              type="password"
              className="fs-input"
              placeholder={t("sshVault.passphrase")}
              value={genPassphrase}
              onChange={(e) => setGenPassphrase(e.target.value)}
            />
            <button
              type="button"
              className="fs-btn fs-btn-primary compact"
              disabled={!genName.trim() || loading}
              onClick={() => void handleGenerate()}
            >
              <Plus size={12} />
              <span>{t("sshVault.generateBtn")}</span>
            </button>
          </div>
        ) : (
          <div
            style={{
              padding: 12,
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              display: "flex",
              flexDirection: "column",
              gap: 8,
            }}
          >
            <div style={{ display: "flex", gap: 8 }}>
              <input
                className="fs-input"
                style={{ flex: 1 }}
                placeholder={t("sshVault.keyName")}
                value={impName}
                onChange={(e) => setImpName(e.target.value)}
              />
              <input
                type="password"
                className="fs-input"
                style={{ width: 180 }}
                placeholder={t("sshVault.passphrase")}
                value={impPassphrase}
                onChange={(e) => setImpPassphrase(e.target.value)}
              />
              <button
                type="button"
                className="fs-btn compact"
                onClick={async () => {
                  const picked = await openFileDialog({ multiple: false });
                  if (typeof picked === "string") {
                    setImpSource(picked);
                    if (!impName.trim()) {
                      const base = picked.split(/[\\/]/).pop() || "imported_key";
                      setImpName(base.replace(/\.(pem|ppk|key)$/i, ""));
                    }
                  }
                }}
              >
                <FolderOpen size={12} />
                <span>{t("sshVault.pickKeyFile")}</span>
              </button>
            </div>
            <textarea
              className="fs-textarea fs-mono"
              rows={3}
              placeholder={t("sshVault.importSource")}
              value={impSource}
              onChange={(e) => setImpSource(e.target.value)}
            />
            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button
                type="button"
                className="fs-btn fs-btn-primary compact"
                disabled={!impName.trim() || !impSource.trim() || loading}
                onClick={() => void handleImport()}
              >
                <Upload size={12} />
                <span>{t("sshVault.importBtn")}</span>
              </button>
            </div>
          </div>
        )}

        {loading && <div className="fs-activity-line" />}
        {errorMsg && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
            {errorMsg}
          </div>
        )}

        <SshKeyVaultKeyList
          keys={keys}
          deployTargets={deployTargets}
          deployingKeyId={deployingKeyId}
          deployTargetValue={deployTargetValue}
          deployBusy={deployBusy}
          onSelectPrivateKey={onSelectPrivateKey}
          onClose={onClose}
          onStatusMessage={onStatusMessage}
          onToggleDeployKey={(keyId) =>
            setDeployingKeyId((prev) => (prev === keyId ? null : keyId))
          }
          onChangeDeployTarget={setDeployTargetValue}
          onDeployPublicKey={(item) => void handleDeployPublicKey(item)}
          onRequestDeleteKey={setDeleteTarget}
        />
      </div>

      {deleteTarget && (
        <WorkbenchConfirmAlert
          title={`${t("common.delete")} "${deleteTarget.name}"?`}
          confirmLabel={t("common.delete")}
          danger
          onCancel={() => setDeleteTarget(null)}
          onConfirm={async () => {
            const target = deleteTarget;
            setDeleteTarget(null);
            try {
              await Backend.sshKeyVaultDelete(target.id);
              setKeys((prev) => prev.filter((k) => k.id !== target.id));
            } catch (err) {
              setErrorMsg(String(err));
            }
          }}
        />
      )}
    </div>,
    document.body
  );
};
