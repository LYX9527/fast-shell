import React, { useMemo, useState } from "react";
import {
  FileCode2,
  Loader2,
  Play,
  Radio,
} from "lucide-react";
import { Backend } from "../../../api";
import { useI18n } from "../../../i18n";
import type {
  ApiEnvironmentModel,
  ApiRequestModel,
  ConnectionProfile,
  GrpcInvokeResponse,
  GrpcRequestConfig,
  GrpcServiceDescriptor,
} from "../../../types";
import { SyntaxCodeEditor } from "../../chrome/SyntaxCodeEditor";
import {
  WorkbenchDropdown,
  WorkbenchSegmented,
} from "../../common/WorkbenchControls";
import { ApiRulesAndBodyEditors } from "../ApiRulesAndBodyEditors";
import {
  dispatchOpenNetDiag,
  parseDiagTargetFromUrl,
  resolveEnvironmentVariables,
  resolveSyncEnvVars,
  runPostResponseExtractionsAndAssertions,
  substituteApiVars,
} from "../apiModels";
import {
  GrpcMetadataAndTunnelEditor,
  GrpcProtoSchemaModal,
  GrpcResponsePanel,
} from "./GrpcProtoAndResponsePanel";

function ensureGrpcConfig(req: ApiRequestModel): GrpcRequestConfig {
  return (
    req.grpcConfig || {
      endpoint: req.url.replace(/^https?:\/\//i, "") || "127.0.0.1:50051",
      service: "",
      method: "",
      protoText: "",
      payloadJson: "{\n  \n}",
      metadata: [],
      tlsMode: req.url.startsWith("https://") ? "tls" : "plain",
      k8sTunnelSpec: req.k8sTunnelSpec || null,
    }
  );
}

export const GrpcWorkbenchPane: React.FC<{
  request: ApiRequestModel;
  activeEnv: ApiEnvironmentModel | null;
  sessionVars: Record<string, string>;
  sshProfiles: ConnectionProfile[];
  allProfiles: ConnectionProfile[];
  onUpdateRequest: (next: ApiRequestModel) => void;
  onApplyExtractedVars: (vars: Record<string, string>) => void;
  onToast: (msg: string) => void;
}> = ({
  request,
  activeEnv,
  sessionVars,
  sshProfiles,
  allProfiles,
  onUpdateRequest,
  onApplyExtractedVars,
  onToast,
}) => {
  const { t } = useI18n();
  const cfg = useMemo(() => ensureGrpcConfig(request), [request]);
  const [tab, setTab] = useState<"payload" | "metadata" | "assertions" | "tunnel">(
    "payload"
  );
  const [services, setServices] = useState<GrpcServiceDescriptor[]>([]);
  const [reflecting, setReflecting] = useState(false);
  const [invoking, setInvoking] = useState(false);
  const [protoModalOpen, setProtoModalOpen] = useState(false);
  const [protoDraft, setProtoDraft] = useState(cfg.protoText || "");
  const [result, setResult] = useState<{
    res: GrpcInvokeResponse;
    verdicts: { label: string; passed: boolean }[];
    extractedVars: Record<string, string>;
  } | null>(null);
  const [errText, setErrText] = useState<string | null>(null);

  const k8sProfiles = useMemo(
    () => allProfiles.filter((p) => p.kind === "kubernetes"),
    [allProfiles]
  );

  const patchCfg = (patch: Partial<GrpcRequestConfig>) => {
    const nextCfg = { ...cfg, ...patch };
    onUpdateRequest({
      ...request,
      protocolMode: "grpc",
      url: nextCfg.endpoint,
      grpcConfig: nextCfg,
      k8sTunnelSpec: nextCfg.k8sTunnelSpec ?? null,
    });
  };

  const activeService = useMemo(
    () => services.find((s) => s.name === cfg.service) || services[0] || null,
    [services, cfg.service]
  );

  const buildMetadataPairs = (
    vars: Record<string, string>
  ): [string, string][] =>
    cfg.metadata
      .filter((m) => m.enabled && m.key.trim())
      .map((m) => [
        substituteApiVars(m.key.trim(), vars),
        substituteApiVars(m.value, vars),
      ]);

  const handleReflect = async (overrideProto?: string) => {
    setReflecting(true);
    setErrText(null);
    try {
      const vars = await resolveEnvironmentVariables(activeEnv, sessionVars);
      const endpoint = substituteApiVars(cfg.endpoint.trim(), vars);
      const list = await Backend.grpcReflectServices({
        endpoint,
        tlsMode: cfg.tlsMode,
        caPem: request.caPem || null,
        metadata: buildMetadataPairs(vars),
        sshTunnelProfileId: request.sshTunnelProfileId || null,
        k8sTunnelSpec: cfg.k8sTunnelSpec || null,
        protoText: (overrideProto ?? cfg.protoText) || null,
      });
      setServices(list);
      if (list.length > 0) {
        const svc = list[0];
        const mth = svc.methods[0];
        patchCfg({
          service: svc.name,
          method: mth?.name || "",
          protoText: overrideProto ?? cfg.protoText,
          payloadJson:
            !cfg.payloadJson.trim() || cfg.payloadJson.trim() === "{}"
              ? mth?.sampleJsonPayload || "{\n  \n}"
              : cfg.payloadJson,
        });
      }
    } catch (e) {
      setErrText(String(e));
    } finally {
      setReflecting(false);
    }
  };

  const handleInvoke = async () => {
    if (!cfg.endpoint.trim() || !cfg.service.trim() || !cfg.method.trim()) return;
    setInvoking(true);
    setErrText(null);
    try {
      const vars = await resolveEnvironmentVariables(activeEnv, sessionVars);
      const endpoint = substituteApiVars(cfg.endpoint.trim(), vars);
      const payloadJson = substituteApiVars(cfg.payloadJson, vars);
      const res = await Backend.grpcInvoke({
        params: {
          endpoint,
          service: cfg.service,
          method: cfg.method,
          protoText: cfg.protoText || null,
          payloadJson,
          metadata: buildMetadataPairs(vars),
          tlsMode: cfg.tlsMode,
          caPem: request.caPem || null,
          sshTunnelProfileId: request.sshTunnelProfileId || null,
          k8sTunnelSpec: cfg.k8sTunnelSpec || null,
          timeoutMs: (request.timeoutSec || 30) * 1000,
        },
      });
      const combinedHeaders: [string, string][] = [
        ...(res.responseHeaders || []),
        ...(res.responseTrailers || []),
      ];
      // B-10: gRPC status 0 is OK (valid gRPC status codes are 0..16, never HTTP 200)
      const grpcAssertions = request.assertions.map((a) =>
        a.kind === "status" && a.expected.trim() === "200"
          ? { ...a, expected: "0" }
          : a
      );
      const post = await runPostResponseExtractionsAndAssertions({
        assertions: grpcAssertions,
        extractions: request.extractions,
        status: res.grpcStatus,
        elapsedMs: res.elapsedMs,
        headers: combinedHeaders,
        body: res.responseJson || "",
        vars,
        t,
        protocol: "grpc",
      });
      if (Object.keys(post.extractedVars).length > 0) {
        onApplyExtractedVars(post.extractedVars);
      }
      setResult({
        res,
        verdicts: post.verdicts,
        extractedVars: post.extractedVars,
      });
    } catch (e) {
      setErrText(String(e));
    } finally {
      setInvoking(false);
    }
  };

  return (
    <div style={{ flex: 1, minHeight: 0, display: "flex", flexDirection: "column" }}>
      {/* Top gRPC Endpoint & Reflection Bar */}
      <div style={{ display: "flex", alignItems: "center", gap: 6, padding: 8, borderBottom: "1px solid var(--fs-track)", flexWrap: "nowrap" }}>
        <WorkbenchDropdown
          compact
          width={98}
          value={cfg.tlsMode}
          onChange={(v) => patchCfg({ tlsMode: v as "plain" | "tls" | "insecure" })}
          choices={[
            { value: "plain", label: "h2c Plain" },
            { value: "tls", label: "gRPC TLS" },
            { value: "insecure", label: "TLS Skip" },
          ]}
        />
        <input
          className="fs-input fs-mono"
          style={{ flex: 1, minWidth: 160 }}
          placeholder={t("grpc.endpointPlaceholder")}
          value={cfg.endpoint}
          onChange={(e) => patchCfg({ endpoint: e.target.value })}
        />
        <button type="button" className="fs-btn compact" disabled={reflecting || !cfg.endpoint.trim()} onClick={() => void handleReflect()}>
          {reflecting ? <Loader2 size={11} className="fs-spin" /> : <Radio size={11} />}
          <span>{t("grpc.reflectBtn")}</span>
        </button>
        <button type="button" className="fs-btn compact" onClick={() => { setProtoDraft(cfg.protoText || ""); setProtoModalOpen(true); }}>
          <FileCode2 size={11} />
          <span>{t("grpc.loadProtoBtn")}</span>
        </button>
        <button type="button" className="fs-btn fs-btn-primary compact" disabled={invoking || !cfg.service.trim() || !cfg.method.trim()} onClick={() => void handleInvoke()}>
          {invoking ? <Loader2 size={11} className="fs-spin" /> : <Play size={11} />}
          <span>{t("grpc.invokeBtn")}</span>
        </button>
      </div>

      {/* Service & Method Selector Row */}
      <div style={{ display: "flex", alignItems: "center", gap: 8, padding: "6px 9px", borderBottom: "1px solid var(--fs-track)", background: "var(--fs-listing)" }}>
        <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>{t("grpc.serviceLabel")}:</span>
        {services.length > 0 ? (
          <WorkbenchDropdown
            compact
            width={230}
            value={cfg.service}
            onChange={(svcName) => {
              const found = services.find((s) => s.name === svcName);
              const firstM = found?.methods[0];
              patchCfg({
                service: svcName,
                method: firstM?.name || "",
                payloadJson: firstM?.sampleJsonPayload || cfg.payloadJson,
              });
            }}
            choices={services.map((s) => ({ value: s.name, label: s.name }))}
          />
        ) : (
          <input
            className="fs-input fs-mono"
            style={{ width: 210, height: 25 }}
            placeholder="package.OrderService"
            value={cfg.service}
            onChange={(e) => patchCfg({ service: e.target.value })}
          />
        )}

        <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {t("grpc.methodLabel")}:
        </span>
        {activeService && activeService.methods.length > 0 ? (
          <WorkbenchDropdown
            compact
            width={190}
            value={cfg.method}
            onChange={(mName) => {
              const found = activeService.methods.find((m) => m.name === mName);
              patchCfg({
                method: mName,
                payloadJson: found?.sampleJsonPayload || cfg.payloadJson,
              });
            }}
            choices={activeService.methods.map((m) => ({
              value: m.name,
              label: m.name,
            }))}
          />
        ) : (
          <input
            className="fs-input fs-mono"
            style={{ width: 170, height: 25 }}
            placeholder="GetOrder"
            value={cfg.method}
            onChange={(e) => patchCfg({ method: e.target.value })}
          />
        )}
        {services.length === 0 && (
          <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("grpc.noServicesHint")}
          </span>
        )}
      </div>

      {/* Request / Response Split */}
      <div
        style={{
          flex: 1,
          minHeight: 0,
          display: "grid",
          gridTemplateColumns: "1fr 1fr",
          overflow: "hidden",
        }}
      >
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            minHeight: 0,
            borderRight: "1px solid var(--fs-track)",
          }}
        >
          <div style={{ padding: "5px 8px", borderBottom: "1px solid var(--fs-track)" }}>
            <WorkbenchSegmented
              value={tab}
              onChange={setTab}
              options={[
                { value: "payload", label: t("grpc.payloadTab") },
                { value: "metadata", label: t("grpc.metadataTab") },
                { value: "assertions", label: t("grpc.assertionsTab") },
                { value: "tunnel", label: t("grpc.tunnelTab") },
              ]}
            />
          </div>

          <div style={{ flex: 1, minHeight: 0, overflow: "auto", padding: 8 }}>
            {tab === "payload" && (
              <SyntaxCodeEditor
                language="json"
                minHeight={210}
                value={cfg.payloadJson}
                onChange={(payloadJson) => patchCfg({ payloadJson })}
              />
            )}
            {(tab === "metadata" || tab === "tunnel") && (
              <GrpcMetadataAndTunnelEditor
                mode={tab}
                cfg={cfg}
                request={request}
                sshProfiles={sshProfiles}
                k8sProfiles={k8sProfiles}
                onPatchCfg={patchCfg}
                onUpdateRequest={onUpdateRequest}
              />
            )}
            {tab === "assertions" && (
              <ApiRulesAndBodyEditors
                section="rules"
                request={request}
                allProfiles={allProfiles}
                bodyFormatErr={null}
                onSetBodyFormatErr={() => {}}
                onUpdateRequest={onUpdateRequest}
                renderFormTable={() => null}
              />
            )}
          </div>
        </div>

        <GrpcResponsePanel
          cfg={cfg}
          errText={errText}
          result={result}
          onOpenNetDiag={() => {
            const useTls = cfg.tlsMode !== "plain";
            const target = parseDiagTargetFromUrl(
              cfg.endpoint,
              resolveSyncEnvVars(activeEnv, sessionVars),
              useTls ? 443 : 50051,
              useTls
            );
            if (target) {
              dispatchOpenNetDiag({
                host: target.host,
                port: target.port,
                mode: "tcpMatrix",
              });
            }
          }}
          onToast={onToast}
        />
      </div>

      <GrpcProtoSchemaModal
        open={protoModalOpen}
        protoDraft={protoDraft}
        onChangeDraft={setProtoDraft}
        onClose={() => setProtoModalOpen(false)}
        onSaveAndReflect={(val) => {
          patchCfg({ protoText: val });
          setProtoModalOpen(false);
          void handleReflect(val);
        }}
      />
    </div>
  );
};
