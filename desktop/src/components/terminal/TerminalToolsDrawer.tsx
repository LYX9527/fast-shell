import React, { useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { ChevronDown, FolderOpen, Play, Radio, Video } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { CommandSnippet, WorkspaceTab } from "../../types";
import { WorkbenchCheckbox } from "../WorkbenchChrome";
import { TerminalRecordingPlayerModal } from "./TerminalRecordingPlayerModal";

export interface TerminalToolsDrawerProps {
  visible: boolean;
  snippets: CommandSnippet[];
  allRemoteTabs: WorkspaceTab[];
  isRecording: boolean;
  lastRecordingCast?: string | null;
  isLightTheme?: boolean;
  getSessionId: () => number | null;
  onToggleRecording: () => Promise<void>;
  onSaveSnippets: (next: CommandSnippet[]) => void;
  onCloseTerminalTools: () => void;
  onStatusMessage?: (msg: string) => void;
}

export const TerminalToolsDrawer: React.FC<TerminalToolsDrawerProps> = ({
  visible,
  snippets,
  allRemoteTabs,
  isRecording,
  lastRecordingCast,
  isLightTheme = false,
  getSessionId,
  onToggleRecording,
  onSaveSnippets,
  onCloseTerminalTools,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [toolsTab, setToolsTab] = useState<
    "snippets" | "broadcast" | "recording"
  >("snippets");
  const [selectedSnippetId, setSelectedSnippetId] = useState<string | null>(
    snippets[0]?.id ?? null
  );
  const [snipName, setSnipName] = useState(snippets[0]?.name ?? "");
  const [snipCmd, setSnipCmd] = useState(snippets[0]?.command ?? "");
  const [broadcastTargets, setBroadcastTargets] = useState<number[]>([]);
  const [broadcastInput, setBroadcastInput] = useState("");
  const [broadcastConfirm, setBroadcastConfirm] = useState<{
    sessionIds: number[];
    hostNames: string[];
    command: string;
  } | null>(null);
  const [broadcastNotice, setBroadcastNotice] = useState<string | null>(null);
  const [replayModal, setReplayModal] = useState<{
    title: string;
    content: string;
  } | null>(null);

  if (!visible) return null;

  const sessionId = getSessionId();

  const requestBroadcastReview = () => {
    const clean = broadcastInput.trim();
    const chosenTabs = allRemoteTabs.filter(
      (rt) =>
        rt.terminalSessionId != null &&
        broadcastTargets.includes(rt.terminalSessionId)
    );
    if (!clean || chosenTabs.length === 0) return;
    setBroadcastNotice(null);
    setBroadcastConfirm({
      sessionIds: chosenTabs.map((rt) => rt.terminalSessionId!),
      hostNames: chosenTabs.map((rt, idx) => `${rt.title} (#${idx + 1})`),
      command: broadcastInput,
    });
  };

  const executeBroadcast = async (withEnter: boolean) => {
    if (!broadcastConfirm) return;
    const payload = withEnter
      ? `${broadcastConfirm.command}\r`
      : broadcastConfirm.command;
    const delivered = await Backend.broadcastTerminal(
      broadcastConfirm.sessionIds,
      payload
    );
    setBroadcastNotice(
      `${t("已发送到")} ${delivered} / ${
        broadcastConfirm.sessionIds.length
      } ${t("个 SSH 会话")}`
    );
    setBroadcastConfirm(null);
    if (delivered > 0) setBroadcastInput("");
  };

  const handleOpenRecordingFile = async () => {
    try {
      const picked = await openFileDialog({
        multiple: false,
        filters: [
          { name: "Asciicast Recording", extensions: ["cast", "jsonl", "txt"] },
        ],
      });
      if (typeof picked !== "string") return;
      const content = await Backend.readLocalTextFile(picked);
      const baseName = picked.split(/[\\/]/).pop() || "recording.cast";
      setReplayModal({ title: baseName, content });
    } catch (err) {
      onStatusMessage?.(String(err));
    }
  };

  return (
    <>
      <div
        style={{
          height: 204,
          minHeight: 204,
          background: "var(--fs-surface)",
          borderTop: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
        }}
      >
        <div
          style={{
            height: 34,
            minHeight: 34,
            padding: "0 9px",
            borderBottom: "1px solid var(--fs-track)",
            display: "flex",
            alignItems: "center",
            gap: 3,
          }}
        >
          <button
            className={`fs-pill ${toolsTab === "snippets" ? "active" : ""}`}
            onClick={() => setToolsTab("snippets")}
          >
            {t("term.snippets")}
          </button>
          <button
            className={`fs-pill ${toolsTab === "broadcast" ? "active" : ""}`}
            onClick={() => setToolsTab("broadcast")}
          >
            <Radio size={11} />
            {t("term.broadcast")}
          </button>
          <button
            className={`fs-pill ${toolsTab === "recording" ? "active" : ""}`}
            onClick={() => setToolsTab("recording")}
          >
            <Video size={11} />
            {t("term.recording")}
          </button>
          <div style={{ flex: 1 }} />
          <button
            className="fs-btn-icon sm"
            title={t("收起终端工具")}
            onClick={onCloseTerminalTools}
          >
            <ChevronDown size={13} />
          </button>
        </div>

        {/* 1. Two-Line Snippets Panel */}
        {toolsTab === "snippets" && (
          <div
            style={{
              display: "grid",
              gridTemplateColumns: "188px 1fr",
              gap: 10,
              padding: "7px 10px",
              flex: 1,
              minHeight: 0,
            }}
          >
            <div
              style={{
                borderRadius: 5,
                background: "var(--fs-listing)",
                overflowY: "auto",
                padding: 3,
              }}
            >
              {snippets.length === 0 ? (
                <div
                  style={{ padding: 8, fontSize: 11, color: "var(--fs-muted)" }}
                >
                  {t("还没有命令片段")}
                </div>
              ) : (
                snippets.map((s) => (
                  <div
                    key={s.id}
                    className={`fs-tree-row ${
                      selectedSnippetId === s.id ? "selected" : ""
                    }`}
                    style={{
                      height: "auto",
                      padding: "5px 7px",
                      flexDirection: "column",
                      alignItems: "flex-start",
                      gap: 2,
                    }}
                    onClick={() => {
                      setSelectedSnippetId(s.id);
                      setSnipName(s.name);
                      setSnipCmd(s.command);
                    }}
                  >
                    <span
                      style={{
                        width: "100%",
                        fontWeight: 600,
                        fontSize: 11,
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {s.name}
                    </span>
                    <span
                      className="fs-mono"
                      style={{
                        width: "100%",
                        fontSize: 10,
                        color: "var(--fs-muted)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {s.command}
                    </span>
                  </div>
                ))
              )}
            </div>

            <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
              <input
                className="fs-input"
                placeholder={t("片段名称")}
                value={snipName}
                onChange={(e) => setSnipName(e.target.value)}
              />
              <input
                className="fs-input fs-mono"
                placeholder={t("输入一行命令")}
                value={snipCmd}
                onChange={(e) => setSnipCmd(e.target.value)}
              />
              <div style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                {t(
                  "片段保存在本机，不要保存密码、令牌或私钥。插入不会自动回车。"
                )}
              </div>
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 5,
                  marginTop: "auto",
                }}
              >
                <button
                  className="fs-btn compact"
                  onClick={() => {
                    setSelectedSnippetId(null);
                    setSnipName("");
                    setSnipCmd("");
                  }}
                >
                  {t("common.create")}
                </button>
                <button
                  className="fs-btn compact"
                  disabled={!snipName.trim() || !snipCmd.trim()}
                  onClick={() => {
                    const id = selectedSnippetId || `snip-${Date.now()}`;
                    const item: CommandSnippet = {
                      id,
                      name: snipName.trim(),
                      command: snipCmd,
                      category: "",
                    };
                    const exists = snippets.some((x) => x.id === id);
                    onSaveSnippets(
                      exists
                        ? snippets.map((x) => (x.id === id ? item : x))
                        : [...snippets, item]
                    );
                    setSelectedSnippetId(id);
                  }}
                >
                  {t("common.save")}
                </button>
                <button
                  className="fs-btn compact"
                  disabled={!selectedSnippetId}
                  onClick={() => {
                    onSaveSnippets(
                      snippets.filter((x) => x.id !== selectedSnippetId)
                    );
                    setSelectedSnippetId(null);
                    setSnipName("");
                    setSnipCmd("");
                  }}
                >
                  {t("common.delete")}
                </button>
                <div style={{ flex: 1 }} />
                <button
                  className="fs-btn fs-btn-primary compact"
                  disabled={!snipCmd || sessionId == null}
                  onClick={() => {
                    const sid = getSessionId();
                    if (sid != null && snipCmd) {
                      void Backend.writeTerminal(sid, snipCmd);
                    }
                  }}
                >
                  {t("term.insertToTerminal")}
                </button>
              </div>
            </div>
          </div>
        )}

        {/* 2. Mandatory 2-Step Broadcast Confirmation Panel */}
        {toolsTab === "broadcast" && (
          <div
            style={{
              padding: "8px 10px",
              display: "flex",
              flexDirection: "column",
              gap: 7,
              flex: 1,
              minHeight: 0,
            }}
          >
            {broadcastConfirm ? (
              <>
                <div
                  style={{
                    flex: 1,
                    minHeight: 0,
                    overflowY: "auto",
                    padding: 8,
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                    border: "1px solid var(--fs-accent)",
                    display: "flex",
                    flexDirection: "column",
                    gap: 4,
                  }}
                >
                  <div style={{ fontSize: 12, fontWeight: 600 }}>
                    {t("将命令发送到所选 SSH 会话？")}
                  </div>
                  <div
                    style={{
                      display: "flex",
                      flexWrap: "wrap",
                      gap: 5,
                      fontSize: 10.5,
                      color: "var(--fs-muted)",
                    }}
                  >
                    {broadcastConfirm.hostNames.map((hn, i) => (
                      <span key={i} className="fs-badge fs-badge-selected">
                        {hn}
                      </span>
                    ))}
                  </div>
                  <pre
                    className="fs-mono"
                    style={{
                      margin: "2px 0 0",
                      padding: "4px 7px",
                      borderRadius: 4,
                      background: "var(--fs-surface)",
                      fontSize: 11.5,
                      userSelect: "text",
                    }}
                  >
                    {broadcastConfirm.command}
                  </pre>
                </div>
                <div
                  style={{
                    display: "flex",
                    justifyContent: "flex-end",
                    gap: 6,
                  }}
                >
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => setBroadcastConfirm(null)}
                  >
                    {t("common.cancel")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={() => void executeBroadcast(false)}
                  >
                    {t("仅发送")}
                  </button>
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    onClick={() => void executeBroadcast(true)}
                  >
                    {t("发送并回车")}
                  </button>
                </div>
              </>
            ) : (
              <>
                <div
                  style={{
                    flex: 1,
                    minHeight: 0,
                    overflowY: "auto",
                    padding: "5px 8px",
                    borderRadius: 5,
                    background: "var(--fs-listing)",
                    display: "flex",
                    gap: 12,
                    flexWrap: "wrap",
                    alignContent: "flex-start",
                  }}
                >
                  {allRemoteTabs.length === 0 ? (
                    <span style={{ fontSize: 11, color: "var(--fs-muted)" }}>
                      {t("本窗口没有已连接的 SSH 会话。")}
                    </span>
                  ) : (
                    allRemoteTabs.map((rt) => {
                      const sid = rt.terminalSessionId;
                      if (!sid) return null;
                      return (
                        <WorkbenchCheckbox
                          key={rt.id}
                          checked={broadcastTargets.includes(sid)}
                          onChange={(nextChecked) =>
                            setBroadcastTargets((prev) =>
                              nextChecked
                                ? [...prev, sid]
                                : prev.filter((x) => x !== sid)
                            )
                          }
                          label={rt.title}
                        />
                      );
                    })
                  )}
                </div>

                {broadcastNotice && (
                  <div style={{ fontSize: 10.5, color: "var(--fs-accent)" }}>
                    {broadcastNotice}
                  </div>
                )}

                <div style={{ display: "flex", gap: 8 }}>
                  <input
                    className="fs-input fs-mono"
                    placeholder={t("向所选 SSH 会话广播输入命令…")}
                    value={broadcastInput}
                    onChange={(e) => setBroadcastInput(e.target.value)}
                    onKeyDown={(e) => {
                      if (e.key === "Enter") {
                        e.preventDefault();
                        requestBroadcastReview();
                      }
                    }}
                  />
                  <button
                    type="button"
                    className="fs-btn fs-btn-primary compact"
                    style={{ height: 28 }}
                    disabled={
                      !broadcastInput.trim() || broadcastTargets.length === 0
                    }
                    onClick={requestBroadcastReview}
                  >
                    {t("检查并发送")}
                  </button>
                </div>
              </>
            )}
          </div>
        )}

        {/* 3. Recording & In-App Replay Player Panel */}
        {toolsTab === "recording" && (
          <div
            style={{
              padding: "10px 14px",
              display: "flex",
              flexDirection: "column",
              gap: 8,
            }}
          >
            <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {t(
                "录制只捕获终端输出，不会保存密码输入或连接配置。回放不会连接主机，也不会执行命令。"
              )}
            </div>
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                flexWrap: "wrap",
              }}
            >
              <button
                type="button"
                className={`fs-btn compact ${
                  isRecording ? "fs-btn-danger" : "fs-btn-primary"
                }`}
                onClick={() => void onToggleRecording()}
              >
                <Video size={12} />
                <span>
                  {isRecording ? t("停止并导出录制…") : t("开始录制")}
                </span>
              </button>

              {lastRecordingCast && !isRecording && (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() =>
                    setReplayModal({
                      title: t("最近录制"),
                      content: lastRecordingCast,
                    })
                  }
                >
                  <Play size={11} />
                  <span>{t("回放最近录制")}</span>
                </button>
              )}

              <button
                type="button"
                className="fs-btn compact"
                onClick={() => void handleOpenRecordingFile()}
              >
                <FolderOpen size={11} />
                <span>{t("打开录制文件…")}</span>
              </button>

              {isRecording && (
                <span style={{ fontSize: 11, color: "var(--fs-warning)" }}>
                  ● {t("终端录制中…")}
                </span>
              )}
            </div>
          </div>
        )}
      </div>

      {replayModal && (
        <TerminalRecordingPlayerModal
          title={replayModal.title}
          castContent={replayModal.content}
          isLightTheme={isLightTheme}
          onClose={() => setReplayModal(null)}
        />
      )}
    </>
  );
};
