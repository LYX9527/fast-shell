import React, { useEffect, useState } from "react";
import { Server } from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, EnvTierKind } from "../../types";
import { WorkbenchSegmented } from "../WorkbenchChrome";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import { resolveProfileEnvTier } from "../workbench/envContextHelpers";
import { RedisKeyBrowserAndInspector } from "./RedisKeyBrowserAndInspector";
import {
  RedisModals,
  RedisOverviewAndConsole,
} from "./RedisOverviewConsoleAndModal";
import {
  RedisPubSubView,
  RedisSlowlogView,
} from "./RedisPubSubAndSlowlogViews";
import {
  parseBase64ToBytes,
  type RedisEditActionKind,
  type RedisEditSheetState,
  type RedisKeyDataType,
  type RedisKeyDetail,
  type RedisKeySummary,
  ServicePageHeader,
} from "./ServicePageHeader";

export interface RedisWorkbenchPaneProps {
  tabId?: string;
  profile: ConnectionProfile;
  envTier?: EnvTierKind;
  externalSearchKey?: { key: string; nonce: number } | null;
  onStatusMessage: (msg: string) => void;
}

export const RedisWorkbenchPane: React.FC<RedisWorkbenchPaneProps> = ({
  tabId,
  profile,
  envTier,
  externalSearchKey,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const isProd = (envTier || resolveProfileEnvTier(profile)) === "prod";
  const [sessionId, setSessionId] = useState<number | null>(null);
  const [redisPage, setRedisPage] = useState<"keys" | "pubsub" | "slowlog">(
    "keys"
  );
  const [connecting, setConnecting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const [dbIndex, setDbIndex] = useState("0");
  const [showDbInput, setShowDbInput] = useState(false);
  const [customDbInput, setCustomDbInput] = useState("");

  const [pattern, setPattern] = useState("");
  const [patternEncoding, setPatternEncoding] = useState<"UTF-8" | "Base64">(
    "UTF-8"
  );
  const [nextCursor, setNextCursor] = useState("0");
  const [keys, setKeys] = useState<RedisKeySummary[]>([]);

  const [selectedKey, setSelectedKey] = useState<RedisKeyDetail | null>(null);

  // `实例概览` (`RedisWorkbench.swift:388-459`)
  const [showOverview, setShowOverview] = useState(true);
  const [infoMetrics, setInfoMetrics] = useState<Record<string, string>>({});

  // `命令控制台` (`RedisWorkbench.swift:460-493`)
  const [showConsole, setShowConsole] = useState(false);
  const [cliInput, setCliInput] = useState("");
  const [cliOutput, setCliOutput] = useState("");
  const [pendingWriteCmd, setPendingWriteCmd] = useState<string | null>(null);

  // `RedisEditSheet` (`450px` 2-step modal)
  const [editSheet, setEditSheet] = useState<RedisEditSheetState | null>(null);

  const decodeInputIfBase64 = (
    raw: string,
    encoding: "UTF-8" | "Base64"
  ): string => {
    if (encoding !== "Base64") return raw;
    const b = parseBase64ToBytes(raw);
    if (!b.ok) throw new Error(b.error);
    return new TextDecoder("utf-8", { fatal: false }).decode(b.bytes);
  };

  const loadInfoOverview = async (sid: number) => {
    try {
      const raw = await callBackend<string>("redis_raw_command", {
        sessionId: sid,
        commandLine: "INFO",
      });
      const parsed: Record<string, string> = {};
      for (const line of raw.split(/\r?\n/)) {
        if (!line || line.startsWith("#")) continue;
        const idx = line.indexOf(":");
        if (idx > 0) {
          parsed[line.slice(0, idx).trim()] = line.slice(idx + 1).trim();
        }
      }
      setInfoMetrics(parsed);
    } catch {
      // INFO optional if restricted by ACL
    }
  };

  const scanKeys = async (
    sid: number,
    matchPattern: string,
    cursor = "0",
    append = false
  ) => {
    setError(null);
    try {
      const effectivePattern =
        patternEncoding === "Base64" && matchPattern.trim()
          ? decodeInputIfBase64(matchPattern.trim(), "Base64")
          : matchPattern.trim();
      const page = await callBackend<{
        nextCursor: string;
        keys: RedisKeySummary[];
      }>("redis_scan", {
        sessionId: sid,
        cursor,
        pattern: effectivePattern || "*",
        count: 200,
      });
      setKeys((prev) => {
        if (!append) return page.keys;
        const seen = new Set(prev.map((k) => k.key));
        return [...prev, ...page.keys.filter((k) => !seen.has(k.key))];
      });
      setNextCursor(page.nextCursor || "0");
    } catch (err) {
      setError(String(err));
    }
  };

  const inspectKey = async (
    sid: number,
    key: string,
    cursor?: string | null,
    append = false
  ) => {
    try {
      const detail = await callBackend<RedisKeyDetail>("redis_get_key", {
        sessionId: sid,
        key,
        cursor: cursor ?? null,
      });
      setSelectedKey((prev) =>
        append && prev && prev.key === detail.key
          ? {
              ...detail,
              entries: [...prev.entries, ...detail.entries],
            }
          : detail
      );
    } catch (err) {
      setError(String(err));
    }
  };

  const connectRedis = async () => {
    setConnecting(true);
    setError(null);
    try {
      const sid = await callBackend<number>("redis_connect", {
        profileId: profile.id,
      });
      setSessionId(sid);
      setDbIndex(String(profile.database || "0"));
      await Promise.all([scanKeys(sid, pattern), loadInfoOverview(sid)]);
    } catch (e) {
      setError(String(e));
    } finally {
      setConnecting(false);
    }
  };

  const disconnectRedis = async () => {
    if (sessionId != null) {
      await callBackend("redis_disconnect", { sessionId }).catch(() => {});
    }
    setSessionId(null);
    setKeys([]);
    setSelectedKey(null);
    setInfoMetrics({});
  };

  const switchRedisDatabase = async (nextDb: string) => {
    if (sessionId === null) return;
    try {
      await callBackend("redis_raw_command", {
        sessionId,
        commandLine: `SELECT ${nextDb}`,
      });
      setDbIndex(nextDb);
      setSelectedKey(null);
      await scanKeys(sessionId, pattern);
    } catch (e) {
      setError(String(e));
    }
  };

  useEffect(() => {
    if (externalSearchKey && sessionId != null) {
      const k = externalSearchKey.key.trim();
      setPattern(`*${k}*`);
      void scanKeys(sessionId, `*${k}*`);
      void inspectKey(sessionId, k);
    }
  }, [externalSearchKey?.nonce]);

  const mutateRedisEntry = async (
    action: "hdel" | "srem" | "zrem" | "lset" | "rpop" | "xdel",
    target: string,
    value?: string
  ) => {
    if (sessionId === null || !selectedKey) return;
    setError(null);
    try {
      await callBackend("redis_mutate_entry", {
        sessionId,
        key: selectedKey.key,
        action,
        target,
        value: value ?? null,
      });
      await inspectKey(sessionId, selectedKey.key);
      onStatusMessage(t("已保存键值"));
    } catch (err) {
      setError(String(err));
    }
  };

  const openEditSheet = (
    action: RedisEditActionKind,
    prefill?: { fieldOrScore?: string; value?: string }
  ) => {
    const curType = (selectedKey?.keyType?.toLowerCase() ||
      "string") as RedisKeyDataType;
    setEditSheet({
      action,
      targetKey: selectedKey?.key || "",
      keyType: action === "create" ? "string" : curType,
      encoding: "UTF-8",
      keyName: "",
      fieldOrScore:
        prefill?.fieldOrScore ??
        (curType === "stream" && (action === "put" || action === "create")
          ? "payload"
          : ""),
      value:
        prefill?.value ??
        (action === "put" &&
        (curType === "string" ||
          (selectedKey?.keyType || "").toLowerCase() === "rejson-rl" ||
          (selectedKey?.keyType || "").toLowerCase() === "json")
          ? selectedKey?.stringValue || ""
          : ""),
      ttlSeconds:
        selectedKey && selectedKey.ttl > 0 ? String(selectedKey.ttl) : "3600",
      pendingSummary: null,
      error: null,
    });
  };

  const editSheetTitle = (
    action: RedisEditActionKind,
    kType: string
  ): string => {
    switch (action) {
      case "create":
        return t("新建键");
      case "put":
        return kType === "string"
          ? t("替换值")
          : kType === "list"
          ? t("追加到末尾")
          : kType === "stream"
          ? t("新增 Stream 条目")
          : t("添加或更新条目");
      case "lset":
        return t("修改列表元素");
      case "rename":
        return t("重命名键");
      case "expire":
        return t("设置有效期");
      case "persist":
        return t("移除有效期");
      case "delete":
        return t("删除键");
    }
  };

  const reviewEditSheet = () => {
    if (!editSheet) return;
    const title = editSheetTitle(editSheet.action, editSheet.keyType);
    if (editSheet.action === "create" && !editSheet.keyName.trim()) {
      setEditSheet({ ...editSheet, error: t("请输入键名。") });
      return;
    }
    if (editSheet.action === "rename" && !editSheet.keyName.trim()) {
      setEditSheet({ ...editSheet, error: t("请输入新键名。") });
      return;
    }
    if (
      editSheet.action === "expire" &&
      (!/^\d+$/.test(editSheet.ttlSeconds.trim()) ||
        Number(editSheet.ttlSeconds) <= 0)
    ) {
      setEditSheet({ ...editSheet, error: t("请输入整数秒。") });
      return;
    }
    if (editSheet.encoding === "Base64") {
      try {
        if (editSheet.keyName) decodeInputIfBase64(editSheet.keyName, "Base64");
        if (editSheet.value) decodeInputIfBase64(editSheet.value, "Base64");
      } catch (e) {
        setEditSheet({ ...editSheet, error: String(e) });
        return;
      }
    }

    const target =
      editSheet.action === "create"
        ? editSheet.keyName.trim()
        : editSheet.targetKey;
    const cmdName =
      editSheet.action === "delete"
        ? "DEL"
        : editSheet.action === "lset"
        ? `LSET ${target} ${editSheet.fieldOrScore}`
        : editSheet.action === "rename"
        ? `RENAMENX ${target} ${editSheet.keyName.trim()}`
        : editSheet.action === "expire"
        ? `EXPIRE ${target} ${editSheet.ttlSeconds.trim()}`
        : editSheet.action === "persist"
        ? `PERSIST ${target}`
        : editSheet.keyType === "hash"
        ? `HSET ${target} ${editSheet.fieldOrScore}`
        : editSheet.keyType === "list"
        ? `RPUSH ${target}`
        : editSheet.keyType === "set"
        ? `SADD ${target}`
        : editSheet.keyType === "zset"
        ? `ZADD ${target} ${editSheet.fieldOrScore || "0"}`
        : editSheet.keyType === "stream"
        ? `XADD ${target} * ${editSheet.fieldOrScore || "payload"}`
        : `SET ${target}`;

    setEditSheet({
      ...editSheet,
      error: null,
      pendingSummary: `${
        isProd ? `[PROD] ${t("env.prodWriteConfirmTitle")}\n` : ""
      }${title}\n${t("目标键")}：${target}\n${t("命令")}：${cmdName}`,
    });
  };

  const executeEditSheet = async () => {
    if (!editSheet || sessionId === null) return;
    try {
      const valDecoded = decodeInputIfBase64(editSheet.value, editSheet.encoding);
      const keyNameDecoded = editSheet.keyName.trim()
        ? decodeInputIfBase64(editSheet.keyName.trim(), editSheet.encoding)
        : "";

      if (editSheet.action === "create" || editSheet.action === "put") {
        const key =
          editSheet.action === "create" ? keyNameDecoded : editSheet.targetKey;
        await callBackend("redis_set_key", {
          sessionId,
          key,
          keyType: editSheet.keyType,
          value: valDecoded,
          fieldOrScore: editSheet.fieldOrScore,
          ttlSeconds: null,
        });
        setEditSheet(null);
        await scanKeys(sessionId, pattern);
        await inspectKey(sessionId, key);
      } else if (editSheet.action === "lset") {
        await callBackend("redis_mutate_entry", {
          sessionId,
          key: editSheet.targetKey,
          action: "lset",
          target: editSheet.fieldOrScore,
          value: valDecoded,
        });
        setEditSheet(null);
        await inspectKey(sessionId, editSheet.targetKey);
      } else if (editSheet.action === "delete") {
        await callBackend("redis_delete_key", {
          sessionId,
          key: editSheet.targetKey,
        });
        setSelectedKey(null);
        setEditSheet(null);
        await scanKeys(sessionId, pattern);
      } else if (editSheet.action === "rename") {
        await Backend.redisRenameKey({
          sessionId,
          key: editSheet.targetKey,
          newKey: keyNameDecoded,
          overwrite: false,
        });
        setEditSheet(null);
        await scanKeys(sessionId, pattern);
        await inspectKey(sessionId, keyNameDecoded);
      } else if (editSheet.action === "expire") {
        await callBackend("redis_expire_key", {
          sessionId,
          key: editSheet.targetKey,
          ttlSeconds: Number(editSheet.ttlSeconds.trim()) || 0,
        });
        setEditSheet(null);
        await inspectKey(sessionId, editSheet.targetKey);
      } else if (editSheet.action === "persist") {
        await callBackend("redis_expire_key", {
          sessionId,
          key: editSheet.targetKey,
          ttlSeconds: -1,
        });
        setEditSheet(null);
        await inspectKey(sessionId, editSheet.targetKey);
      }
      onStatusMessage(t("已保存键值"));
    } catch (e) {
      setEditSheet({ ...editSheet, error: String(e), pendingSummary: null });
    }
  };

  const runCliCommand = async (cmd: string, confirmed = false) => {
    if (sessionId === null || !cmd.trim()) return;
    const firstWord = cmd.trim().split(/\s+/)[0].toUpperCase();
    const isWrite =
      /^(SET|DEL|UNLINK|FLUSHDB|FLUSHALL|HSET|HDEL|LPUSH|RPUSH|LPOP|RPOP|LSET|SADD|SREM|ZADD|ZREM|EXPIRE|PEXPIRE|PERSIST|RENAME|RENAMENX|INCR|DECR|XADD|XDEL|XTRIM)$/i.test(
        firstWord
      );
    if (isWrite && !confirmed) {
      setPendingWriteCmd(cmd.trim());
      return;
    }
    try {
      const out = await callBackend<string>("redis_raw_command", {
        sessionId,
        commandLine: cmd.trim(),
      });
      setCliOutput(out);
    } catch (err) {
      setCliOutput(String(err));
    }
  };

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        flex: 1,
        minHeight: 0,
        background: "var(--fs-surface)",
      }}
    >
      <ServicePageHeader
        profile={profile}
        icon={<Server size={15} />}
        connected={sessionId !== null}
        connecting={connecting}
        onConnect={() => void connectRedis()}
        onDisconnect={() => void disconnectRedis()}
        onPinIncident={() => {
          const content = selectedKey
            ? [
                `Key: ${selectedKey.key} (${selectedKey.keyType}, TTL=${selectedKey.ttl}s)`,
                selectedKey.stringValue ??
                  JSON.stringify(selectedKey.entries.slice(0, 30), null, 2),
              ].join("\n")
            : [
                `Redis: ${profile.host}:${profile.port} (DB ${dbIndex})`,
                infoMetrics.redis_version
                  ? `version=${infoMetrics.redis_version}`
                  : "",
                infoMetrics.used_memory_human
                  ? `used_memory=${infoMetrics.used_memory_human}`
                  : "",
                infoMetrics.connected_clients
                  ? `connected_clients=${infoMetrics.connected_clients}`
                  : "",
              ]
                .filter(Boolean)
                .join("\n");
          pinIncidentEvidence({
            kind: "redis",
            title: selectedKey
              ? `Redis · ${selectedKey.key}`
              : `Redis · ${profile.name}`,
            sourceLabel: `${profile.host}:${profile.port}`,
            content,
          });
          onStatusMessage(t("inc.pinnedToast"));
        }}
      />

      {error && (
        <div
          style={{
            padding: "8px 14px",
            color: "var(--fs-error)",
            fontSize: 12,
            borderBottom: "1px solid var(--fs-track)",
          }}
        >
          {error}
        </div>
      )}

      {sessionId === null ? (
        <div style={{ padding: 14, color: "var(--fs-muted)", fontSize: 12 }}>
          {t("连接后可选择数据库、浏览键和查看实例状态。")}
        </div>
      ) : (
        <div
          style={{
            flex: 1,
            minHeight: 0,
            overflowY: "auto",
            padding: 14,
            display: "flex",
            flexDirection: "column",
            gap: 12,
          }}
        >
          <div style={{ display: "flex", alignItems: "center", gap: 10 }}>
            <div style={{ width: 320 }}>
              <WorkbenchSegmented
                value={redisPage}
                onChange={setRedisPage}
                options={[
                  { value: "keys", label: t("redis.tabKeys") },
                  { value: "pubsub", label: t("redis.tabPubsub") },
                  { value: "slowlog", label: t("redis.tabSlowlog") },
                ]}
              />
            </div>
            {profile.options?.redisMode &&
              profile.options.redisMode !== "standalone" && (
                <span className="fs-badge fs-badge-info">
                  {profile.options.redisMode.toUpperCase()}
                </span>
              )}
          </div>

          {redisPage === "pubsub" ? (
            <RedisPubSubView
              sessionId={sessionId}
              profileId={profile.id}
              onStatusMessage={onStatusMessage}
            />
          ) : redisPage === "slowlog" ? (
            <RedisSlowlogView
              sessionId={sessionId}
              onStatusMessage={onStatusMessage}
            />
          ) : (
            <>
              <RedisKeyBrowserAndInspector
                tabId={tabId}
                sessionId={sessionId}
                dbIndex={dbIndex}
                showDbInput={showDbInput}
                setShowDbInput={setShowDbInput}
                customDbInput={customDbInput}
                setCustomDbInput={setCustomDbInput}
                infoMetrics={infoMetrics}
                switchRedisDatabase={switchRedisDatabase}
                pattern={pattern}
                setPattern={setPattern}
                patternEncoding={patternEncoding}
                setPatternEncoding={setPatternEncoding}
                nextCursor={nextCursor}
                keys={keys}
                selectedKey={selectedKey}
                scanKeys={scanKeys}
                inspectKey={inspectKey}
                openEditSheet={openEditSheet}
                mutateEntry={mutateRedisEntry}
                editSheetTitle={editSheetTitle}
                onStatusMessage={onStatusMessage}
              />

              <RedisOverviewAndConsole
                sessionId={sessionId}
                dbIndex={dbIndex}
                showOverview={showOverview}
                setShowOverview={setShowOverview}
                infoMetrics={infoMetrics}
                loadInfoOverview={loadInfoOverview}
                showConsole={showConsole}
                setShowConsole={setShowConsole}
                cliInput={cliInput}
                setCliInput={setCliInput}
                cliOutput={cliOutput}
                runCliCommand={runCliCommand}
              />
            </>
          )}
        </div>
      )}

      <RedisModals
        profile={profile}
        sessionId={sessionId}
        dbIndex={dbIndex}
        editSheet={editSheet}
        setEditSheet={setEditSheet}
        editSheetTitle={editSheetTitle}
        reviewEditSheet={reviewEditSheet}
        executeEditSheet={executeEditSheet}
        pendingWriteCmd={pendingWriteCmd}
        setPendingWriteCmd={setPendingWriteCmd}
        runCliCommand={runCliCommand}
      />
    </div>
  );
};
