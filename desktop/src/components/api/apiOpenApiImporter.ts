import type {
  ApiBodyKind,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiFieldRow,
  ApiRequestModel,
} from "../../types";
import {
  applyQueryRowsToUrl,
  createEmptyApiRequest,
  isSensitiveHeaderName,
  normalizeApiRequestUrlAndQuery,
} from "./apiModels";

/* ============================================================================
   1. OPENAPI v3 & SWAGGER v2 IMPORTER (Tags -> Nested Folders, Schema Examples)
   ============================================================================ */

function resolveOpenApiRef(
  root: Record<string, unknown>,
  ref: string
): Record<string, unknown> | null {
  if (!ref.startsWith("#/")) return null;
  const parts = ref.slice(2).split("/");
  let cur: unknown = root;
  for (const p of parts) {
    if (!cur || typeof cur !== "object") return null;
    cur = (cur as Record<string, unknown>)[decodeURIComponent(p)];
  }
  return cur && typeof cur === "object" ? (cur as Record<string, unknown>) : null;
}

function buildSchemaSample(
  root: Record<string, unknown>,
  schema: Record<string, unknown> | undefined,
  depth = 0
): unknown {
  if (!schema || depth > 5) return {};
  if (typeof schema.$ref === "string") {
    const target = resolveOpenApiRef(root, schema.$ref);
    return target ? buildSchemaSample(root, target, depth + 1) : {};
  }
  if (schema.example !== undefined) return schema.example;
  if (schema.default !== undefined) return schema.default;
  if (Array.isArray(schema.enum) && schema.enum.length > 0) return schema.enum[0];
  if (Array.isArray(schema.allOf)) {
    const merged: Record<string, unknown> = {};
    for (const sub of schema.allOf) {
      if (sub && typeof sub === "object") {
        const val = buildSchemaSample(root, sub as Record<string, unknown>, depth + 1);
        if (val && typeof val === "object" && !Array.isArray(val)) {
          Object.assign(merged, val);
        }
      }
    }
    return merged;
  }
  const type = String(schema.type || (schema.properties ? "object" : "string"));
  if (type === "array") {
    const items = schema.items as Record<string, unknown> | undefined;
    return [buildSchemaSample(root, items, depth + 1)];
  }
  if (type === "integer" || type === "number") return 0;
  if (type === "boolean") return true;
  if (type === "object") {
    const props = (schema.properties as Record<string, unknown>) || {};
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(props)) {
      if (v && typeof v === "object") {
        out[k] = buildSchemaSample(root, v as Record<string, unknown>, depth + 1);
      }
    }
    return out;
  }
  if (schema.format === "date-time") return new Date().toISOString();
  if (schema.format === "uuid") return "00000000-0000-0000-0000-000000000000";
  return "";
}

export function isOpenApiOrSwaggerJson(obj: Record<string, unknown>): boolean {
  return (
    (typeof obj.openapi === "string" || typeof obj.swagger === "string") &&
    typeof obj.paths === "object" &&
    obj.paths !== null
  );
}

export function parseOpenApiOrSwaggerJson(doc: Record<string, unknown>): {
  collection: ApiCollectionModel;
  allRequests: ApiRequestModel[];
  suggestedEnvironment: ApiEnvironmentModel;
} {
  const info = (doc.info as Record<string, unknown>) || {};
  const colName = String(info.title || "OpenAPI Collection");
  const servers = Array.isArray(doc.servers) ? doc.servers : [];
  let baseUrl = "https://api.example.com";
  if (servers[0] && typeof (servers[0] as Record<string, unknown>).url === "string") {
    baseUrl = String((servers[0] as Record<string, unknown>).url).replace(/\/+$/, "");
  } else if (typeof doc.host === "string") {
    const schemes = Array.isArray(doc.schemes) ? doc.schemes : ["https"];
    const bp = typeof doc.basePath === "string" ? doc.basePath.replace(/\/+$/, "") : "";
    baseUrl = `${schemes[0] || "https"}://${doc.host}${bp}`;
  }

  const envId = `env-oas-${Date.now()}`;
  const suggestedEnvironment: ApiEnvironmentModel = {
    id: envId,
    name: `${colName} Env`,
    variables: [
      {
        id: `v-base-${Date.now()}`,
        enabled: true,
        key: "base_url",
        value: baseUrl,
        secret: false,
      },
    ],
  };

  const foldersByTag = new Map<string, ApiCollectionModel>();
  const rootRequests: ApiRequestModel[] = [];
  const allRequests: ApiRequestModel[] = [];
  const paths = (doc.paths as Record<string, unknown>) || {};
  const methods = ["get", "post", "put", "patch", "delete", "head", "options"];

  let seq = 0;
  for (const [rawPath, pathItem] of Object.entries(paths)) {
    if (!pathItem || typeof pathItem !== "object") continue;
    const pObj = pathItem as Record<string, unknown>;
    const pathParams = Array.isArray(pObj.parameters) ? pObj.parameters : [];

    for (const m of methods) {
      const op = pObj[m] as Record<string, unknown> | undefined;
      if (!op || typeof op !== "object") continue;
      seq += 1;

      const opParams = [
        ...pathParams,
        ...(Array.isArray(op.parameters) ? op.parameters : []),
      ];
      const query: ApiFieldRow[] = [];
      const headers: ApiFieldRow[] = [];
      let bodyKind: ApiBodyKind = "none";
      let body = "";

      for (const rawParam of opParams) {
        if (!rawParam || typeof rawParam !== "object") continue;
        const param = (
          typeof (rawParam as Record<string, unknown>).$ref === "string"
            ? resolveOpenApiRef(doc, String((rawParam as Record<string, unknown>).$ref))
            : (rawParam as Record<string, unknown>)
        ) || {};
        const pIn = String(param.in || "");
        const pName = String(param.name || "");
        if (!pName) continue;
        if (pIn === "query") {
          query.push({
            id: `oas-q-${seq}-${query.length}`,
            enabled: Boolean(param.required ?? true),
            key: pName,
            value: param.example !== undefined ? String(param.example) : "",
            note: String(param.description || ""),
          });
        } else if (pIn === "header") {
          headers.push({
            id: `oas-h-${seq}-${headers.length}`,
            enabled: true,
            key: pName,
            value: param.example !== undefined ? String(param.example) : "",
            note: String(param.description || ""),
          });
        } else if (pIn === "body" && param.schema && typeof param.schema === "object") {
          bodyKind = "json";
          body = JSON.stringify(
            buildSchemaSample(doc, param.schema as Record<string, unknown>),
            null,
            2
          );
        }
      }

      const reqBody = op.requestBody as Record<string, unknown> | undefined;
      if (reqBody && typeof reqBody === "object") {
        const resolvedRb =
          typeof reqBody.$ref === "string"
            ? resolveOpenApiRef(doc, reqBody.$ref) || reqBody
            : reqBody;
        const content = (resolvedRb.content as Record<string, unknown>) || {};
        const jsonMedia =
          (content["application/json"] as Record<string, unknown>) ||
          (Object.values(content)[0] as Record<string, unknown>);
        if (jsonMedia && typeof jsonMedia === "object") {
          bodyKind = "json";
          const ex =
            jsonMedia.example !== undefined
              ? jsonMedia.example
              : buildSchemaSample(
                  doc,
                  jsonMedia.schema as Record<string, unknown> | undefined
                );
          body = typeof ex === "string" ? ex : JSON.stringify(ex, null, 2);
        }
      }

      const normalizedPath = rawPath.replace(/\{([^}]+)\}/g, "{{$1}}");
      const reqTitle = String(
        op.summary || op.operationId || `${m.toUpperCase()} ${rawPath}`
      );
      const baseReqUrl = `{{base_url}}${
        normalizedPath.startsWith("/") ? "" : "/"
      }${normalizedPath}`;
      const reqModel: ApiRequestModel = normalizeApiRequestUrlAndQuery({
        ...createEmptyApiRequest(reqTitle),
        id: `req-oas-${Date.now()}-${seq}`,
        method: m.toUpperCase(),
        url: baseReqUrl,
        query,
        headers,
        bodyKind,
        body,
        environmentId: envId,
      });
      allRequests.push(reqModel);

      const tags = Array.isArray(op.tags) ? op.tags : [];
      const firstTag = tags[0] ? String(tags[0]).trim() : "";
      if (firstTag) {
        let folder = foldersByTag.get(firstTag);
        if (!folder) {
          folder = {
            id: `col-tag-${Date.now()}-${foldersByTag.size}`,
            name: firstTag,
            auth: {
              kind: "inherit",
              username: "",
              key: "X-API-Key",
              inQuery: false,
              secretId: null,
            },
            requests: [],
            folders: [],
          };
          foldersByTag.set(firstTag, folder);
        }
        folder.requests.push(reqModel);
      } else {
        rootRequests.push(reqModel);
      }
    }
  }

  const collection: ApiCollectionModel = {
    id: `col-oas-${Date.now()}`,
    name: colName,
    auth: {
      kind: "none",
      username: "",
      key: "X-API-Key",
      inQuery: false,
      secretId: null,
    },
    requests: rootRequests,
    folders: Array.from(foldersByTag.values()),
  };

  return { collection, allRequests, suggestedEnvironment };
}

/* ============================================================================
   2. NESTED POSTMAN COLLECTION v2.1 IMPORTER & EXPORTER
   ============================================================================ */

interface PostmanNode {
  name?: string;
  item?: PostmanNode[];
  request?: {
    method?: string;
    url?:
      | string
      | {
          raw?: string;
          query?: Array<{
            key?: string;
            value?: string;
            description?: string;
            disabled?: boolean;
          }>;
        };
    header?: Array<{ key?: string; value?: string; disabled?: boolean }>;
    body?: {
      mode?: string;
      raw?: string;
      urlencoded?: Array<{ key?: string; value?: string; disabled?: boolean }>;
      formdata?: Array<{
        key?: string;
        value?: string;
        src?: string;
        type?: string;
        disabled?: boolean;
      }>;
      graphql?: { query?: string; variables?: string };
    };
  };
}

export function parseNestedPostmanCollection(doc: {
  info?: { name?: string };
  item?: PostmanNode[];
}): { collection: ApiCollectionModel; allRequests: ApiRequestModel[] } {
  const allRequests: ApiRequestModel[] = [];
  let seq = 0;

  const buildFolder = (
    name: string,
    items: PostmanNode[],
    isRoot: boolean
  ): ApiCollectionModel => {
    const reqs: ApiRequestModel[] = [];
    const subFolders: ApiCollectionModel[] = [];

    for (const node of items) {
      if (node.request) {
        seq += 1;
        const r = node.request;
        const rawUrl = typeof r.url === "string" ? r.url : r.url?.raw || "";
        const pmQueryRows: ApiFieldRow[] =
          typeof r.url === "object" && Array.isArray(r.url?.query)
            ? r.url.query.map((q, qi) => ({
                id: `pm-q-${seq}-${qi}`,
                enabled: !q.disabled,
                key: q.key || "",
                value: q.value || "",
                note: q.description || "",
              }))
            : [];
        const bMode = r.body?.mode || "";
        let bodyKind: ApiBodyKind = "none";
        let body = "";
        let graphQLVariables = "{\n  \n}";
        const form: ApiFieldRow[] = [];

        if (bMode === "urlencoded" && Array.isArray(r.body?.urlencoded)) {
          bodyKind = "form";
          r.body.urlencoded.forEach((f, fi) =>
            form.push({
              id: `pm-f-${seq}-${fi}`,
              enabled: !f.disabled,
              key: f.key || "",
              value: f.value || "",
            })
          );
        } else if (bMode === "formdata" && Array.isArray(r.body?.formdata)) {
          bodyKind = "multipart";
          r.body.formdata.forEach((f, fi) =>
            form.push({
              id: `pm-mp-${seq}-${fi}`,
              enabled: !f.disabled,
              key: f.key || "",
              value: f.value || "",
              filePath: f.type === "file" && typeof f.src === "string" ? f.src : undefined,
            })
          );
        } else if (bMode === "graphql" && r.body?.graphql) {
          bodyKind = "graphql";
          body = r.body.graphql.query || "";
          graphQLVariables = r.body.graphql.variables || "{\n  \n}";
        } else if (r.body?.raw) {
          body = r.body.raw;
          bodyKind =
            body.trim().startsWith("{") || body.trim().startsWith("[")
              ? "json"
              : "text";
        }

        const model: ApiRequestModel = normalizeApiRequestUrlAndQuery({
          ...createEmptyApiRequest(node.name || `Request ${seq}`),
          id: `req-pm-${Date.now()}-${seq}`,
          method: (r.method || "GET").toUpperCase(),
          url: rawUrl,
          query: pmQueryRows,
          headers: (r.header || []).map((h, hi) => ({
            id: `pm-h-${seq}-${hi}`,
            enabled: !h.disabled,
            key: h.key || "",
            value: h.value || "",
          })),
          bodyKind,
          body,
          form,
          graphQLVariables,
        });
        reqs.push(model);
        allRequests.push(model);
      } else if (Array.isArray(node.item)) {
        subFolders.push(
          buildFolder(node.name || `Folder ${subFolders.length + 1}`, node.item, false)
        );
      }
    }

    return {
      id: `col-pm-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
      name,
      auth: {
        kind: isRoot ? "none" : "inherit",
        username: "",
        key: "X-API-Key",
        inQuery: false,
        secretId: null,
      },
      requests: reqs,
      folders: subFolders,
    };
  };

  const root = buildFolder(doc.info?.name || "Postman Collection", doc.item || [], true);
  return { collection: root, allRequests };
}

export function serializeNestedPostmanCollection(
  col: ApiCollectionModel
): Record<string, unknown> {
  const serializeItems = (node: ApiCollectionModel): unknown[] => [
    ...node.folders.map((sub) => ({
      name: sub.name,
      item: serializeItems(sub),
    })),
    ...node.requests.map((r) => ({
      name: r.name,
      request: {
        method: r.method,
        header: r.headers
          .filter((h) => h.enabled && h.key.trim().length > 0)
          .map((h) => ({
            key: h.key,
            value: isSensitiveHeaderName(h.key) ? "<REDACTED>" : h.value,
          })),
        url: {
          raw: applyQueryRowsToUrl(r.url, r.query),
          query: r.query.map((q) => ({
            key: q.key,
            value: q.value,
            description: q.note || undefined,
            disabled: !q.enabled,
          })),
        },
        body:
          r.bodyKind === "form"
            ? {
                mode: "urlencoded",
                urlencoded: r.form.map((f) => ({
                  key: f.key,
                  value: f.value,
                  disabled: !f.enabled,
                })),
              }
            : r.bodyKind === "multipart"
            ? {
                mode: "formdata",
                formdata: r.form.map((f) => ({
                  key: f.key,
                  value: f.value,
                  type: f.filePath ? "file" : "text",
                  src: f.filePath,
                  disabled: !f.enabled,
                })),
              }
            : r.bodyKind === "graphql"
            ? {
                mode: "graphql",
                graphql: { query: r.body, variables: r.graphQLVariables },
              }
            : r.bodyKind !== "none"
            ? { mode: "raw", raw: r.body }
            : undefined,
      },
    })),
  ];

  return {
    info: {
      name: col.name,
      schema:
        "https://schema.getpostman.com/json/collection/v2.1.0/collection.json",
    },
    item: serializeItems(col),
  };
}
