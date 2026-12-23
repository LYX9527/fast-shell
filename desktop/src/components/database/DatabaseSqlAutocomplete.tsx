import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  Columns3,
  Code2,
  Eye,
  GitBranch,
  Link2,
  Table as TableIcon,
} from "lucide-react";
import { useI18n } from "../../i18n";
import {
  measureTextareaCaretViewportPos,
  type SqlCompletionChoice,
  type SqlCompletionContext,
  type SqlSuggestionKind,
} from "./sqlCompletionUtils";

export interface DatabaseSqlAutocompleteProps {
  textareaRef: React.RefObject<HTMLTextAreaElement | null>;
  context: SqlCompletionContext | null;
  selectedIndex: number;
  onSelectIndex: (idx: number) => void;
  onAccept: (choice: SqlCompletionChoice) => void;
  onDismiss: () => void;
}

function renderKindIcon(kind: SqlSuggestionKind): React.ReactNode {
  switch (kind) {
    case "table":
      return <TableIcon size={11} color="var(--fs-good)" />;
    case "view":
      return <Eye size={11} color="var(--fs-info)" />;
    case "column":
      return <Columns3 size={11} color="var(--fs-syntax-key)" />;
    case "cte":
      return <GitBranch size={11} color="var(--fs-copper)" />;
    case "alias":
      return <Link2 size={11} color="var(--fs-warning)" />;
    case "keyword":
    default:
      return <Code2 size={11} color="var(--fs-accent)" />;
  }
}

export const DatabaseSqlAutocomplete: React.FC<
  DatabaseSqlAutocompleteProps
> = ({
  textareaRef,
  context,
  selectedIndex,
  onSelectIndex,
  onAccept,
  onDismiss,
}) => {
  const { t } = useI18n();
  const popupRef = useRef<HTMLDivElement | null>(null);
  const activeRowRef = useRef<HTMLButtonElement | null>(null);
  const [pos, setPos] = useState<{
    left: number;
    top: number;
    maxHeight: number;
  } | null>(null);

  useLayoutEffect(() => {
    const el = textareaRef.current;
    if (!el || !context || context.choices.length === 0) {
      setPos(null);
      return;
    }
    const updatePosition = () => {
      const caret = measureTextareaCaretViewportPos(el, context.replaceStart);
      const vw = window.innerWidth;
      const vh = window.innerHeight;
      const popupWidth = 316;
      const estHeight = Math.min(238, context.choices.length * 25 + 32);
      const belowSpace = vh - (caret.top + caret.lineHeight + 6) - 8;
      const aboveSpace = caret.top - 12;
      const openBelow = belowSpace >= estHeight || belowSpace >= aboveSpace;
      const maxHeight = Math.max(
        110,
        Math.min(238, openBelow ? belowSpace : aboveSpace)
      );
      const left = Math.max(8, Math.min(caret.left, vw - popupWidth - 8));
      const top = openBelow
        ? caret.top + caret.lineHeight + 4
        : Math.max(8, caret.top - Math.min(estHeight, maxHeight) - 4);
      setPos({ left, top, maxHeight });
    };

    updatePosition();
    el.addEventListener("scroll", updatePosition);
    window.addEventListener("resize", updatePosition);
    return () => {
      el.removeEventListener("scroll", updatePosition);
      window.removeEventListener("resize", updatePosition);
    };
  }, [textareaRef, context]);

  useEffect(() => {
    activeRowRef.current?.scrollIntoView({ block: "nearest" });
  }, [selectedIndex]);

  useEffect(() => {
    if (!context || context.choices.length === 0) return;
    const onMouseDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (
        target &&
        (popupRef.current?.contains(target) ||
          textareaRef.current?.contains(target))
      ) {
        return;
      }
      onDismiss();
    };
    window.addEventListener("mousedown", onMouseDown, true);
    return () => window.removeEventListener("mousedown", onMouseDown, true);
  }, [context, onDismiss, textareaRef]);

  if (!context || context.choices.length === 0 || !pos) {
    return null;
  }

  const safeIdx = Math.max(
    0,
    Math.min(selectedIndex, context.choices.length - 1)
  );

  return createPortal(
    <div
      ref={popupRef}
      style={{
        position: "fixed",
        left: pos.left,
        top: pos.top,
        width: 316,
        maxHeight: pos.maxHeight,
        zIndex: 435,
        background: "var(--fs-popup)",
        border: "1px solid var(--fs-edge)",
        borderRadius: 7,
        boxShadow: "var(--fs-shadow)",
        display: "flex",
        flexDirection: "column",
        overflow: "hidden",
      }}
      onMouseDown={(e) => {
        // Keep focus & caret inside SQL textarea when clicking suggestions
        e.preventDefault();
      }}
    >
      <div
        style={{
          flex: 1,
          overflowY: "auto",
          padding: 4,
          display: "flex",
          flexDirection: "column",
          gap: 1,
        }}
      >
        {context.choices.map((item, idx) => {
          const active = idx === safeIdx;
          return (
            <button
              key={item.key}
              ref={active ? activeRowRef : undefined}
              type="button"
              onMouseEnter={() => onSelectIndex(idx)}
              onClick={() => onAccept(item)}
              style={{
                position: "relative",
                display: "flex",
                alignItems: "center",
                gap: 7,
                width: "100%",
                height: 24,
                minHeight: 24,
                padding: "0 8px",
                border: "none",
                borderRadius: 4,
                background: active ? "var(--fs-selected)" : "transparent",
                color:
                  item.kind === "keyword"
                    ? "var(--fs-accent)"
                    : "var(--fs-ink)",
                cursor: "pointer",
                textAlign: "left",
                fontSize: 11.5,
              }}
            >
              {active && (
                <span
                  style={{
                    position: "absolute",
                    left: 2,
                    top: 5,
                    bottom: 5,
                    width: 2,
                    borderRadius: 2,
                    background: "var(--fs-accent)",
                  }}
                />
              )}
              <span
                style={{
                  width: 14,
                  display: "inline-flex",
                  alignItems: "center",
                  justifyContent: "center",
                  flexShrink: 0,
                }}
              >
                {renderKindIcon(item.kind)}
              </span>
              <span
                className="fs-mono"
                style={{
                  flex: 1,
                  fontWeight: 500,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                }}
              >
                {item.label}
              </span>
              <span
                style={{
                  fontSize: 10,
                  color: "var(--fs-muted)",
                  maxWidth: 120,
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                  whiteSpace: "nowrap",
                  flexShrink: 0,
                }}
              >
                {item.detail}
              </span>
            </button>
          );
        })}
      </div>

      <div
        className="fs-mono"
        style={{
          height: 21,
          minHeight: 21,
          padding: "0 8px",
          borderTop: "1px solid var(--fs-track)",
          background: "var(--fs-surface)",
          display: "flex",
          alignItems: "center",
          justifyContent: "space-between",
          fontSize: 10,
          color: "var(--fs-muted)",
        }}
      >
        <span>{t("↑↓ 选择 · Tab / Enter 补全 · Esc 关闭")}</span>
        <span>{`${safeIdx + 1}/${context.choices.length}`}</span>
      </div>
    </div>,
    document.body
  );
};
