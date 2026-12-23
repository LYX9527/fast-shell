import React, { useEffect, useMemo, useRef, useState } from "react";
import { ChevronDown, ChevronRight } from "lucide-react";
import { useI18n } from "../../i18n";
import {
  computeJsonFoldRanges,
  tokenizeSyntaxDocument,
  type SyntaxLanguage,
} from "./syntaxTokenizer";

/* ============================================================================
   1:1 SyntaxCodeEditor — Line-Numbered Syntax Editor & Read-Only Fold Viewer
   Matches SFTPTextEditorWindow.swift, APICodeEditor, SQL Editor & Kafka Viewer
   ============================================================================ */

export interface SyntaxCodeEditorProps {
  value: string;
  onChange?: (next: string) => void;
  language?: SyntaxLanguage;
  readOnly?: boolean;
  enableFolding?: boolean;
  foldCommand?: { action: "collapseAll" | "expandAll"; seq: number } | null;
  kafkaJsonLiterals?: boolean;
  placeholder?: string;
  minHeight?: number;
  maxHeight?: number;
  style?: React.CSSProperties;
  textareaRef?: React.RefObject<HTMLTextAreaElement | null>;
  onKeyDown?: (e: React.KeyboardEvent<HTMLTextAreaElement>) => void;
  onContextMenu?: (e: React.MouseEvent<HTMLElement>) => void;
  onCursorChange?: (info: {
    line: number;
    column: number;
    totalLines: number;
    selectionStart: number;
    selectionEnd: number;
  }) => void;
}

export const SyntaxCodeEditor: React.FC<SyntaxCodeEditorProps> = ({
  value,
  onChange,
  language = "plain",
  readOnly = false,
  enableFolding = false,
  foldCommand = null,
  kafkaJsonLiterals = false,
  placeholder,
  minHeight = 120,
  maxHeight,
  style,
  textareaRef: externalTextareaRef,
  onKeyDown,
  onContextMenu,
  onCursorChange,
}) => {
  const { t } = useI18n();
  const internalTextareaRef = useRef<HTMLTextAreaElement | null>(null);
  const textareaRef = externalTextareaRef ?? internalTextareaRef;
  const gutterRef = useRef<HTMLDivElement | null>(null);
  const overlayRef = useRef<HTMLPreElement | null>(null);
  const viewerRef = useRef<HTMLDivElement | null>(null);
  const [activeLine, setActiveLine] = useState<number>(1);
  const [collapsedLines, setCollapsedLines] = useState<Set<number>>(
    () => new Set()
  );

  const lines = useMemo(() => value.split("\n"), [value]);
  const lineCount = Math.max(1, lines.length);

  // Highlight up to 5,000 lines for instant responsiveness on large payloads
  const tokenizedLines = useMemo(() => {
    if (language === "plain" || lines.length > 5000) {
      return null;
    }
    return tokenizeSyntaxDocument(value, language, { kafkaJsonLiterals });
  }, [value, language, kafkaJsonLiterals, lines.length]);

  const foldRanges = useMemo(() => {
    if (
      !enableFolding ||
      !readOnly ||
      (language !== "json" && language !== "jsonc") ||
      lines.length > 5000
    ) {
      return new Map();
    }
    return computeJsonFoldRanges(value);
  }, [enableFolding, readOnly, language, value, lines.length]);

  useEffect(() => {
    setCollapsedLines(new Set());
  }, [value]);

  useEffect(() => {
    if (!foldCommand) return;
    if (foldCommand.action === "expandAll") {
      setCollapsedLines(new Set());
    } else if (foldCommand.action === "collapseAll") {
      const topLevel = new Set<number>();
      let skipUntil = -1;
      for (let i = 0; i < lines.length; i++) {
        if (i <= skipUntil) continue;
        const r = foldRanges.get(i);
        if (r && (i > 0 || lines.length > 2)) {
          if (i === 0 && r.endLine === lines.length - 1) continue;
          topLevel.add(i);
          skipUntil = r.endLine;
        }
      }
      setCollapsedLines(topLevel);
    }
  }, [foldCommand, foldRanges, lines.length]);

  const reportCursor = (el: HTMLTextAreaElement | null) => {
    if (!el) return;
    const pos = el.selectionStart ?? 0;
    const before = el.value.slice(0, pos);
    const firstNewlineSplit = before.split("\n");
    const line = firstNewlineSplit.length;
    const column = (firstNewlineSplit[firstNewlineSplit.length - 1]?.length ?? 0) + 1;
    setActiveLine(line);
    onCursorChange?.({
      line,
      column,
      totalLines: Math.max(1, el.value.split("\n").length),
      selectionStart: el.selectionStart ?? 0,
      selectionEnd: el.selectionEnd ?? 0,
    });
  };

  // Read-Only Foldable Viewer Mode (used by JSON Response Viewer & Kafka Payload Viewer)
  if (readOnly && enableFolding && foldRanges.size > 0) {
    const visibleRows: {
      lineIdx: number;
      folded?: { endLine: number; kind: "object" | "array"; count: number };
    }[] = [];
    for (let idx = 0; idx < lines.length; idx++) {
      const fold = foldRanges.get(idx);
      if (fold && collapsedLines.has(idx)) {
        visibleRows.push({ lineIdx: idx, folded: fold });
        idx = fold.endLine;
      } else {
        visibleRows.push({ lineIdx: idx });
      }
    }

    return (
      <div
        className="fs-code-editor is-readonly-foldable"
        style={{ minHeight, maxHeight, ...style }}
        onContextMenu={onContextMenu}
      >
        <div ref={gutterRef} className="fs-code-gutter is-foldable">
          {visibleRows.map(({ lineIdx }) => {
            const hasFold = foldRanges.has(lineIdx);
            const isCollapsed = collapsedLines.has(lineIdx);
            return (
              <div key={lineIdx} className="fs-code-gutter-row">
                <span>{lineIdx + 1}</span>
                <span className="fs-code-fold-slot">
                  {hasFold ? (
                    <button
                      type="button"
                      className="fs-code-fold-btn"
                      onClick={() =>
                        setCollapsedLines((prev) => {
                          const next = new Set(prev);
                          if (next.has(lineIdx)) next.delete(lineIdx);
                          else next.add(lineIdx);
                          return next;
                        })
                      }
                    >
                      {isCollapsed ? (
                        <ChevronRight size={10} />
                      ) : (
                        <ChevronDown size={10} />
                      )}
                    </button>
                  ) : null}
                </span>
              </div>
            );
          })}
        </div>
        <div
          ref={viewerRef}
          className="fs-code-viewer"
          onScroll={(e) => {
            if (gutterRef.current) {
              gutterRef.current.scrollTop = e.currentTarget.scrollTop;
            }
          }}
        >
          {visibleRows.map(({ lineIdx, folded }) => {
            const toks = tokenizedLines ? tokenizedLines[lineIdx] : null;
            return (
              <div key={lineIdx} className="fs-code-viewer-line">
                {toks && toks.length > 0
                  ? toks.map((tok, ti) => (
                      <span key={ti} className={`fs-tok-${tok.kind}`}>
                        {tok.text}
                      </span>
                    ))
                  : lines[lineIdx] || "\u200b"}
                {folded && (
                  <button
                    type="button"
                    className="fs-code-fold-pill"
                    onClick={() =>
                      setCollapsedLines((prev) => {
                        const next = new Set(prev);
                        next.delete(lineIdx);
                        return next;
                      })
                    }
                  >
                    {folded.kind === "object"
                      ? `{…} ${folded.count} ${t("个字段")}`
                      : `[…] ${folded.count} ${t("个元素")}`}
                  </button>
                )}
              </div>
            );
          })}
        </div>
      </div>
    );
  }

  const useSyntaxOverlay = tokenizedLines !== null;

  return (
    <div
      className="fs-code-editor"
      style={{ minHeight, maxHeight, ...style }}
    >
      <div ref={gutterRef} className="fs-code-gutter">
        {Array.from({ length: Math.min(lineCount, 5000) }, (_, idx) => {
          const ln = idx + 1;
          const isCur = !readOnly && ln === activeLine;
          return (
            <div
              key={idx}
              className={isCur ? "fs-code-gutter-active" : undefined}
            >
              {ln}
            </div>
          );
        })}
      </div>

      <div className="fs-code-stage">
        {useSyntaxOverlay && (
          <pre
            ref={overlayRef}
            className="fs-code-highlight-layer"
            aria-hidden="true"
          >
            {tokenizedLines.map((toks, idx) => {
              const ln = idx + 1;
              const isCur = !readOnly && ln === activeLine;
              return (
                <div
                  key={idx}
                  className={`fs-code-line ${isCur ? "is-active-line" : ""}`}
                >
                  {toks.length === 0
                    ? "\n"
                    : toks.map((tok, ti) => (
                        <span key={ti} className={`fs-tok-${tok.kind}`}>
                          {tok.text}
                        </span>
                      ))}
                </div>
              );
            })}
          </pre>
        )}

        <textarea
          ref={(el) => {
            (
              internalTextareaRef as React.MutableRefObject<HTMLTextAreaElement | null>
            ).current = el;
            if (externalTextareaRef) {
              (
                externalTextareaRef as React.MutableRefObject<HTMLTextAreaElement | null>
              ).current = el;
            }
          }}
          className={`fs-code-textarea ${
            useSyntaxOverlay ? "has-syntax-overlay" : ""
          }`}
          value={value}
          readOnly={readOnly}
          placeholder={placeholder}
          spellCheck={false}
          autoCapitalize="off"
          autoComplete="off"
          autoCorrect="off"
          onContextMenu={onContextMenu}
          onClick={(e) => reportCursor(e.currentTarget)}
          onKeyUp={(e) => reportCursor(e.currentTarget)}
          onSelect={(e) => reportCursor(e.currentTarget)}
          onKeyDown={(e) => {
            onKeyDown?.(e);
            if (e.defaultPrevented) return;
            if (!readOnly && e.key === "Tab") {
              e.preventDefault();
              const el = e.currentTarget;
              const start = el.selectionStart ?? 0;
              const end = el.selectionEnd ?? 0;
              const next = `${value.slice(0, start)}  ${value.slice(end)}`;
              onChange?.(next);
              requestAnimationFrame(() => {
                el.selectionStart = start + 2;
                el.selectionEnd = start + 2;
                reportCursor(el);
              });
            }
          }}
          onChange={(e) => {
            onChange?.(e.target.value);
            reportCursor(e.currentTarget);
          }}
          onScroll={(e) => {
            const top = e.currentTarget.scrollTop;
            const left = e.currentTarget.scrollLeft;
            if (gutterRef.current) {
              gutterRef.current.scrollTop = top;
            }
            if (overlayRef.current) {
              overlayRef.current.scrollTop = top;
              overlayRef.current.scrollLeft = left;
            }
          }}
        />
      </div>
    </div>
  );
};
