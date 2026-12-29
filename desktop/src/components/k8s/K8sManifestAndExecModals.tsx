import React, { useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { Check, Loader2, Play, ShieldCheck, Terminal, X } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { K8sResourceItem } from "../../types";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import {
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../common/WorkbenchControls";
import { buildCompactLineDiff } from "../terminal/terminalOutputEnhancer";

export const K8sManifestDiffModal: React.FC<{
  profileId: string;
  resource: K8sResourceItem | null;
  onClose: () => void;
  onApplied: () => void;
  onToast: (msg: string) => void;
}> = ({ profileId, resource, onClose, onApplied, onToast }) => {
  const { t } = useI18n();
  const [originalText, setOriginalText] = useState("");
  const [draftText, setDraftText] = useState("");
  const [loading, setLoading] = useState(false);
  const [applying, setApplying] = useState(false);
  const [dryRunning, setDryRunning] = useState(false);
  const [dryRunOkMsg, setDryRunOkMsg] = useState<string | null>(null);
  const [forceApply, setForceApply] = useState(false);
  const [showDiff, setShowDiff] = useState(false);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    if (!resource) return;
    setLoading(true);
    setErr(null);
    setDryRunOkMsg(null);
    setForceApply(false);
    setShowDiff(false);
    void Backend.k8sGetManifest({
      profileId,
      kind: resource.kind,
      namespace: resource.namespace || "default",
      name: resource.name,
    })
      .then((txt) => {
        let formatted = txt;
        try {
          formatted = JSON.stringify(JSON.parse(txt), null, 2);
        } catch {
          // keep YAML/raw
        }
        setOriginalText(formatted);
        setDraftText(formatted);
      })
      .catch((e) => setErr(String(e)))
      .finally(() => setLoading(false));
  }, [profileId, resource]);

  const diffRows = useMemo(
    () => (showDiff ? buildCompactLineDiff(originalText, draftText) : []),
    [showDiff, originalText, draftText]
  );

  if (!resource) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 690, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 14 }}>
            {t("k8s.editManifest")} · {resource.kind}/{resource.name} (
            {resource.namespace})
          </strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        {err && (
          <div style={{ color: "var(--fs-error)", fontSize: 11.5 }}>{err}</div>
        )}
        {dryRunOkMsg && (
          <div style={{ color: "var(--fs-good)", fontSize: 11.5 }}>
            {dryRunOkMsg}
          </div>
        )}

        {loading ? (
          <div style={{ padding: 24, display: "flex", alignItems: "center", gap: 8 }}>
            <Loader2 size={14} className="fs-spin" />
            <span>Loading manifest…</span>
          </div>
        ) : showDiff ? (
          <div
            className="fs-mono"
            style={{
              maxHeight: 370,
              overflow: "auto",
              padding: 10,
              borderRadius: 6,
              background: "var(--fs-listing)",
              fontSize: 11.5,
            }}
          >
            {diffRows.map((r, i) => (
              <div
                key={i}
                style={{
                  color:
                    r.kind === "add"
                      ? "var(--fs-good)"
                      : r.kind === "del"
                      ? "var(--fs-error)"
                      : "var(--fs-muted)",
                }}
              >
                {r.text}
              </div>
            ))}
          </div>
        ) : (
          <SyntaxCodeEditor
            language={draftText.trimStart().startsWith("{") ? "json" : "plain"}
            minHeight={290}
            maxHeight={390}
            value={draftText}
            onChange={(v) => {
              setDraftText(v);
              setDryRunOkMsg(null);
            }}
          />
        )}

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
          }}
        >
          <WorkbenchCheckbox
            checked={forceApply}
            onChange={setForceApply}
            label="Force Conflict Override (force=true)"
          />
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <button
              type="button"
              className="fs-btn"
              onClick={() => setShowDiff((v) => !v)}
            >
              {t("k8s.diffPreviewBtn")}
            </button>
            <button
              type="button"
              className="fs-btn"
              disabled={dryRunning || applying || loading}
              onClick={async () => {
                setDryRunning(true);
                setErr(null);
                setDryRunOkMsg(null);
                try {
                  await Backend.k8sApplyManifest({
                    profileId,
                    kind: resource.kind,
                    namespace: resource.namespace || "default",
                    name: resource.name,
                    manifestJson: draftText,
                    dryRun: true,
                    force: forceApply,
                  });
                  setDryRunOkMsg(
                    `Server-Side Dry-Run (dryRun=All) passed for ${resource.kind}/${resource.name}`
                  );
                } catch (e) {
                  setErr(String(e));
                } finally {
                  setDryRunning(false);
                }
              }}
            >
              {dryRunning ? (
                <Loader2 size={12} className="fs-spin" />
              ) : (
                <ShieldCheck size={12} />
              )}
              <span>Dry-Run</span>
            </button>
            <button
              type="button"
              className="fs-btn fs-btn-primary"
              disabled={applying || dryRunning || loading || draftText === originalText}
              onClick={async () => {
                setApplying(true);
                setErr(null);
                setDryRunOkMsg(null);
                try {
                  await Backend.k8sApplyManifest({
                    profileId,
                    kind: resource.kind,
                    namespace: resource.namespace || "default",
                    name: resource.name,
                    manifestJson: draftText,
                    dryRun: false,
                    force: forceApply,
                  });
                  onToast(`${resource.kind}/${resource.name} applied`);
                  onApplied();
                  onClose();
                } catch (e) {
                  setErr(String(e));
                } finally {
                  setApplying(false);
                }
              }}
            >
              {applying ? <Loader2 size={12} className="fs-spin" /> : <Check size={12} />}
              <span>{t("k8s.applyManifestBtn")}</span>
            </button>
          </div>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const K8sPodExecModal: React.FC<{
  profileId: string;
  pod: K8sResourceItem | null;
  onClose: () => void;
}> = ({ profileId, pod, onClose }) => {
  const { t } = useI18n();
  const [container, setContainer] = useState(pod?.containers?.[0] || "");
  const [cmd, setCmd] = useState("ls -la");
  const [output, setOutput] = useState("");
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    setContainer(pod?.containers?.[0] || "");
    setOutput("");
  }, [pod]);

  if (!pod) return null;

  const runExec = async () => {
    if (!cmd.trim()) return;
    setBusy(true);
    try {
      const res = await Backend.k8sExecCommand({
        profileId,
        namespace: pod.namespace || "default",
        pod: pod.name,
        container: container || null,
        command: cmd,
      });
      setOutput((prev) => `${prev ? `${prev}\n` : ""}$ ${cmd}\n${res}`);
    } catch (e) {
      setOutput((prev) => `${prev ? `${prev}\n` : ""}$ ${cmd}\nERROR: ${String(e)}`);
    } finally {
      setBusy(false);
    }
  };

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 650, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 14 }}>
            <Terminal size={13} style={{ marginRight: 6 }} />
            {t("k8s.podExecConsole")} · {pod.name} ({pod.namespace})
          </strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <div style={{ display: "flex", gap: 6 }}>
          {pod.containers && pod.containers.length > 1 && (
            <WorkbenchDropdown
              compact
              width={160}
              value={container}
              onChange={setContainer}
              choices={pod.containers.map((c) => ({ value: c, label: c }))}
            />
          )}
          <input
            className="fs-input fs-mono"
            style={{ flex: 1 }}
            placeholder={t("k8s.execPlaceholder")}
            value={cmd}
            onChange={(e) => setCmd(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") void runExec();
            }}
          />
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            disabled={busy || !cmd.trim()}
            onClick={() => void runExec()}
          >
            {busy ? <Loader2 size={11} className="fs-spin" /> : <Play size={11} />}
            <span>Run</span>
          </button>
        </div>

        <pre
          className="fs-mono"
          style={{
            margin: 0,
            minHeight: 240,
            maxHeight: 350,
            overflow: "auto",
            padding: 10,
            borderRadius: 6,
            background: "#17171a",
            color: "#e4e4e7",
            fontSize: 11.5,
            whiteSpace: "pre-wrap",
          }}
        >
          {output || "$ _"}
        </pre>
      </div>
    </div>,
    document.body
  );
};
