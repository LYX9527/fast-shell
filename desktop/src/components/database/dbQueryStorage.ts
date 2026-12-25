import { Backend } from "../../api";
import type { DbQueryHistoryItem, DbSavedQueryItem } from "../../types";

const SAVED_QUERIES_KV_KEY = "db_saved_queries";
const QUERY_HISTORY_KV_KEY = "db_query_history";
const MAX_QUERY_HISTORY = 300;

let cachedSavedQueries: DbSavedQueryItem[] | null = null;
let cachedQueryHistory: DbQueryHistoryItem[] | null = null;

function notifyDbQueriesUpdated(): void {
  if (typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent("fastshell:db-queries-updated"));
  }
}

export async function loadSavedQueries(): Promise<DbSavedQueryItem[]> {
  if (cachedSavedQueries) return cachedSavedQueries;
  try {
    const raw = await Backend.kvGet(SAVED_QUERIES_KV_KEY);
    if (!raw) {
      cachedSavedQueries = [];
      return [];
    }
    const parsed = JSON.parse(raw) as unknown;
    cachedSavedQueries = Array.isArray(parsed)
      ? (parsed as DbSavedQueryItem[])
      : [];
    return cachedSavedQueries;
  } catch {
    cachedSavedQueries = [];
    return [];
  }
}

export async function upsertSavedQuery(params: {
  id?: string;
  name: string;
  profileId: string;
  database: string;
  engine: string;
  sql: string;
}): Promise<DbSavedQueryItem> {
  const existing = await loadSavedQueries();
  const item: DbSavedQueryItem = {
    id: params.id || `sqlq-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
    name: params.name.trim(),
    profileId: params.profileId,
    database: params.database,
    engine: params.engine,
    sql: params.sql,
    updatedAt: Date.now(),
  };
  const idx = existing.findIndex((q) => q.id === item.id);
  const next =
    idx >= 0
      ? existing.map((q, i) => (i === idx ? item : q))
      : [item, ...existing];
  cachedSavedQueries = next;
  await Backend.kvSet(SAVED_QUERIES_KV_KEY, JSON.stringify(next));
  notifyDbQueriesUpdated();
  return item;
}

export async function renameSavedQuery(
  id: string,
  newName: string
): Promise<DbSavedQueryItem[]> {
  const existing = await loadSavedQueries();
  const next = existing.map((q) =>
    q.id === id ? { ...q, name: newName.trim(), updatedAt: Date.now() } : q
  );
  cachedSavedQueries = next;
  await Backend.kvSet(SAVED_QUERIES_KV_KEY, JSON.stringify(next));
  notifyDbQueriesUpdated();
  return next;
}

export async function deleteSavedQuery(id: string): Promise<DbSavedQueryItem[]> {
  const existing = await loadSavedQueries();
  const next = existing.filter((q) => q.id !== id);
  cachedSavedQueries = next;
  await Backend.kvSet(SAVED_QUERIES_KV_KEY, JSON.stringify(next));
  notifyDbQueriesUpdated();
  return next;
}

export async function replaceAllSavedQueries(
  items: DbSavedQueryItem[]
): Promise<void> {
  cachedSavedQueries = items;
  await Backend.kvSet(SAVED_QUERIES_KV_KEY, JSON.stringify(items));
  notifyDbQueriesUpdated();
}

export async function loadQueryHistory(): Promise<DbQueryHistoryItem[]> {
  if (cachedQueryHistory) return cachedQueryHistory;
  try {
    const raw = await Backend.kvGet(QUERY_HISTORY_KV_KEY);
    if (!raw) {
      cachedQueryHistory = [];
      return [];
    }
    const parsed = JSON.parse(raw) as unknown;
    cachedQueryHistory = Array.isArray(parsed)
      ? (parsed as DbQueryHistoryItem[])
      : [];
    return cachedQueryHistory;
  } catch {
    cachedQueryHistory = [];
    return [];
  }
}

export async function appendQueryHistory(
  entry: Omit<DbQueryHistoryItem, "id" | "timestamp">
): Promise<void> {
  const existing = await loadQueryHistory();
  const item: DbQueryHistoryItem = {
    ...entry,
    id: `sqlh-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
    timestamp: Date.now(),
  };
  const next = [item, ...existing].slice(0, MAX_QUERY_HISTORY);
  cachedQueryHistory = next;
  await Backend.kvSet(QUERY_HISTORY_KV_KEY, JSON.stringify(next)).catch(
    () => {}
  );
  notifyDbQueriesUpdated();
}

export async function clearQueryHistory(): Promise<void> {
  cachedQueryHistory = [];
  await Backend.kvSet(QUERY_HISTORY_KV_KEY, "[]").catch(() => {});
  notifyDbQueriesUpdated();
}
