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
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const idealH = Math.min(327, 12 + choices.length * 27 + choices.filter((c) => c.separatorBefore).length * 7);
    const spaceBelow = vh - rect.bottom - 8;
    const spaceAbove = rect.top - 8;
    const openBelow = spaceBelow >= idealH || spaceBelow >= spaceAbove;
    const maxHeight = Math.max(96, Math.min(327, openBelow ? spaceBelow : spaceAbove));
    const width = Math.min(380, Math.max(150, rect.width));
    const left = Math.max(6, Math.min(rect.left, vw - width - 6));
    const top = openBelow
      ? rect.bottom + 4
      : Math.max(6, rect.top - Math.min(idealH, maxHeight) - 4);
    setPos({ left, top, width, maxHeight });
  };

  useLayoutEffect(() => {
    if (!open) return;
    computePosition();
    const idx = choices.findIndex((c) => c.value === value);
    setCursor(idx >= 0 ? idx : 0);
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
    const rect = btnRef.current.getBoundingClientRect();
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const estWidth = 224;
    const estHeight = Math.min(340, 14 + items.length * 28);
    const spaceBelow = vh - rect.bottom - 8;
    const openBelow = spaceBelow >= estHeight || spaceBelow >= rect.top - 8;
    const maxHeight = Math.max(120, Math.min(340, openBelow ? spaceBelow : rect.top - 8));
    const rawLeft = align === "right" ? rect.right - estWidth : rect.left;
    const left = Math.max(6, Math.min(rawLeft, vw - estWidth - 6));
    const top = openBelow ? rect.bottom + 4 : Math.max(6, rect.top - estHeight - 4);
    setPos({ left, top, maxHeight });
  }, [open, items.length, align]);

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
  confirmLabel: string;
  cancelLabel?: string;
  danger?: boolean;
  onConfirm: () => void;
  onCancel: () => void;
}> = ({
  title,
  message,
  confirmLabel,
  cancelLabel,
  danger = false,
  onConfirm,
  onCancel,
}) => {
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
          {message && (
            <div
              style={{
                fontSize: 12,
                color: "var(--fs-muted)",
                lineHeight: 1.45,
                whiteSpace: "pre-wrap",
              }}
            >
              {message}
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
