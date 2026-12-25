import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Columns2, LayoutGrid, Rows2, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type { WorkbenchLayoutMode, WorkbenchTopologyPreset } from "../../types";
import { computeSafeAnchoredMenuPos } from "../common/WorkbenchControls";

interface TopologyCardSpec {
  id: WorkbenchTopologyPreset;
  labelKey: string;
  renderDiagram: (active: boolean) => React.ReactNode;
}

const strokeFor = (active: boolean) =>
  active ? "var(--fs-accent)" : "var(--fs-muted)";

const TOPOLOGY_CARDS: TopologyCardSpec[] = [
  {
    id: "single",
    labelKey: "layout.single",
    renderDiagram: (a) => (
      <svg width="28" height="20" viewBox="0 0 28 20" fill="none">
        <rect x="1.5" y="1.5" width="25" height="17" rx="2.5" stroke={strokeFor(a)} strokeWidth="1.4" />
      </svg>
    ),
  },
  {
    id: "split",
    labelKey: "layout.splitLr",
    renderDiagram: (a) => (
      <svg width="28" height="20" viewBox="0 0 28 20" fill="none">
        <rect x="1.5" y="1.5" width="25" height="17" rx="2.5" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="14" y1="2" x2="14" y2="18" stroke={strokeFor(a)} strokeWidth="1.4" />
      </svg>
    ),
  },
  {
    id: "splitVertical",
    labelKey: "layout.splitTb",
    renderDiagram: (a) => (
      <svg width="28" height="20" viewBox="0 0 28 20" fill="none">
        <rect x="1.5" y="1.5" width="25" height="17" rx="2.5" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="2" y1="10" x2="26" y2="10" stroke={strokeFor(a)} strokeWidth="1.4" />
      </svg>
    ),
  },
  {
    id: "left1Right2",
    labelKey: "layout.left1Right2",
    renderDiagram: (a) => (
      <svg width="28" height="20" viewBox="0 0 28 20" fill="none">
        <rect x="1.5" y="1.5" width="25" height="17" rx="2.5" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="14" y1="2" x2="14" y2="18" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="14" y1="10" x2="26" y2="10" stroke={strokeFor(a)} strokeWidth="1.4" />
      </svg>
    ),
  },
  {
    id: "left2Right1",
    labelKey: "layout.left2Right1",
    renderDiagram: (a) => (
      <svg width="28" height="20" viewBox="0 0 28 20" fill="none">
        <rect x="1.5" y="1.5" width="25" height="17" rx="2.5" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="14" y1="2" x2="14" y2="18" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="2" y1="10" x2="14" y2="10" stroke={strokeFor(a)} strokeWidth="1.4" />
      </svg>
    ),
  },
  {
    id: "grid",
    labelKey: "layout.grid2x2",
    renderDiagram: (a) => (
      <svg width="28" height="20" viewBox="0 0 28 20" fill="none">
        <rect x="1.5" y="1.5" width="25" height="17" rx="2.5" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="14" y1="2" x2="14" y2="18" stroke={strokeFor(a)} strokeWidth="1.4" />
        <line x1="2" y1="10" x2="26" y2="10" stroke={strokeFor(a)} strokeWidth="1.4" />
      </svg>
    ),
  },
];

export const TopbarLayoutGalleryPopover: React.FC<{
  layoutMode: WorkbenchLayoutMode;
  paneCount: number;
  onSelectPreset: (preset: WorkbenchTopologyPreset) => void;
  onSplitFocusedPane: (direction: "row" | "col") => void;
  onCloseFocusedPane: () => void;
}> = ({
  layoutMode,
  paneCount,
  onSelectPreset,
  onSplitFocusedPane,
  onCloseFocusedPane,
}) => {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const btnRef = useRef<HTMLButtonElement | null>(null);
  const popRef = useRef<HTMLDivElement | null>(null);
  const [pos, setPos] = useState<{ left: number; top: number }>({
    left: 0,
    top: 0,
  });

  useLayoutEffect(() => {
    if (!open || !btnRef.current) return;
    const rect = btnRef.current.getBoundingClientRect();
    const safe = computeSafeAnchoredMenuPos(rect, 292, 268, "right", 320);
    setPos({ left: safe.left, top: safe.top });
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (
        target &&
        (btnRef.current?.contains(target) || popRef.current?.contains(target))
      ) {
        return;
      }
      setOpen(false);
    };
    const onKey = (ev: KeyboardEvent) => {
      if (ev.key === "Escape") setOpen(false);
    };
    window.addEventListener("mousedown", onDown, true);
    window.addEventListener("keydown", onKey, true);
    return () => {
      window.removeEventListener("mousedown", onDown, true);
      window.removeEventListener("keydown", onKey, true);
    };
  }, [open]);

  return (
    <>
      <button
        ref={btnRef}
        type="button"
        className={`fs-btn-icon ${paneCount > 1 || open ? "active" : ""}`}
        title={t("layout.galleryTitle")}
        aria-label={t("layout.galleryTitle")}
        onClick={(e) => {
          e.stopPropagation();
          setOpen((v) => !v);
        }}
      >
        {layoutMode === "split" ? (
          <Columns2 size={14} />
        ) : layoutMode === "splitVertical" ? (
          <Rows2 size={14} />
        ) : (
          <LayoutGrid size={14} />
        )}
      </button>

      {open &&
        createPortal(
          <div
            ref={popRef}
            className="fs-popup-menu"
            style={{
              left: pos.left,
              top: pos.top,
              width: 292,
              padding: 10,
              display: "flex",
              flexDirection: "column",
              gap: 8,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            <div
              style={{
                fontSize: 11,
                fontWeight: 600,
                color: "var(--fs-muted)",
                display: "flex",
                alignItems: "center",
                justifyContent: "space-between",
              }}
            >
              <span>{t("layout.galleryTitle")}</span>
              <span className="fs-mono" style={{ fontSize: 10 }}>
                {paneCount}×
              </span>
            </div>

            <div
              style={{
                display: "grid",
                gridTemplateColumns: "1fr 1fr",
                gap: 6,
              }}
            >
              {TOPOLOGY_CARDS.map((card) => {
                const isCurrent =
                  layoutMode === card.id &&
                  ((card.id === "single" && paneCount === 1) ||
                    ((card.id === "split" || card.id === "splitVertical") &&
                      paneCount === 2) ||
                    ((card.id === "left1Right2" || card.id === "left2Right1") &&
                      paneCount === 3) ||
                    (card.id === "grid" && paneCount === 4));
                return (
                  <button
                    key={card.id}
                    type="button"
                    onClick={() => {
                      onSelectPreset(card.id);
                      setOpen(false);
                    }}
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 7,
                      padding: "6px 7px",
                      borderRadius: 6,
                      border: isCurrent
                        ? "1px solid var(--fs-accent)"
                        : "1px solid var(--fs-track)",
                      background: isCurrent
                        ? "var(--fs-selected)"
                        : "var(--fs-listing)",
                      color: "var(--fs-ink)",
                      fontSize: 11,
                      cursor: "pointer",
                      textAlign: "left",
                    }}
                  >
                    <span style={{ flexShrink: 0 }}>
                      {card.renderDiagram(isCurrent)}
                    </span>
                    <span
                      style={{
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {t(card.labelKey)}
                    </span>
                  </button>
                );
              })}
            </div>

            <div className="fs-popup-sep" />

            <div style={{ display: "flex", gap: 5 }}>
              <button
                type="button"
                className="fs-btn compact"
                style={{ flex: 1, justifyContent: "center" }}
                onClick={() => {
                  onSplitFocusedPane("row");
                  setOpen(false);
                }}
              >
                <Columns2 size={12} />
                <span>{t("layout.splitRight")}</span>
              </button>
              <button
                type="button"
                className="fs-btn compact"
                style={{ flex: 1, justifyContent: "center" }}
                onClick={() => {
                  onSplitFocusedPane("col");
                  setOpen(false);
                }}
              >
                <Rows2 size={12} />
                <span>{t("layout.splitDown")}</span>
              </button>
              {paneCount > 1 && (
                <button
                  type="button"
                  className="fs-btn compact"
                  title={t("layout.closePane")}
                  onClick={() => {
                    onCloseFocusedPane();
                    setOpen(false);
                  }}
                >
                  <X size={12} />
                </button>
              )}
            </div>
          </div>,
          document.body
        )}
    </>
  );
};
