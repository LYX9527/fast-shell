import React, { useEffect, useState } from "react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";

/* ============================================================================
   UNIFIED SYSTEM-STYLED CUSTOM WINDOW TITLEBAR & CAPTION CONTROLS
   Replaces native OS titlebar with FastShell PanelPalette chrome
   ============================================================================ */

export type WindowResizeDir =
  | "n"
  | "s"
  | "e"
  | "w"
  | "ne"
  | "nw"
  | "se"
  | "sw";

export interface WorkbenchWindowFrameController {
  isMaximized: boolean;
  isWindowFocused: boolean;
  windowWidth: number;
  minimize: () => void;
  toggleMaximize: () => void;
  close: () => void;
  startResize: (dir: WindowResizeDir) => void;
}

export function useWorkbenchWindowFrame(): WorkbenchWindowFrameController {
  const [isMaximized, setIsMaximized] = useState(false);
  const [isWindowFocused, setIsWindowFocused] = useState(true);
  const [windowWidth, setWindowWidth] = useState<number>(() =>
    typeof window !== "undefined" ? window.innerWidth : 1280
  );

  useEffect(() => {
    let cancelled = false;
    let rafId = 0;

    const syncMaximized = () => {
      Backend.windowIsMaximized()
        .then((max) => {
          if (!cancelled) setIsMaximized(Boolean(max));
        })
        .catch(() => {});
    };

    syncMaximized();

    const onResize = () => {
      setWindowWidth(window.innerWidth);
      if (rafId) cancelAnimationFrame(rafId);
      rafId = requestAnimationFrame(syncMaximized);
    };
    const onFocus = () => setIsWindowFocused(true);
    const onBlur = () => setIsWindowFocused(false);

    window.addEventListener("resize", onResize);
    window.addEventListener("focus", onFocus);
    window.addEventListener("blur", onBlur);
    return () => {
      cancelled = true;
      if (rafId) cancelAnimationFrame(rafId);
      window.removeEventListener("resize", onResize);
      window.removeEventListener("focus", onFocus);
      window.removeEventListener("blur", onBlur);
    };
  }, []);

  return {
    isMaximized,
    isWindowFocused,
    windowWidth,
    minimize: () => {
      Backend.windowMinimize().catch(() => {});
    },
    toggleMaximize: () => {
      Backend.windowToggleMaximize()
        .then((next) => setIsMaximized(Boolean(next)))
        .catch(() => {});
    },
    close: () => {
      Backend.windowClose().catch(() => {});
    },
    startResize: (dir: WindowResizeDir) => {
      Backend.windowStartResizeDragging(dir).catch(() => {});
    },
  };
}

export const WorkbenchWindowResizeHandles: React.FC<{
  isMaximized: boolean;
  onStartResize: (dir: WindowResizeDir) => void;
}> = ({ isMaximized, onStartResize }) => {
  if (isMaximized) return null;
  const dirs: WindowResizeDir[] = [
    "n",
    "s",
    "w",
    "e",
    "nw",
    "ne",
    "sw",
    "se",
  ];
  return (
    <>
      {dirs.map((dir) => (
        <div
          key={dir}
          className={`fs-win-resize-edge edge-${dir}`}
          onMouseDown={(e) => {
            if (e.button !== 0) return;
            e.preventDefault();
            e.stopPropagation();
            onStartResize(dir);
          }}
        />
      ))}
    </>
  );
};

export const WorkbenchWindowControls: React.FC<{
  isMaximized: boolean;
  onMinimize: () => void;
  onToggleMaximize: () => void;
  onClose: () => void;
}> = ({ isMaximized, onMinimize, onToggleMaximize, onClose }) => {
  const { t } = useI18n();
  return (
    <div className="fs-window-controls" data-no-drag="true">
      <button
        type="button"
        className="fs-win-btn"
        title={t("win.minimize")}
        aria-label={t("win.minimize")}
        onClick={onMinimize}
      >
        <svg
          width="12"
          height="12"
          viewBox="0 0 12 12"
          fill="none"
          aria-hidden="true"
        >
          <path
            d="M2.25 6H9.75"
            stroke="currentColor"
            strokeWidth="1.25"
            strokeLinecap="round"
          />
        </svg>
      </button>

      <button
        type="button"
        className="fs-win-btn"
        title={isMaximized ? t("win.restore") : t("win.maximize")}
        aria-label={isMaximized ? t("win.restore") : t("win.maximize")}
        onClick={onToggleMaximize}
      >
        {isMaximized ? (
          <svg
            width="12"
            height="12"
            viewBox="0 0 12 12"
            fill="none"
            aria-hidden="true"
          >
            <rect
              x="1.85"
              y="3.85"
              width="6.3"
              height="6.3"
              rx="1"
              stroke="currentColor"
              strokeWidth="1.2"
            />
            <path
              d="M3.85 3.85V2.75C3.85 2.25 4.25 1.85 4.75 1.85H9.25C9.75 1.85 10.15 2.25 10.15 2.75V7.25C10.15 7.75 9.75 8.15 9.25 8.15H8.15"
              stroke="currentColor"
              strokeWidth="1.2"
              strokeLinecap="round"
            />
          </svg>
        ) : (
          <svg
            width="12"
            height="12"
            viewBox="0 0 12 12"
            fill="none"
            aria-hidden="true"
          >
            <rect
              x="2.25"
              y="2.25"
              width="7.5"
              height="7.5"
              rx="1.15"
              stroke="currentColor"
              strokeWidth="1.25"
            />
          </svg>
        )}
      </button>

      <button
        type="button"
        className="fs-win-btn win-close"
        title={t("win.close")}
        aria-label={t("win.close")}
        onClick={onClose}
      >
        <svg
          width="12"
          height="12"
          viewBox="0 0 12 12"
          fill="none"
          aria-hidden="true"
        >
          <path
            d="M2.6 2.6L9.4 9.4M9.4 2.6L2.6 9.4"
            stroke="currentColor"
            strokeWidth="1.25"
            strokeLinecap="round"
          />
        </svg>
      </button>
    </div>
  );
};

function isTitleBarInteractiveElement(target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  return Boolean(
    target.closest(
      "button, a, input, textarea, select, [role='button'], [role='menuitem'], .fs-tab, .fs-window-controls, [data-no-drag]"
    )
  );
}

export const WorkbenchTitleBar: React.FC<{
  brand: React.ReactNode;
  tabs: React.ReactNode;
  actions: React.ReactNode;
  isMaximized: boolean;
  showWindowControls?: boolean;
  onMinimize: () => void;
  onToggleMaximize: () => void;
  onClose: () => void;
}> = ({
  brand,
  tabs,
  actions,
  isMaximized,
  showWindowControls = true,
  onMinimize,
  onToggleMaximize,
  onClose,
}) => {
  const handleMouseDown = (e: React.MouseEvent<HTMLElement>) => {
    if (e.button !== 0) return;
    if (isTitleBarInteractiveElement(e.target)) return;
    e.preventDefault();
    if (e.detail === 2) {
      onToggleMaximize();
    } else if (e.detail === 1) {
      Backend.windowStartDragging().catch(() => {});
    }
  };

  return (
    <header className="fs-topbar" onMouseDown={handleMouseDown}>
      {brand}
      <div className="fs-topbar-sep" />
      {tabs}
      <div
        className="fs-topbar-drag-spacer"
        style={{ minWidth: 72, height: "100%", flexShrink: 0 }}
        title=""
      />
      <div className="fs-topbar-sep" />
      {actions}
      {showWindowControls && (
        <>
          <div className="fs-topbar-sep" />
          <WorkbenchWindowControls
            isMaximized={isMaximized}
            onMinimize={onMinimize}
            onToggleMaximize={onToggleMaximize}
            onClose={onClose}
          />
        </>
      )}
    </header>
  );
};
