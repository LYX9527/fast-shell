import React, { useState } from "react";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import {
  Check,
  ChevronDown,
  Circle,
  Radio,
  Search,
  Sparkles,
  Video,
  X,
} from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type {
  CommandSnippet,
  ConnectionProfile,
  SshChallengePayload,
  WorkspaceTab,
} from "../../types";
import {
  defaultIconForProfile,
  ServerIconBadge,
  WorkbenchCheckbox,
} from "../WorkbenchChrome";

export interface TerminalFindAndAiBarsProps {
  showFindBar: boolean;
  onCloseFindBar: () => void;
  findQuery: string;
  onChangeFindQuery: (q: string) => void;
  onFindNext: (q: string) => void;
  onFindPrevious: (q: string) => void;
  showAiBar: boolean;
  onCloseAiBar: () => void;
  getSessionId: () => number | null;
  onStatusMessage: (msg: string) => void;
}

export const TerminalFindAndAiBars: React.FC<TerminalFindAndAiBarsProps> = ({
  showFindBar,
  onCloseFindBar,
  findQuery,
  onChangeFindQuery,
  onFindNext,
  onFindPrevious,
  showAiBar,
  onCloseAiBar,
  getSessionId,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [aiPrompt, setAiPrompt] = useState("");
  const [aiBusy, setAiBusy] = useState(false);

  const runAiDraft = async () => {
    if (!aiPrompt.trim() || aiBusy) return;
    setAiBusy(true);
    try {
      const cmd = await Backend.aiDraftQuery("shell", "", aiPrompt.trim());
      const sid = getSessionId();
      if (sid != null && cmd) {
        await Backend.writeTerminal(sid, cmd);
      }
      setAiPrompt("");
    } catch (err) {
      onStatusMessage(String(err));
    } finally {
      setAiBusy(false);
    }
  };

  return (
    <>
      {showFindBar && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "5px 10px",
            background: "var(--fs-toolbar)",
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          <Search size={12} color="var(--fs-muted)" />
          <input
            autoFocus
            className="fs-input"
            style={{ maxWidth: 260, height: 24 }}
            placeholder={t("在当前终端查找")}
            value={findQuery}
            onChange={(e) => {
              onChangeFindQuery(e.target.value);
              onFindNext(e.target.value);
            }}
            onKeyDown={(e) => {
              if (e.key === "Enter") onFindNext(findQuery);
              else if (e.key === "Escape") onCloseFindBar();
            }}
          />
          <button className="fs-btn compact" onClick={() => onFindPrevious(findQuery)}>
            ↑
          </button>
          <button className="fs-btn compact" onClick={() => onFindNext(findQuery)}>
            ↓
          </button>
          <div style={{ flex: 1 }} />
          <button className="fs-btn-icon sm" onClick={onCloseFindBar}>
            <X size={12} />
          </button>
        </div>
      )}

      {showAiBar && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "6px 10px",
            background: "var(--fs-toolbar)",
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          <Sparkles size={13} color="var(--fs-accent)" />
          <input
            autoFocus
            className="fs-input"
            style={{ flex: 1, height: 25 }}
            placeholder={t("用自然语言生成 Shell 命令（插入终端，不自动回车）…")}
            value={aiPrompt}
            onChange={(e) => setAiPrompt(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") void runAiDraft();
            }}
          />
          <button
            className="fs-btn fs-btn-primary compact"
            disabled={aiBusy || !aiPrompt.trim()}
            onClick={() => void runAiDraft()}
          >
            {t("term.insertToTerminal")}
          </button>
          <button className="fs-btn-icon sm" onClick={onCloseAiBar}>
            <X size={12} />
          </button>
        </div>
      )}
    </>
  );
};

const ChallengeActionRow: React.FC<{ children: React.ReactNode }> = ({ children }) => (
  <div
    style={{
      display: "flex",
      justifyContent: "flex-end",
      gap: 6,
      paddingTop: 4,
      borderTop: "1px solid var(--fs-track)",
    }}
  >
    {children}
  </div>
);

export interface TerminalSshChallengeOverlayProps {
  tab: WorkspaceTab;
  profile?: ConnectionProfile;
  shellOpened: boolean;
  challenge: SshChallengePayload | null;
  statusError: string | null;
  challengeSecret: string;
  onChangeChallengeSecret: (val: string) => void;
  challengeKeyPath: string;
  onChangeChallengeKeyPath: (val: string) => void;
  challengePassphrase: string;
  onChangeChallengePassphrase: (val: string) => void;
  challengeAnswers: string[];
  onChangeChallengeAnswers: (next: string[]) => void;
  rememberSecret: boolean;
  onChangeRememberSecret: (next: boolean) => void;
  onCancelChallenge: () => void;
  onSubmitChallenge: (rememberHost?: boolean) => Promise<void>;
}

export const TerminalSshChallengeOverlay: React.FC<
  TerminalSshChallengeOverlayProps
> = ({
  tab,
  profile,
  shellOpened,
  challenge,
  statusError,
  challengeSecret,
  onChangeChallengeSecret,
  challengeKeyPath,
  onChangeChallengeKeyPath,
  challengePassphrase,
  onChangeChallengePassphrase,
  challengeAnswers,
  onChangeChallengeAnswers,
  rememberSecret,
  onChangeRememberSecret,
  onCancelChallenge,
  onSubmitChallenge,
}) => {
  const { t } = useI18n();

  if (tab.kind !== "ssh" || (shellOpened && challenge === null)) return null;

  const currentStep = !challenge ? 0 : challenge.prompt === "hostKey" ? 1 : 2;

  return (
    <div
      style={{
        position: "absolute",
        top: 35,
        left: 0,
        right: 0,
        bottom: 0,
        zIndex: 15,
        background: "var(--fs-surface)",
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        padding: 20,
        overflowY: "auto",
      }}
    >
      <div
        style={{
          position: "relative",
          width: "100%",
          maxWidth: 392,
          padding: 17,
          borderRadius: 9,
          background: "var(--fs-raised)",
          border: "1px solid var(--fs-track)",
          display: "flex",
          flexDirection: "column",
          gap: 13,
          fontSize: 11,
        }}
      >
        <span
          style={{
            position: "absolute",
            top: 0,
            left: 17,
            width: 24,
            height: 2,
            borderRadius: 99,
            background: statusError ? "var(--fs-warning)" : "var(--fs-accent)",
          }}
        />

        <div style={{ display: "flex", alignItems: "center", gap: 9, color: "var(--fs-muted)" }}>
          <ServerIconBadge preset={profile?.icon || defaultIconForProfile("ssh")} />
          <span style={{ fontSize: 12, fontWeight: 500, flex: 1 }}>
            {profile?.name || tab.title}
          </span>
          <span className="fs-mono">SSH</span>
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <div style={{ fontSize: 19, fontWeight: 600 }}>
            {challenge?.prompt === "hostKey"
              ? t("核对主机指纹")
              : challenge?.prompt === "password"
              ? t("登录 SSH")
              : statusError
              ? t("连接未完成")
              : t("正在建立 SSH 连接…")}
          </div>
          {profile && (
            <div className="fs-mono" style={{ fontSize: 11, color: "var(--fs-muted)" }}>
              {profile.user}@{profile.host}:{profile.port || 22}
            </div>
          )}
        </div>

        {!challenge && !statusError && <div className="fs-activity-line" />}

        <div style={{ display: "flex", alignItems: "center", gap: 14 }}>
          {[t("建立通道"), t("核对主机"), t("登录终端")].map((stepLabel, idx) => {
            const done = idx < currentStep;
            const active = idx === currentStep;
            return (
              <span
                key={stepLabel}
                style={{
                  display: "inline-flex",
                  alignItems: "center",
                  gap: 4,
                  fontSize: 10.5,
                  fontWeight: active ? 600 : 400,
                  color: done ? "var(--fs-good)" : active ? "var(--fs-ink)" : "var(--fs-dim)",
                }}
              >
                {done ? <Check size={11} /> : <Circle size={9} />}
                <span>{stepLabel}</span>
              </span>
            );
          })}
        </div>

        {statusError && <div style={{ color: "var(--fs-warning)" }}>{statusError}</div>}

        {challenge?.prompt === "hostKey" && (
          <>
            {challenge.previousFingerprint ? (
              <div style={{ color: "var(--fs-warning)" }}>
                {t("主机密钥变更可能是服务器重装，也可能是第三方冒充。请先通过可信渠道核对新指纹。")}
              </div>
            ) : (
              <div style={{ color: "var(--fs-muted)" }}>
                {t("请通过可信渠道核对此主机的完整指纹。FastShell 不读取系统 known_hosts。")}
              </div>
            )}
            <div
              className="fs-mono"
              style={{
                padding: 8,
                borderRadius: 5,
                background: "var(--fs-field)",
                wordBreak: "break-all",
                userSelect: "text",
              }}
            >
              {challenge.fingerprint}
            </div>
            <ChallengeActionRow>
              <button className="fs-btn" onClick={onCancelChallenge}>{t("common.cancel")}</button>
              <button className="fs-btn" onClick={() => void onSubmitChallenge(false)}>
                {t("仅本次信任")}
              </button>
              <button className="fs-btn fs-btn-primary" onClick={() => void onSubmitChallenge(true)}>
                {t("保存信任并连接")}
              </button>
            </ChallengeActionRow>
          </>
        )}

        {challenge?.prompt === "password" && (
          <>
            <input
              autoFocus
              type="password"
              className="fs-input"
              placeholder={t("输入 SSH 密码")}
              value={challengeSecret}
              onChange={(e) => onChangeChallengeSecret(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter") void onSubmitChallenge(true);
              }}
            />
            {profile && (
              <WorkbenchCheckbox
                checked={rememberSecret}
                onChange={onChangeRememberSecret}
                label={<span style={{ color: "var(--fs-muted)" }}>{t("登录后在本机加密保存密码")}</span>}
              />
            )}
            <ChallengeActionRow>
              <button className="fs-btn" onClick={onCancelChallenge}>{t("取消连接")}</button>
              <button className="fs-btn fs-btn-primary" onClick={() => void onSubmitChallenge(true)}>
                {t("登录")}
              </button>
            </ChallengeActionRow>
          </>
        )}

        {challenge?.prompt === "privateKey" && (
          <>
            <div style={{ display: "flex", gap: 6 }}>
              <input
                className="fs-input fs-mono"
                placeholder={t("OpenSSH 私钥文件")}
                value={challengeKeyPath}
                onChange={(e) => onChangeChallengeKeyPath(e.target.value)}
              />
              <button
                className="fs-btn compact"
                style={{ height: 28 }}
                onClick={async () => {
                  const p = await openFileDialog({ multiple: false });
                  if (typeof p === "string") onChangeChallengeKeyPath(p);
                }}
              >
                {t("选择文件…")}
              </button>
            </div>
            <input
              type="password"
              className="fs-input"
              placeholder={t("私钥口令（无口令可留空）")}
              value={challengePassphrase}
              onChange={(e) => onChangeChallengePassphrase(e.target.value)}
            />
            <ChallengeActionRow>
              <button className="fs-btn" onClick={onCancelChallenge}>{t("common.cancel")}</button>
              <button className="fs-btn fs-btn-primary" onClick={() => void onSubmitChallenge(true)}>
                {t("登录")}
              </button>
            </ChallengeActionRow>
          </>
        )}

        {challenge?.prompt === "agent" && (
          <>
            <input
              className="fs-input fs-mono"
              placeholder="\\.\pipe\openssh-ssh-agent"
              value={challengeSecret}
              onChange={(e) => onChangeChallengeSecret(e.target.value)}
            />
            <ChallengeActionRow>
              <button className="fs-btn" onClick={onCancelChallenge}>{t("common.cancel")}</button>
              <button className="fs-btn fs-btn-primary" onClick={() => void onSubmitChallenge(true)}>
                {t("使用此套接字")}
              </button>
            </ChallengeActionRow>
          </>
        )}

        {challenge?.prompt === "keyboardInteractive" && (
          <>
            {challenge.instructions && (
              <div style={{ color: "var(--fs-muted)" }}>{challenge.instructions}</div>
            )}
            {challenge.questions.map((q, idx) => (
              <label key={idx} className="fs-field-label">
                <span>{q.prompt}</span>
                <input
                  type={q.echo ? "text" : "password"}
                  className="fs-input"
                  value={challengeAnswers[idx] ?? ""}
                  onChange={(e) => {
                    const next = [...challengeAnswers];
                    next[idx] = e.target.value;
                    onChangeChallengeAnswers(next);
                  }}
                />
              </label>
            ))}
            <ChallengeActionRow>
              <button className="fs-btn" onClick={onCancelChallenge}>{t("common.cancel")}</button>
              <button className="fs-btn fs-btn-primary" onClick={() => void onSubmitChallenge(true)}>
                {t("提交回答")}
              </button>
            </ChallengeActionRow>
          </>
        )}
      </div>
    </div>
  );
};

export interface TerminalToolsDrawerProps {
  visible: boolean;
  snippets: CommandSnippet[];
  allRemoteTabs: WorkspaceTab[];
  isRecording: boolean;
  getSessionId: () => number | null;
  onToggleRecording: () => Promise<void>;
  onSaveSnippets: (next: CommandSnippet[]) => void;
  onCloseTerminalTools: () => void;
}

export const TerminalToolsDrawer: React.FC<TerminalToolsDrawerProps> = ({
  visible,
  snippets,
  allRemoteTabs,
  isRecording,
  getSessionId,
  onToggleRecording,
  onSaveSnippets,
  onCloseTerminalTools,
}) => {
  const { t } = useI18n();
  const [toolsTab, setToolsTab] = useState<"snippets" | "broadcast" | "recording">("snippets");
  const [selectedSnippetId, setSelectedSnippetId] = useState<string | null>(snippets[0]?.id ?? null);
  const [snipName, setSnipName] = useState(snippets[0]?.name ?? "");
  const [snipCmd, setSnipCmd] = useState(snippets[0]?.command ?? "");
  const [broadcastTargets, setBroadcastTargets] = useState<number[]>([]);
  const [broadcastInput, setBroadcastInput] = useState("");

  if (!visible) return null;

  const sessionId = getSessionId();

  return (
    <div
      style={{
        height: 192,
        minHeight: 192,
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
        <button className="fs-btn-icon sm" title={t("收起终端工具")} onClick={onCloseTerminalTools}>
          <ChevronDown size={13} />
        </button>
      </div>

      {toolsTab === "snippets" && (
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "176px 1fr",
            gap: 10,
            padding: "7px 10px",
            flex: 1,
            minHeight: 0,
          }}
        >
          <div style={{ borderRadius: 5, background: "var(--fs-listing)", overflowY: "auto", padding: 3 }}>
            {snippets.length === 0 ? (
              <div style={{ padding: 8, fontSize: 11, color: "var(--fs-muted)" }}>
                {t("还没有命令片段")}
              </div>
            ) : (
              snippets.map((s) => (
                <div
                  key={s.id}
                  className={`fs-tree-row ${selectedSnippetId === s.id ? "selected" : ""}`}
                  onClick={() => {
                    setSelectedSnippetId(s.id);
                    setSnipName(s.name);
                    setSnipCmd(s.command);
                  }}
                >
                  <span style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                    {s.name}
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
              {t("片段保存在本机，不要保存密码、令牌或私钥。插入不会自动回车。")}
            </div>
            <div style={{ display: "flex", alignItems: "center", gap: 5, marginTop: "auto" }}>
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
                    exists ? snippets.map((x) => (x.id === id ? item : x)) : [...snippets, item]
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
                  onSaveSnippets(snippets.filter((x) => x.id !== selectedSnippetId));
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
                  if (sid != null && snipCmd) void Backend.writeTerminal(sid, snipCmd);
                }}
              >
                {t("term.insertToTerminal")}
              </button>
            </div>
          </div>
        </div>
      )}

      {toolsTab === "broadcast" && (
        <div style={{ padding: "8px 10px", display: "flex", flexDirection: "column", gap: 8, flex: 1 }}>
          <div style={{ display: "flex", gap: 10, flexWrap: "wrap", overflowY: "auto" }}>
            {allRemoteTabs.map((rt) => {
              const sid = rt.terminalSessionId;
              if (!sid) return null;
              return (
                <WorkbenchCheckbox
                  key={rt.id}
                  checked={broadcastTargets.includes(sid)}
                  onChange={(nextChecked) =>
                    setBroadcastTargets((prev) =>
                      nextChecked ? [...prev, sid] : prev.filter((x) => x !== sid)
                    )
                  }
                  label={rt.title}
                />
              );
            })}
          </div>
          <div style={{ display: "flex", gap: 8, marginTop: "auto" }}>
            <input
              className="fs-input fs-mono"
              placeholder={t("向所选 SSH 会话广播输入命令…")}
              value={broadcastInput}
              onChange={(e) => setBroadcastInput(e.target.value)}
              onKeyDown={async (e) => {
                if (e.key === "Enter" && broadcastInput && broadcastTargets.length > 0) {
                  await Backend.broadcastTerminal(broadcastTargets, `${broadcastInput}\r`);
                  setBroadcastInput("");
                }
              }}
            />
            <button
              className="fs-btn fs-btn-primary compact"
              style={{ height: 28 }}
              disabled={!broadcastInput || broadcastTargets.length === 0}
              onClick={async () => {
                await Backend.broadcastTerminal(broadcastTargets, `${broadcastInput}\r`);
                setBroadcastInput("");
              }}
            >
              {t("发送并回车")}
            </button>
          </div>
        </div>
      )}

      {toolsTab === "recording" && (
        <div style={{ padding: "12px 14px", display: "flex", flexDirection: "column", gap: 8 }}>
          <div style={{ fontSize: 11, color: "var(--fs-muted)" }}>
            {t("从现在开始录制终端输出流，仅在停止时手动导出为本地文件。")}
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
            <button
              className={`fs-btn compact ${isRecording ? "fs-btn-danger" : "fs-btn-primary"}`}
              onClick={() => void onToggleRecording()}
            >
              <Video size={12} />
              {isRecording ? t("停止并导出录制…") : t("开始录制")}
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
  );
};
