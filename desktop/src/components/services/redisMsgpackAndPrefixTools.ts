import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { Backend, callBackend } from "../../api";
import type { RedisKeyDetail, RedisKeySummary } from "./ServicePageHeader";

/**
 * Lightweight zero-dependency MsgPack decoder + browser Gzip DecompressionStream
 * so Redis & Kafka binary values unpack cleanly into readable JSON!
 */
export function decodeMsgPack(bytes: Uint8Array): unknown {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const utf8 = new TextDecoder("utf-8", { fatal: false });
  let pos = 0;

  const read = (): unknown => {
    if (pos >= bytes.length) throw new Error("EOF");
    const b = bytes[pos++];
    if (b <= 0x7f) return b;
    if (b >= 0xe0) return b - 256;
    if ((b & 0xf0) === 0x80) return readMap(b & 0x0f);
    if ((b & 0xf0) === 0x90) return readArr(b & 0x0f);
    if ((b & 0xe0) === 0xa0) return readStr(b & 0x1f);
    switch (b) {
      case 0xc0:
        return null;
      case 0xc2:
        return false;
      case 0xc3:
        return true;
      case 0xca: {
        const v = view.getFloat32(pos);
        pos += 4;
        return v;
      }
      case 0xcb: {
        const v = view.getFloat64(pos);
        pos += 8;
        return v;
      }
      case 0xcc:
        return bytes[pos++];
      case 0xcd: {
        const v = view.getUint16(pos);
        pos += 2;
        return v;
      }
      case 0xce: {
        const v = view.getUint32(pos);
        pos += 4;
        return v;
      }
      case 0xd0: {
        const v = view.getInt8(pos);
        pos += 1;
        return v;
      }
      case 0xd1: {
        const v = view.getInt16(pos);
        pos += 2;
        return v;
      }
      case 0xd2: {
        const v = view.getInt32(pos);
        pos += 4;
        return v;
      }
      case 0xd9:
        return readStr(bytes[pos++]);
      case 0xda: {
        const len = view.getUint16(pos);
        pos += 2;
        return readStr(len);
      }
      case 0xdb: {
        const len = view.getUint32(pos);
        pos += 4;
        return readStr(len);
      }
      case 0xdc: {
        const len = view.getUint16(pos);
        pos += 2;
        return readArr(len);
      }
      case 0xdd: {
        const len = view.getUint32(pos);
        pos += 4;
        return readArr(len);
      }
      case 0xde: {
        const len = view.getUint16(pos);
        pos += 2;
        return readMap(len);
      }
      case 0xdf: {
        const len = view.getUint32(pos);
        pos += 4;
        return readMap(len);
      }
      default:
        throw new Error(`Unsupported tag 0x${b.toString(16)}`);
    }
  };

  const readStr = (len: number) => {
    const slice = bytes.subarray(pos, pos + len);
    pos += len;
    return utf8.decode(slice);
  };
  const readArr = (len: number) => {
    const arr: unknown[] = [];
    for (let i = 0; i < len; i++) arr.push(read());
    return arr;
  };
  const readMap = (len: number) => {
    const obj: Record<string, unknown> = {};
    for (let i = 0; i < len; i++) {
      const k = String(read());
      obj[k] = read();
    }
    return obj;
  };

  const val = read();
  if (pos < bytes.length - 2) throw new Error("Trailing bytes");
  return val;
}

export async function tryUnpackBinaryValue(
  bytes: Uint8Array
): Promise<{ format: "GZIP" | "MSGPACK"; text: string } | null> {
  if (bytes.length < 2) return null;
  // 1. Gzip magic: 0x1f 0x8b
  if (
    bytes[0] === 0x1f &&
    bytes[1] === 0x8b &&
    typeof DecompressionStream !== "undefined"
  ) {
    try {
      const ds = new DecompressionStream("gzip");
      const copy = new Uint8Array(bytes.byteLength);
      copy.set(bytes);
      const stream = new Blob([copy.buffer]).stream().pipeThrough(ds);
      const ab = await new Response(stream).arrayBuffer();
      const text = new TextDecoder("utf-8", { fatal: false }).decode(ab);
      return { format: "GZIP", text };
    } catch {
      // ignore invalid gzip
    }
  }

  // 2. MsgPack map/array header: fixmap (0x81..0x8f), fixarray (0x91..0x9f), map16 (0xde), array16 (0xdc)
  const first = bytes[0];
  if (
    (first >= 0x81 && first <= 0x9f) ||
    first === 0xdc ||
    first === 0xde
  ) {
    try {
      const decoded = decodeMsgPack(bytes);
      if (typeof decoded === "object" && decoded !== null) {
        return {
          format: "MSGPACK",
          text: JSON.stringify(decoded, null, 2),
        };
      }
    } catch {
      // not msgpack
    }
  }
  return null;
}

export async function sampleRedisPrefixMemory(
  sessionId: number,
  prefix: string,
  keys: RedisKeySummary[]
): Promise<string> {
  const matched = keys.filter(
    (k) => k.key.startsWith(`${prefix}:`) || k.key.startsWith(`${prefix}/`)
  );
  const sample = matched.slice(0, 25);
  let sampledBytes = 0;
  for (const item of sample) {
    try {
      const out = await callBackend<string>("redis_raw_command", {
        sessionId,
        commandLine: `MEMORY USAGE "${item.key.replace(/"/g, '\\"')}"`,
      });
      const n = parseInt(String(out).replace(/[^0-9]/g, ""), 10);
      if (Number.isFinite(n)) sampledBytes += n;
    } catch {
      // ignore if Redis < 4.0
    }
  }
  const estTotal =
    sample.length > 0
      ? Math.round((sampledBytes / sample.length) * matched.length)
      : 0;
  return `${prefix}:* (${matched.length} keys) ≈ ${(estTotal / 1024).toFixed(1)} KiB`;
}

export async function batchSetRedisPrefixTtl(
  sessionId: number,
  prefix: string,
  keys: RedisKeySummary[],
  ttlSec: number
): Promise<number> {
  const matched = keys.filter(
    (k) => k.key.startsWith(`${prefix}:`) || k.key.startsWith(`${prefix}/`)
  );
  for (const item of matched) {
    await callBackend("redis_expire_key", {
      sessionId,
      key: item.key,
      ttlSeconds: ttlSec,
    });
  }
  return matched.length;
}

export async function batchUnlinkRedisPrefix(
  sessionId: number,
  prefix: string,
  keys: RedisKeySummary[]
): Promise<number> {
  const matched = keys.filter(
    (k) => k.key.startsWith(`${prefix}:`) || k.key.startsWith(`${prefix}/`)
  );
  for (const item of matched) {
    await callBackend("redis_raw_command", {
      sessionId,
      commandLine: `UNLINK "${item.key.replace(/"/g, '\\"')}"`,
    }).catch(() =>
      callBackend("redis_delete_key", { sessionId, key: item.key })
    );
  }
  return matched.length;
}

export async function exportRedisPrefixJson(
  sessionId: number,
  prefix: string,
  keys: RedisKeySummary[]
): Promise<number> {
  const matched = keys
    .filter(
      (k) => k.key.startsWith(`${prefix}:`) || k.key.startsWith(`${prefix}/`)
    )
    .slice(0, 500);
  const outPath = await saveFileDialog({
    defaultPath: `redis-${prefix.replace(/[^A-Za-z0-9_-]/g, "_")}.json`,
    filters: [{ name: "JSON", extensions: ["json"] }],
  });
  if (!outPath) return 0;

  const dump: Record<string, unknown> = {};
  for (const item of matched) {
    const detail = await callBackend<RedisKeyDetail>("redis_get_key", {
      sessionId,
      key: item.key,
      cursor: null,
    }).catch(() => null);
    if (detail) {
      dump[item.key] = {
        type: detail.keyType,
        ttl: detail.ttl,
        value: detail.stringValue ?? detail.entries,
      };
    }
  }
  await Backend.writeLocalTextFile(outPath, JSON.stringify(dump, null, 2));
  return Object.keys(dump).length;
}
