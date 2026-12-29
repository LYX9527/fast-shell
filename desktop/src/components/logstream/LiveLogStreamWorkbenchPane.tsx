import React, { useEffect, useMemo, useRef, useState } from "react";
import {
  Activity,
  Pause,
  Play,
  Search,
  Trash2,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { LogStreamSourceSpec } from "../../types";
import { LogEntryDetailDrawer } from "./LogEntryDetailDrawer";
import {
  type LogSeverityLevel,
  parseStructuredLogLine,
  readActiveApiRequestId,
  type StructuredLogEntry,
} from "./logLineParser";

const MAX_RING_LINES = 8000;
const ROW_HEIGHT = 24;

const LEVEL_COLORS: Record<LogSeverityLevel, string> = {
  ERROR: "var(--fs-error)",
  WARN: "var(--fs-warning)",
  INFO: "var(--fs-good)",
  DEBUG: "var(--fs-accent)",
  OTHER: "var(--fs-muted)",
};

export const LiveLogStreamWorkbenchPane: React.FC<{
  source: LogStreamSourceSpec;
  onStatusMessage: (msg: string) => void;
}> = ({ source, onStatusMessage }) => {
  const { t } = useI18n();
  const [entries, setEntries] = useState<StructuredLogEntry[]>([]);
  const [paused, setPaused] = useState(false);
  const [bufferedCount, setBufferedCount] = useState(0);
  const [levelFilter, setLevelFilter] = useState<"ALL" | LogSeverityLevel>(
    "ALL"
  );
  const [keyword, setKeyword] = useState("");
  const [selectedEntry, setSelectedEntry] =
    useState<StructuredLogEntry | null>(null);
  const [activeApiReqId, setActiveApiReqId] = useState<string>(() =>
    readActiveApiRequestId()
  );
  const [scrollTop, setScrollTop] = useState(0);

  const pausedRef = useRef(paused);
  pausedRef.current = paused;
  const pendingRingRef = useRef<StructuredLogEntry[]>([]);
  const nextIdRef = useRef(1);
  const sftpOffsetRef = useRef<number | null>(null);
  const sftpCarryLineRef = useRef<string>("");
  const seenTailHashRef = useRef<string>("");
  const viewportRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    const onReqId = (ev: Event) => {
      const id = String((ev as CustomEvent).detail?.reqId || "");
      setActiveApiReqId(id);
    };
    window.addEventListener("fastshell:active-request-id", onReqId);
    return () =>
      window.removeEventListener("fastshell:active-request-id", onReqId);
  }, []);

  const ingestLines = (rawChunk: string, replaceMode = false) => {
    const lines = rawChunk
      .split(/\r?\n/)
      .filter((l) => l.trim().length > 0);
    if (lines.length === 0) return;

    const parsed = lines.map((l) =>
      parseStructuredLogLine(nextIdRef.current++, l)
    );

    if (pausedRef.current) {
      pendingRingRef.current = [...pendingRingRef.current, ...parsed].slice(
        -MAX_RING_LINES
      );
      setBufferedCount(pendingRingRef.current.length);
      return;
    }

    setEntries((prev) =>
      replaceMode
        ? parsed.slice(-MAX_RING_LINES)
        : [...prev, ...parsed].slice(-MAX_RING_LINES)
    );
    requestAnimationFrame(() => {
      if (viewportRef.current && !pausedRef.current) {
        viewportRef.current.scrollTop = viewportRef.current.scrollHeight;
      }
    });
  };

  // Poll / stream from SFTP byte-slice, K8s Pod logs, Docker logs, or Kafka topic
  useEffect(() => {
    let cancelled = false;
    sftpOffsetRef.current = null;
    sftpCarryLineRef.current = "";
    seenTailHashRef.current = "";

    const ingestSftpIncrementalText = (
      rawText: string,
      isInitialMidFileSlice: boolean
    ) => {
      if (!rawText) return;
      const combined = sftpCarryLineRef.current + rawText;
      const endsWithNewline = combined.endsWith("\n");
      const rawLines = combined.split(/\r?\n/);

      // If initial tail slice started mid-file (>0 offset), drop leading partial fragment
      if (isInitialMidFileSlice && rawLines.length > 1) {
        rawLines.shift();
      }

      if (!endsWithNewline) {
        sftpCarryLineRef.current = rawLines.pop() ?? "";
      } else {
        sftpCarryLineRef.current = "";
      }

      const completeChunk = rawLines
        .filter((l) => l.trim().length > 0)
        .join("\n");
      if (completeChunk) {
        ingestLines(completeChunk);
      }
    };

    const pollOnce = async () => {
      if (cancelled) return;
      try {
        if (
          source.sourceKind === "sftp" &&
          source.sshSessionId &&
          source.remotePath
        ) {
          const prevOffset = sftpOffsetRef.current;
          let chunk = await Backend.sftpStatAndSlice({
            sessionId: source.sshSessionId,
            remotePath: source.remotePath,
            mode: prevOffset == null ? "tail" : "range",
            offset: prevOffset ?? undefined,
            maxBytes: 65536,
          });
          // Detect log rotation / file truncation (file shrunk below previous read cursor)
          if (prevOffset != null && chunk.totalSize < prevOffset) {
            sftpOffsetRef.current = 0;
            sftpCarryLineRef.current = "";
            chunk = await Backend.sftpStatAndSlice({
              sessionId: source.sshSessionId,
              remotePath: source.remotePath,
              mode: "range",
              offset: 0,
              maxBytes: 65536,
            });
          }
          if (chunk.nextOffset !== sftpOffsetRef.current) {
            const isInitialMidFile =
              prevOffset == null && (chunk.offset ?? 0) > 0;
            sftpOffsetRef.current = chunk.nextOffset;
            if (chunk.text) {
              ingestSftpIncrementalText(chunk.text, isInitialMidFile);
            }
          }
        } else if (
          source.sourceKind === "k8s" &&
          source.k8sProfileId &&
          source.k8sPod
        ) {
          const raw = await Backend.k8sPodLogs({
            profileId: source.k8sProfileId,
            namespace: source.k8sNamespace || "default",
            pod: source.k8sPod,
            container: source.k8sContainer || null,
            tailLines: 250,
          });
          if (raw && raw !== seenTailHashRef.current) {
            seenTailHashRef.current = raw;
            ingestLines(raw, true);
          }
        } else if (
          source.sourceKind === "docker" &&
          source.sshSessionId &&
          source.dockerContainerId
        ) {
          const out = await Backend.sshAgentExec(source.sshSessionId, [
            "docker",
            "logs",
            "--tail",
            "200",
            source.dockerContainerId,
          ]);
          const combined = `${out.stdout}\n${out.stderr}`.trim();
          if (combined && combined !== seenTailHashRef.current) {
            seenTailHashRef.current = combined;
            ingestLines(combined, true);
          }
        } else if (
          source.sourceKind === "kafka" &&
          source.kafkaProfileId &&
          source.kafkaTopic
        ) {
          type KafkaLogRow = {
            partition?: number;
            offset?: number;
            key?: string | null;
            value?: string | null;
            decodedJson?: string | null;
            timestampMs?: number;
          };
          const resp = await Backend.kafkaSearchRecords<
            KafkaLogRow[] | { matches?: KafkaLogRow[]; records?: KafkaLogRow[] }
          >({
            profileId: source.kafkaProfileId,
            params: {
              topic: source.kafkaTopic,
              query: "",
              maxMatches: 150,
            },
          });
          const records: KafkaLogRow[] = Array.isArray(resp)
            ? resp
            : resp?.matches ?? resp?.records ?? [];
          const text = records
            .map((r) => r.decodedJson || r.value || JSON.stringify(r))
            .join("\n");
          if (text && text !== seenTailHashRef.current) {
            seenTailHashRef.current = text;
            ingestLines(text, true);
          }
        }
      } catch (e) {
        if (source.sourceKind === "kafka") {
          onStatusMessage(String(e));
        }
      }
    };

    void pollOnce();
    const timer = setInterval(() => void pollOnce(), 1600);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [
    source.sourceKind,
    source.sshSessionId,
    source.remotePath,
    source.k8sProfileId,
    source.k8sPod,
    source.dockerContainerId,
    source.kafkaProfileId,
    source.kafkaTopic,
  ]);

  const handleTogglePause = () => {
    if (paused) {
      const flushed = pendingRingRef.current;
      pendingRingRef.current = [];
      setBufferedCount(0);
      setPaused(false);
      if (flushed.length > 0) {
        setEntries((prev) => [...prev, ...flushed].slice(-MAX_RING_LINES));
      }
    } else {
      setPaused(true);
    }
  };

  const filtered = useMemo(() => {
    const q = keyword.trim().toLowerCase();
    return entries.filter((e) => {
      if (levelFilter !== "ALL" && e.level !== levelFilter) return false;
      if (!q) return true;
      return (
        e.message.toLowerCase().includes(q) ||
        e.traceId.toLowerCase().includes(q) ||
        e.raw.toLowerCase().includes(q)
      );
    });
  }, [entries, levelFilter, keyword]);

  // Virtualized viewport slice
  const viewportHeight = viewportRef.current?.clientHeight || 600;
  const startIdx = Math.max(0, Math.floor(scrollTop / ROW_HEIGHT) - 10);
  const visibleCount = Math.ceil(viewportHeight / ROW_HEIGHT) + 25;
  const endIdx = Math.min(filtered.length, startIdx + visibleCount);
  const visibleSlice = filtered.slice(startIdx, endIdx);

  return (
    <div style={{ display: "flex", flexDirection: "column", flex: 1, minHeight: 0 }}>
      <div
        className="fs-pane-bar"
        style={{ gap: 6, flexWrap: "nowrap", overflowX: "auto" }}
      >
        <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
          <Activity size={13} color="var(--fs-copper, #F39C75)" />
          <strong style={{ fontSize: 12 }}>{source.title}</strong>
          <span className="fs-badge fs-badge-selected">
            {source.sourceKind.toUpperCase()}
          </span>
        </div>

        <div style={{ display: "flex", alignItems: "center", gap: 4 }}>
          {(["ALL", "ERROR", "WARN", "INFO", "DEBUG"] as const).map((lvl) => (
            <button
              key={lvl}
              type="button"
              className={`fs-pill ${levelFilter === lvl ? "active" : ""}`}
              onClick={() => setLevelFilter(lvl)}
            >
              {lvl}
            </button>
          ))}
        </div>

        <div className="fs-field-box" style={{ height: 24, width: 190 }}>
          <Search size={11} color="var(--fs-muted)" />
          <input
            value={keyword}
            onChange={(e) => setKeyword(e.target.value)}
            placeholder="trace_id / keyword…"
            style={{ fontSize: 11 }}
          />
        </div>

        {activeApiReqId && (
          <span
            className="fs-badge fs-badge-info fs-mono"
            title={t("log.activeTraceHighlight", activeApiReqId)}
          >
            Trace: {activeApiReqId.slice(0, 12)}
            <X
              size={10}
              style={{ cursor: "pointer", marginLeft: 3 }}
              onClick={() => setActiveApiReqId("")}
            />
          </span>
        )}

        <div style={{ flex: 1 }} />

        <button
          type="button"
          className={`fs-btn compact ${paused ? "fs-btn-primary" : ""}`}
          onClick={handleTogglePause}
        >
          {paused ? <Play size={11} /> : <Pause size={11} />}
          <span>
            {paused
              ? t("log.resumeBuffered", bufferedCount)
              : t("log.pauseBtn")}
          </span>
        </button>

        <button
          type="button"
          className="fs-btn-icon sm"
          title="Clear"
          onClick={() => setEntries([])}
        >
          <Trash2 size={12} />
        </button>
      </div>

      <div style={{ display: "flex", flex: 1, minHeight: 0 }}>
        <div
          ref={viewportRef}
          onScroll={(e) => setScrollTop(e.currentTarget.scrollTop)}
          style={{
            flex: 1,
            minWidth: 0,
            overflowY: "auto",
            background: "var(--fs-field)",
            position: "relative",
          }}
        >
          <div
            style={{
              height: filtered.length * ROW_HEIGHT,
              position: "relative",
            }}
          >
            {visibleSlice.map((entry, idx) => {
              const absIdx = startIdx + idx;
              const matchesActiveApiTrace = Boolean(
                activeApiReqId &&
                  (entry.traceId === activeApiReqId ||
                    entry.raw.includes(activeApiReqId))
              );
              return (
                <div
                  key={entry.id}
                  onClick={() => setSelectedEntry(entry)}
                  className="fs-mono"
                  style={{
                    position: "absolute",
                    top: absIdx * ROW_HEIGHT,
                    left: 0,
                    right: 0,
                    height: ROW_HEIGHT,
                    padding: "0 10px",
                    display: "flex",
                    alignItems: "center",
                    gap: 8,
                    fontSize: 11.5,
                    cursor: "pointer",
                    background: matchesActiveApiTrace
                      ? "rgba(243, 156, 117, 0.22)"
                      : selectedEntry?.id === entry.id
                      ? "var(--fs-selected)"
                      : "transparent",
                    borderLeft: matchesActiveApiTrace
                      ? "3px solid var(--fs-copper, #F39C75)"
                      : undefined,
                  }}
                >
                  {entry.timestamp && (
                    <span
                      style={{
                        color: "var(--fs-muted)",
                        fontSize: 10.5,
                        flexShrink: 0,
                      }}
                    >
                      {entry.timestamp.slice(-12)}
                    </span>
                  )}
                  <span
                    style={{
                      width: 44,
                      fontWeight: 700,
                      color: LEVEL_COLORS[entry.level],
                      flexShrink: 0,
                    }}
                  >
                    {entry.level}
                  </span>
                  {entry.traceId && (
                    <span
                      style={{
                        color: "var(--fs-copper, #F39C75)",
                        fontSize: 10.5,
                        flexShrink: 0,
                      }}
                    >
                      [{entry.traceId.slice(0, 12)}]
                    </span>
                  )}
                  <span
                    style={{
                      flex: 1,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {entry.message}
                  </span>
                </div>
              );
            })}
          </div>
        </div>

        {selectedEntry && (
          <LogEntryDetailDrawer
            entry={selectedEntry}
            sourceTitle={source.title}
            onClose={() => setSelectedEntry(null)}
            onStatusMessage={onStatusMessage}
          />
        )}
      </div>
    </div>
  );
};
