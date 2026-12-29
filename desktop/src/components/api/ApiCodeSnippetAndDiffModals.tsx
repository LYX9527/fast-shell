import React, { useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, KeyRound, X } from "lucide-react";
import { Backend, isTauriRuntime, utf8ToBase64 } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ApiAuthConfig,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiPreRequestOAuthConfig,
  ApiRequestModel,
} from "../../types";
import { SyntaxCodeEditor } from "../chrome/SyntaxCodeEditor";
import {
  WorkbenchSegmented,
  WorkbenchSwitch,
} from "../common/WorkbenchControls";
import {
  buildApiCurlString,
  buildFinalApiUrl,
  invalidatePreOAuthTokenCache,
  preOauthSecretKey,
  resolveEnvironmentVariables,
  resolveInheritedAuth,
  resolveSyncEnvVars,
  substituteApiVars,
} from "./apiModels";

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

export interface CodeSnippetGenerateOptions {
  envVars?: Record<string, string>;
  resolvedAuth?: ApiAuthConfig;
  authSecret?: string | null;
}

export function generateApiCodeSnippet(
  req: ApiRequestModel,
  lang: CodeSnippetLang,
  options?: CodeSnippetGenerateOptions
): string {
  const vars = options?.envVars || {};
  const auth = options?.resolvedAuth || req.auth;
  const resolvedSecret = options?.authSecret
    ? substituteApiVars(options.authSecret, vars)
    : null;

  if (lang === "curl") {
    return buildApiCurlString(req, true, {
      envVars: vars,
      resolvedAuth: auth,
      authSecret: resolvedSecret,
    });
  }

  const method =
    req.bodyKind === "graphql"
      ? "POST"
      : (substituteApiVars(req.method || "GET", vars) || "GET").toUpperCase();
  const isHead = method === "HEAD";
  let url = buildFinalApiUrl(req, vars, { preserveTemplates: true });
  const hdrs: [string, string][] = req.headers
    .filter((h) => h.enabled && h.key.trim())
    .map((h) => [
      substituteApiVars(h.key.trim(), vars),
      substituteApiVars(h.value, vars),
    ]);

  const hasHeader = (name: string) =>
    hdrs.some(([k]) => k.toLowerCase() === name.toLowerCase());

  let basicAuthPair: { user: string; pass: string } | null = null;
  if (auth.kind === "bearer") {
    const tok = resolvedSecret || "{{BEARER_TOKEN}}";
    if (!hasHeader("Authorization")) {
      hdrs.push(["Authorization", `Bearer ${tok}`]);
    }
  } else if (auth.kind === "basic") {
    const user = substituteApiVars(auth.username || "", vars);
    const pass = resolvedSecret || "{{BASIC_PASSWORD}}";
    basicAuthPair = { user, pass };
    if (
      !hasHeader("Authorization") &&
      (lang === "typescript" || lang === "java")
    ) {
      hdrs.push(["Authorization", `Basic ${utf8ToBase64(`${user}:${pass}`)}`]);
    }
  } else if (auth.kind === "apiKey") {
    const kName = substituteApiVars(auth.key || "X-API-Key", vars);
    const kVal = resolvedSecret || "{{API_KEY}}";
    if (auth.inQuery) {
      url +=
        (url.includes("?") ? "&" : "?") +
        `${encodeURIComponent(kName)}=${encodeURIComponent(kVal)}`;
    } else if (!hasHeader(kName)) {
      hdrs.push([kName, kVal]);
    }
  }

  const activeForm = isHead
    ? []
    : req.form
        .filter((f) => f.enabled && (f.key.trim() || Boolean(f.filePath)))
        .map((f) => ({
          key: substituteApiVars(f.key.trim(), vars),
          value: substituteApiVars(f.value, vars),
          filePath: f.filePath
            ? substituteApiVars(f.filePath, vars)
            : undefined,
        }));

  let rawBody = "";
  if (!isHead) {
    if (req.bodyKind === "json") {
      const expanded = substituteApiVars(req.body, vars);
      if (expanded.trim().length > 0) {
        if (!hasHeader("Content-Type")) {
          hdrs.push(["Content-Type", "application/json"]);
        }
        rawBody = expanded;
      }
    } else if (req.bodyKind === "text") {
      const expanded = substituteApiVars(req.body, vars);
      if (expanded.length > 0) {
        if (!hasHeader("Content-Type")) {
          const isXml = expanded.trimStart().startsWith("<");
          hdrs.push([
            "Content-Type",
            isXml
              ? "application/xml; charset=utf-8"
              : "text/plain; charset=utf-8",
          ]);
        }
        rawBody = expanded;
      }
    } else if (req.bodyKind === "graphql") {
      const expanded = substituteApiVars(req.body, vars);
      if (expanded.trim().length > 0) {
        if (!hasHeader("Content-Type")) {
          hdrs.push(["Content-Type", "application/json"]);
        }
        let parsedVars: unknown = {};
        try {
          const vRaw = substituteApiVars(
            req.graphQLVariables || "",
            vars
          ).trim();
          parsedVars = vRaw ? JSON.parse(vRaw) : {};
        } catch {
          parsedVars = {};
        }
        rawBody = JSON.stringify({
          query: expanded,
          variables: parsedVars,
        });
      }
    } else if (req.bodyKind === "form" && activeForm.length > 0) {
      if (!hasHeader("Content-Type")) {
        hdrs.push(["Content-Type", "application/x-www-form-urlencoded"]);
      }
      rawBody = activeForm
        .map(
          (f) => `${encodeURIComponent(f.key)}=${encodeURIComponent(f.value)}`
        )
        .join("&");
    }
  }

  const filteredMultipartHdrs =
    req.bodyKind === "multipart"
      ? hdrs.filter(([k]) => k.toLowerCase() !== "content-type")
      : hdrs;

  if (lang === "typescript") {
    const hdrObj = Object.fromEntries(filteredMultipartHdrs);
    if (req.bodyKind === "multipart") {
      const hasFiles = activeForm.some((f) => Boolean(f.filePath));
      const importLine = hasFiles
        ? 'import { openAsBlob } from "node:fs";\nimport { basename } from "node:path";\n\n'
        : "";
      const formLines = activeForm
        .map((f) =>
          f.filePath
            ? `form.append(${JSON.stringify(f.key)}, await openAsBlob(${JSON.stringify(
                f.filePath
              )}), basename(${JSON.stringify(f.filePath)}));`
            : `form.append(${JSON.stringify(f.key)}, ${JSON.stringify(f.value)});`
        )
        .join("\n");
      return `${importLine}const form = new FormData();\n${formLines}\n\nconst response = await fetch(${JSON.stringify(
        url
      )}, {\n  method: ${JSON.stringify(method)},\n  headers: ${JSON.stringify(
        hdrObj,
        null,
        4
      )},\n  body: form,\n});\nconst data = await response.text();\nconsole.log(response.status, data);`;
    }
    if (req.bodyKind === "form") {
      const pairsJson = JSON.stringify(
        activeForm.map((f) => [f.key, f.value]),
        null,
        2
      );
      return `const body = new URLSearchParams(${pairsJson});\nconst response = await fetch(${JSON.stringify(
        url
      )}, {\n  method: ${JSON.stringify(method)},\n  headers: ${JSON.stringify(
        hdrObj,
        null,
        4
      )},\n  body,\n});\nconst data = await response.text();\nconsole.log(response.status, data);`;
    }
    return `const response = await fetch(${JSON.stringify(url)}, {\n  method: ${JSON.stringify(
      method
    )},\n  headers: ${JSON.stringify(hdrObj, null, 4)},\n${
      rawBody ? `  body: ${JSON.stringify(rawBody)},\n` : ""
    }});\nconst data = await response.json();\nconsole.log(response.status, data);`;
  }

  if (lang === "python") {
    const pyHeaders =
      req.bodyKind === "form"
        ? filteredMultipartHdrs.filter(
            ([k]) => k.toLowerCase() !== "content-type"
          )
        : filteredMultipartHdrs;
    const hdrObj = Object.fromEntries(pyHeaders);
    const authLine = basicAuthPair
      ? `\n    auth=(${JSON.stringify(basicAuthPair.user)}, ${JSON.stringify(
          basicAuthPair.pass
        )}),`
      : "";
    if (req.bodyKind === "multipart") {
      const textFields = activeForm.filter((f) => !f.filePath);
      const fileFields = activeForm.filter((f) => Boolean(f.filePath));
      const dataArg =
        textFields.length > 0
          ? `\n    data=[${textFields
              .map((f) => `(${JSON.stringify(f.key)}, ${JSON.stringify(f.value)})`)
              .join(", ")}],`
          : "";
      const filesArg =
        fileFields.length > 0
          ? `\n    files=[${fileFields
              .map(
                (f) =>
                  `(${JSON.stringify(f.key)}, open(${JSON.stringify(
                    f.filePath
                  )}, "rb"))`
              )
              .join(", ")}],`
          : "";
      return `import requests\n\nresp = requests.request(\n    ${JSON.stringify(
        method
      )},\n    ${JSON.stringify(url)},\n    headers=${JSON.stringify(
        hdrObj,
        null,
        4
      )},${authLine}${dataArg}${filesArg}\n    timeout=${
        req.timeoutSec || 30
      },\n)\nprint(resp.status_code, resp.text)`;
    }
    if (req.bodyKind === "form") {
      const dataTuples = activeForm
        .map((f) => `(${JSON.stringify(f.key)}, ${JSON.stringify(f.value)})`)
        .join(", ");
      return `import requests\n\nresp = requests.request(\n    ${JSON.stringify(
        method
      )},\n    ${JSON.stringify(url)},\n    headers=${JSON.stringify(
        hdrObj,
        null,
        4
      )},${authLine}\n    data=[${dataTuples}],\n    timeout=${
        req.timeoutSec || 30
      },\n)\nprint(resp.status_code, resp.text)`;
    }
    return `import requests\n\nresp = requests.request(\n    ${JSON.stringify(
      method
    )},\n    ${JSON.stringify(url)},\n    headers=${JSON.stringify(
      hdrObj,
      null,
      4
    )},${authLine}${
      rawBody ? `\n    data=${JSON.stringify(rawBody)},` : ""
    }\n    timeout=${req.timeoutSec || 30},\n)\nprint(resp.status_code, resp.text)`;
  }

  if (lang === "go") {
    const hLines = filteredMultipartHdrs
      .map(
        ([k, v]) =>
          `\treq.Header.Set(${JSON.stringify(k)}, ${JSON.stringify(v)})`
      )
      .join("\n");
    const basicLine = basicAuthPair
      ? `\n\treq.SetBasicAuth(${JSON.stringify(
          basicAuthPair.user
        )}, ${JSON.stringify(basicAuthPair.pass)})`
      : "";
    if (req.bodyKind === "multipart") {
      const hasFiles = activeForm.some((f) => Boolean(f.filePath));
      const extraImports = hasFiles
        ? '\t"mime/multipart"\n\t"os"\n\t"path/filepath"'
        : '\t"mime/multipart"';
      const fieldLines = activeForm
        .map((f, idx) =>
          f.filePath
            ? `\tf${idx}, err := os.Open(${JSON.stringify(
                f.filePath
              )})\n\tif err != nil {\n\t\tpanic(err)\n\t}\n\tdefer f${idx}.Close()\n\tfw${idx}, _ := mw.CreateFormFile(${JSON.stringify(
                f.key
              )}, filepath.Base(${JSON.stringify(
                f.filePath
              )}))\n\t_, _ = io.Copy(fw${idx}, f${idx})`
            : `\t_ = mw.WriteField(${JSON.stringify(f.key)}, ${JSON.stringify(
                f.value
              )})`
        )
        .join("\n");
      return `package main\n\nimport (\n\t"bytes"\n\t"fmt"\n\t"io"\n${extraImports}\n\t"net/http"\n)\n\nfunc main() {\n\tvar buf bytes.Buffer\n\tmw := multipart.NewWriter(&buf)\n${fieldLines}\n\t_ = mw.Close()\n\treq, _ := http.NewRequest(${JSON.stringify(
        method
      )}, ${JSON.stringify(
        url
      )}, &buf)\n\treq.Header.Set("Content-Type", mw.FormDataContentType())\n${hLines}${basicLine}\n\tresp, err := http.DefaultClient.Do(req)\n\tif err != nil {\n\t\tpanic(err)\n\t}\n\tdefer resp.Body.Close()\n\traw, _ := io.ReadAll(resp.Body)\n\tfmt.Println(resp.StatusCode, string(raw))\n}`;
    }
    if (req.bodyKind === "form") {
      const formAdds = activeForm
        .map(
          (f) =>
            `\tform.Add(${JSON.stringify(f.key)}, ${JSON.stringify(f.value)})`
        )
        .join("\n");
      return `package main\n\nimport (\n\t"fmt"\n\t"io"\n\t"net/http"\n\tneturl "net/url"\n\t"strings"\n)\n\nfunc main() {\n\tform := neturl.Values{}\n${formAdds}\n\treq, _ := http.NewRequest(${JSON.stringify(
        method
      )}, ${JSON.stringify(
        url
      )}, strings.NewReader(form.Encode()))\n${hLines}${basicLine}\n\tresp, err := http.DefaultClient.Do(req)\n\tif err != nil {\n\t\tpanic(err)\n\t}\n\tdefer resp.Body.Close()\n\traw, _ := io.ReadAll(resp.Body)\n\tfmt.Println(resp.StatusCode, string(raw))\n}`;
    }
    return `package main\n\nimport (\n\t"fmt"\n\t"io"\n\t"net/http"\n\t"strings"\n)\n\nfunc main() {\n\tbody := strings.NewReader(${JSON.stringify(
      rawBody
    )})\n\treq, _ := http.NewRequest(${JSON.stringify(
      method
    )}, ${JSON.stringify(url)}, body)\n${hLines}${basicLine}\n\tresp, err := http.DefaultClient.Do(req)\n\tif err != nil {\n\t\tpanic(err)\n\t}\n\tdefer resp.Body.Close()\n\traw, _ := io.ReadAll(resp.Body)\n\tfmt.Println(resp.StatusCode, string(raw))\n}`;
  }

  if (lang === "rust") {
    const rsHeaders =
      req.bodyKind === "form"
        ? filteredMultipartHdrs.filter(
            ([k]) => k.toLowerCase() !== "content-type"
          )
        : filteredMultipartHdrs;
    const hLines = rsHeaders
      .map(
        ([k, v]) =>
          `        .header(${JSON.stringify(k)}, ${JSON.stringify(v)})`
      )
      .join("\n");
    const basicLine = basicAuthPair
      ? `\n        .basic_auth(${JSON.stringify(
          basicAuthPair.user
        )}, Some(${JSON.stringify(basicAuthPair.pass)}))`
      : "";
    if (req.bodyKind === "multipart") {
      const mpSetup = activeForm
        .map((f, idx) => {
          if (f.filePath) {
            const fname = f.filePath.split(/[\\/]/).pop() || "upload.bin";
            return `    let file_bytes_${idx} = tokio::fs::read(${JSON.stringify(
              f.filePath
            )}).await?;\n    let form = form.part(${JSON.stringify(
              f.key
            )}, reqwest::multipart::Part::bytes(file_bytes_${idx}).file_name(${JSON.stringify(
              fname
            )}));`;
          }
          return `    let form = form.text(${JSON.stringify(
            f.key
          )}, ${JSON.stringify(f.value)});`;
        })
        .join("\n");
      return `#[tokio::main]\nasync fn main() -> Result<(), Box<dyn std::error::Error>> {\n    let client = reqwest::Client::new();\n    let form = reqwest::multipart::Form::new();\n${mpSetup}\n    let resp = client\n        .request(reqwest::Method::from_bytes(b"${method}")?, ${JSON.stringify(
        url
      )})\n${hLines}${basicLine}\n        .multipart(form)\n        .send()\n        .await?;\n    println!("{} {}", resp.status(), resp.text().await?);\n    Ok(())\n}`;
    }
    if (req.bodyKind === "form") {
      const formPairs = activeForm
        .map((f) => `(${JSON.stringify(f.key)}, ${JSON.stringify(f.value)})`)
        .join(", ");
      return `#[tokio::main]\nasync fn main() -> Result<(), Box<dyn std::error::Error>> {\n    let client = reqwest::Client::new();\n    let resp = client\n        .request(reqwest::Method::from_bytes(b"${method}")?, ${JSON.stringify(
        url
      )})\n${hLines}${basicLine}\n        .form(&[${formPairs}])\n        .send()\n        .await?;\n    println!("{} {}", resp.status(), resp.text().await?);\n    Ok(())\n}`;
    }
    return `#[tokio::main]\nasync fn main() -> Result<(), Box<dyn std::error::Error>> {\n    let client = reqwest::Client::new();\n    let resp = client\n        .request(reqwest::Method::from_bytes(b"${method}")?, ${JSON.stringify(
      url
    )})\n${hLines}${basicLine}${
      rawBody ? `\n        .body(${JSON.stringify(rawBody)})` : ""
    }\n        .send()\n        .await?;\n    println!("{} {}", resp.status(), resp.text().await?);\n    Ok(())\n}`;
  }

  // Java 11+ HttpClient
  const jHeaders = filteredMultipartHdrs
    .map(
      ([k, v]) => `        .header(${JSON.stringify(k)}, ${JSON.stringify(v)})`
    )
    .join("\n");

  if (req.bodyKind === "multipart") {
    const boundary = "----FastShellJavaBoundary";
    const partLines = activeForm
      .map((f) => {
        if (f.filePath) {
          const fname = f.filePath.split(/[\\/]/).pop() || "upload.bin";
          return `baos.write(${JSON.stringify(
            `--${boundary}\r\nContent-Disposition: form-data; name="${f.key}"; filename="${fname}"\r\nContent-Type: application/octet-stream\r\n\r\n`
          )}.getBytes(java.nio.charset.StandardCharsets.UTF_8));\nbaos.write(java.nio.file.Files.readAllBytes(java.nio.file.Path.of(${JSON.stringify(
            f.filePath
          )})));\nbaos.write("\\r\\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));`;
        }
        return `baos.write(${JSON.stringify(
          `--${boundary}\r\nContent-Disposition: form-data; name="${f.key}"\r\n\r\n${f.value}\r\n`
        )}.getBytes(java.nio.charset.StandardCharsets.UTF_8));`;
      })
      .join("\n");
    return `var baos = new java.io.ByteArrayOutputStream();\n${partLines}\nbaos.write(${JSON.stringify(
      `--${boundary}--\r\n`
    )}.getBytes(java.nio.charset.StandardCharsets.UTF_8));\nvar client = java.net.http.HttpClient.newHttpClient();\nvar req = java.net.http.HttpRequest.newBuilder()\n        .uri(java.net.URI.create(${JSON.stringify(
      url
    )}))\n        .header("Content-Type", ${JSON.stringify(
      `multipart/form-data; boundary=${boundary}`
    )})\n${jHeaders}\n        .method(${JSON.stringify(
      method
    )}, java.net.http.HttpRequest.BodyPublishers.ofByteArray(baos.toByteArray()))\n        .build();\nvar res = client.send(req, java.net.http.HttpResponse.BodyHandlers.ofString());\nSystem.out.println(res.statusCode() + " " + res.body());`;
  }

  return `var client = java.net.http.HttpClient.newHttpClient();\nvar req = java.net.http.HttpRequest.newBuilder()\n        .uri(java.net.URI.create(${JSON.stringify(
    url
  )}))\n${jHeaders}\n        .method(${JSON.stringify(method)}, ${
    rawBody
      ? `java.net.http.HttpRequest.BodyPublishers.ofString(${JSON.stringify(
          rawBody
        )})`
      : "java.net.http.HttpRequest.BodyPublishers.noBody()"
  })\n        .build();\nvar res = client.send(req, java.net.http.HttpResponse.BodyHandlers.ofString());\nSystem.out.println(res.statusCode() + " " + res.body());`;
}

export const ApiCodeSnippetModal: React.FC<{
  open: boolean;
  request: ApiRequestModel;
  activeEnv?: ApiEnvironmentModel | null;
  collections?: ApiCollectionModel[];
  sessionVars?: Record<string, string>;
  onClose: () => void;
  onToast: (msg: string) => void;
}> = ({
  open,
  request,
  activeEnv = null,
  collections = [],
  sessionVars,
  onClose,
  onToast,
}) => {
  const { t } = useI18n();
  const [lang, setLang] = useState<CodeSnippetLang>("curl");
  const syncVars = useMemo(
    () => resolveSyncEnvVars(activeEnv, sessionVars),
    [activeEnv, sessionVars]
  );
  const [resolvedVars, setResolvedVars] =
    useState<Record<string, string>>(syncVars);
  const [authSecret, setAuthSecret] = useState<string | null>(null);

  const effectiveAuth = useMemo<ApiAuthConfig>(
    () =>
      request.auth.kind === "inherit"
        ? resolveInheritedAuth(request.id, collections).auth
        : request.auth,
    [request.id, request.auth, collections]
  );

  useEffect(() => {
    if (!open) return;
    let cancelled = false;
    setResolvedVars(syncVars);
    void resolveEnvironmentVariables(activeEnv, sessionVars)
      .then((v) => {
        if (!cancelled) setResolvedVars(v);
      })
      .catch(() => {
        if (!cancelled) setResolvedVars(syncVars);
      });

    if (
      effectiveAuth.kind !== "none" &&
      effectiveAuth.kind !== "inherit" &&
      effectiveAuth.secretId
    ) {
      void Backend.getApiSecret(effectiveAuth.secretId)
        .then((sec) => {
          if (!cancelled) setAuthSecret(sec || null);
        })
        .catch(() => {
          if (!cancelled) setAuthSecret(null);
        });
    } else {
      setAuthSecret(null);
    }

    return () => {
      cancelled = true;
    };
  }, [open, activeEnv, sessionVars, syncVars, effectiveAuth]);

  if (!open) return null;
  const code = generateApiCodeSnippet(request, lang, {
    envVars: resolvedVars,
    resolvedAuth: effectiveAuth,
    authSecret,
  });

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
  requestId?: string;
  config?: ApiPreRequestOAuthConfig | null;
  onSave: (cfg: ApiPreRequestOAuthConfig) => void;
  onClose: () => void;
  onToast?: (msg: string) => void;
}> = ({ open, requestId = "default", config, onSave, onClose, onToast }) => {
  const { lang, t } = useI18n();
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
  const [secretInput, setSecretInput] = useState("");
  const [hasVaultSecret, setHasVaultSecret] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    if (!open) return;
    let cancelled = false;
    const baseCfg: ApiPreRequestOAuthConfig = config || {
      enabled: false,
      grantType: "client_credentials",
      tokenUrl: "",
      clientId: "",
      clientSecret: "",
      scope: "",
      tokenJsonPath: "access_token",
      targetHeader: "Authorization",
    };
    setDraft(baseCfg);
    setSaveError(null);
    const vaultKey = baseCfg.secretId || preOauthSecretKey(requestId);
    setSecretInput(baseCfg.clientSecret || "");
    setHasVaultSecret(false);

    if (isTauriRuntime()) {
      void Backend.getApiSecret(vaultKey)
        .then((sec) => {
          if (cancelled) return;
          if (sec && sec.length > 0) {
            setSecretInput(sec);
            setHasVaultSecret(true);
          } else if (baseCfg.clientSecret) {
            setSecretInput(baseCfg.clientSecret);
          }
        })
        .catch((err) => {
          if (!cancelled) setSaveError(String(err));
        });
    }
    return () => {
      cancelled = true;
    };
  }, [open, requestId, config]);

  if (!open) return null;

  const handleSave = async () => {
    setSaving(true);
    setSaveError(null);
    const vaultKey = draft.secretId || preOauthSecretKey(requestId);
    try {
      if (secretInput.length > 0 && isTauriRuntime()) {
        await Backend.setApiSecret(vaultKey, secretInput);
      }
      invalidatePreOAuthTokenCache(requestId);
      onSave({
        ...draft,
        secretId: vaultKey,
        clientSecret: "",
      });
      onToast?.(
        lang === "en"
          ? "Saved Pre-Request OAuth2 configuration in SecretVault"
          : "前置 OAuth2 配置已保存（密钥已加密存入凭据库）"
      );
      onClose();
    } catch (err) {
      setSaveError(err instanceof Error ? err.message : String(err));
    } finally {
      setSaving(false);
    }
  };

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
            placeholder={
              hasVaultSecret ? "client_secret (Vault)" : "client_secret"
            }
            value={secretInput}
            onChange={(e) => setSecretInput(e.target.value)}
          />
        </div>
        <input
          className="fs-input fs-mono"
          placeholder="Scope (optional)"
          value={draft.scope || ""}
          onChange={(e) => setDraft({ ...draft, scope: e.target.value })}
        />

        {saveError && (
          <div style={{ fontSize: 11.5, color: "var(--fs-error)" }}>
            {saveError}
          </div>
        )}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="fs-btn" onClick={onClose}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            disabled={saving}
            onClick={() => void handleSave()}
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
