import { useEffect, useState } from "react";
import type {
  IncidentEvidenceItem,
  IncidentEvidenceKind,
  IncidentReportDocument,
} from "../../types";

const INCIDENT_STORAGE_KEY = "fastshell.incidentPinboard.v1";
const PIN_EVENT_NAME = "fastshell:pin-incident-evidence";
const OPEN_EVENT_NAME = "fastshell:open-incident-pinboard";

function defaultIncidentDoc(): IncidentReportDocument {
  return {
    title: "Production Incident Postmortem",
    severity: "SEV-2",
    owner: "",
    summary: "",
    rootCause: "",
    actionItems: "",
    createdAtMs: Date.now(),
    items: [],
  };
}

let currentDoc: IncidentReportDocument = loadFromStorage();
const listeners = new Set<() => void>();

function loadFromStorage(): IncidentReportDocument {
  if (typeof window === "undefined") return defaultIncidentDoc();
  try {
    const raw = window.localStorage.getItem(INCIDENT_STORAGE_KEY);
    if (!raw) return defaultIncidentDoc();
    const parsed = JSON.parse(raw) as Partial<IncidentReportDocument>;
    return {
      ...defaultIncidentDoc(),
      ...parsed,
      items: Array.isArray(parsed.items) ? parsed.items : [],
    };
  } catch {
    return defaultIncidentDoc();
  }
}

function persistAndNotify() {
  if (typeof window !== "undefined") {
    try {
      window.localStorage.setItem(
        INCIDENT_STORAGE_KEY,
        JSON.stringify(currentDoc)
      );
    } catch {
      // ignore quota error
    }
  }
  for (const fn of listeners) fn();
}

export function pinIncidentEvidence(input: {
  kind: IncidentEvidenceKind;
  title: string;
  sourceLabel: string;
  content: string;
  imageDataUrl?: string;
  tags?: string[];
}): IncidentEvidenceItem {
  const item: IncidentEvidenceItem = {
    id: `ev-${Date.now()}-${Math.floor(Math.random() * 10000)}`,
    timestampMs: Date.now(),
    kind: input.kind,
    title: input.title,
    sourceLabel: input.sourceLabel,
    content: input.content,
    imageDataUrl: input.imageDataUrl,
    tags: input.tags,
  };
  currentDoc = {
    ...currentDoc,
    items: [...currentDoc.items, item],
  };
  persistAndNotify();
  return item;
}

export function requestOpenIncidentPinboard(): void {
  if (typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent(OPEN_EVENT_NAME));
  }
}

export function updateIncidentMeta(
  patch: Partial<Omit<IncidentReportDocument, "items">>
): void {
  currentDoc = { ...currentDoc, ...patch };
  persistAndNotify();
}

export function removeIncidentEvidence(id: string): void {
  currentDoc = {
    ...currentDoc,
    items: currentDoc.items.filter((x) => x.id !== id),
  };
  persistAndNotify();
}

export function moveIncidentEvidence(id: string, delta: -1 | 1): void {
  const idx = currentDoc.items.findIndex((x) => x.id === id);
  if (idx < 0) return;
  const target = idx + delta;
  if (target < 0 || target >= currentDoc.items.length) return;
  const copy = [...currentDoc.items];
  const [picked] = copy.splice(idx, 1);
  copy.splice(target, 0, picked);
  currentDoc = { ...currentDoc, items: copy };
  persistAndNotify();
}

export function clearIncidentPinboard(): void {
  currentDoc = defaultIncidentDoc();
  persistAndNotify();
}

/**
 * Zero-Trust live PII / Bearer / Password / Secret / Email / Internal Key redactor
 * for live UI preview before invoking Backend.exportIncidentReport.
 */
export function redactIncidentText(raw: string): string {
  if (!raw) return "";
  return raw
    .replace(
      /(Bearer\s+)[A-Za-z0-9\-._~+/]+=*/gi,
      "$1[REDACTED_BEARER_TOKEN]"
    )
    .replace(
      /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/g,
      "[REDACTED_JWT]"
    )
    .replace(
      /\b(AKIA|ASIA|LTAI|AKID)[A-Z0-9]{12,28}\b/g,
      "[REDACTED_CLOUD_AK]"
    )
    .replace(
      /\b(sk-[A-Za-z0-9_-]{16,})\b/g,
      "[REDACTED_API_KEY]"
    )
    .replace(
      /((?:password|passwd|pwd|secret|token|api[_-]?key|authorization)\s*[:=]\s*["']?)([^\s"',;}\n]+)/gi,
      "$1[REDACTED_SECRET]"
    )
    .replace(
      /(:\/\/[^:/\s]+:)([^@/\s]+)(@)/g,
      "$1[REDACTED_PASS]$3"
    )
    .replace(
      /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g,
      "[REDACTED_EMAIL]"
    );
}

if (typeof window !== "undefined") {
  window.addEventListener(PIN_EVENT_NAME, (ev: Event) => {
    const detail = (ev as CustomEvent).detail;
    if (detail && detail.title) {
      pinIncidentEvidence(detail);
    }
  });
}

export function useIncidentPinboard() {
  const [doc, setDoc] = useState<IncidentReportDocument>(currentDoc);

  useEffect(() => {
    const sync = () => setDoc(currentDoc);
    listeners.add(sync);
    return () => {
      listeners.delete(sync);
    };
  }, []);

  return {
    doc,
    itemCount: doc.items.length,
    pinEvidence: pinIncidentEvidence,
    updateMeta: updateIncidentMeta,
    removeItem: removeIncidentEvidence,
    moveItem: moveIncidentEvidence,
    clearAll: clearIncidentPinboard,
  };
}
