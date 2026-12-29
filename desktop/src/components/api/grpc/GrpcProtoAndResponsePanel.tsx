import React from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { CheckCircle2, FileCode2, Pin, Plus, Trash2, X, XCircle, Zap } from "lucide-react";
import { Backend } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  ApiRequestModel,
  ConnectionProfile,
  GrpcInvokeResponse,
  GrpcRequestConfig,
} from "../../../types";
import { SyntaxCodeEditor } from "../../chrome/SyntaxCodeEditor";
import {
  WorkbenchCheckbox,
  WorkbenchDropdown,
} from "../../common/WorkbenchControls";
import { pinIncidentEvidence } from "../../incident/incidentPinboardStore";
import { K8sTunnelSelectorCard } from "../../k8s/K8sTunnelSelectorCard";

export const GrpcResponsePanel: React.FC<{
  cfg: GrpcRequestConfig;
  errText: string | null;
  result: {
    res: GrpcInvokeResponse;
    verdicts: { label: string; passed: boolean }[];
    extractedVars: Record<string, string>;
  } | null;
  onOpenNetDiag?: () => void;
  onToast: (msg: string) => void;
}> = ({ cfg, errText, result, onOpenNetDiag, onToast }) => {
  const { lang, t } = useI18n();
  return (
    <div style={{ display: "flex", flexDirection: "column", minHeight: 0, padding: 8, gap: 6 }}>
      {errText && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 8,
            color: "var(--fs-error)",
            fontSize: 11.5,
          }}
        >
          <span style={{ flex: 1, wordBreak: "break-word" }}>{errText}</span>
          {onOpenNetDiag && (
            <button
              type="button"
              className="fs-btn compact"
              style={{ flexShrink: 0, height: 22 }}
              onClick={onOpenNetDiag}
            >
              <Zap size={11} />
              <span>{lang === "en" ? "Network Diagnose" : "网络诊断"}</span>
            </button>
          )}
        </div>
      )}
      {result ? (
        <>
          <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <strong
              style={{
                fontSize: 12,
                color: result.res.ok ? "var(--fs-good)" : "var(--fs-error)",
              }}
            >
              ● gRPC Status {result.res.grpcStatus} ({result.res.grpcMessage || "OK"})
            </strong>
            <span className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {result.res.elapsedMs} ms
            </span>
            <div style={{ flex: 1 }} />
            {!result.res.ok && !errText && onOpenNetDiag && (
              <button
                type="button"
                className="fs-btn compact"
                onClick={onOpenNetDiag}
              >
                <Zap size={11} />
                <span>{lang === "en" ? "Network Diagnose" : "网络诊断"}</span>
              </button>
            )}
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => {
                const title = `gRPC ${cfg.service}/${cfg.method}`;
                pinIncidentEvidence({
                  kind: "grpc",
                  title,
                  sourceLabel: cfg.endpoint,
                  content: `Status: ${result.res.grpcStatus} (${result.res.elapsedMs} ms)\nRequest:\n${cfg.payloadJson}\n\nResponse:\n${result.res.responseJson}`,
                });
                onToast(t("inc.pinnedToast", title));
              }}
            >
              <Pin size={11} />
              <span>{t("inc.pinBtn")}</span>
            </button>
          </div>
          <SyntaxCodeEditor
            readOnly
            language="json"
            style={{ flex: 1, minHeight: 140 }}
            value={result.res.responseJson || "{}"}
          />
          {result.verdicts.length > 0 && (
            <div style={{ display: "flex", flexDirection: "column", gap: 3 }}>
              {result.verdicts.map((v, i) => (
                <div
                  key={i}
                  style={{
                    display: "flex",
                    alignItems: "center",
                    gap: 5,
                    fontSize: 11.5,
                    color: v.passed ? "var(--fs-good)" : "var(--fs-error)",
                  }}
                >
                  {v.passed ? <CheckCircle2 size={12} /> : <XCircle size={12} />}
                  <span>{v.label}</span>
                </div>
              ))}
            </div>
          )}
          {result.res.responseTrailers?.length > 0 && (
            <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              <strong>{t("grpc.trailersLabel")}:</strong>{" "}
              {result.res.responseTrailers.map(([k, v]) => `${k}=${v}`).join("; ")}
            </div>
          )}
        </>
      ) : (
        <div
          style={{
            flex: 1,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            color: "var(--fs-muted)",
            fontSize: 12,
          }}
        >
          {t("发送请求后在这里查看响应。")}
        </div>
      )}
    </div>
  );
};

export const GrpcProtoSchemaModal: React.FC<{
  open: boolean;
  protoDraft: string;
  onChangeDraft: (val: string) => void;
  onSaveAndReflect: (val: string) => void;
  onClose: () => void;
}> = ({ open, protoDraft, onChangeDraft, onSaveAndReflect, onClose }) => {
  const { t } = useI18n();
  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 620, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 14 }}>{t("grpc.protoModalTitle")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>
        <button
          type="button"
          className="fs-btn compact"
          style={{ alignSelf: "flex-start" }}
          onClick={async () => {
            const p = await openFileDialog({
              multiple: false,
              filters: [{ name: "Protobuf", extensions: ["proto"] }],
            });
            if (typeof p === "string") {
              const txt = await Backend.readLocalTextFile(p);
              onChangeDraft(txt);
            }
          }}
        >
          <FileCode2 size={11} />
          <span>{t("grpc.loadProtoBtn")}</span>
        </button>
        <SyntaxCodeEditor
          language="plain"
          minHeight={240}
          maxHeight={340}
          value={protoDraft}
          onChange={onChangeDraft}
        />
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => onSaveAndReflect(protoDraft)}
          >
            {t("common.save")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const GrpcMetadataAndTunnelEditor: React.FC<{
  mode: "metadata" | "tunnel";
  cfg: GrpcRequestConfig;
  request: ApiRequestModel;
  sshProfiles: ConnectionProfile[];
  k8sProfiles: ConnectionProfile[];
  onPatchCfg: (patch: Partial<GrpcRequestConfig>) => void;
  onUpdateRequest: (next: ApiRequestModel) => void;
}> = ({
  mode,
  cfg,
  request,
  sshProfiles,
  k8sProfiles,
  onPatchCfg,
  onUpdateRequest,
}) => {
  const { t } = useI18n();
  if (mode === "tunnel") {
    return (
      <div style={{ display: "flex", flexDirection: "column", gap: 9 }}>
        <WorkbenchDropdown
          value={request.sshTunnelProfileId || ""}
          onChange={(val) =>
            onUpdateRequest({ ...request, sshTunnelProfileId: val || "" })
          }
          choices={[
            { value: "", label: t("不使用（直连）") },
            ...sshProfiles.map((sp) => ({
              value: sp.id,
              label: `SSH · ${sp.name} (${sp.host})`,
            })),
          ]}
        />
        <K8sTunnelSelectorCard
          spec={cfg.k8sTunnelSpec || null}
          k8sProfiles={k8sProfiles}
          defaultRemotePort={50051}
          onChange={(k8sTunnelSpec) => onPatchCfg({ k8sTunnelSpec })}
        />
      </div>
    );
  }

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
      {cfg.metadata.map((row, idx) => (
        <div key={row.id} style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <WorkbenchCheckbox
            checked={row.enabled}
            onChange={(enabled) => {
              const copy = [...cfg.metadata];
              copy[idx] = { ...row, enabled };
              onPatchCfg({ metadata: copy });
            }}
          />
          <input
            className="fs-input fs-mono"
            placeholder="x-request-id / authorization"
            value={row.key}
            onChange={(e) => {
              const copy = [...cfg.metadata];
              copy[idx] = { ...row, key: e.target.value };
              onPatchCfg({ metadata: copy });
            }}
          />
          <input
            className="fs-input fs-mono"
            placeholder="Bearer {{token}}"
            value={row.value}
            onChange={(e) => {
              const copy = [...cfg.metadata];
              copy[idx] = { ...row, value: e.target.value };
              onPatchCfg({ metadata: copy });
            }}
          />
          <button
            type="button"
            className="fs-btn-icon sm"
            onClick={() =>
              onPatchCfg({ metadata: cfg.metadata.filter((_, i) => i !== idx) })
            }
          >
            <Trash2 size={12} />
          </button>
        </div>
      ))}
      <button
        type="button"
        className="fs-btn compact"
        style={{ alignSelf: "flex-start" }}
        onClick={() =>
          onPatchCfg({
            metadata: [
              ...cfg.metadata,
              { id: `md-${Date.now()}`, enabled: true, key: "", value: "" },
            ],
          })
        }
      >
        <Plus size={11} />
        <span>{t("grpc.metadataTab")}</span>
      </button>
    </div>
  );
};
