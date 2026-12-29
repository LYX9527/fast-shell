import React, { useMemo, useState } from "react";
import { Lock, ShieldAlert, ShieldCheck } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  NetworkDiagnosticResult,
  TlsCertificateHop,
} from "../../types";
import { WorkbenchDropdown } from "../common/WorkbenchControls";

function isCertSelfSigned(hop: TlsCertificateHop): boolean {
  if (typeof hop.isSelfSigned === "boolean") return hop.isSelfSigned;
  return Boolean(hop.subject && hop.subject === hop.issuer);
}

function resolveAccurateCertRole(
  hop: TlsCertificateHop
): "leaf" | "intermediate" | "root" {
  if (hop.depth === 0) return "leaf";
  return isCertSelfSigned(hop) ? "root" : "intermediate";
}

export const TlsCertChainCards: React.FC<{
  result: NetworkDiagnosticResult;
  profiles: ConnectionProfile[];
  onProfileCaUpdated?: (updated: ConnectionProfile) => void;
  onToast: (msg: string) => void;
}> = ({ result, profiles, onProfileCaUpdated, onToast }) => {
  const { lang, t } = useI18n();
  const [bindProfileId, setBindProfileId] = useState<string>(
    profiles[0]?.id || ""
  );

  const { caPemToBind, isTrueRootCa } = useMemo(() => {
    const chain = result.certChain;
    if (!chain || chain.length === 0) {
      return { caPemToBind: "", isTrueRootCa: false };
    }
    const trueRoot = chain.find((c) => isCertSelfSigned(c));
    if (trueRoot) {
      return { caPemToBind: trueRoot.pem || "", isTrueRootCa: true };
    }
    const topHop = chain[chain.length - 1];
    return { caPemToBind: topHop?.pem || "", isTrueRootCa: false };
  }, [result.certChain]);

  if (!result.certChain || result.certChain.length === 0) return null;

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 10,
          flexWrap: "wrap",
        }}
      >
        {result.tlsProtocol && (
          <div className="fs-mono" style={{ fontSize: 11.5 }}>
            Protocol: <strong>{result.tlsProtocol}</strong> · Cipher:{" "}
            <strong>{result.tlsCipher || "—"}</strong>
          </div>
        )}
        {result.tlsVerified === true && (
          <span
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 5,
              padding: "2px 8px",
              borderRadius: 4,
              fontSize: 11,
              fontWeight: 600,
              color: "var(--fs-good)",
              border: "1px solid var(--fs-good)",
              background: "var(--fs-surface)",
            }}
          >
            <ShieldCheck size={13} />
            <span>
              {lang === "en"
                ? "TLS Verified (Trusted Chain & Hostname)"
                : "证书校验通过（系统信任链与主机名匹配）"}
            </span>
          </span>
        )}
        {result.tlsVerified === false && (
          <span
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 5,
              padding: "2px 8px",
              borderRadius: 4,
              fontSize: 11,
              fontWeight: 600,
              color: "var(--fs-error)",
              border: "1px solid var(--fs-error)",
              background: "var(--fs-surface)",
            }}
          >
            <ShieldAlert size={13} />
            <span>
              {lang === "en"
                ? "Untrusted TLS: Self-signed, hostname mismatch, or incomplete chain!"
                : "不受信任证书：自签名、主机名不匹配或证书链不完整！"}
            </span>
          </span>
        )}
      </div>

      {[...result.certChain].reverse().map((hop, idx) => {
        const selfSigned = isCertSelfSigned(hop);
        const role = resolveAccurateCertRole(hop);
        const untrustedLeaf =
          hop.depth === 0 && (result.tlsVerified === false || selfSigned);
        const expiryColor =
          hop.daysRemaining < 14
            ? "var(--fs-error)"
            : hop.daysRemaining < 30
            ? "var(--fs-warning)"
            : "var(--fs-good)";
        const shieldColor = untrustedLeaf ? "var(--fs-warning)" : expiryColor;

        return (
          <div
            key={idx}
            style={{
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-surface)",
              border: `1px solid ${
                untrustedLeaf ? "var(--fs-warning)" : "var(--fs-edge)"
              }`,
              display: "flex",
              flexDirection: "column",
              gap: 4,
            }}
          >
            <div style={{ display: "flex", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
              {hop.daysRemaining < 14 || untrustedLeaf ? (
                <ShieldAlert size={14} color={shieldColor} />
              ) : (
                <ShieldCheck size={14} color={shieldColor} />
              )}
              <strong style={{ fontSize: 12, textTransform: "uppercase" }}>
                {role} Certificate
              </strong>
              {hop.depth === 0 && selfSigned && (
                <span
                  className="fs-mono"
                  style={{
                    padding: "1px 6px",
                    borderRadius: 4,
                    fontSize: 10.5,
                    color: "var(--fs-warning)",
                    border: "1px solid var(--fs-warning)",
                  }}
                >
                  {lang === "en" ? "Self-Signed" : "自签名"}
                </span>
              )}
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

      {caPemToBind && profiles.length > 0 && (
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
                caPem: caPemToBind,
              };
              await Backend.saveProfile(updated);
              onProfileCaUpdated?.(updated);
              onToast(t("netdiag.caBoundToast", updated.name));
            }}
          >
            <Lock size={11} />
            <span>
              {isTrueRootCa
                ? t("netdiag.bindRootCaBtn")
                : lang === "en"
                ? "Bind Top Intermediate CA"
                : "绑定链顶中间 CA"}
            </span>
          </button>
        </div>
      )}
    </div>
  );
};
