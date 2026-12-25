import React from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Check, Copy, KeyRound, Send, Trash2 } from "lucide-react";
import { useI18n } from "../../i18n";
import type { SshVaultKeyItem } from "../../types";
import { WorkbenchDropdown } from "../WorkbenchChrome";

export interface SshKeyVaultKeyListProps {
  keys: SshVaultKeyItem[];
  deployTargets: { value: string; label: string }[];
  deployingKeyId: string | null;
  deployTargetValue: string;
  deployBusy: boolean;
  onSelectPrivateKey?: (privateKeyPath: string) => void;
  onClose: () => void;
  onStatusMessage: (msg: string) => void;
  onToggleDeployKey: (keyId: string) => void;
  onChangeDeployTarget: (val: string) => void;
  onDeployPublicKey: (item: SshVaultKeyItem) => void;
  onRequestDeleteKey: (item: SshVaultKeyItem) => void;
}

export const SshKeyVaultKeyList: React.FC<SshKeyVaultKeyListProps> = ({
  keys,
  deployTargets,
  deployingKeyId,
  deployTargetValue,
  deployBusy,
  onSelectPrivateKey,
  onClose,
  onStatusMessage,
  onToggleDeployKey,
  onChangeDeployTarget,
  onDeployPublicKey,
  onRequestDeleteKey,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        minHeight: 180,
        maxHeight: 340,
        overflowY: "auto",
        padding: 6,
        borderRadius: 6,
        background: "var(--fs-listing)",
        display: "flex",
        flexDirection: "column",
        gap: 7,
      }}
    >
      {keys.length === 0 ? (
        <div style={{ padding: 20, fontSize: 12, color: "var(--fs-muted)" }}>
          {t("sshVault.empty")}
        </div>
      ) : (
        keys.map((item) => (
          <div
            key={item.id}
            style={{
              padding: "9px 11px",
              borderRadius: 6,
              background: "var(--fs-surface)",
              border: "1px solid var(--fs-track)",
              display: "flex",
              flexDirection: "column",
              gap: 6,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                flexWrap: "wrap",
              }}
            >
              <KeyRound size={13} color="var(--fs-accent)" />
              <strong style={{ fontSize: 12.5 }}>{item.name}</strong>
              <span className="fs-badge fs-badge-selected">
                {item.algorithm.toUpperCase()}
              </span>
              <span
                className="fs-mono"
                style={{
                  fontSize: 10.5,
                  color: "var(--fs-muted)",
                  flex: 1,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
                title={item.fingerprint}
              >
                {item.fingerprint}
              </span>

              <button
                type="button"
                className="fs-btn compact"
                onClick={async () => {
                  await writeText(item.publicKey);
                  onStatusMessage(t("common.copied"));
                }}
              >
                <Copy size={11} />
                <span>{t("sshVault.copyPubKey")}</span>
              </button>

              {onSelectPrivateKey && (
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  onClick={() => {
                    onSelectPrivateKey(item.privateKeyPath);
                    onClose();
                  }}
                >
                  <Check size={11} />
                  <span>{t("sshVault.selectForConn")}</span>
                </button>
              )}

              {deployTargets.length > 0 && (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() => onToggleDeployKey(item.id)}
                >
                  <Send size={11} />
                  <span>{t("sshVault.deployToServer")}</span>
                </button>
              )}

              <button
                type="button"
                className="fs-btn-icon sm"
                title={t("common.delete")}
                onClick={() => onRequestDeleteKey(item)}
              >
                <Trash2 size={11} />
              </button>
            </div>

            <div
              className="fs-mono"
              style={{
                fontSize: 10.5,
                color: "var(--fs-muted)",
                overflow: "hidden",
                textOverflow: "ellipsis",
                whiteSpace: "nowrap",
              }}
            >
              {item.privateKeyPath}
            </div>

            {deployingKeyId === item.id && deployTargets.length > 0 && (
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 8,
                  paddingTop: 4,
                  borderTop: "1px dashed var(--fs-track)",
                }}
              >
                <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                  {t("sshVault.deployTarget")}:
                </span>
                <WorkbenchDropdown
                  style={{ flex: 1 }}
                  value={deployTargetValue}
                  onChange={onChangeDeployTarget}
                  choices={deployTargets}
                />
                <button
                  type="button"
                  className="fs-btn fs-btn-primary compact"
                  disabled={deployBusy || !deployTargetValue}
                  onClick={() => onDeployPublicKey(item)}
                >
                  <Send size={11} />
                  <span>{t("sshVault.deployNow")}</span>
                </button>
              </div>
            )}
          </div>
        ))
      )}
    </div>
  );
};
