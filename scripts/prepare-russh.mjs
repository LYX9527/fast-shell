#!/usr/bin/env node
/**
 * Cross-platform (Windows / macOS / Linux) zero-dependency preparer for patched russh-0.65.4.
 * Verifies crate SHA-256 and applies core/patches/russh-rekey.patch into build/russh-patched/russh-0.65.4
 * so desktop/src-tauri builds identically on Windows MSVC/GNU, macOS, and Linux without Unix patch/tar.
 */
import crypto from "node:crypto";
import fs from "node:fs";
import https from "node:https";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");
const CRATE_NAME = "russh-0.65.4";
const EXPECTED_SHA256 = "569d8c45e20c123af2fc5ecb4803fde0a98572449ba4c24ed97741d7b02fedf7";
const OUT_ROOT = path.join(ROOT, "build", "russh-patched");
const OUT_DIR = path.join(OUT_ROOT, CRATE_NAME);
const MARKER = "pub const FASTSHELL_REVALIDATES_REKEY: () = ();";

function alreadyPrepared() {
  const clientMod = path.join(OUT_DIR, "src", "client", "mod.rs");
  if (!fs.existsSync(clientMod)) return false;
  const text = fs.readFileSync(clientMod, "utf8");
  return text.includes(MARKER);
}

function findCachedCrate() {
  const cargoHome = process.env.CARGO_HOME || path.join(os.homedir(), ".cargo");
  const cacheBase = path.join(cargoHome, "registry", "cache");
  if (!fs.existsSync(cacheBase)) return null;
  for (const entry of fs.readdirSync(cacheBase)) {
    const candidate = path.join(cacheBase, entry, `${CRATE_NAME}.crate`);
    if (fs.existsSync(candidate)) {
      return candidate;
    }
  }
  return null;
}

function downloadBuffer(url) {
  return new Promise((resolve, reject) => {
    const get = (targetUrl, redirects = 0) => {
      if (redirects > 5) {
        reject(new Error("Too many redirects downloading russh crate"));
        return;
      }
      https
        .get(targetUrl, (res) => {
          if (res.statusCode && res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
            res.resume();
            get(new URL(res.headers.location, targetUrl).toString(), redirects + 1);
            return;
          }
          if (res.statusCode !== 200) {
            res.resume();
            reject(new Error(`HTTP ${res.statusCode} downloading ${targetUrl}`));
            return;
          }
          const chunks = [];
          res.on("data", (c) => chunks.push(c));
          res.on("end", () => resolve(Buffer.concat(chunks)));
        })
        .on("error", reject);
    };
    get(url);
  });
}

function extractTarBuffer(tarBuf, destRoot) {
  let offset = 0;
  let longName = null;
  while (offset + 512 <= tarBuf.length) {
    const header = tarBuf.subarray(offset, offset + 512);
    offset += 512;
    if (header.every((b) => b === 0)) break;

    const readStr = (start, len) => {
      const slice = header.subarray(start, start + len);
      const nul = slice.indexOf(0);
      return slice.subarray(0, nul === -1 ? len : nul).toString("utf8");
    };
    let name = longName || readStr(0, 100);
    const prefix = longName ? "" : readStr(345, 155);
    if (prefix) name = `${prefix}/${name}`;
    longName = null;

    const sizeOctal = readStr(124, 12).trim();
    const size = sizeOctal ? parseInt(sizeOctal, 8) : 0;
    const typeFlag = header[156] ? String.fromCharCode(header[156]) : "0";

    const content = tarBuf.subarray(offset, offset + size);
    const padded = Math.ceil(size / 512) * 512;
    offset += padded;

    if (typeFlag === "L") {
      const nul = content.indexOf(0);
      longName = content.subarray(0, nul === -1 ? content.length : nul).toString("utf8");
      continue;
    }
    if (typeFlag === "x" || typeFlag === "g") {
      continue;
    }

    const normalized = name.replace(/\\/g, "/").replace(/^\/+/, "");
    if (!normalized || normalized.includes("..")) continue;
    const outPath = path.join(destRoot, normalized);
    if (typeFlag === "5" || normalized.endsWith("/")) {
      fs.mkdirSync(outPath, { recursive: true });
    } else if (typeFlag === "0" || typeFlag === "\0" || typeFlag === "") {
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      fs.writeFileSync(outPath, content);
    }
  }
}

function applyRekeyPatch(clientModPath) {
  let src = fs.readFileSync(clientModPath, "utf8").replace(/\r\n/g, "\n");

  // Hunk 1: FASTSHELL_REVALIDATES_REKEY marker constant
  const h1Target = "/// Actual client session's state.";
  const h1Replacement =
    "/// FastShell's host verifier is invoked again before activating new transport keys.\n" +
    "pub const FASTSHELL_REVALIDATES_REKEY: () = ();\n\n" +
    "/// Actual client session's state.";
  if (!src.includes(h1Target)) {
    throw new Error("russh-rekey patch hunk 1 target not found");
  }
  src = src.replace(h1Target, h1Replacement);

  // Hunk 2: Remove closed channel entry immediately on local Msg::Channel(_, ChannelMsg::Close)
  const h2Target = "            Msg::Channel(id, ChannelMsg::Close) => self.close(id)?,";
  const h2Replacement = [
    "            Msg::Channel(id, ChannelMsg::Close) => {",
    "                // A local close stops delivery. The encrypted table may remove",
    "                // the channel before the peer's Close reaches the dispatcher.",
    "                self.close(id)?;",
    "                self.channels.remove(&id);",
    "            }",
  ].join("\n");
  if (!src.includes(h2Target)) {
    throw new Error("russh-rekey patch hunk 2 target not found");
  }
  src = src.replace(h2Target, h2Replacement);

  // Hunk 3: Re-validate host key before activating rekeyed transport keys
  const h3Target = [
    "                    if session.common.encrypted.is_some() {",
    "                        // This is a rekey",
  ].join("\n");
  const h3Replacement = [
    "                    if session.common.encrypted.is_some() {",
    "                        // Ask the client to validate the identity again before",
    "                        // installing keys or delivering queued application data.",
    "                        let identity = if let Some(certificate) = server_host_certificate {",
    "                            PublicKeyOrCertificate::from(certificate)",
    "                        } else if let Some(key) = server_host_key {",
    "                            PublicKeyOrCertificate::from(key)",
    "                        } else {",
    "                            return Err(crate::Error::UnknownKey.into());",
    "                        };",
    "                        if !handler.check_server_key(&identity).await? {",
    "                            return Err(crate::Error::UnknownKey.into());",
    "                        }",
    "",
    "                        // This is a rekey",
  ].join("\n");
  if (!src.includes(h3Target)) {
    throw new Error("russh-rekey patch hunk 3 target not found");
  }
  src = src.replace(h3Target, h3Replacement);

  fs.writeFileSync(clientModPath, src, "utf8");
}

async function main() {
  if (alreadyPrepared()) {
    console.log(`[prepare-russh] Patched ${CRATE_NAME} ready at ${OUT_DIR}`);
    return;
  }

  let crateBytes;
  const cached = findCachedCrate();
  if (cached) {
    crateBytes = fs.readFileSync(cached);
  } else {
    const url = "https://static.crates.io/crates/russh/russh-0.65.4.crate";
    console.log(`[prepare-russh] Downloading ${url} ...`);
    crateBytes = await downloadBuffer(url);
  }

  const digest = crypto.createHash("sha256").update(crateBytes).digest("hex");
  if (digest !== EXPECTED_SHA256) {
    throw new Error(`SHA-256 mismatch for ${CRATE_NAME}.crate: expected ${EXPECTED_SHA256}, got ${digest}`);
  }

  fs.rmSync(OUT_DIR, { recursive: true, force: true });
  fs.mkdirSync(OUT_ROOT, { recursive: true });

  const tarBytes = zlib.gunzipSync(crateBytes);
  extractTarBuffer(tarBytes, OUT_ROOT);
  applyRekeyPatch(path.join(OUT_DIR, "src", "client", "mod.rs"));

  if (!alreadyPrepared()) {
    throw new Error("Failed to verify FASTSHELL_REVALIDATES_REKEY marker after patching");
  }
  console.log(`[prepare-russh] Prepared audited ${CRATE_NAME} at ${OUT_DIR}`);
}

main().catch((err) => {
  console.error("[prepare-russh] ERROR:", err);
  process.exit(1);
});
