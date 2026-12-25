import React, { useMemo, useState } from "react";
import { Lock, ShieldAlert, ShieldCheck } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, NetworkDiagnosticResult } from "../../types";
import { WorkbenchDropdown } from "../common/WorkbenchControls";

export const TlsCertChainCards: React.FC<{
  result: NetworkDiagnosticResult;
  profiles: ConnectionProfile[];
  onProfileCaUpdated?: (updated: ConnectionProfile) => void;
  onToast: (msg: string) => void;
}> = ({ result, profiles, onProfileCaUpdated, onToast }) => {
  const { t } = useI18n();
  const [bindProfileId, setBindProfileId] = useState<string>(
    profiles[0]?.id || ""
  );

  const rootOrTopCaPem = useMemo(() => {
    const chain = result.certChain;
    if (!chain || chain.length === 0) return "";
    const rootHop =
      chain.find((c) => c.role === "root" || c.isSelfSigned) ||
      chain[chain.length - 1];
    return rootHop?.pem || "";
  }, [result.certChain]);

  if (!result.certChain || result.certChain.length === 0) return null;

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      {result.tlsProtocol && (
        <div className="fs-mono" style={{ fontSize: 11.5 }}>
          Protocol: <strong>{result.tlsProtocol}</strong> · Cipher:{" "}
          <strong>{result.tlsCipher || "—"}</strong>
        </div>
      )}
      {[...result.certChain].reverse().map((hop, idx) => {
        const expiryColor =
          hop.daysRemaining < 14
            ? "var(--fs-error)"
            : hop.daysRemaining < 30
            ? "var(--fs-warning)"
            : "var(--fs-good)";
        return (
          <div
            key={idx}
            style={{
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-surface)",
              border: "1px solid var(--fs-edge)",
              display: "flex",
              flexDirection: "column",
              gap: 4,
            }}
          >
            <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
              {hop.daysRemaining < 14 ? (
                <ShieldAlert size={14} color={expiryColor} />
              ) : (
                <ShieldCheck size={14} color={expiryColor} />
              )}
              <strong style={{ fontSize: 12, textTransform: "uppercase" }}>
                {hop.role} Certificate
              </strong>
              <span
                className="fs-mono"
                style={{
                  padding: "1px 6px",
                  borderRadius: 4,
                  fontSize: 10.5,
                  color: expiryColor,
                  border: `1px solid ${expiryColor}`,
                }}
              >
                {t("netdiag.daysRemaining", hop.daysRemaining)}
              </span>
              <span className="fs-mono" style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                {hop.validFrom} → {hop.validTo}
              </span>
            </div>
            <div className="fs-mono" style={{ fontSize: 11 }}>
              <strong>Subject:</strong> {hop.subject}
            </div>
            <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              <strong>Issuer:</strong> {hop.issuer}
            </div>
            <div className="fs-mono" style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
              <strong>SHA-256:</strong> {hop.sha256Fingerprint}
            </div>
            {hop.sanList && hop.sanList.length > 0 && (
              <div className="fs-mono" style={{ fontSize: 10.5 }}>
                <strong>SAN:</strong> {hop.sanList.join(", ")}
              </div>
            )}
          </div>
        );
      })}

      {rootOrTopCaPem && profiles.length > 0 && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            paddingTop: 4,
          }}
        >
          <WorkbenchDropdown
            compact
            width={260}
            value={bindProfileId}
            onChange={setBindProfileId}
            choices={profiles.map((p) => ({
              value: p.id,
              label: `${p.name} (${p.kind.toUpperCase()})`,
            }))}
          />
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            onClick={async () => {
              const target = profiles.find((p) => p.id === bindProfileId);
              if (!target) return;
              const updated: ConnectionProfile = {
                ...target,
                caPem: rootOrTopCaPem,
              };
              await Backend.saveProfile(updated);
              onProfileCaUpdated?.(updated);
              onToast(t("netdiag.caBoundToast", updated.name));
            }}
          >
            <Lock size={11} />
            <span>{t("netdiag.bindRootCaBtn")}</span>
          </button>
        </div>
      )}
    </div>
  );
};
