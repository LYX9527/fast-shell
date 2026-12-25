import React from "react";
import { createPortal } from "react-dom";
import { open as openFileDialog } from "@tauri-apps/plugin-dialog";
import { AlertTriangle, Check, Circle, Edit3, RotateCw, Search, X } from "lucide-react";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  SshChallengePayload,
  WorkspaceTab,
} from "../../types";
import {
  defaultIconForProfile,
  ServerIconBadge,
  WorkbenchCheckbox,
} from "../WorkbenchChrome";

export {
  TerminalToolsDrawer,
  type TerminalToolsDrawerProps,
} from "./TerminalToolsDrawer";

export interface TerminalFindOptions {
  caseSensitive: boolean;
  regex: boolean;
  wholeWord: boolean;
}

export interface TerminalFindBarProps {
  visible: boolean;
  findQuery: string;
  options: TerminalFindOptions;
  matchInfo: { resultIndex: number; resultCount: number } | null;
  onChangeFindQuery: (q: string) => void;
  onChangeOptions: (next: TerminalFindOptions) => void;
  onFindNext: (q: string, opts: TerminalFindOptions) => void;
  onFindPrevious: (q: string, opts: TerminalFindOptions) => void;
  onClose: () => void;
}

export const TerminalFindBar: React.FC<TerminalFindBarProps> = ({
  visible,
  findQuery,
  options,
  matchInfo,
  onChangeFindQuery,
  onChangeOptions,
  onFindNext,
  onFindPrevious,
  onClose,
}) => {
  const { t } = useI18n();
  if (!visible) return null;

  const toggleOption = (key: keyof TerminalFindOptions) => {
    const next = { ...options, [key]: !options[key] };
    onChangeOptions(next);
    if (findQuery) onFindNext(findQuery, next);
  };

  return (
    <div
      style={{
        display: "flex",
        alignItems: "center",
        gap: 5,
        padding: "5px 10px",
        background: "var(--fs-toolbar)",
        borderBottom: "1px solid var(--fs-track)",
      }}
    >
      <Search size={12} color="var(--fs-muted)" />
      <input
        autoFocus
        className="fs-input"
        style={{ maxWidth: 230, height: 24 }}
        placeholder={t("在当前终端查找")}
        value={findQuery}
        onChange={(e) => {
          const val = e.target.value;
          onChangeFindQuery(val);
          onFindNext(val, options);
        }}
        onKeyDown={(e) => {
          if (e.key === "Enter") {
            if (e.shiftKey) onFindPrevious(findQuery, options);
            else onFindNext(findQuery, options);
          } else if (e.key === "Escape") {
            onClose();
          }
        }}
      />

      <button
        type="button"
        className={`fs-btn compact fs-mono ${
          options.caseSensitive ? "fs-btn-primary" : ""
        }`}
        title={t("区分大小写")}
        onClick={() => toggleOption("caseSensitive")}
      >
        Aa
      </button>

      <button
        type="button"
        className={`fs-btn compact fs-mono ${
          options.regex ? "fs-btn-primary" : ""
        }`}
        title={t("正则表达式")}
        onClick={() => toggleOption("regex")}
      >
        .*
      </button>

      <button
        type="button"
        className={`fs-btn compact ${options.wholeWord ? "fs-btn-primary" : ""}`}
        title={t("全词匹配")}
        onClick={() => toggleOption("wholeWord")}
      >
        {t("全词")}
      </button>

      {findQuery.length > 0 && (
        <span
          className="fs-badge fs-badge-selected fs-mono"
          style={{ minWidth: 46, justifyContent: "center" }}
        >
          {!matchInfo || matchInfo.resultCount === 0
            ? "0 / 0"
            : matchInfo.resultIndex < 0
            ? `${matchInfo.resultCount}+`
            : `${matchInfo.resultIndex + 1} / ${matchInfo.resultCount}`}
        </span>
      )}

      <button
        type="button"
        className="fs-btn compact"
        disabled={!findQuery}
        onClick={() => onFindPrevious(findQuery, options)}
      >
        ↑
      </button>
      <button
        type="button"
        className="fs-btn compact"
        disabled={!findQuery}
        onClick={() => onFindNext(findQuery, options)}
      >
        ↓
      </button>
      <div style={{ flex: 1 }} />
      <button type="button" className="fs-btn-icon sm" onClick={onClose}>
        <X size={12} />
      </button>
    </div>
  );
};

export const MultilinePasteConfirmModal: React.FC<{
  text: string;
  onConfirm: (finalText: string) => void;
  onCancel: () => void;
}> = ({ text, onConfirm, onCancel }) => {
  const { t } = useI18n();
  const normalized = text.replace(/\r\n/g, "\n");
  const trimmedLines = normalized.replace(/\n$/, "").split("\n");
  const lineCount = Math.max(2, trimmedLines.length);

  return createPortal(
    <div
      className="fs-modal-backdrop"
      style={{ zIndex: 390 }}
      onClick={onCancel}
    >
      <div
        className="fs-modal"
        style={{
          width: 460,
          background: "var(--fs-popup)",
          display: "flex",
          flexDirection: "column",
        }}
        onClick={(e) => e.stopPropagation()}
      >
        <div
          style={{
            padding: "14px 16px 10px",
            display: "flex",
            alignItems: "center",
            gap: 8,
          }}
        >
          <AlertTriangle size={16} color="var(--fs-warning)" />
          <span style={{ fontSize: 15, fontWeight: 600 }}>
            {`${t("粘贴")} ${lineCount} ${t("行命令到终端？")}`}
          </span>
        </div>
        <div
          style={{
            padding: "0 16px 12px",
            display: "flex",
            flexDirection: "column",
            gap: 8,
          }}
        >
          <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t("包含换行符的文本粘贴到终端后会立即逐行执行，请核对以下内容：")}
          </div>
          <pre
            className="fs-mono"
            style={{
              margin: 0,
              padding: 9,
              maxHeight: 190,
              overflow: "auto",
              borderRadius: 5,
              background: "var(--fs-listing)",
              border: "1px solid var(--fs-track)",
              fontSize: 11.5,
              whiteSpace: "pre-wrap",
              wordBreak: "break-all",
              userSelect: "text",
            }}
          >
            {normalized}
          </pre>
        </div>
        <div
          className="fs-modal-ftr"
          style={{
            background: "var(--fs-popup)",
            borderTop: "1px solid var(--fs-track)",
          }}
        >
          <button type="button" className="fs-btn" onClick={onCancel}>
            {t("common.cancel")}
          </button>
          <button
            type="button"
            className="fs-btn fs-btn-primary"
            onClick={() => onConfirm(text)}
          >
            {t("确认粘贴")}
          </button>
        </div>
      </div>
    </div>,
    document.body
  );
};

const ChallengeActionRow: React.FC<{ children: React.ReactNode }> = ({
  children,
}) => (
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
  onRetryConnect?: () => void;
  onEditProfile?: () => void;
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
  onRetryConnect,
  onEditProfile,
}) => {
  const { t } = useI18n();

  const isRemoteOrDeviceKind =
    tab.kind === "ssh" ||
    tab.kind === "mosh" ||
    tab.kind === "telnet" ||
    tab.kind === "serial";

  if (!isRemoteOrDeviceKind || (shellOpened && challenge === null)) {
    return null;
  }

  const currentStep = !challenge ? 0 : challenge.prompt === "hostKey" ? 1 : 2;
  const protocolBadge =
    tab.kind === "mosh"
      ? "MOSH"
      : tab.kind === "telnet"
      ? "TELNET"
      : tab.kind === "serial"
      ? "SERIAL"
      : challenge && challenge.hop > 0
      ? `SSH · Hop ${challenge.hop + 1}`
      : "SSH";
  const connectingHeadline =
    tab.kind === "mosh"
      ? t("term.connectingMosh")
      : tab.kind === "telnet"
      ? t("term.connectingTelnet")
      : tab.kind === "serial"
      ? t("term.connectingSerial")
      : t("正在建立 SSH 连接…");
  const endpointSummary = profile
    ? tab.kind === "serial"
      ? `${profile.filePath} · ${profile.options?.baud || "115200"}`
      : `${profile.user ? `${profile.user}@` : ""}${profile.host}:${
          profile.port || (tab.kind === "telnet" ? 23 : 22)
        }`
    : null;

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

        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 9,
            color: "var(--fs-muted)",
          }}
        >
          <ServerIconBadge
            preset={profile?.icon || defaultIconForProfile(tab.kind)}
          />
          <span style={{ fontSize: 12, fontWeight: 500, flex: 1 }}>
            {profile?.name || tab.title}
          </span>
          <span className="fs-mono">{protocolBadge}</span>
        </div>

        <div style={{ display: "flex", flexDirection: "column", gap: 4 }}>
          <div style={{ fontSize: 19, fontWeight: 600 }}>
            {challenge?.prompt === "hostKey"
              ? t("核对主机指纹")
              : challenge?.prompt === "password"
              ? t("登录 SSH")
              : statusError
              ? t("连接未完成")
              : connectingHeadline}
          </div>
          {challenge?.hostLabel ? (
            <div
              className="fs-mono"
              style={{ fontSize: 11, color: "var(--fs-muted)" }}
            >
              {challenge.hostLabel}
            </div>
          ) : (
            endpointSummary && (
              <div
                className="fs-mono"
                style={{ fontSize: 11, color: "var(--fs-muted)" }}
              >
                {endpointSummary}
              </div>
            )
          )}
        </div>

        {!challenge && !statusError && <div className="fs-activity-line" />}

        {tab.kind === "ssh" && (
          <div style={{ display: "flex", alignItems: "center", gap: 14 }}>
            {[t("建立通道"), t("核对主机"), t("登录终端")].map(
              (stepLabel, idx) => {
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
                      color: done
                        ? "var(--fs-good)"
                        : active
                        ? "var(--fs-ink)"
                        : "var(--fs-dim)",
                    }}
                  >
                    {done ? <Check size={11} /> : <Circle size={9} />}
                    <span>{stepLabel}</span>
                  </span>
                );
              }
            )}
          </div>
        )}

        {statusError && (
          <div
            style={{
              padding: "8px 10px",
              borderRadius: 6,
              background: "var(--fs-field)",
              border: "1px solid var(--fs-track)",
              color: "var(--fs-warning)",
              lineHeight: 1.45,
              wordBreak: "break-word",
              userSelect: "text",
            }}
          >
            {statusError.replace(/^Error:\s*/i, "")}
          </div>
        )}

        {statusError && !challenge && (onRetryConnect || onEditProfile) && (
          <ChallengeActionRow>
            {onEditProfile && (
              <button type="button" className="fs-btn" onClick={onEditProfile}>
                <Edit3 size={12} />
                <span>{t("wb.editConnection")}</span>
              </button>
            )}
            {onRetryConnect && (
              <button
                type="button"
                className="fs-btn fs-btn-primary"
                onClick={onRetryConnect}
              >
                <RotateCw size={12} />
                <span>{t("term.retryConnect")}</span>
              </button>
            )}
          </ChallengeActionRow>
        )}

        {challenge?.prompt === "hostKey" && (
          <>
            {challenge.previousFingerprint ? (
              <div style={{ color: "var(--fs-warning)" }}>
                {t(
                  "主机密钥变更可能是服务器重装，也可能是第三方冒充。请先通过可信渠道核对新指纹。"
                )}
              </div>
            ) : (
              <div style={{ color: "var(--fs-muted)" }}>
                {t(
                  "请通过可信渠道核对此主机的完整指纹。FastShell 不读取系统 known_hosts。"
                )}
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
              <button className="fs-btn" onClick={onCancelChallenge}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn"
                onClick={() => void onSubmitChallenge(false)}
              >
                {t("仅本次信任")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={() => void onSubmitChallenge(true)}
              >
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
                label={
                  <span style={{ color: "var(--fs-muted)" }}>
                    {t("登录后在本机加密保存密码")}
                  </span>
                }
              />
            )}
            <ChallengeActionRow>
              <button className="fs-btn" onClick={onCancelChallenge}>
                {t("取消连接")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={() => void onSubmitChallenge(true)}
              >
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
              <button className="fs-btn" onClick={onCancelChallenge}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={() => void onSubmitChallenge(true)}
              >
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
              <button className="fs-btn" onClick={onCancelChallenge}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={() => void onSubmitChallenge(true)}
              >
                {t("使用此套接字")}
              </button>
            </ChallengeActionRow>
          </>
        )}

        {challenge?.prompt === "keyboardInteractive" && (
          <>
            {challenge.instructions && (
              <div style={{ color: "var(--fs-muted)" }}>
                {challenge.instructions}
              </div>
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
              <button className="fs-btn" onClick={onCancelChallenge}>
                {t("common.cancel")}
              </button>
              <button
                className="fs-btn fs-btn-primary"
                onClick={() => void onSubmitChallenge(true)}
              >
                {t("提交回答")}
              </button>
            </ChallengeActionRow>
          </>
        )}
      </div>
    </div>
  );
};
