import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Check, ChevronDown, ChevronRight, ChevronUp } from "lucide-react";
import { useI18n } from "../../i18n";

/* ============================================================================
   1:1 SHARED CONTROLS (WorkbenchMenus.swift & WorkbenchControls.swift)
   Zero native <select> or unstyled <input type="checkbox"> anywhere!
   ============================================================================ */

export interface DropdownChoice<T extends string | number> {
  value: T;
  label: string;
  icon?: React.ReactNode;
  disabled?: boolean;
  separatorBefore?: boolean;
}

const VIEWPORT_SAFE_PAD = 8;

export function computeSafePointMenuPos(
  x: number,
  y: number,
  menuWidth: number,
  menuHeight: number
): { left: number; top: number } {
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  let left = x;
  if (left + menuWidth + VIEWPORT_SAFE_PAD > vw) {
    left =
      x - menuWidth >= VIEWPORT_SAFE_PAD
        ? x - menuWidth
        : vw - menuWidth - VIEWPORT_SAFE_PAD;
  }
  left = Math.max(
    VIEWPORT_SAFE_PAD,
    Math.min(left, Math.max(VIEWPORT_SAFE_PAD, vw - menuWidth - VIEWPORT_SAFE_PAD))
  );

  let top = y;
  if (top + menuHeight + VIEWPORT_SAFE_PAD > vh) {
    top =
      y - menuHeight >= VIEWPORT_SAFE_PAD
        ? y - menuHeight
        : vh - menuHeight - VIEWPORT_SAFE_PAD;
  }
  top = Math.max(
    VIEWPORT_SAFE_PAD,
    Math.min(top, Math.max(VIEWPORT_SAFE_PAD, vh - menuHeight - VIEWPORT_SAFE_PAD))
  );
  return { left, top };
}

export function computeSafeAnchoredMenuPos(
  anchor: DOMRect,
  menuWidth: number,
  menuHeight: number,
  align: "left" | "right" = "left",
  maxCap = 340
): { left: number; top: number; maxHeight: number } {
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  const spaceBelow = vh - anchor.bottom - VIEWPORT_SAFE_PAD - 4;
  const spaceAbove = anchor.top - VIEWPORT_SAFE_PAD - 4;
  const openBelow = spaceBelow >= menuHeight || spaceBelow >= spaceAbove;
  const availableV = Math.max(96, openBelow ? spaceBelow : spaceAbove);
  const maxHeight = Math.min(maxCap, availableV);
  const effectiveHeight = Math.min(menuHeight, maxHeight);
  const rawLeft = align === "right" ? anchor.right - menuWidth : anchor.left;
  const left = Math.max(
    VIEWPORT_SAFE_PAD,
    Math.min(rawLeft, Math.max(VIEWPORT_SAFE_PAD, vw - menuWidth - VIEWPORT_SAFE_PAD))
  );
  const top = openBelow
    ? Math.min(anchor.bottom + 4, Math.max(VIEWPORT_SAFE_PAD, vh - effectiveHeight - VIEWPORT_SAFE_PAD))
    : Math.max(VIEWPORT_SAFE_PAD, anchor.top - effectiveHeight - 4);
  return { left, top, maxHeight };
}

export const WorkbenchFloatingContextMenu: React.FC<{
  x: number;
  y: number;
  minWidth?: number;
  onClose?: () => void;
  onMouseDown?: React.MouseEventHandler<HTMLDivElement>;
  onClick?: React.MouseEventHandler<HTMLDivElement>;
  className?: string;
  style?: React.CSSProperties;
  children: React.ReactNode;
}> = ({
  x,
  y,
  minWidth,
  onClose,
  onMouseDown,
  onClick,
  className = "fs-ctx-menu",
  style,
  children,
}) => {
  const menuRef = useRef<HTMLDivElement | null>(null);
  const [pos, setPos] = useState<{ left: number; top: number }>(() =>
    computeSafePointMenuPos(x, y, minWidth ?? 220, 180)
  );

  useLayoutEffect(() => {
    const el = menuRef.current;
    if (!el) return;
    const measure = () => {
      const rect = el.getBoundingClientRect();
      const next = computeSafePointMenuPos(x, y, rect.width, rect.height);
      setPos((prev) =>
        prev.left === next.left && prev.top === next.top ? prev : next
      );
    };
    measure();
    const ro =
      typeof ResizeObserver !== "undefined" ? new ResizeObserver(measure) : null;
    ro?.observe(el);
    window.addEventListener("resize", measure);
    return () => {
      ro?.disconnect();
      window.removeEventListener("resize", measure);
    };
  }, [x, y]);

  useEffect(() => {
    if (!onClose) return;
    const onDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (target && menuRef.current?.contains(target)) return;
      onClose();
    };
    const onKey = (ev: KeyboardEvent) => {
      if (ev.key === "Escape") {
        ev.preventDefault();
        ev.stopPropagation();
        onClose();
      }
    };
    window.addEventListener("mousedown", onDown, true);
    window.addEventListener("keydown", onKey, true);
    return () => {
      window.removeEventListener("mousedown", onDown, true);
      window.removeEventListener("keydown", onKey, true);
    };
  }, [onClose]);

  return createPortal(
    <div
      ref={menuRef}
      className={className}
      style={{
        left: pos.left,
        top: pos.top,
        ...(minWidth ? { minWidth } : undefined),
        ...style,
      }}
      onClick={(e) => {
        e.stopPropagation();
        onClick?.(e);
      }}
      onMouseDown={(e) => {
        e.stopPropagation();
        onMouseDown?.(e);
      }}
      onContextMenu={(e) => {
        e.preventDefault();
        e.stopPropagation();
      }}
    >
      {children}
    </div>,
    document.body
  );
};

export function WorkbenchDropdown<T extends string | number>({
  value,
  choices,
  onChange,
  leading,
  placeholder,
  disabled = false,
  compact = false,
  width,
  style,
  ariaLabel,
}: {
  value: T;
  choices: DropdownChoice<T>[];
  onChange: (next: T) => void;
  leading?: React.ReactNode;
  placeholder?: string;
  disabled?: boolean;
  compact?: boolean;
  width?: number | string;
  style?: React.CSSProperties;
  ariaLabel?: string;
}): React.ReactElement {
  const { t } = useI18n();
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<{
    left: number;
    top: number;
    width: number;
    maxHeight: number;
  } | null>(null);
  const [cursor, setCursor] = useState<number>(-1);
  const btnRef = useRef<HTMLButtonElement | null>(null);
  const menuRef = useRef<HTMLDivElement | null>(null);

  const selectedChoice = choices.find((c) => c.value === value);
  const displayTitle =
    selectedChoice?.label ?? placeholder ?? t("未选择");

  const computePosition = () => {
    const el = btnRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const menuRect = menuRef.current?.getBoundingClientRect();
    const idealH =
      menuRect && menuRect.height > 0
        ? menuRect.height
        : Math.min(
            327,
            12 +
              choices.length * 27 +
              choices.filter((c) => c.separatorBefore).length * 7
          );
    const width = Math.min(
      380,
      Math.max(150, rect.width, menuRect ? menuRect.width : 0)
    );
    const safe = computeSafeAnchoredMenuPos(rect, width, idealH, "left", 327);
    setPos({
      left: safe.left,
      top: safe.top,
      width: Math.min(380, Math.max(150, rect.width)),
      maxHeight: safe.maxHeight,
    });
  };

  useLayoutEffect(() => {
    if (!open) return;
    computePosition();
    const raf = requestAnimationFrame(computePosition);
    const idx = choices.findIndex((c) => c.value === value);
    setCursor(idx >= 0 ? idx : 0);
    return () => cancelAnimationFrame(raf);
  }, [open, choices.length, value]);

  useEffect(() => {
    if (!open) return;
    const onDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (
        target &&
        (btnRef.current?.contains(target) || menuRef.current?.contains(target))
      ) {
        return;
      }
      setOpen(false);
    };
    const onKey = (ev: KeyboardEvent) => {
      if (ev.key === "Escape") {
        ev.preventDefault();
        ev.stopPropagation();
        setOpen(false);
      } else if (ev.key === "ArrowDown") {
        ev.preventDefault();
        setCursor((prev) => {
          const next = (prev + 1) % Math.max(1, choices.length);
          return next;
        });
      } else if (ev.key === "ArrowUp") {
        ev.preventDefault();
        setCursor((prev) => {
          const len = Math.max(1, choices.length);
          return (prev - 1 + len) % len;
        });
      } else if (ev.key === "Enter") {
        ev.preventDefault();
        const item = choices[cursor];
        if (item && !item.disabled) {
          onChange(item.value);
          setOpen(false);
        }
      }
    };
    const onResize = () => setOpen(false);
    window.addEventListener("mousedown", onDown, true);
    window.addEventListener("keydown", onKey, true);
    window.addEventListener("resize", onResize);
    return () => {
      window.removeEventListener("mousedown", onDown, true);
      window.removeEventListener("keydown", onKey, true);
      window.removeEventListener("resize", onResize);
    };
  }, [open, choices, cursor, onChange]);

  return (
    <>
      <button
        ref={btnRef}
        type="button"
        aria-label={ariaLabel}
        disabled={disabled || choices.length === 0}
        className={`fs-dropdown-trigger ${compact ? "compact" : ""} ${
          open ? "open" : ""
        }`}
        style={width !== undefined ? { width, ...style } : style}
        onClick={(e) => {
          e.stopPropagation();
          if (disabled || choices.length === 0) return;
          setOpen((v) => !v);
        }}
      >
        {leading ?? selectedChoice?.icon}
        <span className="fs-dropdown-label">{displayTitle}</span>
        {open ? (
          <ChevronUp size={11} color="var(--fs-accent)" strokeWidth={2.4} />
        ) : (
          <ChevronDown size={11} color="var(--fs-accent)" strokeWidth={2.4} />
        )}
      </button>

      {open &&
        pos &&
        createPortal(
          <div
            ref={menuRef}
            className="fs-popup-menu"
            style={{
              left: pos.left,
              top: pos.top,
              minWidth: pos.width,
              maxWidth: 380,
              maxHeight: pos.maxHeight,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            {choices.map((item, idx) => {
              const checked = item.value === value;
              return (
                <React.Fragment key={String(item.value)}>
                  {item.separatorBefore && <div className="fs-popup-sep" />}
                  <button
                    type="button"
                    disabled={item.disabled}
                    className={`fs-popup-row ${checked ? "checked" : ""} ${
                      cursor === idx ? "highlighted" : ""
                    }`}
                    onMouseEnter={() => setCursor(idx)}
                    onClick={() => {
                      if (item.disabled) return;
                      onChange(item.value);
                      setOpen(false);
                    }}
                  >
                    {item.icon && (
                      <span
                        style={{
                          width: 15,
                          display: "inline-flex",
                          justifyContent: "center",
                          color: "var(--fs-accent)",
                          flexShrink: 0,
                        }}
                      >
                        {item.icon}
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
                      {item.label}
                    </span>
                    {checked && (
                      <Check
                        size={11}
                        color="var(--fs-accent)"
                        strokeWidth={2.5}
                      />
                    )}
                  </button>
                </React.Fragment>
              );
            })}
          </div>,
          document.body
        )}
    </>
  );
}

export interface PopupMenuItemSpec {
  label: string;
  icon?: React.ReactNode;
  checked?: boolean;
  danger?: boolean;
  disabled?: boolean;
  separatorBefore?: boolean;
  shortcutHint?: string;
  keepOpen?: boolean;
  onClick: () => void;
}

export const WorkbenchMenuButton: React.FC<{
  title?: string;
  ariaLabel?: string;
  className?: string;
  style?: React.CSSProperties;
  disabled?: boolean;
  items: PopupMenuItemSpec[];
  align?: "left" | "right";
  children: React.ReactNode;
}> = ({
  title,
  ariaLabel,
  className = "fs-btn-icon sm",
  style,
  disabled = false,
  items,
  align = "left",
  children,
}) => {
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<{
    left: number;
    top: number;
    maxHeight: number;
  } | null>(null);
  const btnRef = useRef<HTMLButtonElement | null>(null);
  const menuRef = useRef<HTMLDivElement | null>(null);

  useLayoutEffect(() => {
    if (!open || !btnRef.current) return;
    const measure = () => {
      if (!btnRef.current) return;
      const rect = btnRef.current.getBoundingClientRect();
      const menuRect = menuRef.current?.getBoundingClientRect();
      const estWidth = menuRect && menuRect.width > 0 ? menuRect.width : 224;
      const estHeight =
        menuRect && menuRect.height > 0
          ? menuRect.height
          : Math.min(340, 14 + items.length * 28 + (title ? 30 : 0));
      const safe = computeSafeAnchoredMenuPos(
        rect,
        estWidth,
        estHeight,
        align,
        340
      );
      setPos(safe);
    };
    measure();
    const raf = requestAnimationFrame(measure);
    return () => cancelAnimationFrame(raf);
  }, [open, items.length, align, title]);

  useEffect(() => {
    if (!open) return;
    const onDown = (ev: MouseEvent) => {
      const target = ev.target as Node | null;
      if (
        target &&
        (btnRef.current?.contains(target) || menuRef.current?.contains(target))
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
        title={ariaLabel}
        aria-label={ariaLabel}
        disabled={disabled}
        className={className}
        style={style}
        onClick={(e) => {
          e.stopPropagation();
          if (!disabled) setOpen((v) => !v);
        }}
      >
        {children}
      </button>

      {open &&
        pos &&
        createPortal(
          <div
            ref={menuRef}
            className="fs-popup-menu"
            style={{
              left: pos.left,
              top: pos.top,
              minWidth: 218,
              maxWidth: 320,
              maxHeight: pos.maxHeight,
            }}
            onClick={(e) => e.stopPropagation()}
          >
            {title && (
              <>
                <div className="fs-popup-hdr">{title}</div>
                <div className="fs-popup-sep" />
              </>
            )}
            {items.map((item, idx) => (
              <React.Fragment key={idx}>
                {item.separatorBefore && <div className="fs-popup-sep" />}
                <button
                  type="button"
                  disabled={item.disabled}
                  className={`fs-popup-row ${item.checked ? "checked" : ""} ${
                    item.danger ? "danger" : ""
                  }`}
                  onClick={() => {
                    if (item.disabled) return;
                    if (!item.keepOpen) setOpen(false);
                    item.onClick();
                  }}
                >
                  {item.icon && (
                    <span
                      style={{
                        width: 15,
                        display: "inline-flex",
                        justifyContent: "center",
                        color: item.danger
                          ? "var(--fs-error)"
                          : "var(--fs-accent)",
                        flexShrink: 0,
                      }}
                    >
                      {item.icon}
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
                    {item.label}
                  </span>
                  {item.checked ? (
                    <Check
                      size={11}
                      color="var(--fs-accent)"
                      strokeWidth={2.5}
                    />
                  ) : item.shortcutHint ? (
                    <span
                      className="fs-mono"
                      style={{ fontSize: 10, color: "var(--fs-muted)" }}
                    >
                      {item.shortcutHint}
                    </span>
                  ) : null}
                </button>
              </React.Fragment>
            ))}
          </div>,
          document.body
        )}
    </>
  );
};

export const WorkbenchCheckbox: React.FC<{
  checked: boolean;
  onChange: (next: boolean) => void;
  label?: React.ReactNode;
  disabled?: boolean;
  style?: React.CSSProperties;
}> = ({ checked, onChange, label, disabled = false, style }) => (
  <span
    role="checkbox"
    aria-checked={checked}
    tabIndex={disabled ? -1 : 0}
    className={`fs-checkbox-row ${disabled ? "disabled" : ""}`}
    style={style}
    onClick={(e) => {
      e.stopPropagation();
      if (!disabled) onChange(!checked);
    }}
    onKeyDown={(e) => {
      if ((e.key === " " || e.key === "Enter") && !disabled) {
        e.preventDefault();
        onChange(!checked);
      }
    }}
  >
    <span className={`fs-checkbox-box ${checked ? "checked" : ""}`}>
      <Check size={10} strokeWidth={3} />
    </span>
    {label !== undefined && <span>{label}</span>}
  </span>
);

export const WorkbenchSwitch: React.FC<{
  checked: boolean;
  onChange: (next: boolean) => void;
  label?: React.ReactNode;
  disabled?: boolean;
}> = ({ checked, onChange, label, disabled = false }) => (
  <span
    role="switch"
    aria-checked={checked}
    tabIndex={disabled ? -1 : 0}
    className={`fs-switch-row ${disabled ? "disabled" : ""}`}
    onClick={() => {
      if (!disabled) onChange(!checked);
    }}
    onKeyDown={(e) => {
      if ((e.key === " " || e.key === "Enter") && !disabled) {
        e.preventDefault();
        onChange(!checked);
      }
    }}
  >
    {label && <span style={{ fontWeight: 500 }}>{label}</span>}
    <span className={`fs-switch-track ${checked ? "checked" : ""}`}>
      <span className="fs-switch-thumb" />
    </span>
  </span>
);

export function WorkbenchSegmented<T extends string>({
  value,
  options,
  items,
  onChange,
  style,
}: {
  value: T;
  options?: { value: T; label: string; icon?: React.ReactNode }[];
  items?: { value: T; label: string; icon?: React.ReactNode }[];
  onChange: (next: T) => void;
  style?: React.CSSProperties;
}): React.ReactElement {
  const list = options ?? items ?? [];
  return (
    <div className="fs-segmented" style={style}>
      {list.map((opt) => {
        const active = opt.value === value;
        return (
          <button
            key={opt.value}
            type="button"
            className={`fs-segmented-btn ${active ? "active" : ""}`}
            style={{ flex: 1 }}
            onClick={() => onChange(opt.value)}
          >
            {opt.icon}
            <span>{opt.label}</span>
          </button>
        );
      })}
    </div>
  );
}

export const WorkbenchDisclosure: React.FC<{
  open: boolean;
  onToggle: () => void;
  title: React.ReactNode;
  icon?: React.ReactNode;
  children: React.ReactNode;
}> = ({ open, onToggle, title, icon, children }) => (
  <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
    <button
      type="button"
      onClick={onToggle}
      style={{
        display: "inline-flex",
        alignItems: "center",
        gap: 6,
        padding: "2px 0",
        border: "none",
        background: "transparent",
        color: "var(--fs-ink)",
        fontSize: 12,
        fontWeight: 500,
        cursor: "pointer",
        textAlign: "left",
      }}
    >
      <span className={`fs-disclosure-chevron ${open ? "open" : ""}`}>
        <ChevronRight size={11} color="var(--fs-muted)" />
      </span>
      {icon}
      <span>{title}</span>
    </button>
    {open && <div className="fs-disclosure-body" style={{ paddingLeft: 16 }}>{children}</div>}
  </div>
);

export const WorkbenchConfirmAlert: React.FC<{
  title: string;
  message?: string;
  description?: string;
  confirmLabel: string;
  cancelLabel?: string;
  danger?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
}> = ({
  title,
  message,
  description,
  confirmLabel,
  cancelLabel,
  danger = false,
  onConfirm,
  onCancel,
}) => {
  const bodyMessage = message ?? description;
  const { t } = useI18n();
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        onCancel();
      }
    };
    window.addEventListener("keydown", onKey, true);
    return () => window.removeEventListener("keydown", onKey, true);
  }, [onCancel]);
  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 380 }}
      onClick={onCancel}
    >
      <div
        className="fs-modal"
        style={{ width: 380, background: "var(--fs-popup)" }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            padding: "16px 16px 12px",
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          <div style={{ fontSize: 15, fontWeight: 600 }}>{title}</div>
          {bodyMessage && (
            <div
              style={{
                fontSize: 12,
                color: "var(--fs-muted)",
                lineHeight: 1.45,
                whiteSpace: "pre-wrap",
              }}
            >
              {bodyMessage}
            </div>
          )}
        </div>
        <div
          className="fs-modal-ftr"
          style={{ background: "var(--fs-popup)", borderTop: "1px solid var(--fs-track)" }}
        >
          <button type="button" className="fs-btn" onClick={onCancel}>
            {cancelLabel || t("common.cancel")}
          </button>
          <button
            type="button"
            className={`fs-btn ${danger ? "fs-btn-danger" : "fs-btn-primary"}`}
            onClick={onConfirm}
          >
            {confirmLabel}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

export const HighlightSearchText: React.FC<{
  text: string;
  query: string;
}> = ({ text, query }) => {
  const q = query.trim();
  if (!q) return <>{text}</>;
  const lower = text.toLowerCase();
  const qLower = q.toLowerCase();
  const parts: React.ReactNode[] = [];
  let cursor = 0;
  let key = 0;
  while (cursor < text.length) {
    const hit = lower.indexOf(qLower, cursor);
    if (hit < 0) {
      parts.push(text.slice(cursor));
      break;
    }
    if (hit > cursor) {
      parts.push(text.slice(cursor, hit));
    }
    parts.push(
      <span key={key++} className="fs-search-hit">
        {text.slice(hit, hit + q.length)}
      </span>
    );
    cursor = hit + q.length;
  }
  return <>{parts}</>;
};
