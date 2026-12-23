import React, { useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import { Pause, Play, RotateCcw, Video, X } from "lucide-react";
import { useI18n } from "../../i18n";
import { WorkbenchSegmented } from "../WorkbenchChrome";

/* ============================================================================
   1:1 In-App Terminal Recording Player Modal (.cast Asciicast v2)
   Read-only xterm screen, interactive timeline scrubber, 1x / 2x / 4x speed
   ============================================================================ */

export interface CastFrame {
  timeSec: number;
  text: string;
}

export interface ParsedCastRecording {
  width: number;
  height: number;
  durationSec: number;
  frames: CastFrame[];
}

export function parseAsciicastContent(raw: string): ParsedCastRecording {
  const lines = raw.split(/\r?\n/).filter((l) => l.trim().length > 0);
  let width = 80;
  let height = 24;
  const frames: CastFrame[] = [];

  for (let i = 0; i < lines.length; i++) {
    try {
      const parsed = JSON.parse(lines[i]) as unknown;
      if (
        i === 0 &&
        parsed &&
        typeof parsed === "object" &&
        !Array.isArray(parsed)
      ) {
        const hdr = parsed as { width?: number; height?: number };
        if (hdr.width && hdr.width > 10) width = Math.min(512, hdr.width);
        if (hdr.height && hdr.height > 2) height = Math.min(512, hdr.height);
        continue;
      }
      if (
        Array.isArray(parsed) &&
        parsed.length >= 3 &&
        typeof parsed[0] === "number" &&
        typeof parsed[2] === "string"
      ) {
        if (parsed[1] === "o" || parsed[1] === "stdout") {
          frames.push({
            timeSec: Math.max(0, parsed[0]),
            text: parsed[2],
          });
        }
      }
    } catch {
      // Fallback for plain text line
      if (i > 0 || !lines[0].startsWith("{")) {
        frames.push({ timeSec: i * 0.05, text: `${lines[i]}\r\n` });
      }
    }
  }

  frames.sort((a, b) => a.timeSec - b.timeSec);
  const baseTime = frames[0]?.timeSec ?? 0;
  const normalized = frames.map((f) => ({
    timeSec: Math.max(0, f.timeSec - baseTime),
    text: f.text,
  }));
  const durationSec =
    normalized.length > 0 ? normalized[normalized.length - 1].timeSec : 0;

  return { width, height, durationSec, frames: normalized };
}

function formatClock(sec: number): string {
  const s = Math.max(0, sec);
  const mins = Math.floor(s / 60);
  const rem = Math.floor(s % 60);
  const tenths = Math.floor((s - Math.floor(s)) * 10);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${pad(mins)}:${pad(rem)}.${tenths}`;
}

export interface TerminalRecordingPlayerModalProps {
  title: string;
  castContent: string;
  isLightTheme?: boolean;
  onClose: () => void;
}

export const TerminalRecordingPlayerModal: React.FC<
  TerminalRecordingPlayerModalProps
> = ({ title, castContent, isLightTheme = false, onClose }) => {
  const { t } = useI18n();
  const parsed = useMemo(() => parseAsciicastContent(castContent), [castContent]);

  const containerRef = useRef<HTMLDivElement | null>(null);
  const termRef = useRef<Terminal | null>(null);
  const trackRef = useRef<HTMLDivElement | null>(null);
  const renderedIdxRef = useRef<number>(0);

  const [playing, setPlaying] = useState(true);
  const [speed, setSpeed] = useState<"1" | "2" | "4">("1");
  const [currentSec, setCurrentSec] = useState(0);

  const renderUpToTime = (targetSec: number, resetFirst = false) => {
    const term = termRef.current;
    if (!term) return;
    if (resetFirst) {
      term.reset();
      renderedIdxRef.current = 0;
    }
    let idx = renderedIdxRef.current;
    let batch = "";
    while (
      idx < parsed.frames.length &&
      parsed.frames[idx].timeSec <= targetSec
    ) {
      batch += parsed.frames[idx].text;
      idx += 1;
    }
    renderedIdxRef.current = idx;
    if (batch) {
      term.write(batch);
    }
  };

  useEffect(() => {
    if (!containerRef.current) return;
    const term = new Terminal({
      cols: parsed.width,
      rows: parsed.height,
      disableStdin: true,
      cursorBlink: false,
      fontSize: 12.5,
      fontFamily:
        '"JetBrains Mono", "Cascadia Mono", "SF Mono", Menlo, Consolas, monospace',
      theme: isLightTheme
        ? {
            background: "#f7f7fa",
            foreground: "#26232e",
            cursor: "#5e448e",
            selectionBackground: "#d9c9ee",
          }
        : {
            background: "#1e1e21",
            foreground: "#ece9ee",
            cursor: "#f39c75",
            selectionBackground: "#524261",
          },
    });
    const fitAddon = new FitAddon();
    term.loadAddon(fitAddon);
    term.open(containerRef.current);
    try {
      fitAddon.fit();
    } catch {
      // ignore initial fit race
    }
    termRef.current = term;
    renderedIdxRef.current = 0;
    renderUpToTime(0, true);

    return () => {
      termRef.current = null;
      try {
        term.dispose();
      } catch {
        // ignore
      }
    };
  }, [parsed, isLightTheme]);

  useEffect(() => {
    if (!playing) return;
    if (parsed.durationSec <= 0) {
      renderUpToTime(0, false);
      setPlaying(false);
      return;
    }

    let rafId = 0;
    let lastTs = performance.now();
    const mult = Number(speed);

    const step = (now: number) => {
      const dt = ((now - lastTs) / 1000) * mult;
      lastTs = now;
      setCurrentSec((prev) => {
        const next = Math.min(parsed.durationSec, prev + dt);
        renderUpToTime(next, false);
        if (next >= parsed.durationSec) {
          setPlaying(false);
        }
        return next;
      });
      rafId = requestAnimationFrame(step);
    };

    rafId = requestAnimationFrame(step);
    return () => cancelAnimationFrame(rafId);
  }, [playing, speed, parsed]);

  const seekToFraction = (fraction: number) => {
    const clamped = Math.min(1, Math.max(0, fraction));
    const target = clamped * parsed.durationSec;
    setCurrentSec(target);
    renderUpToTime(target, true);
  };

  const handleTrackMouseDown = (e: React.MouseEvent<HTMLDivElement>) => {
    const compute = (clientX: number) => {
      const el = trackRef.current;
      if (!el) return;
      const r = el.getBoundingClientRect();
      if (r.width <= 0) return;
      seekToFraction((clientX - r.left) / r.width);
    };
    setPlaying(false);
    compute(e.clientX);

    const onMove = (ev: MouseEvent) => compute(ev.clientX);
    const onUp = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  const progressPct =
    parsed.durationSec > 0
      ? Math.min(100, (currentSec / parsed.durationSec) * 100)
      : 100;

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 780,
          height: 520,
          display: "flex",
          flexDirection: "column",
        }}
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header */}
        <div
          style={{
            height: 44,
            padding: "0 14px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 9,
          }}
        >
          <Video size={15} color="var(--fs-accent)" />
          <span style={{ fontSize: 13, fontWeight: 600, flex: 1 }}>
            {`${t("录制回放")} — ${title}`}
          </span>
          <span className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {`${parsed.width}×${parsed.height} · ${parsed.frames.length} frames`}
          </span>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={13} />
          </button>
        </div>

        {/* Read-Only xterm Viewport */}
        <div
          ref={containerRef}
          style={{
            flex: 1,
            minHeight: 0,
            padding: 6,
            background: "var(--fs-field)",
            overflow: "hidden",
          }}
        />

        {/* Scrubber & Playback Controls */}
        <div
          style={{
            padding: "10px 14px",
            borderTop: "1px solid var(--fs-track)",
            background: "var(--fs-toolbar)",
            display: "flex",
            alignItems: "center",
            gap: 10,
          }}
        >
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => {
              if (currentSec >= parsed.durationSec) {
                seekToFraction(0);
                setPlaying(true);
              } else {
                setPlaying((v) => !v);
              }
            }}
          >
            {playing ? <Pause size={11} /> : <Play size={11} />}
            <span>{playing ? t("暂停") : t("播放")}</span>
          </button>

          <button
            type="button"
            className="fs-btn compact"
            title={t("从头回放")}
            onClick={() => {
              seekToFraction(0);
              setPlaying(true);
            }}
          >
            <RotateCcw size={11} />
          </button>

          {/* Interactive Timeline Scrubber */}
          <div
            ref={trackRef}
            onMouseDown={handleTrackMouseDown}
            style={{
              flex: 1,
              height: 18,
              display: "flex",
              alignItems: "center",
              cursor: "pointer",
            }}
          >
            <div
              style={{
                position: "relative",
                width: "100%",
                height: 6,
                borderRadius: 99,
                background: "var(--fs-track)",
              }}
            >
              <div
                style={{
                  width: `${progressPct}%`,
                  height: "100%",
                  borderRadius: 99,
                  background: "var(--fs-accent)",
                }}
              />
              <div
                style={{
                  position: "absolute",
                  top: "50%",
                  left: `${progressPct}%`,
                  transform: "translate(-50%, -50%)",
                  width: 11,
                  height: 11,
                  borderRadius: "50%",
                  background: "var(--fs-ink)",
                  border: "2px solid var(--fs-accent)",
                }}
              />
            </div>
          </div>

          <span
            className="fs-mono"
            style={{ fontSize: 11, color: "var(--fs-muted)", minWidth: 96 }}
          >
            {`${formatClock(currentSec)} / ${formatClock(parsed.durationSec)}`}
          </span>

          <WorkbenchSegmented
            value={speed}
            options={[
              { value: "1", label: "1×" },
              { value: "2", label: "2×" },
              { value: "4", label: "4×" },
            ]}
            onChange={setSpeed}
          />
        </div>
      </div>
    </div>,
    document.body
  );
};
