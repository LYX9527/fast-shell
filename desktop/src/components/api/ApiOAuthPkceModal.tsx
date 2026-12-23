import React, { useState } from "react";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, ExternalLink, KeyRound } from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import { ApiSheetFrame } from "./apiModels";

export interface ApiOAuthPkceModalProps {
  open: boolean;
  onClose: () => void;
  onTokenAcquired: (accessToken: string) => Promise<void>;
  onToast: (msg: string) => void;
}

interface PkceChallengeSession {
  authUrl: string;
  verifier: string;
  state: string;
  redirectUri: string;
}

function toBase64Url(bytes: Uint8Array): string {
  let bin = "";
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function generateRandomBase64Url(byteLen = 32): string {
  const buf = new Uint8Array(byteLen);
  crypto.getRandomValues(buf);
  return toBase64Url(buf);
}

async function computeS256Challenge(verifier: string): Promise<string> {
  const data = new TextEncoder().encode(verifier);
  const digest = await crypto.subtle.digest("SHA-256", data);
  return toBase64Url(new Uint8Array(digest));
}

export const ApiOAuthPkceModal: React.FC<ApiOAuthPkceModalProps> = ({
  open,
  onClose,
  onTokenAcquired,
  onToast,
}) => {
  const { t } = useI18n();
  const [authEndpoint, setAuthEndpoint] = useState("");
  const [tokenEndpoint, setTokenEndpoint] = useState("");
  const [clientId, setClientId] = useState("");
  const [redirectUri, setRedirectUri] = useState(
    "fastshell-api://oauth/callback"
  );
  const [scope, setScope] = useState("");
  const [pkce, setPkce] = useState<PkceChallengeSession | null>(null);
  const [callbackOrCode, setCallbackOrCode] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!open) return null;

  const buildAuthorizationSession = async () => {
    setError(null);
    const authEp = authEndpoint.trim();
    const tokEp = tokenEndpoint.trim();
    const cid = clientId.trim();
    const redir = redirectUri.trim() || "fastshell-api://oauth/callback";
    if (!authEp || !tokEp || !cid) {
      setError(t("请填写授权端点、令牌端点与客户端 ID。"));
      return;
    }
    let parsedAuth: URL;
    try {
      parsedAuth = new URL(authEp);
      new URL(tokEp);
    } catch {
      setError(t("请输入有效的 HTTPS 端点，不可包含账号、密码或片段。"));
      return;
    }
    const verifier = generateRandomBase64Url(32);
    const state = generateRandomBase64Url(24);
    const challenge = await computeS256Challenge(verifier);

    parsedAuth.searchParams.set("response_type", "code");
    parsedAuth.searchParams.set("client_id", cid);
    parsedAuth.searchParams.set("redirect_uri", redir);
    parsedAuth.searchParams.set("state", state);
    parsedAuth.searchParams.set("code_challenge", challenge);
    parsedAuth.searchParams.set("code_challenge_method", "S256");
    if (scope.trim()) {
      parsedAuth.searchParams.set("scope", scope.trim());
    }

    const session: PkceChallengeSession = {
      authUrl: parsedAuth.toString(),
      verifier,
      state,
      redirectUri: redir,
    };
    setPkce(session);
    try {
      await Backend.openSystemTarget(session.authUrl);
    } catch {
      // User can also copy the URL directly
    }
  };

  const exchangeToken = async () => {
    if (!pkce) return;
    setError(null);
    const raw = callbackOrCode.trim();
    if (!raw) {
      setError(t("请粘贴回调 URL 或授权码 (code)。"));
      return;
    }

    let code = raw;
    if (raw.includes("://") || raw.includes("code=")) {
      try {
        const qIdx = raw.indexOf("?");
        const qs = qIdx >= 0 ? raw.slice(qIdx + 1).split("#")[0] : raw;
        const params = new URLSearchParams(qs);
        const errParam = params.get("error");
        if (errParam) {
          setError(`${t("授权未获批准。请检查客户端配置和权限范围。")} (${errParam})`);
          return;
        }
        const returnedState = params.get("state");
        if (returnedState && returnedState !== pkce.state) {
          setError(t("授权回调 state 校验不匹配，请重新发起授权。"));
          return;
        }
        const extracted = params.get("code");
        if (!extracted) {
          setError(t("回调地址中未找到 code 参数。"));
          return;
        }
        code = extracted;
      } catch {
        setError(t("授权回调无效，请检查注册的回调 URI，再重新授权。"));
        return;
      }
    }

    setBusy(true);
    try {
      const formBody = new URLSearchParams({
        grant_type: "authorization_code",
        client_id: clientId.trim(),
        code,
        redirect_uri: pkce.redirectUri,
        code_verifier: pkce.verifier,
      }).toString();

      const res = await callBackend<{
        status: number;
        body: string;
      }>("api_send_request", {
        req: {
          method: "POST",
          url: tokenEndpoint.trim(),
          headers: [
            ["Content-Type", "application/x-www-form-urlencoded"],
            ["Accept", "application/json"],
          ],
          body: formBody,
          caPem: "",
          timeoutMs: 20000,
          expectedStatus: null,
          expectedContains: "",
          followsRedirects: false,
        },
      });

      if (res.status < 200 || res.status >= 300) {
        setError(`${t("未能获取有效的 Bearer 令牌。请检查令牌端点和客户端配置。")} (HTTP ${res.status})`);
        return;
      }
      const parsed = JSON.parse(res.body) as {
        access_token?: string;
        error?: string;
        error_description?: string;
      };
      if (parsed.error || !parsed.access_token) {
        setError(
          parsed.error_description ||
            parsed.error ||
            t("未能获取有效的 Bearer 令牌。请检查令牌端点和客户端配置。")
        );
        return;
      }
      await onTokenAcquired(parsed.access_token);
      onToast(t("已获取并保存 OAuth 2.0 访问令牌"));
      onClose();
    } catch (e) {
      setError(String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <ApiSheetFrame
      title={t("OAuth 2.0 授权")}
      note={t(
        "使用支持 PKCE（S256）的公共客户端，不需要客户端密钥。令牌过期后需重新授权。"
      )}
      width={500}
      onClose={onClose}
      actions={
        <>
          <button className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            className="fs-btn"
            disabled={
              busy ||
              !authEndpoint.trim() ||
              !tokenEndpoint.trim() ||
              !clientId.trim()
            }
            onClick={() => void buildAuthorizationSession()}
          >
            <ExternalLink size={12} /> {t("在浏览器授权")}
          </button>
          {pkce && (
            <button
              className="fs-btn fs-btn-primary"
              disabled={busy || !callbackOrCode.trim()}
              onClick={() => void exchangeToken()}
            >
              <KeyRound size={12} />{" "}
              {busy ? t("正在交换访问令牌…") : t("交换访问令牌")}
            </button>
          )}
        </>
      }
    >
      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {t("授权端点")}
        </span>
        <input
          className="fs-input fs-mono"
          placeholder="https://auth.example.com/oauth2/authorize"
          value={authEndpoint}
          onChange={(e) => setAuthEndpoint(e.target.value)}
        />

        <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {t("令牌端点")}
        </span>
        <input
          className="fs-input fs-mono"
          placeholder="https://auth.example.com/oauth2/token"
          value={tokenEndpoint}
          onChange={(e) => setTokenEndpoint(e.target.value)}
        />

        <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8 }}>
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
              {t("客户端 ID")}
            </span>
            <input
              className="fs-input fs-mono"
              placeholder="Client ID"
              value={clientId}
              onChange={(e) => setClientId(e.target.value)}
            />
          </div>
          <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
            <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
              {t("权限范围（可选）")}
            </span>
            <input
              className="fs-input fs-mono"
              placeholder={t("多个 scope 用空格分隔")}
              value={scope}
              onChange={(e) => setScope(e.target.value)}
            />
          </div>
        </div>

        <span style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
          {t("将此回调 URI 注册到 OAuth 客户端：")}
        </span>
        <div style={{ display: "flex", gap: 6 }}>
          <input
            className="fs-input fs-mono"
            style={{ flex: 1, color: "var(--fs-accent)" }}
            value={redirectUri}
            onChange={(e) => setRedirectUri(e.target.value)}
          />
          <button
            type="button"
            className="fs-btn compact"
            onClick={async () => {
              await writeText(redirectUri);
              onToast(t("common.copied"));
            }}
          >
            <Copy size={11} />
          </button>
        </div>
      </div>

      {pkce && (
        <div
          style={{
            marginTop: 4,
            padding: 9,
            borderRadius: 5,
            background: "var(--fs-listing)",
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
              justifyContent: "space-between",
              fontSize: 11,
            }}
          >
            <span style={{ color: "var(--fs-good)", fontWeight: 600 }}>
              PKCE (S256) {t("授权链接已生成")}
            </span>
            <button
              type="button"
              className="fs-btn compact"
              onClick={async () => {
                await writeText(pkce.authUrl);
                onToast(t("common.copied"));
              }}
            >
              <Copy size={11} /> {t("复制授权链接")}
            </button>
          </div>
          <input
            className="fs-input fs-mono"
            placeholder={t("粘贴授权完成后的回调 URL 或 code 参数值")}
            value={callbackOrCode}
            onChange={(e) => setCallbackOrCode(e.target.value)}
          />
        </div>
      )}

      {error && (
        <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>{error}</div>
      )}
    </ApiSheetFrame>
  );
};
