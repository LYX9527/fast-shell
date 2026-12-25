import React, { useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { Copy, FileText, Search, Send, X } from "lucide-react";
import { Backend, base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import type { DockerContainerItem } from "../../types";
import {
  WorkbenchCheckbox,
  WorkbenchFloatingContextMenu,
} from "../WorkbenchChrome";
import { parentOfRemotePath } from "./sftpTransferQueue";

export interface ParsedDockerInspect {
  state: string;
  image: string | null;
  portLines: string[];
  configOnly: boolean;
  composePaths: { path: string; directory: string; name: string }[];
  composeNote: string | null;
}

export function parseInspectPayload(
  raw: Record<string, unknown>,
  t: (k: string) => string
): ParsedDockerInspect {
  const stateObj = raw.State as Record<string, unknown> | undefined;
  const configObj = raw.Config as Record<string, unknown> | undefined;
  const netObj = raw.NetworkSettings as Record<string, unknown> | undefined;
  const hostCfg = raw.HostConfig as Record<string, unknown> | undefined;
  const labels = (configObj?.Labels as Record<string, string> | undefined) ?? {};

  const state = String(raw.state ?? stateObj?.Status ?? "unknown").toLowerCase();
  const image =
    typeof raw.image === "string"
      ? raw.image
      : typeof configObj?.Image === "string"
      ? configObj.Image
      : null;

  const configOnly =
    state !== "running" && state !== "paused" && state !== "restarting";

  type PortMap = Record<string, { HostIp?: string; HostPort?: string }[] | null>;
  const published =
    (raw.published as PortMap | undefined) ??
    (netObj?.Ports as PortMap | undefined) ??
    {};
  const configured =
    (raw.configured as PortMap | undefined) ??
    (hostCfg?.PortBindings as PortMap | undefined) ??
    {};

  const mergedPorts = configOnly ? { ...published, ...configured } : published;
  const portLines: string[] = [];

  for (const [portProto, bindings] of Object.entries(mergedPorts)) {
    const [cPort, proto = "tcp"] = portProto.split("/");
    if (!bindings || bindings.length === 0) {
      portLines.push(`${portProto} ${t("未发布")}`);
      continue;
    }
    const dest = proto === "tcp" ? cPort : portProto;
    for (const b of bindings) {
      const hip = (b.HostIp || "").trim();
      const hport = (b.HostPort || "").trim() || t("自动分配");
      const showHost =
        hip && hip !== "0.0.0.0" && hip !== "::"
          ? hip.includes(":")
            ? `[${hip}]:${hport}`
            : `${hip}:${hport}`
          : hport;
      portLines.push(`${showHost} → ${dest}`);
    }
  }

  const rawFiles =
    typeof raw.files === "string"
      ? raw.files
      : labels["com.docker.compose.project.config_files"] || "";
  const rawWorkDir =
    typeof raw.workingDirectory === "string"
      ? raw.workingDirectory
      : labels["com.docker.compose.project.working_dir"] || "";

  const composePaths: { path: string; directory: string; name: string }[] = [];
  let composeNote: string | null = null;

  if (!rawFiles.trim()) {
    composeNote = t("容器未记录 Compose 配置文件路径。");
  } else {
    const parts = rawFiles
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    for (const part of parts) {
      const abs = part.startsWith("/")
        ? part
        : rawWorkDir.startsWith("/")
        ? `${rawWorkDir.replace(/\/+$/, "")}/${part}`
        : "";
      if (!abs.startsWith("/")) {
        composeNote = t(
          "Compose 只记录了相对路径，没有可用的工作目录，无法在 SFTP 定位。"
        );
        break;
      }
      const directory = parentOfRemotePath(abs) || "/";
      const name = abs.split("/").pop() || abs;
      composePaths.push({ path: abs, directory, name });
    }
  }

  return { state, image, portLines, configOnly, composePaths, composeNote };
}

function sanitizeDockerLogChunk(text: string): string {
  let out = "";
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code === 0x0a || code === 0x09 || code >= 0x20) {
      out += text[i];
    }
  }
  return out;
}

export const DockerLogsModal: React.FC<{
  sshSessionId: number;
  socket: string;
  hostName: string;
  container: DockerContainerItem;
  onClose: () => void;
}> = ({ sshSessionId, socket, hostName, container, onClose }) => {
  const { t } = useI18n();
  const [logText, setLogText] = useState("");
  const [phase, setPhase] = useState<"starting" | "active" | "ended" | "failed">(
    "starting"
  );
  const [errMsg, setErrMsg] = useState<string | null>(null);
  const [truncated, setTruncated] = useState(false);
  const [searchQuery, setSearchQuery] = useState("");
  const [onlyMatched, setOnlyMatched] = useState(false);
  const [ctxMenu, setCtxMenu] = useState<{
    x: number;
    y: number;
    selection: string;
  } | null>(null);
  const scrollRef = useRef<HTMLPreElement | null>(null);
  const streamIdRef = useRef<number | null>(null);

  const displayedLogText = useMemo(() => {
    const q = searchQuery.trim().toLowerCase();
    if (!q || !onlyMatched) return logText;
    return logText
      .split("\n")
      .filter((ln) => ln.toLowerCase().includes(q))
      .join("\n");
  }, [logText, searchQuery, onlyMatched]);

  useEffect(() => {
    let cancelled = false;
    let unlisten: (() => void) | null = null;
    const decoder = new TextDecoder("utf-8");

    const boot = async () => {
      unlisten = await Backend.onTerminalEvent((ev) => {
        if (ev.sessionId !== streamIdRef.current) return;
        if (ev.kind === "started") {
          setPhase("active");
        } else if (ev.kind === "output" && ev.dataBase64) {
          setPhase("active");
          const chunk = decoder.decode(base64ToUint8Array(ev.dataBase64), {
            stream: true,
          });
          const clean = sanitizeDockerLogChunk(chunk);
          if (!clean) return;
          const el = scrollRef.current;
          const stickToBottom = el
            ? el.scrollTop + el.clientHeight >= el.scrollHeight - 24
            : true;
          setLogText((prev) => {
            const combined = prev + clean;
            if (combined.length > 512 * 1024) {
              setTruncated(true);
              const cut = combined.indexOf("\n", combined.length - 512 * 1024);
              return cut >= 0
                ? combined.slice(cut + 1)
                : combined.slice(-512 * 1024);
            }
            return combined;
          });
          if (stickToBottom) {
            requestAnimationFrame(() => {
              if (scrollRef.current) {
                scrollRef.current.scrollTop = scrollRef.current.scrollHeight;
              }
            });
          }
        } else if (ev.kind === "exited" || ev.kind === "cancelled") {
          setPhase("ended");
        } else if (ev.kind === "failed") {
          setPhase("failed");
          setErrMsg(ev.failure || t("无法打开 Docker 日志。"));
        }
      });

      if (cancelled) return;
      try {
        const sid = await Backend.dockerOpenStream(
          sshSessionId,
          container.id,
          socket,
          false,
          32,
          120
        );
        streamIdRef.current = sid;
      } catch (err) {
        setPhase("failed");
        setErrMsg(String(err));
      }
    };

    void boot();

    return () => {
      cancelled = true;
      if (unlisten) unlisten();
      if (streamIdRef.current != null) {
        void Backend.closeTerminal(streamIdRef.current);
        streamIdRef.current = null;
      }
    };
  }, [sshSessionId, socket, container.id]);

  return createPortal(
    <div className="fs-modal-backdrop" onClick={onClose}>
      <div
        className="fs-modal"
        style={{
          width: 760,
          height: 510,
          display: "flex",
          flexDirection: "column",
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            height: 46,
            padding: "0 14px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 10,
          }}
        >
          <FileText size={15} color="var(--fs-info)" />
          <div style={{ flex: 1, minWidth: 0 }}>
            <div style={{ fontSize: 13, fontWeight: 600 }}>{container.name}</div>
            <div
              className="fs-mono"
              style={{ fontSize: 10, color: "var(--fs-muted)" }}
            >
              {`${hostName} / ${container.id.slice(0, 12)}`}
            </div>
          </div>
          <div className="fs-field-box" style={{ width: 200, height: 26 }}>
            <Search size={12} color="var(--fs-accent)" />
            <input
              placeholder={t("docker.searchLogsPlaceholder")}
              value={searchQuery}
              onChange={(e) => setSearchQuery(e.target.value)}
            />
          </div>
          {searchQuery.trim() && (
            <WorkbenchCheckbox
              checked={onlyMatched}
              onChange={setOnlyMatched}
              label={t("docker.onlyMatchedLines")}
            />
          )}
          <button
            type="button"
            className="fs-btn compact"
            onClick={() => {
              if (scrollRef.current) {
                scrollRef.current.scrollTop = scrollRef.current.scrollHeight;
              }
            }}
          >
            {t("跳到最新日志")}
          </button>
          <button type="button" className="fs-btn-icon sm" onClick={onClose}>
            <X size={13} />
          </button>
        </div>

        <pre
          ref={scrollRef}
          className="fs-mono"
          onContextMenu={(e) => {
            const sel = window.getSelection()?.toString().trim() || "";
            if (!sel) return;
            e.preventDefault();
            setCtxMenu({ x: e.clientX, y: e.clientY, selection: sel });
          }}
          style={{
            flex: 1,
            margin: 0,
            padding: "10px 12px",
            overflow: "auto",
            background: "var(--fs-listing)",
            fontSize: 11.5,
            lineHeight: 1.45,
            whiteSpace: "pre-wrap",
            wordBreak: "break-word",
            userSelect: "text",
          }}
        >
          {displayedLogText ||
            (phase === "starting"
              ? t("正在打开 Docker 日志…")
              : errMsg || t("暂无日志输出"))}
        </pre>

        <div
          style={{
            height: 28,
            padding: "0 13px",
            borderTop: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 6,
            fontSize: 10.5,
            color: phase === "failed" ? "var(--fs-error)" : "var(--fs-muted)",
          }}
        >
          <span
            style={{
              width: 6,
              height: 6,
              borderRadius: "50%",
              background:
                phase === "active" ? "var(--fs-info)" : "var(--fs-muted)",
            }}
          />
          <span>
            {phase === "starting"
              ? t("正在打开 Docker 日志…")
              : phase === "active"
              ? t("实时跟踪日志")
              : phase === "failed"
              ? errMsg || t("无法打开 Docker 日志。")
              : t("日志流已结束")}
          </span>
          <div style={{ flex: 1 }} />
          {truncated && <span>{t("较早的日志已截断")}</span>}
        </div>
      </div>

      {ctxMenu && (
        <WorkbenchFloatingContextMenu
          x={ctxMenu.x}
          y={ctxMenu.y}
          onClose={() => setCtxMenu(null)}
        >
          <button
            type="button"
            className="fs-ctx-item"
            onClick={async () => {
              await writeText(ctxMenu.selection);
              setCtxMenu(null);
            }}
          >
            <span>{t("common.copy")}</span>
            <Copy size={11} />
          </button>
          <button
            type="button"
            className="fs-ctx-item"
            onClick={() => {
              const rawText = ctxMenu.selection;
              setCtxMenu(null);
              window.dispatchEvent(
                new CustomEvent("fastshell:replay-in-api", {
                  detail: { rawText },
                })
              );
            }}
          >
            <span>{t("api.replayFromLog")}</span>
            <Send size={11} color="var(--fs-accent)" />
          </button>
        </WorkbenchFloatingContextMenu>
      )}
    </div>,
    document.body
  );
};
