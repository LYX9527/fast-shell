import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";

export function isTauriRuntime(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export async function callBackend<T>(
  cmd: string,
  args?: Record<string, unknown>
): Promise<T> {
  if (!isTauriRuntime()) {
    throw new Error(`Tauri runtime required for ${cmd}`);
  }
  return invoke<T>(cmd, args);
}

export async function callBackendWithFallback<T>(
  primaryCmd: string,
  fallbackCmd: string,
  args?: Record<string, unknown>
): Promise<T> {
  try {
    return await callBackend<T>(primaryCmd, args);
  } catch (err) {
    const msg = String(err);
    if (
      /command\s+.*not\s+found/i.test(msg) ||
      /unknown\s+command/i.test(msg)
    ) {
      return callBackend<T>(fallbackCmd, args);
    }
    throw err;
  }
}

export async function onBackendEvent<T>(
  eventName: string,
  handler: (payload: T) => void
): Promise<UnlistenFn> {
  if (!isTauriRuntime()) {
    return () => {};
  }
  return listen<T>(eventName, (ev) => handler(ev.payload));
}

export function utf8ToBase64(str: string): string {
  const bytes = new TextEncoder().encode(str);
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

export function base64ToUint8Array(b64: string): Uint8Array {
  const binary = atob(b64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}
