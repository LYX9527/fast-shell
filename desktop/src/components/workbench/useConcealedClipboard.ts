import { useCallback, useEffect, useRef } from "react";
import { readText, writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Backend, isTauriRuntime } from "../../api";

const CONCEALED_CLIPBOARD_CLEAR_MS = 45_000;

async function writeConcealedSecretSafe(value: string): Promise<void> {
  if (isTauriRuntime()) {
    try {
      await Backend.copyConcealedSecret(value);
      return;
    } catch {
      try {
        await writeText(value);
        return;
      } catch {
        // fall through to navigator.clipboard
      }
    }
  }
  if (typeof navigator !== "undefined" && navigator.clipboard) {
    await navigator.clipboard.writeText(value);
  }
}

async function clearClipboardSafe(): Promise<void> {
  if (isTauriRuntime()) {
    try {
      await Backend.copyConcealedSecret("");
      return;
    } catch {
      try {
        await writeText("");
        return;
      } catch {
        // fall through
      }
    }
  }
  if (typeof navigator !== "undefined" && navigator.clipboard) {
    await navigator.clipboard.writeText("");
  }
}

async function readClipboardSafe(): Promise<string | null> {
  try {
    if (isTauriRuntime()) {
      return await readText();
    }
    if (typeof navigator !== "undefined" && navigator.clipboard) {
      return await navigator.clipboard.readText();
    }
  } catch {
    // Ignore clipboard read permission error
  }
  return null;
}

/**
 * 1:1 port of macOS `SavedPasswordClipboard.swift`:
 * Copies a secret to the system clipboard and schedules a 45-second concealed
 * auto-clear timer that wipes the clipboard only if it still holds that secret.
 */
export function useConcealedClipboard(params: {
  t: (key: string, ...args: Array<string | number>) => string;
  onToast: (msg: string) => void;
}) {
  const latestParamsRef = useRef(params);
  latestParamsRef.current = params;

  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const lastSecretRef = useRef<string | null>(null);

  const clearScheduledTimer = useCallback(() => {
    if (timerRef.current !== null) {
      clearTimeout(timerRef.current);
      timerRef.current = null;
    }
  }, []);

  useEffect(() => {
    return () => {
      clearScheduledTimer();
    };
  }, [clearScheduledTimer]);

  const copyConcealedSecret = useCallback(
    async (secret: string, toastMessage?: string) => {
      if (!secret) return;
      clearScheduledTimer();
      await writeConcealedSecretSafe(secret);
      lastSecretRef.current = secret;

      timerRef.current = setTimeout(() => {
        const expected = lastSecretRef.current;
        timerRef.current = null;
        if (!expected) return;
        void readClipboardSafe().then((current) => {
          if (current === expected) {
            void clearClipboardSafe();
          }
          if (lastSecretRef.current === expected) {
            lastSecretRef.current = null;
          }
        });
      }, CONCEALED_CLIPBOARD_CLEAR_MS);

      const { t, onToast } = latestParamsRef.current;
      onToast(
        toastMessage || t("已复制密码（45 秒后自动清除剪贴板）")
      );
    },
    [clearScheduledTimer]
  );

  const copySavedProfilePassword = useCallback(
    async (profileId: string) => {
      const { t, onToast } = latestParamsRef.current;
      try {
        let secret = await Backend.getProfileSecret(profileId, "password");
        if (!secret) {
          secret = await Backend.getProfileSecret(profileId, "passphrase");
        }
        if (!secret) {
          onToast(t("此凭据不在系统凭据库中。"));
          return false;
        }
        await copyConcealedSecret(secret);
        return true;
      } catch (e) {
        onToast(String(e));
        return false;
      }
    },
    [copyConcealedSecret]
  );

  return {
    copyConcealedSecret,
    copySavedProfilePassword,
  };
}
