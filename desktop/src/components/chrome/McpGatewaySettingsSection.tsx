import React, { useCallback, useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import {
  Check,
  Copy,
  RefreshCw,
  ShieldCheck,
  Terminal,
  Trash2,
} from "lucide-react";
import { isTauriRuntime } from "../../api";
import { useI18n } from "../../i18n";

export interface McpCapabilityDomains {
  connections: boolean;
  sql: boolean;
  filesql: boolean;
  redis: boolean;
  k8s: boolean;
  s3: boolean;
  ssh: boolean;
  api: boolean;
  netdiag: boolean;
}

export interface McpGatewayConfig {
  enabled: boolean;
  prodReadOnlyLock: boolean;
  zeroTrustRedaction: boolean;
  allowedDomains: McpCapabilityDomains;
}

export interface McpUiStatusPayload {
  running: boolean;
  port: number | null;
  pid: number | null;
  startedAt: number | null;
  hostKind: string | null;
  appDataDir: string;
  bridgeFile: string;
  config: McpGatewayConfig;
  fsBinaryPath: string;
}

export interface McpAuditEntry {
  id: string;
  timestampMs: number;
  timestampIso: string;
  source: string;
  clientName: string;
  toolName: string;
  targetProfile: string;
  envTier: string;
  durationMs: number;
  status: "ok" | "blocked" | "error" | string;
  blockedReason?: string | null;
  redacted: boolean;
  redactionCount: number;
  summary: string;
}

type ClientTarget = "claude" | "cursor" | "antigravity";

const DEFAULT_CONFIG: McpGatewayConfig = {
  enabled: true,
  prodReadOnlyLock: true,
  zeroTrustRedaction: true,
  allowedDomains: {
    connections: true,
    sql: true,
    filesql: true,
    redis: true,
    k8s: true,
    s3: true,
    ssh: true,
    api: true,
    netdiag: true,
  },
};

const DOMAIN_ITEMS: {
  key: keyof McpCapabilityDomains;
  label: string;
  cliHint: string;
}[] = [
  { key: "connections", label: "连接清单元数据", cliHint: "fs connections list" },
  { key: "sql", label: "SQL 只读查询 & Schema", cliHint: "fs sql query" },
  { key: "filesql", label: "FileSQL 跨文件分析", cliHint: "fs filesql query" },
  { key: "redis", label: "Redis 键值巡检", cliHint: "fs redis inspect" },
  { key: "k8s", label: "Kubernetes 资源 & 日志", cliHint: "fs k8s inspect" },
  { key: "s3", label: "S3 / OSS 桶与对象", cliHint: "fs s3 ls" },
  { key: "ssh", label: "SSH 受控只读排障", cliHint: "fs ssh exec" },
  { key: "api", label: "API 请求执行", cliHint: "fs api run" },
  { key: "netdiag", label: "NetDiag 端口 & TLS", cliHint: "fs netdiag" },
];

export const McpGatewaySettingsSection: React.FC = () => {
  const { t } = useI18n();
  const [status, setStatus] = useState<McpUiStatusPayload>({
    running: false,
    port: null,
    pid: null,
    startedAt: null,
    hostKind: "tauri-desktop",
    appDataDir: "",
    bridgeFile: "",
    config: DEFAULT_CONFIG,
    fsBinaryPath: "fs",
  });
  const [selectedClient, setSelectedClient] = useState<ClientTarget>("claude");
  const [clientSnippet, setClientSnippet] = useState<string>("");
  const [auditEntries, setAuditEntries] = useState<McpAuditEntry[]>([]);
  const [copiedFlag, setCopiedFlag] = useState<string | null>(null);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);

  const loadStatusAndAudit = useCallback(async () => {
    if (!isTauriRuntime()) {
      setClientSnippet(
        JSON.stringify(
          {
            mcpServers: {
              fastshell: {
                command: "fs",
                args: ["mcp", "serve"],
              },
            },
          },
          null,
          2
        )
      );
      return;
    }
    try {
      const [st, aud] = await Promise.all([
        invoke<McpUiStatusPayload>("mcp_gateway_status"),
        invoke<McpAuditEntry[]>("mcp_gateway_audit_list", { limit: 60 }),
      ]);
      setStatus(st);
      setAuditEntries(aud);
    } catch (err) {
      setErrorMsg(String(err));
    }
  }, []);

  const loadClientSnippet = useCallback(async (client: ClientTarget) => {
    if (!isTauriRuntime()) return;
    try {
      const jsonText = await invoke<string>("mcp_gateway_client_config", {
        client,
      });
      setClientSnippet(jsonText);
    } catch (err) {
      setErrorMsg(String(err));
    }
  }, []);

  useEffect(() => {
    void loadStatusAndAudit();
    const timer = window.setInterval(() => {
      if (isTauriRuntime()) {
        void invoke<McpAuditEntry[]>("mcp_gateway_audit_list", { limit: 60 })
          .then(setAuditEntries)
          .catch(() => {});
      }
    }, 2500);
    return () => window.clearInterval(timer);
  }, [loadStatusAndAudit]);

  useEffect(() => {
    void loadClientSnippet(selectedClient);
  }, [selectedClient, loadClientSnippet]);

  const applyConfig = async (next: McpGatewayConfig) => {
    setErrorMsg(null);
    setStatus((prev) => ({ ...prev, config: next }));
    if (!isTauriRuntime()) return;
    try {
      const updated = await invoke<McpUiStatusPayload>(
        "mcp_gateway_set_config",
        { config: next }
      );
      setStatus(updated);
    } catch (err) {
      setErrorMsg(String(err));
    }
  };

  const handleCopy = async (text: string, tag: string) => {
    try {
      await navigator.clipboard.writeText(text);
      setCopiedFlag(tag);
      window.setTimeout(() => setCopiedFlag(null), 2000);
    } catch {
      // ignore clipboard restriction
    }
  };

  const handleClearAudit = async () => {
    if (!isTauriRuntime()) {
      setAuditEntries([]);
      return;
    }
    try {
      await invoke("mcp_gateway_audit_clear");
      setAuditEntries([]);
    } catch (err) {
      setErrorMsg(String(err));
    }
  };

  const cfg = status.config;

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
      {/* 1. Bridge Status & Master Toggle */}
      <div
        style={{
          padding: "10px 12px",
          borderRadius: 6,
          background: "var(--fs-listing)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 8,
        }}
      >
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 10,
          }}
        >
          <label
            style={{
              display: "inline-flex",
              alignItems: "center",
              gap: 8,
              fontSize: 12.5,
              fontWeight: 600,
              cursor: "pointer",
            }}
          >
            <input
              type="checkbox"
              checked={cfg.enabled}
              onChange={(e) =>
                void applyConfig({ ...cfg, enabled: e.target.checked })
              }
            />
            <ShieldCheck size={14} style={{ color: "var(--fs-accent)" }} />
            <span>{t("启用本机 MCP & CLI 零信任网关")}</span>
          </label>

          <span
            style={{
              fontSize: 11,
              fontFamily: "var(--fs-font-mono, monospace)",
              padding: "2px 8px",
              borderRadius: 999,
              background: "var(--fs-surface)",
              border: "1px solid var(--fs-track)",
              color: status.running ? "var(--fs-good, #4ade80)" : "var(--fs-muted)",
            }}
          >
            {status.running && status.port
              ? `● 127.0.0.1:${status.port} · 256-bit Bearer ON`
              : t("○ 已停止（离线工具仍可用）")}
          </span>
        </div>

        <div style={{ fontSize: 11, color: "var(--fs-muted)", lineHeight: 1.45 }}>
          {t("让 Claude Code、Cursor、Antigravity 与终端 fs CLI 直接复用 FastShell 已打通的 SSH 跳板隧道、K8s Port-Forward 与保险库密钥，外部 AI 全程零接触任何明文密码或私钥。")}
        </div>

        {errorMsg && (
          <div style={{ fontSize: 11, color: "var(--fs-warning)" }}>
            {errorMsg}
          </div>
        )}
      </div>

      {/* 2. Zero-Trust Guardrails */}
      <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
        <div style={{ fontSize: 12.5, fontWeight: 600 }}>
          {t("零信任安全护栏 (Zero-Trust Guardrails)")}
        </div>

        <label
          style={{
            padding: "9px 11px",
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "flex-start",
            justifyContent: "space-between",
            gap: 12,
            cursor: "pointer",
          }}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 2 }}>
            <span style={{ fontSize: 12, fontWeight: 600 }}>
              {t("PROD 生产环境强制只读锁 (Prod Read-Only Lock)")}
            </span>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("拦截可写 CTE SQL（WITH d AS (DELETE/UPDATE/INSERT/MERGE ...)）、Redis 写与阻塞命令、SSH 危险命令与注入，并拒绝 PROD 非只读 API 调用。")}
            </span>
          </div>
          <input
            type="checkbox"
            checked={cfg.prodReadOnlyLock}
            onChange={(e) =>
              void applyConfig({ ...cfg, prodReadOnlyLock: e.target.checked })
            }
          />
        </label>

        <label
          style={{
            padding: "9px 11px",
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "flex-start",
            justifyContent: "space-between",
            gap: 12,
            cursor: "pointer",
          }}
        >
          <div style={{ display: "flex", flexDirection: "column", gap: 2 }}>
            <span style={{ fontSize: 12, fontWeight: 600 }}>
              {t("零信任无回溯输出脱敏器 (Zero-Trust Output Redactor)")}
            </span>
            <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t("自动脱敏 PEM/OpenSSH 私钥块、URI 连接串密码、Bearer/JWT、sk-/ghp_/AKIA 令牌与内联 password/secret 字段。")}
            </span>
          </div>
          <input
            type="checkbox"
            checked={cfg.zeroTrustRedaction}
            onChange={(e) =>
              void applyConfig({ ...cfg, zeroTrustRedaction: e.target.checked })
            }
          />
        </label>
      </div>

      {/* 3. Capability Domains */}
      <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
        <div style={{ fontSize: 12.5, fontWeight: 600 }}>
          {t("允许暴露的能力域 (Capability Domains)")}
        </div>
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "repeat(3, minmax(0, 1fr))",
            gap: 6,
          }}
        >
          {DOMAIN_ITEMS.map((item) => {
            const checked = cfg.allowedDomains[item.key];
            return (
              <label
                key={item.key}
                style={{
                  padding: "7px 9px",
                  borderRadius: 5,
                  background: checked ? "var(--fs-selected)" : "var(--fs-listing)",
                  border: `1px solid ${
                    checked ? "var(--fs-accent)" : "var(--fs-track)"
                  }`,
                  display: "flex",
                  alignItems: "center",
                  gap: 7,
                  cursor: "pointer",
                  fontSize: 11.5,
                }}
              >
                <input
                  type="checkbox"
                  checked={checked}
                  onChange={(e) =>
                    void applyConfig({
                      ...cfg,
                      allowedDomains: {
                        ...cfg.allowedDomains,
                        [item.key]: e.target.checked,
                      },
                    })
                  }
                />
                <div style={{ minWidth: 0 }}>
                  <div
                    style={{
                      fontWeight: 600,
                      whiteSpace: "nowrap",
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                    }}
                  >
                    {t(item.label)}
                  </div>
                  <div
                    style={{
                      fontSize: 10,
                      color: "var(--fs-muted)",
                      fontFamily: "var(--fs-font-mono, monospace)",
                    }}
                  >
                    {item.cliHint}
                  </div>
                </div>
              </label>
            );
          })}
        </div>
      </div>

      {/* 4. One-Click MCP JSON Config */}
      <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
          }}
        >
          <span style={{ fontSize: 12.5, fontWeight: 600 }}>
            {t("一键复制 MCP 客户端配置")}
          </span>
          <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
            {(
              [
                ["claude", "Claude Code"],
                ["cursor", "Cursor"],
                ["antigravity", "Antigravity"],
              ] as [ClientTarget, string][]
            ).map(([id, title]) => (
              <button
                key={id}
                type="button"
                className={
                  selectedClient === id ? "fs-btn fs-btn-primary" : "fs-btn"
                }
                style={{ fontSize: 11, padding: "2px 8px" }}
                onClick={() => setSelectedClient(id)}
              >
                {title}
              </button>
            ))}
            <button
              type="button"
              className="fs-btn"
              style={{
                fontSize: 11,
                padding: "2px 8px",
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
              }}
              onClick={() => void handleCopy(clientSnippet, "mcp-json")}
            >
              {copiedFlag === "mcp-json" ? (
                <Check size={12} />
              ) : (
                <Copy size={12} />
              )}
              <span>{copiedFlag === "mcp-json" ? t("已复制") : t("复制 JSON")}</span>
            </button>
          </div>
        </div>

        <pre
          style={{
            margin: 0,
            padding: "9px 11px",
            borderRadius: 6,
            background: "var(--fs-listing)",
            border: "1px solid var(--fs-track)",
            fontSize: 11,
            fontFamily: "var(--fs-font-mono, monospace)",
            overflowX: "auto",
            userSelect: "text",
          }}
        >
          {clientSnippet}
        </pre>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            fontSize: 11,
            color: "var(--fs-muted)",
          }}
        >
          <span style={{ display: "inline-flex", alignItems: "center", gap: 5 }}>
            <Terminal size={12} />
            {t("fs CLI 路径:")} <code>{status.fsBinaryPath}</code>
          </span>
          <button
            type="button"
            className="fs-btn"
            style={{ fontSize: 10.5, padding: "1px 7px" }}
            onClick={() =>
              void handleCopy(status.fsBinaryPath, "fs-path")
            }
          >
            {copiedFlag === "fs-path" ? t("已复制路径") : t("复制路径")}
          </button>
        </div>
      </div>

      {/* 5. Real-Time Audit Ledger */}
      <div style={{ display: "flex", flexDirection: "column", gap: 7 }}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
          }}
        >
          <span style={{ fontSize: 12.5, fontWeight: 600 }}>
            {t("MCP & CLI 实时调用审计账本 (%lld)", auditEntries.length)}
          </span>
          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            <button
              type="button"
              className="fs-btn"
              style={{
                fontSize: 11,
                padding: "2px 8px",
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
              }}
              onClick={() => void loadStatusAndAudit()}
            >
              <RefreshCw size={11} />
              <span>{t("刷新")}</span>
            </button>
            <button
              type="button"
              className="fs-btn"
              disabled={auditEntries.length === 0}
              style={{
                fontSize: 11,
                padding: "2px 8px",
                display: "inline-flex",
                alignItems: "center",
                gap: 4,
              }}
              onClick={() => void handleClearAudit()}
            >
              <Trash2 size={11} />
              <span>{t("清空")}</span>
            </button>
          </div>
        </div>

        {auditEntries.length === 0 ? (
          <div
            style={{
              padding: "10px 12px",
              borderRadius: 6,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              fontSize: 11,
              color: "var(--fs-muted)",
            }}
          >
            {t("暂无 MCP 或 fs CLI 调用记录。")}
          </div>
        ) : (
          <div style={{ display: "flex", flexDirection: "column", gap: 5 }}>
            {auditEntries.slice(0, 35).map((item) => {
              const blocked = item.status === "blocked";
              return (
                <div
                  key={item.id}
                  style={{
                    padding: "7px 9px",
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                    border: `1px solid ${
                      blocked ? "var(--fs-warning)" : "var(--fs-track)"
                    }`,
                    fontSize: 11,
                    display: "flex",
                    flexDirection: "column",
                    gap: 3,
                  }}
                >
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 6,
                      flexWrap: "wrap",
                    }}
                  >
                    <span
                      style={{
                        fontWeight: 700,
                        fontFamily: "var(--fs-font-mono, monospace)",
                        color: blocked
                          ? "var(--fs-warning)"
                          : "var(--fs-good, #4ade80)",
                      }}
                    >
                      {item.status.toUpperCase()}
                    </span>
                    <span
                      style={{
                        fontWeight: 600,
                        fontFamily: "var(--fs-font-mono, monospace)",
                      }}
                    >
                      [{item.source.toUpperCase()}] {item.toolName}
                    </span>
                    {item.targetProfile && item.targetProfile !== "-" && (
                      <span style={{ color: "var(--fs-muted)" }}>
                        → {item.targetProfile}
                      </span>
                    )}
                    {item.envTier && (
                      <span
                        style={{
                          fontWeight: 700,
                          color:
                            item.envTier === "PROD"
                              ? "var(--fs-warning)"
                              : "var(--fs-accent)",
                        }}
                      >
                        {item.envTier}
                      </span>
                    )}
                    {item.redacted && (
                      <span style={{ color: "var(--fs-accent)", fontWeight: 600 }}>
                        REDACTED({item.redactionCount})
                      </span>
                    )}
                    <span
                      style={{
                        marginLeft: "auto",
                        color: "var(--fs-muted)",
                        fontFamily: "var(--fs-font-mono, monospace)",
                        fontSize: 10.5,
                      }}
                    >
                      {item.durationMs} ms · {item.timestampIso.slice(-13)}
                    </span>
                  </div>
                  <div
                    style={{
                      fontFamily: "var(--fs-font-mono, monospace)",
                      color: blocked ? "var(--fs-warning)" : "var(--fs-muted)",
                      wordBreak: "break-all",
                    }}
                  >
                    {item.blockedReason || item.summary}
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </div>
    </div>
  );
};
