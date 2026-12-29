import React, { forwardRef, useImperativeHandle, useRef } from "react";
import { base64ToUint8Array, Backend, callBackend } from "../../api";

export interface DesktopFramePatch {
  x: number;
  y: number;
  width: number;
  height: number;
  fullWidth: number;
  fullHeight: number;
  rgbaBase64?: string;
  pngBase64?: string;
}

export interface RdpEmbeddedCanvasHandle {
  paintFrame: (patch: DesktopFramePatch) => void;
  clear: () => void;
  focus: () => void;
  capturePngDataUrl: () => string | null;
}

export interface RdpEmbeddedCanvasProps {
  protocol: "rdp" | "vnc";
  sessionId: number;
  waitingLabel: string;
  hasFrame: boolean;
}

/** IBM PC XT Set-1 Scancodes matching `ironrdp::input::Scancode` (`core/crates/rdp/src/lib.rs:113`) */
const DOM_CODE_TO_SET1_SCANCODE: Record<string, number> = {
  Escape: 0x01,
  Digit1: 0x02,
  Digit2: 0x03,
  Digit3: 0x04,
  Digit4: 0x05,
  Digit5: 0x06,
  Digit6: 0x07,
  Digit7: 0x08,
  Digit8: 0x09,
  Digit9: 0x0a,
  Digit0: 0x0b,
  Minus: 0x0c,
  Equal: 0x0d,
  Backspace: 0x0e,
  Tab: 0x0f,
  KeyQ: 0x10,
  KeyW: 0x11,
  KeyE: 0x12,
  KeyR: 0x13,
  KeyT: 0x14,
  KeyY: 0x15,
  KeyU: 0x16,
  KeyI: 0x17,
  KeyO: 0x18,
  KeyP: 0x19,
  BracketLeft: 0x1a,
  BracketRight: 0x1b,
  Enter: 0x1c,
  ControlLeft: 0x1d,
  KeyA: 0x1e,
  KeyS: 0x1f,
  KeyD: 0x20,
  KeyF: 0x21,
  KeyG: 0x22,
  KeyH: 0x23,
  KeyJ: 0x24,
  KeyK: 0x25,
  KeyL: 0x26,
  Semicolon: 0x27,
  Quote: 0x28,
  Backquote: 0x29,
  ShiftLeft: 0x2a,
  Backslash: 0x2b,
  KeyZ: 0x2c,
  KeyX: 0x2d,
  KeyC: 0x2e,
  KeyV: 0x2f,
  KeyB: 0x30,
  KeyN: 0x31,
  KeyM: 0x32,
  Comma: 0x33,
  Period: 0x34,
  Slash: 0x35,
  ShiftRight: 0x36,
  NumpadMultiply: 0x37,
  AltLeft: 0x38,
  Space: 0x39,
  CapsLock: 0x3a,
  F1: 0x3b,
  F2: 0x3c,
  F3: 0x3d,
  F4: 0x3e,
  F5: 0x3f,
  F6: 0x40,
  F7: 0x41,
  F8: 0x42,
  F9: 0x43,
  F10: 0x44,
  NumLock: 0x45,
  ScrollLock: 0x46,
  Numpad7: 0x47,
  Numpad8: 0x48,
  Numpad9: 0x49,
  NumpadSubtract: 0x4a,
  Numpad4: 0x4b,
  Numpad5: 0x4c,
  Numpad6: 0x4d,
  NumpadAdd: 0x4e,
  Numpad1: 0x4f,
  Numpad2: 0x50,
  Numpad3: 0x51,
  Numpad0: 0x52,
  NumpadDecimal: 0x53,
  F11: 0x57,
  F12: 0x58,
  NumpadEnter: 0xe01c,
  ControlRight: 0xe01d,
  NumpadDivide: 0xe035,
  PrintScreen: 0xe037,
  AltRight: 0xe038,
  Home: 0xe047,
  ArrowUp: 0xe048,
  PageUp: 0xe049,
  ArrowLeft: 0xe04b,
  ArrowRight: 0xe04d,
  End: 0xe04f,
  ArrowDown: 0xe050,
  PageDown: 0xe051,
  Insert: 0xe052,
  Delete: 0xe053,
  MetaLeft: 0xe05b,
  MetaRight: 0xe05c,
  ContextMenu: 0xe05d,
};

/** X11 Keysyms for RFB / VNC key events (`VNCInput.swift`) */
const DOM_KEY_TO_X11_KEYSYM: Record<string, number> = {
  Backspace: 0xff08,
  Tab: 0xff09,
  Enter: 0xff0d,
  Escape: 0xff1b,
  Insert: 0xff63,
  Delete: 0xffff,
  Home: 0xff50,
  ArrowLeft: 0xff51,
  ArrowUp: 0xff52,
  ArrowRight: 0xff53,
  ArrowDown: 0xff54,
  PageUp: 0xff55,
  PageDown: 0xff56,
  End: 0xff57,
  Shift: 0xffe1,
  Control: 0xffe3,
  Alt: 0xffe9,
  Meta: 0xffeb,
  CapsLock: 0xffe5,
  F1: 0xffbe,
  F2: 0xffbf,
  F3: 0xffc0,
  F4: 0xffc1,
  F5: 0xffc2,
  F6: 0xffc3,
  F7: 0xffc4,
  F8: 0xffc5,
  F9: 0xffc6,
  F10: 0xffc7,
  F11: 0xffc8,
  F12: 0xffc9,
};

function domButtonsToRfbMask(domButtons: number): number {
  let mask = 0;
  if (domButtons & 1) mask |= 1; // Left -> bit 0
  if (domButtons & 4) mask |= 2; // Middle -> bit 1
  if (domButtons & 2) mask |= 4; // Right -> bit 2
  return mask;
}

function domButtonToRdpCode(domButton: number): number {
  if (domButton === 0) return 1; // Left
  if (domButton === 2) return 2; // Right
  if (domButton === 1) return 3; // Middle
  return 0;
}

export const RdpEmbeddedCanvas = forwardRef<
  RdpEmbeddedCanvasHandle,
  RdpEmbeddedCanvasProps
>(({ protocol, sessionId, waitingLabel, hasFrame }, ref) => {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const imeInputRef = useRef<HTMLTextAreaElement | null>(null);
  const isComposingRef = useRef<boolean>(false);

  const focusInteractiveTarget = () => {
    if (imeInputRef.current) {
      imeInputRef.current.focus({ preventScroll: true });
    } else {
      canvasRef.current?.focus({ preventScroll: true });
    }
  };

  const notifyRdpFocus = (focused: boolean) => {
    if (protocol !== "rdp") return;
    void callBackend("rdp_clipboard_focus", {
      sessionId,
      focused,
    }).catch(() => {});
  };

  const sendUnicodeText = (text: string) => {
    if (!text) return;
    if (protocol === "rdp") {
      for (let i = 0; i < text.length; i++) {
        const cu = text.charCodeAt(i);
        void Backend.rdpInput({
          sessionId,
          kind: 5,
          flags: 1,
          code: cu,
          x: 0,
          y: 0,
          delta: 0,
        }).catch(() => {});
        void Backend.rdpInput({
          sessionId,
          kind: 5,
          flags: 0,
          code: cu,
          x: 0,
          y: 0,
          delta: 0,
        }).catch(() => {});
      }
      return;
    }

    for (const ch of text) {
      const cp = ch.codePointAt(0) || 0;
      const keysym = cp <= 0xff ? cp : 0x01000000 | cp;
      void callBackend("vnc_key", {
        sessionId,
        down: true,
        keysym,
      }).catch(() => {});
      void callBackend("vnc_key", {
        sessionId,
        down: false,
        keysym,
      }).catch(() => {});
    }
  };

  useImperativeHandle(ref, () => ({
    paintFrame: (patch: DesktopFramePatch) => {
      const canvas = canvasRef.current;
      if (!canvas) return;
      const ctx = canvas.getContext("2d");
      if (!ctx) return;

      const targetFullW = patch.fullWidth || patch.width;
      const targetFullH = patch.fullHeight || patch.height;
      if (
        targetFullW > 0 &&
        targetFullH > 0 &&
        (canvas.width !== targetFullW || canvas.height !== targetFullH)
      ) {
        let prevImg: ImageData | null = null;
        if (canvas.width > 0 && canvas.height > 0) {
          try {
            prevImg = ctx.getImageData(0, 0, canvas.width, canvas.height);
          } catch {
            prevImg = null;
          }
        }
        canvas.width = targetFullW;
        canvas.height = targetFullH;
        if (prevImg) {
          ctx.putImageData(prevImg, 0, 0);
        }
      }

      if (patch.rgbaBase64 && patch.width > 0 && patch.height > 0) {
        const rgba = base64ToUint8Array(patch.rgbaBase64);
        const expectedLen = patch.width * patch.height * 4;
        if (rgba.length >= expectedLen) {
          const imgData = ctx.createImageData(patch.width, patch.height);
          imgData.data.set(rgba.subarray(0, expectedLen));
          ctx.putImageData(imgData, patch.x, patch.y);
        }
      } else if (patch.pngBase64) {
        const img = new Image();
        img.onload = () => {
          const curCtx = canvasRef.current?.getContext("2d");
          if (curCtx) {
            curCtx.drawImage(
              img,
              patch.x,
              patch.y,
              patch.width || img.width,
              patch.height || img.height
            );
          }
        };
        img.src = `data:image/png;base64,${patch.pngBase64}`;
      }
    },
    clear: () => {
      const canvas = canvasRef.current;
      if (!canvas) return;
      const ctx = canvas.getContext("2d");
      ctx?.clearRect(0, 0, canvas.width, canvas.height);
    },
    capturePngDataUrl: () => {
      const canvas = canvasRef.current;
      if (!canvas || canvas.width === 0 || canvas.height === 0) return null;
      try {
        return canvas.toDataURL("image/png");
      } catch {
        return null;
      }
    },
    focus: () => {
      focusInteractiveTarget();
    },
  }));

  const mapCoords = (
    e: React.MouseEvent<HTMLCanvasElement>
  ): { x: number; y: number } => {
    const canvas = e.currentTarget;
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || canvas.width <= 0) {
      return { x: 0, y: 0 };
    }
    const scaleX = canvas.width / rect.width;
    const scaleY = canvas.height / rect.height;
    const x = Math.min(
      Math.max(0, Math.round((e.clientX - rect.left) * scaleX)),
      Math.max(0, canvas.width - 1)
    );
    const y = Math.min(
      Math.max(0, Math.round((e.clientY - rect.top) * scaleY)),
      Math.max(0, canvas.height - 1)
    );
    return { x, y };
  };

  const handleKeyEvent = (
    e: React.KeyboardEvent<HTMLElement>,
    down: boolean
  ) => {
    // Allow Chinese / CJK IME composition candidate window to process keys natively without sending broken scancodes
    if (
      isComposingRef.current ||
      e.nativeEvent.isComposing ||
      e.keyCode === 229 ||
      e.key === "Process"
    ) {
      return;
    }

    e.preventDefault();
    e.stopPropagation();

    if (protocol === "rdp") {
      const scan = DOM_CODE_TO_SET1_SCANCODE[e.code];
      if (scan !== undefined) {
        void Backend.rdpInput({
          sessionId,
          kind: 4,
          flags: down ? 1 : 0,
          code: scan,
          x: 0,
          y: 0,
          delta: 0,
        }).catch(() => {});
        return;
      }
      if (e.key.length === 1) {
        void Backend.rdpInput({
          sessionId,
          kind: 5,
          flags: down ? 1 : 0,
          code: e.key.charCodeAt(0),
          x: 0,
          y: 0,
          delta: 0,
        }).catch(() => {});
      }
      return;
    }

    // VNC X11 Keysym
    const special = DOM_KEY_TO_X11_KEYSYM[e.key];
    if (special !== undefined) {
      void callBackend("vnc_key", {
        sessionId,
        down,
        keysym: special,
      }).catch(() => {});
    } else if (e.key.length === 1) {
      const cp = e.key.codePointAt(0) || 0;
      const keysym = cp <= 0xff ? cp : 0x01000000 | cp;
      void callBackend("vnc_key", {
        sessionId,
        down,
        keysym,
      }).catch(() => {});
    }
  };

  return (
    <div
      style={{
        flex: 1,
        minHeight: 0,
        position: "relative",
        overflow: "auto",
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        background: "#000000",
      }}
    >
      {/* Hidden IME proxy `<textarea>` supporting Chinese / CJK compositionstart & compositionend */}
      <textarea
        ref={imeInputRef}
        aria-label="Remote Desktop Input Proxy"
        autoCapitalize="off"
        autoComplete="off"
        autoCorrect="off"
        spellCheck={false}
        rows={1}
        style={{
          position: "absolute",
          left: 0,
          top: 0,
          width: 1,
          height: 1,
          padding: 0,
          border: "none",
          opacity: 0,
          resize: "none",
          overflow: "hidden",
          pointerEvents: "none",
          zIndex: -1,
        }}
        onFocus={() => notifyRdpFocus(true)}
        onBlur={() => {
          isComposingRef.current = false;
          if (protocol === "rdp") {
            void Backend.rdpInput({
              sessionId,
              kind: 6,
              flags: 0,
              code: 0,
              x: 0,
              y: 0,
              delta: 0,
            }).catch(() => {});
          }
          notifyRdpFocus(false);
        }}
        onCompositionStart={() => {
          isComposingRef.current = true;
        }}
        onCompositionEnd={(e) => {
          isComposingRef.current = false;
          const committed = e.data || "";
          if (committed) {
            sendUnicodeText(committed);
          }
          if (imeInputRef.current) {
            imeInputRef.current.value = "";
          }
        }}
        onInput={(e) => {
          if (isComposingRef.current) return;
          const el = e.currentTarget;
          if (el.value) {
            sendUnicodeText(el.value);
            el.value = "";
          }
        }}
        onKeyDown={(e) => handleKeyEvent(e, true)}
        onKeyUp={(e) => handleKeyEvent(e, false)}
      />

      <canvas
        ref={canvasRef}
        width={1280}
        height={720}
        tabIndex={0}
        style={{
          outline: "none",
          maxWidth: "100%",
          maxHeight: "100%",
          objectFit: "contain",
          cursor: "default",
        }}
        onContextMenu={(e) => e.preventDefault()}
        onFocus={() => notifyRdpFocus(true)}
        onBlur={() => {
          if (protocol === "rdp") {
            void Backend.rdpInput({
              sessionId,
              kind: 6,
              flags: 0,
              code: 0,
              x: 0,
              y: 0,
              delta: 0,
            }).catch(() => {});
          }
          notifyRdpFocus(false);
        }}
        onMouseMove={(e) => {
          const { x, y } = mapCoords(e);
          if (protocol === "rdp") {
            void Backend.rdpInput({
              sessionId,
              kind: 1,
              flags: 0,
              code: 0,
              x,
              y,
              delta: 0,
            }).catch(() => {});
          } else {
            void callBackend("vnc_pointer", {
              sessionId,
              mask: domButtonsToRfbMask(e.buttons),
              x,
              y,
            }).catch(() => {});
          }
        }}
        onMouseDown={(e) => {
          focusInteractiveTarget();
          const { x, y } = mapCoords(e);
          if (protocol === "rdp") {
            const btnCode = domButtonToRdpCode(e.button);
            if (btnCode > 0) {
              void Backend.rdpInput({
                sessionId,
                kind: 2,
                flags: 1,
                code: btnCode,
                x,
                y,
                delta: 0,
              }).catch(() => {});
            }
          } else {
            void callBackend("vnc_pointer", {
              sessionId,
              mask: domButtonsToRfbMask(e.buttons),
              x,
              y,
            }).catch(() => {});
          }
        }}
        onMouseUp={(e) => {
          const { x, y } = mapCoords(e);
          if (protocol === "rdp") {
            const btnCode = domButtonToRdpCode(e.button);
            if (btnCode > 0) {
              void Backend.rdpInput({
                sessionId,
                kind: 2,
                flags: 0,
                code: btnCode,
                x,
                y,
                delta: 0,
              }).catch(() => {});
            }
          } else {
            void callBackend("vnc_pointer", {
              sessionId,
              mask: domButtonsToRfbMask(e.buttons),
              x,
              y,
            }).catch(() => {});
          }
        }}
        onWheel={(e) => {
          e.preventDefault();
          const { x, y } = mapCoords(e);
          if (protocol === "rdp") {
            const isHoriz = Math.abs(e.deltaX) > Math.abs(e.deltaY);
            const raw = isHoriz ? e.deltaX : -e.deltaY;
            const units = Math.max(
              -255,
              Math.min(255, Math.round(raw === 0 ? 0 : raw > 0 ? Math.max(120, raw) : Math.min(-120, raw)))
            );
            if (units !== 0) {
              void Backend.rdpInput({
                sessionId,
                kind: 3,
                flags: isHoriz ? 1 : 0,
                code: 0,
                x,
                y,
                delta: units,
              }).catch(() => {});
            }
          } else if (e.deltaY !== 0) {
            const wheelBit = e.deltaY < 0 ? 8 : 16;
            void callBackend("vnc_pointer", {
              sessionId,
              mask: wheelBit,
              x,
              y,
            }).catch(() => {});
            void callBackend("vnc_pointer", {
              sessionId,
              mask: 0,
              x,
              y,
            }).catch(() => {});
          }
        }}
        onKeyDown={(e) => handleKeyEvent(e, true)}
        onKeyUp={(e) => handleKeyEvent(e, false)}
      />

      {!hasFrame && (
        <div
          style={{
            position: "absolute",
            inset: 0,
            display: "flex",
            alignItems: "center",
            justifyContent: "center",
            color: "rgba(255, 255, 255, 0.76)",
            fontSize: 13,
            pointerEvents: "none",
          }}
        >
          {waitingLabel}
        </div>
      )}
    </div>
  );
});

RdpEmbeddedCanvas.displayName = "RdpEmbeddedCanvas";
