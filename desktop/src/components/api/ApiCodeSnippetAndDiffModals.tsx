import React, { useState } from "react";
import { createPortal } from "react-dom";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, KeyRound, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ApiPreRequestOAuthConfig,
  ApiRequestModel,
} from "../../types";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import {
  WorkbenchSegmented,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";
import { buildApiCurlString, buildFinalApiUrl } from "./apiModels";

export {
  ApiResponseDiffAndAiModal,
  mergeCollectionIncremental,
} from "./ApiResponseDiffAndAiModal";

export type CodeSnippetLang =
  | "curl"
  | "typescript"
  | "python"
  | "go"
  | "rust"
  | "java";

export function generateApiCodeSnippet(
  req: ApiRequestModel,
  lang: CodeSnippetLang
): string {
  if (lang === "curl") return buildApiCurlString(req, true);
  const url = buildFinalApiUrl(req, {});
  const hdrs = req.headers.filter((h) => h.enabled && h.key.trim());
  const body = req.bodyKind !== "none" ? req.body : "";

  if (lang === "typescript") {
    const hdrObj = Object.fromEntries(hdrs.map((h) => [h.key.trim(), h.value]));
    return `const response = await fetch(${JSON.stringify(url)}, {\n  method: ${JSON.stringify(
      req.method
    )},\n  headers: ${JSON.stringify(hdrObj, null, 4)},\n${
      body ? `  body: ${JSON.stringify(body)},\n` : ""
    }});\nconst data = await response.json();\nconsole.log(response.status, data);`;
  }
  if (lang === "python") {
    const hdrObj = Object.fromEntries(hdrs.map((h) => [h.key.trim(), h.value]));
    return `import requests\n\nresp = requests.request(\n    ${JSON.stringify(
      req.method
    )},\n    ${JSON.stringify(url)},\n    headers=${JSON.stringify(hdrObj, null, 4)},${
      body ? `\n    data=${JSON.stringify(body)},` : ""
    }\n    timeout=${req.timeoutSec || 30},\n)\nprint(resp.status_code, resp.text)`;
  }
  if (lang === "go") {
    const hLines = hdrs
      .map(
        (h) =>
          `\treq.Header.Set(${JSON.stringify(h.key.trim())}, ${JSON.stringify(
            h.value
          )})`
      )
      .join("\n");
    return `package main\n\nimport (\n\t"fmt"\n\t"io"\n\t"net/http"\n\t"strings"\n)\n\nfunc main() {\n\tbody := strings.NewReader(${JSON.stringify(
      body
    )})\n\treq, _ := http.NewRequest(${JSON.stringify(
      req.method
    )}, ${JSON.stringify(url)}, body)\n${hLines}\n\tresp, err := http.DefaultClient.Do(req)\n\tif err != nil {\n\t\tpanic(err)\n\t}\n\tdefer resp.Body.Close()\n\traw, _ := io.ReadAll(resp.Body)\n\tfmt.Println(resp.StatusCode, string(raw))\n}`;
  }
  if (lang === "rust") {
    const hLines = hdrs
      .map(
        (h) =>
          `        .header(${JSON.stringify(h.key.trim())}, ${JSON.stringify(
            h.value
          )})`
      )
      .join("\n");
    return `#[tokio::main]\nasync fn main() -> Result<(), Box<dyn std::error::Error>> {\n    let client = reqwest::Client::new();\n    let resp = client\n        .request(reqwest::Method::from_bytes(b"${req.method}")?, ${JSON.stringify(
      url
    )})\n${hLines}${
      body ? `\n        .body(${JSON.stringify(body)})` : ""
    }\n        .send()\n        .await?;\n    println!("{} {}", resp.status(), resp.text().await?);\n    Ok(())\n}`;
  }
  // Java 11+ HttpClient
  const jHeaders = hdrs
    .map(
      (h) =>
        `        .header(${JSON.stringify(h.key.trim())}, ${JSON.stringify(
          h.value
        )})`
    )
    .join("\n");
  return `var client = java.net.http.HttpClient.newHttpClient();\nvar req = java.net.http.HttpRequest.newBuilder()\n        .uri(java.net.URI.create(${JSON.stringify(
    url
  )}))\n${jHeaders}\n        .method(${JSON.stringify(req.method)}, ${
    body
      ? `java.net.http.HttpRequest.BodyPublishers.ofString(${JSON.stringify(body)})`
      : "java.net.http.HttpRequest.BodyPublishers.noBody()"
  })\n        .build();\nvar res = client.send(req, java.net.http.HttpResponse.BodyHandlers.ofString());\nSystem.out.println(res.statusCode() + " " + res.body());`;
}

export const ApiCodeSnippetModal: React.FC<{
  open: boolean;
  request: ApiRequestModel;
  onClose: () => void;
  onToast: (msg: string) => void;
}> = ({ open, request, onClose, onToast }) => {
  const { t } = useI18n();
  const [lang, setLang] = useState<CodeSnippetLang>("curl");
  if (!open) return null;
  const code = generateApiCodeSnippet(request, lang);

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 650, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 15 }}>{t("api.codeGenBtn")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <WorkbenchSegmented
          value={lang}
          onChange={setLang}
          options={[
            { value: "curl", label: "cURL" },
            { value: "go", label: "Go" },
            { value: "python", label: "Python" },
            { value: "typescript", label: "TypeScript" },
            { value: "rust", label: "Rust" },
            { value: "java", label: "Java" },
          ]}
        />

        <SyntaxCodeEditor
          readOnly
          language={lang === "curl" ? "shell" : "plain"}
          minHeight={240}
          maxHeight={360}
          value={code}
          onChange={() => {}}
        />

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button
            type="button"
            className="fs-btn fs-btn-primary compact"
            onClick={async () => {
              await writeText(code);
              onToast(t("common.copied"));
            }}
          >
            <Copy size={11} />
            <span>{t("common.copy")}</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const ApiPreRequestOAuthModal: React.FC<{
  open: boolean;
  config?: ApiPreRequestOAuthConfig | null;
  onSave: (cfg: ApiPreRequestOAuthConfig) => void;
  onClose: () => void;
}> = ({ open, config, onSave, onClose }) => {
  const { t } = useI18n();
  const [draft, setDraft] = useState<ApiPreRequestOAuthConfig>(
    () =>
      config || {
        enabled: false,
        grantType: "client_credentials",
        tokenUrl: "",
        clientId: "",
        clientSecret: "",
        scope: "",
        tokenJsonPath: "access_token",
        targetHeader: "Authorization",
      }
  );
  if (!open) return null;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{ width: 470, padding: 16, gap: 10 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div style={{ display: "flex", justifyContent: "space-between" }}>
          <strong style={{ fontSize: 15 }}>{t("api.oauthPreReqBtn")}</strong>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={14} />
          </button>
        </div>

        <WorkbenchSwitch
          checked={draft.enabled}
          onChange={(enabled) => setDraft({ ...draft, enabled })}
          label="Enable Pre-Request OAuth2 client_credentials Auto-Refresh"
        />

        <input
          className="fs-input fs-mono"
          placeholder="Token Endpoint (https://auth.example.com/oauth/token)"
          value={draft.tokenUrl}
          onChange={(e) => setDraft({ ...draft, tokenUrl: e.target.value })}
        />
        <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 8 }}>
          <input
            className="fs-input fs-mono"
            placeholder="client_id"
            value={draft.clientId}
            onChange={(e) => setDraft({ ...draft, clientId: e.target.value })}
          />
          <input
            type="password"
            className="fs-input fs-mono"
            placeholder="client_secret"
            value={draft.clientSecret}
            onChange={(e) =>
              setDraft({ ...draft, clientSecret: e.target.value })
            }
          />
        </div>
        <input
          className="fs-input fs-mono"
          placeholder="Scope (optional)"
          value={draft.scope || ""}
          onChange={(e) => setDraft({ ...draft, scope: e.target.value })}
        />

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => {
              onSave(draft);
              onClose();
            }}
          >
            <KeyRound size={11} />
            <span>{t("common.save")}</span>
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};
