import React from "react";
import type {
  ApiAuthConfig,
  ApiCollectionModel,
  ApiEnvironmentModel,
  ApiLibraryState,
  ApiRequestModel,
  ConnectionProfile,
} from "../../types";

declare module "../../types" {
  interface ApiFieldRow {
    secret?: boolean;
  }
  interface ApiHistoryEntry {
    responseBody?: string;
    responseStatus?: number;
    responseStatusText?: string;
    responseTruncated?: boolean;
  }
  interface ApiAssertionRule {
    retryMs?: number;
  }
}

declare module "../../types/tier3CloudAndIncidentTypes" {
  interface ApiPreRequestOAuthConfig {
    secretId?: string | null;
  }
}

export { parseApiPasteText, parsePowerShellRequest } from "./apiPasteParsers";
export * from "./apiQueryUrlSync";
export * from "./apiCurlAndCollectionHelpers";
export * from "./apiAssertionsAndAuth";

export interface ApiWorkbenchPaneProps {
  request: ApiRequestModel;
  library: ApiLibraryState;
  sshProfiles?: ConnectionProfile[];
  profiles?: ConnectionProfile[];
  onUpdateRequest: (next: ApiRequestModel) => void;
  onDirtyChange?: (dirty: boolean) => void;
  onOpenRequestInTab: (req: ApiRequestModel) => void;
  onUpdateLibrary: (next: ApiLibraryState) => void;
  onRunningChange?: (running: boolean) => void;
  onCrossPaneFilterSql?: (value: string) => void;
  onCrossPaneLocateRedis?: (key: string) => void;
  onToast: (msg: string) => void;
}

export type ApiRequestSection =
  | "query"
  | "headers"
  | "auth"
  | "body"
  | "rules"
  | "options";

export type ApiResponseTab = "body" | "headers" | "cookies" | "checks";

export interface ApiResponseData {
  status: number;
  statusText: string;
  elapsedMs: number;
  timing?: {
    connectMs: number;
    ttfbMs: number;
    downloadMs: number;
    totalMs: number;
  };
  sizeBytes: number;
  headers: [string, string][];
  body: string;
  isBinary: boolean;
  truncatedPreview: boolean;
  reachedDownloadLimit: boolean;
  rawBase64?: string | null;
  cachedBinaryId?: string | null;
  verdicts: { label: string; passed: boolean }[];
  extractedVars: Record<string, string>;
}

export interface PastePreviewModel {
  collectionName: string;
  isCollection: boolean;
  isCurl: boolean;
  sourceKind: "curl" | "powershell" | "postman" | "openapi";
  hasSensitiveHeaders: boolean;
  warnings: string[];
  requests: ApiRequestModel[];
  rootCollection?: ApiCollectionModel;
  suggestedEnvironment?: ApiEnvironmentModel;
}

export interface PasteSheetState {
  fromFile: boolean;
  text: string;
  preview: PastePreviewModel | null;
  revealHeaders: boolean;
  keepSensitiveHeaders: boolean;
  failure: string | null;
}

export interface SaveModalState {
  name: string;
  collectionId: string;
  environmentId: string;
}

export interface CollectionModalState {
  existing?: ApiCollectionModel;
  name: string;
  subfolder: string;
  auth: ApiAuthConfig;
}

export interface CredentialModalState {
  target: "request" | "collection";
  secretId: string | null;
  value: string;
  copied: boolean;
  failure: string | null;
}

export type ConfirmRemovalState =
  | { kind: "clearHistory" }
  | { kind: "request"; req: ApiRequestModel }
  | { kind: "group"; col: ApiCollectionModel };

export function createEmptyApiRequest(name = ""): ApiRequestModel {
  return {
    id: `req-${Date.now()}-${Math.floor(Math.random() * 1000)}`,
    name,
    method: "GET",
    url: "",
    query: [],
    headers: [],
    form: [],
    auth: {
      kind: "inherit",
      username: "",
      key: "X-API-Key",
      inQuery: false,
      secretId: null,
    },
    bodyKind: "none",
    body: "",
    graphQLVariables: "{\n  \n}",
    assertions: [],
    extractions: [],
    timeoutSec: 30,
    followsRedirects: true,
    environmentId: null,
  };
}

export function createDefaultApiLibrary(defaultTitle: string): ApiLibraryState {
  return {
    collections: [
      {
        id: "col-default",
        name: defaultTitle,
        auth: {
          kind: "none",
          username: "",
          key: "X-API-Key",
          inQuery: false,
          secretId: null,
        },
        requests: [],
        folders: [],
      },
    ],
    environments: [],
    history: [],
  };
}

/** 1:1 `APISheetFrame` (`APILibraryViews.swift:205-220`) */
export const ApiSheetFrame: React.FC<{
  title: string;
  note: string;
  width?: number;
  onClose: () => void;
  actions: React.ReactNode;
  children: React.ReactNode;
}> = ({ title, note, width = 530, onClose, actions, children }) =>
  React.createElement(
    "div",
    { className: "fs-modal-backdrop", onClick: onClose },
    React.createElement(
      "div",
      {
        className: "fs-modal",
        style: { width, background: "var(--fs-surface)", padding: 14, gap: 9 },
        onClick: (e: React.MouseEvent) => e.stopPropagation(),
      },
      React.createElement(
        "div",
        { style: { fontSize: 16, fontWeight: 600, color: "var(--fs-ink)" } },
        title
      ),
      React.createElement(
        "div",
        {
          style: { fontSize: 11, color: "var(--fs-muted)", lineHeight: 1.45 },
        },
        note
      ),
      React.createElement(
        "div",
        { style: { display: "flex", flexDirection: "column", gap: 8 } },
        children
      ),
      React.createElement("div", {
        className: "fs-rule",
        style: { marginTop: 2 },
      }),
      React.createElement(
        "div",
        {
          style: {
            display: "flex",
            alignItems: "center",
            justifyContent: "flex-end",
            gap: 7,
          },
        },
        actions
      )
    )
  );
