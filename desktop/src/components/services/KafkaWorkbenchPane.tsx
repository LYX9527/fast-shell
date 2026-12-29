import React, { useEffect, useMemo, useRef, useState } from "react";
import { AlertCircle, Info, Layers, Lock } from "lucide-react";
import { Backend, callBackend, callBackendWithFallback } from "../../api";
import { useI18n } from "../../i18n";
import type {
  ConnectionProfile,
  EnvTierKind,
  PluginStatusItem,
} from "../../types";
import { formatJsonLossless, WorkbenchSegmented } from "../WorkbenchChrome";
import { pinIncidentEvidence } from "../incident/incidentPinboardStore";
import { resolveProfileEnvTier } from "../workbench/envContextHelpers";
import {
  KafkaAlterConfigsModal,
  KafkaExpandPartitionsModal,
  KafkaResetOffsetsModal,
} from "./KafkaAdminModals";
import { KafkaWriteSheetModal } from "./KafkaModals";
import { KafkaDisconnectedSetupCard } from "./KafkaRecordDetailPane";
import { KafkaSidebarBrowser } from "./KafkaSidebarBrowser";
import { KafkaStreamingSearchBar } from "./KafkaSearchAndReplayBar";
import { KafkaTopicMessagesView } from "./KafkaTopicMessagesView";
import {
  KafkaBrokersDetailView,
  KafkaConsumerGroupDetailView,
  KafkaTopicMetaTabsView,
} from "./KafkaTopicMetaAndGroupView";
import {
  formatKafkaHeadersSearchText,
  type KafkaConsumerGroupItem,
  type KafkaGroupDetail,
  type KafkaHealthInfo,
  type KafkaMsgFilterState,
  type KafkaPartitionInfo,
  type KafkaRecordItem,
  type KafkaSectionKind,
  type KafkaStartMode,
  type KafkaTopicConfigItem,
  type KafkaTopicItem,
  type KafkaTopicPageKind,
  type KafkaWriteDraftState,
  type KafkaWriteKind,
  ServicePageHeader,
  textToEncodedBytes,
} from "./ServicePageHeader";

export interface KafkaWorkbenchPaneProps {
  tabId?: string;
  profile: ConnectionProfile;
  envTier?: EnvTierKind;
  plugins: PluginStatusItem[];
  externalFilter?: {
    value: string;
    fieldHint?: string;
    nonce: number;
  } | null;
  onPluginsChanged?: (next: PluginStatusItem[]) => void;
  onOpenPluginCenter: () => void;
  onStatusMessage: (msg: string) => void;
}

function defaultLocalDateTimeInput(minutesAgo = 15): string {
  const d = new Date(Date.now() - minutesAgo * 60 * 1000);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(
    d.getHours()
  )}:${pad(d.getMinutes())}`;
}

export const KafkaWorkbenchPane: React.FC<KafkaWorkbenchPaneProps> = ({
  tabId,
  profile,
  envTier,
  plugins,
  externalFilter,
  onPluginsChanged,
  onOpenPluginCenter,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const isProd = (envTier || resolveProfileEnvTier(profile)) === "prod";
  const kafkaReady = Boolean(plugins.find((p) => p.id === "kafka")?.installed);
  const [connected, setConnected] = useState(false);
  const [connecting, setConnecting] = useState(false);
  const [installing, setInstalling] = useState(false);
  const [issue, setIssue] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const [section, setSection] = useState<KafkaSectionKind>("topics");
  const [browseFilter, setBrowseFilter] = useState("");
  const [topicPage, setTopicPage] = useState<KafkaTopicPageKind>("messages");

  const [health, setHealth] = useState<KafkaHealthInfo | null>(null);
  const [selectedBrokerId, setSelectedBrokerId] = useState<string>("");

  const [topics, setTopics] = useState<KafkaTopicItem[]>([]);
  const [selectedTopic, setSelectedTopic] = useState<string>("");
  const [partitions, setPartitions] = useState<KafkaPartitionInfo[]>([]);
  const [topicConfigs, setTopicConfigs] = useState<KafkaTopicConfigItem[]>([]);

  const [fetchPartition, setFetchPartition] = useState("");
  const [fetchStart, setFetchStart] = useState<KafkaStartMode>("earliest");
  const [fetchOffset, setFetchOffset] = useState("0");
  const [fetchTimestampInput, setFetchTimestampInput] = useState(() =>
    defaultLocalDateTimeInput(15)
  );
  const [fetchMax, setFetchMax] = useState("100");
  const [fetching, setFetching] = useState(false);
  const [livePolling, setLivePolling] = useState(false);
  const [records, setRecords] = useState<KafkaRecordItem[]>([]);
  const [recordFilter, setRecordFilter] = useState("");
  const [selectedRecordKey, setSelectedRecordKey] = useState<string | null>(null);
  const receiveCursorsRef = useRef<Record<string, number>>({});

  const [showMsgFilterPopover, setShowMsgFilterPopover] = useState(false);
  const [msgFilter, setMsgFilter] = useState<KafkaMsgFilterState>({
    enabled: false,
    mode: "contains",
    key: "",
    value: "",
  });

  const [groups, setGroups] = useState<KafkaConsumerGroupItem[]>([]);
  const [selectedGroup, setSelectedGroup] = useState<string>("");
  const [groupDetail, setGroupDetail] = useState<KafkaGroupDetail | null>(null);
  const [writeDraft, setWriteDraft] = useState<KafkaWriteDraftState | null>(null);
  const [showExpandPartitions, setShowExpandPartitions] = useState(false);
  const [showAlterConfigs, setShowAlterConfigs] = useState(false);
  const [showResetOffsets, setShowResetOffsets] = useState(false);

  const reloadActiveTopicDescribe = async () => {
    if (!connected || !selectedTopic) return;
    try {
      const [p, rawCfg] = await callBackend<[KafkaPartitionInfo[], unknown[]]>(
        "kafka_describe_topic",
        {
          profileId: profile.id,
          topic: selectedTopic,
        }
      );
      setPartitions(p);
      if (Array.isArray(rawCfg) && rawCfg.length > 0) {
        setTopicConfigs(
          rawCfg.map((item) => {
            if (Array.isArray(item)) {
              return {
                name: String(item[0] ?? ""),
                value: String(item[1] ?? ""),
                source: String(item[2] ?? "DEFAULT_CONFIG"),
                sensitive: Boolean(item[3]),
              };
            }
            const obj = item as Record<string, unknown>;
            return {
              name: String(obj.name ?? obj.key ?? ""),
              value: String(obj.value ?? ""),
              source: String(obj.source ?? "DEFAULT_CONFIG"),
              sensitive: Boolean(obj.sensitive),
            };
          })
        );
      }
    } catch {
      // ignore
    }
  };

  const connectCluster = async () => {
    if (!kafkaReady) return;
    setConnecting(true);
    setIssue(null);
    setNotice(null);
    try {
      const [h, tp, gr] = await Promise.all([
        callBackend<KafkaHealthInfo | null>("kafka_health", { profileId: profile.id }),
        callBackend<KafkaTopicItem[]>("kafka_list_topics", { profileId: profile.id }),
        callBackend<KafkaConsumerGroupItem[]>("kafka_list_groups", {
          profileId: profile.id,
        }).catch(() => []),
      ]);
      setHealth(h);
      setTopics(tp);
      setGroups(gr);
      setConnected(true);
      if (!selectedTopic && tp.length > 0) setSelectedTopic(tp[0].name);
    } catch (err) {
      setIssue(String(err));
      onStatusMessage(String(err));
    } finally {
      setConnecting(false);
    }
  };

  useEffect(() => {
    setLivePolling(false);
    if (!connected || !selectedTopic) return;
    void callBackend<[KafkaPartitionInfo[], unknown[]]>("kafka_describe_topic", {
      profileId: profile.id,
      topic: selectedTopic,
    })
      .then(([p, rawCfg]) => {
        setPartitions(p);
        if (Array.isArray(rawCfg) && rawCfg.length > 0) {
          setTopicConfigs(
            rawCfg.map((item) => {
              if (Array.isArray(item)) {
                return {
                  name: String(item[0] ?? ""),
                  value: String(item[1] ?? ""),
                  source: String(item[2] ?? "DEFAULT_CONFIG"),
                  sensitive: Boolean(item[3]),
                };
              }
              const obj = item as Record<string, unknown>;
              return {
                name: String(obj.name ?? obj.key ?? ""),
                value: String(obj.value ?? ""),
                source: String(obj.source ?? "DEFAULT_CONFIG"),
                sensitive: Boolean(obj.sensitive),
              };
            })
          );
        } else {
          setTopicConfigs([
            { name: "cleanup.policy", value: "delete", source: "DEFAULT_CONFIG" },
            { name: "retention.ms", value: "604800000", source: "DEFAULT_CONFIG" },
            { name: "compression.type", value: "producer", source: "DEFAULT_CONFIG" },
          ]);
        }
      })
      .catch(() => {});
  }, [selectedTopic, connected, profile.id]);

  useEffect(() => {
    receiveCursorsRef.current = {};
  }, [selectedTopic, fetchPartition, fetchStart, fetchOffset, fetchTimestampInput]);

  useEffect(() => {
    if (!externalFilter) return;
    setSection("topics");
    setTopicPage("messages");
    setRecordFilter(externalFilter.value);
    if (connected && selectedTopic && records.length === 0 && !fetching) {
      void fetchTopicMessages(false);
    }
  }, [externalFilter?.nonce]);

  const fetchTopicMessages = async (incremental = false) => {
    if (!selectedTopic) return;
    setIssue(null);
    setFetching(true);
    try {
      const limitNum = Math.min(500, Math.max(1, Number(fetchMax) || 100));
      let position = "";
      if (fetchStart === "offset") {
        position = fetchOffset.trim() || "0";
      } else if (fetchStart === "time") {
        const parsedMs = /^\d+$/.test(fetchTimestampInput.trim())
          ? Number(fetchTimestampInput.trim())
          : Date.parse(fetchTimestampInput);
        if (!Number.isFinite(parsedMs) || parsedMs < 0) {
          throw new Error(t("请输入有效的起始日期时间或毫秒时间戳。"));
        }
        position = String(Math.floor(parsedMs));
      }

      if (!incremental) {
        receiveCursorsRef.current = {};
      }
      const activeCursors =
        incremental && Object.keys(receiveCursorsRef.current).length > 0
          ? receiveCursorsRef.current
          : undefined;

      const rawRes = await callBackendWithFallback<
        | KafkaRecordItem[]
        | {
            records?: KafkaRecordItem[];
            cursors?: Record<string, number>;
            nextCursors?: Record<string, number>;
          }
      >("kafka_receive", "kafka_fetch_messages", {
        profile,
        profileId: profile.id,
        topic: selectedTopic,
        partition: fetchPartition ? Number(fetchPartition) : null,
        mode: fetchStart,
        position,
        limit: limitNum,
        cursors: activeCursors ?? null,
      });

      const list = Array.isArray(rawRes) ? rawRes : rawRes.records || [];
      const returnedCursors = !Array.isArray(rawRes)
        ? rawRes.cursors ?? rawRes.nextCursors
        : undefined;
      if (returnedCursors) {
        receiveCursorsRef.current = {
          ...receiveCursorsRef.current,
          ...returnedCursors,
        };
      } else {
        for (const rec of list) {
          const pKey = String(rec.partition);
          const nextOff = rec.offset + 1;
          if (
            receiveCursorsRef.current[pKey] === undefined ||
            nextOff > receiveCursorsRef.current[pKey]
          ) {
            receiveCursorsRef.current[pKey] = nextOff;
          }
        }
      }

      setRecords((prev) => {
        const combined = incremental ? [...prev, ...list] : list;
        const seen = new Set<string>();
        const deduped: KafkaRecordItem[] = [];
        for (const r of combined) {
          const k = `P${r.partition}/${r.offset}`;
          if (!seen.has(k)) {
            seen.add(k);
            deduped.push(r);
          }
        }
        const capped =
          deduped.length > limitNum ? deduped.slice(-limitNum) : deduped;
        setSelectedRecordKey((prevKey) =>
          prevKey && capped.some((r) => `P${r.partition}/${r.offset}` === prevKey)
            ? prevKey
            : capped[0]
            ? `P${capped[0].partition}/${capped[0].offset}`
            : null
        );
        return capped;
      });
    } catch (err) {
      setIssue(String(err));
      setLivePolling(false);
    } finally {
      setFetching(false);
    }
  };

  useEffect(() => {
    if (!connected || !selectedTopic || !livePolling) return;
    const timer = window.setInterval(() => void fetchTopicMessages(true), 2500);
    return () => window.clearInterval(timer);
  }, [
    connected,
    selectedTopic,
    livePolling,
    fetchPartition,
    fetchStart,
    fetchOffset,
    fetchTimestampInput,
    fetchMax,
  ]);

  const isInternalTopic = useMemo(
    () => Boolean(topics.find((tp) => tp.name === selectedTopic)?.internal),
    [topics, selectedTopic]
  );

  const msgFilterActive =
    msgFilter.enabled && (msgFilter.key.length > 0 || msgFilter.value.length > 0);

  const filteredRecords = useMemo(() => {
    const matchStr = (text: string, pat: string) => {
      if (!pat) return true;
      if (msgFilter.mode === "equals") return text === pat;
      if (msgFilter.mode === "startsWith") return text.startsWith(pat);
      if (msgFilter.mode === "endsWith") return text.endsWith(pat);
      return text.includes(pat);
    };
    const q = recordFilter.trim().toLowerCase();
    return records.filter((r) => {
      if (msgFilterActive) {
        if (msgFilter.key && !matchStr(r.key || "", msgFilter.key)) return false;
        if (msgFilter.value && !matchStr(r.value || "", msgFilter.value))
          return false;
      }
      if (!q) return true;
      return (
        String(r.offset).includes(q) ||
        String(r.partition).includes(q) ||
        (r.key || "").toLowerCase().includes(q) ||
        (r.value || "").toLowerCase().includes(q) ||
        (r.decodedJson || "").toLowerCase().includes(q) ||
        formatKafkaHeadersSearchText(r.headers).toLowerCase().includes(q)
      );
    });
  }, [records, recordFilter, msgFilter, msgFilterActive]);

  const inspectedRecord = useMemo(
    () =>
      records.find((r) => `P${r.partition}/${r.offset}` === selectedRecordKey) ||
      null,
    [records, selectedRecordKey]
  );

  const openWriteSheet = (kind: KafkaWriteKind) => {
    const targetName = kind === "deleteGroup" ? selectedGroup : selectedTopic;
    setWriteDraft({
      kind,
      targetName,
      name: "",
      partitions: "3",
      replicas: "1",
      partition: "",
      keyNull: true,
      key: "",
      keyEncoding: "UTF-8",
      valueNull: false,
      value: '{\n  "event": "ping"\n}',
      valueEncoding: "JSON",
      headers: [],
      pendingSummary:
        kind === "deleteTopic"
          ? `${isProd ? `[PROD] ${t("env.prodWriteConfirmTitle")}\n` : ""}${t(
              "目标主题"
            )}：${targetName}`
          : kind === "deleteGroup"
          ? `${isProd ? `[PROD] ${t("env.prodWriteConfirmTitle")}\n` : ""}${t(
              "目标消费组"
            )}：${targetName}`
          : null,
      validation: null,
    });
  };

  const prepareWriteDraft = () => {
    if (!writeDraft) return;
    if (writeDraft.kind === "create") {
      const nm = writeDraft.name.trim();
      if (
        !nm ||
        nm.length > 249 ||
        nm === "." ||
        nm === ".." ||
        !/^[A-Za-z0-9._-]+$/.test(nm)
      ) {
        setWriteDraft({
          ...writeDraft,
          validation: t(
            "请输入 1–249 个 ASCII 字母、数字、点、短横线或下划线。名称不能为 . 或 ..。"
          ),
        });
        return;
      }
      const pCount = Number(writeDraft.partitions);
      const rCount = Number(writeDraft.replicas);
      if (
        !Number.isInteger(pCount) ||
        pCount < 1 ||
        !Number.isInteger(rCount) ||
        rCount < 1
      ) {
        setWriteDraft({
          ...writeDraft,
          validation: t("分区数和副本因子必须是有效的正整数。"),
        });
        return;
      }
      setWriteDraft({
        ...writeDraft,
        validation: null,
        pendingSummary: `${pCount} ${t("个分区")}，${t("副本因子")} ${rCount}；${t(
          "目标主题"
        )}：${nm}`,
      });
    } else if (writeDraft.kind === "publish") {
      let keyByteLen = 0;
      if (!writeDraft.keyNull) {
        if (writeDraft.keyEncoding === "JSON") {
          const chk = formatJsonLossless(writeDraft.key);
          if (!chk.ok) {
            setWriteDraft({
              ...writeDraft,
              validation: `${t("键")} ${t("JSON 格式错误")}：${chk.error}`,
            });
            return;
          }
        }
        const enc = textToEncodedBytes(writeDraft.key, writeDraft.keyEncoding);
        if (!enc.ok) {
          setWriteDraft({ ...writeDraft, validation: `${t("键")}：${enc.error}` });
          return;
        }
        keyByteLen = enc.bytes.length;
      }

      let valByteLen = 0;
      if (!writeDraft.valueNull) {
        if (writeDraft.valueEncoding === "JSON") {
          const chk = formatJsonLossless(writeDraft.value);
          if (!chk.ok) {
            setWriteDraft({
              ...writeDraft,
              validation: `${t("值")} ${t("JSON 格式错误")}：${chk.error}`,
            });
            return;
          }
        }
        const enc = textToEncodedBytes(writeDraft.value, writeDraft.valueEncoding);
        if (!enc.ok) {
          setWriteDraft({ ...writeDraft, validation: `${t("值")}：${enc.error}` });
          return;
        }
        valByteLen = enc.bytes.length;
      }

      const partDesc = writeDraft.partition
        ? `${t("分区")} ${writeDraft.partition}`
        : t("由生产者选择分区");
      const kDesc = writeDraft.keyNull
        ? "null"
        : `${keyByteLen} ${t("字节")} (${writeDraft.keyEncoding})`;
      const vDesc = writeDraft.valueNull
        ? "null"
        : `${valByteLen} ${t("字节")} (${writeDraft.valueEncoding})`;
      setWriteDraft({
        ...writeDraft,
        validation: null,
        pendingSummary: `${partDesc}，${t("键")} ${kDesc}，${t(
          "值"
        )} ${vDesc}；${t("目标主题")}：${writeDraft.targetName}`,
      });
    }
  };

  const executeWriteDraft = async () => {
    if (!writeDraft) return;
    try {
      if (writeDraft.kind === "create") {
        await callBackend("kafka_create_topic", {
          profileId: profile.id,
          topic: writeDraft.name.trim(),
          partitions: Number(writeDraft.partitions) || 1,
          replicationFactor: Number(writeDraft.replicas) || 1,
        });
        setNotice(`${t("已创建主题")} ${writeDraft.name.trim()}`);
        setWriteDraft(null);
        await connectCluster();
      } else if (writeDraft.kind === "publish") {
        // FIX: Preserve lossless Base64 / Hex binary bytes without utf8Lossy corruption!
        const keyEncoded = writeDraft.keyNull
          ? null
          : textToEncodedBytes(writeDraft.key, writeDraft.keyEncoding);
        const valEncoded = writeDraft.valueNull
          ? null
          : textToEncodedBytes(writeDraft.value, writeDraft.valueEncoding);
        const isKeyBinary =
          writeDraft.keyEncoding === "Base64" ||
          writeDraft.keyEncoding === "Hex";
        const isValBinary =
          writeDraft.valueEncoding === "Base64" ||
          writeDraft.valueEncoding === "Hex";
        const customHeaders = (writeDraft.headers || [])
          .filter((h) => h.key.trim().length > 0)
          .map((h) => ({
            key: h.key.trim(),
            value: h.value,
            encoding: h.encoding || "utf8",
          }));
        await callBackend("kafka_produce_message", {
          profileId: profile.id,
          topic: writeDraft.targetName,
          partition: writeDraft.partition ? Number(writeDraft.partition) : null,
          key:
            keyEncoded && keyEncoded.ok
              ? isKeyBinary
                ? null
                : writeDraft.key
              : null,
          keyBase64:
            keyEncoded && keyEncoded.ok && isKeyBinary
              ? keyEncoded.base64
              : null,
          keyEncoding: writeDraft.keyEncoding.toLowerCase(),
          value:
            valEncoded && valEncoded.ok
              ? isValBinary
                ? null
                : writeDraft.value
              : null,
          valueBase64:
            valEncoded && valEncoded.ok && isValBinary
              ? valEncoded.base64
              : null,
          valueEncoding: writeDraft.valueEncoding.toLowerCase(),
          headers: customHeaders.length > 0 ? customHeaders : undefined,
        });
        setNotice(`${t("已发布消息到")} ${writeDraft.targetName}`);
        setWriteDraft(null);
        await fetchTopicMessages();
      } else if (writeDraft.kind === "deleteTopic") {
        await callBackend("kafka_delete_topic", {
          profileId: profile.id,
          topic: writeDraft.targetName,
        });
        setSelectedTopic("");
        setWriteDraft(null);
        await connectCluster();
      } else if (writeDraft.kind === "deleteGroup") {
        const deletedGroup = writeDraft.targetName;
        await Backend.kafkaDeleteGroup(profile, deletedGroup);
        setSelectedGroup("");
        setGroupDetail(null);
        setWriteDraft(null);
        await connectCluster();
        setNotice(t("kafka.groupDeleted", deletedGroup));
      }
    } catch (e) {
      const errMsg = String(e);
      setIssue(errMsg);
      onStatusMessage(errMsg);
      setWriteDraft(null);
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
        fontSize: 11.5,
      }}
      onClick={() => setShowMsgFilterPopover(false)}
    >
      <ServicePageHeader
        profile={profile}
        icon={<Layers size={15} />}
        connected={connected}
        connecting={connecting}
        canConnect={kafkaReady && !installing}
        onConnect={() => void connectCluster()}
        onDisconnect={() => {
          setLivePolling(false);
          setConnected(false);
          setHealth(null);
          setTopics([]);
          setRecords([]);
        }}
        onPinIncident={() => {
          const content = inspectedRecord
            ? [
                `Topic: ${selectedTopic} [P${inspectedRecord.partition} @ ${inspectedRecord.offset}]`,
                inspectedRecord.key != null ? `Key: ${inspectedRecord.key}` : "",
                inspectedRecord.decodedJson || inspectedRecord.value || "(null)",
              ]
                .filter(Boolean)
                .join("\n")
            : [
                `Cluster: ${health?.clusterId || profile.name}`,
                `Brokers: ${
                  health?.brokers.map((b) => `${b.host}:${b.port}`).join(", ") ||
                  `${profile.host}:${profile.port}`
                }`,
                selectedTopic ? `Active Topic: ${selectedTopic} (${records.length} msgs)` : "",
              ]
                .filter(Boolean)
                .join("\n");
          pinIncidentEvidence({
            kind: "kafka",
            title: selectedTopic
              ? `Kafka · ${selectedTopic}`
              : `Kafka · ${profile.name}`,
            sourceLabel: profile.name,
            content,
          });
          onStatusMessage(t("inc.pinnedToast"));
        }}
      />

      {(issue || notice) && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "7px 12px",
            background: "var(--fs-listing)",
            borderBottom: "1px solid var(--fs-track)",
            color: issue ? "var(--fs-error)" : "var(--fs-accent)",
          }}
        >
          {issue ? <AlertCircle size={13} /> : <Info size={13} />}
          <span>{issue || notice}</span>
        </div>
      )}

      {!connected ? (
        <KafkaDisconnectedSetupCard
          kafkaReady={kafkaReady}
          installing={installing}
          setInstalling={setInstalling}
          setIssue={setIssue}
          onPluginsChanged={onPluginsChanged}
          onOpenPluginCenter={onOpenPluginCenter}
        />
      ) : (
        <div
          style={{
            display: "grid",
            gridTemplateColumns: "248px 1fr",
            flex: 1,
            minHeight: 0,
          }}
        >
          <KafkaSidebarBrowser
            profile={profile}
            section={section}
            setSection={setSection}
            browseFilter={browseFilter}
            setBrowseFilter={setBrowseFilter}
            health={health}
            selectedBrokerId={selectedBrokerId}
            setSelectedBrokerId={setSelectedBrokerId}
            topics={topics}
            selectedTopic={selectedTopic}
            setSelectedTopic={setSelectedTopic}
            isInternalTopic={isInternalTopic}
            groups={groups}
            selectedGroup={selectedGroup}
            setSelectedGroup={setSelectedGroup}
            setGroupDetail={setGroupDetail}
            setIssue={setIssue}
            connectCluster={connectCluster}
            openWriteSheet={openWriteSheet}
          />

          <div
            style={{
              display: "flex",
              flexDirection: "column",
              minHeight: 0,
              overflow: "auto",
              padding: 12,
              gap: 10,
            }}
          >
            {section === "brokers" && health && (
              <KafkaBrokersDetailView
                profile={profile}
                health={health}
                selectedBrokerId={selectedBrokerId}
              />
            )}

            {section === "topics" &&
              (selectedTopic ? (
                <>
                  <div
                    style={{
                      display: "flex",
                      alignItems: "center",
                      justifyContent: "space-between",
                      gap: 8,
                    }}
                  >
                    <strong className="fs-mono" style={{ fontSize: 13 }}>
                      {selectedTopic}
                    </strong>
                    {isInternalTopic ? (
                      <span
                        style={{
                          display: "inline-flex",
                          alignItems: "center",
                          gap: 4,
                          color: "var(--fs-muted)",
                        }}
                      >
                        <Lock size={12} /> {t("内部主题")}
                      </span>
                    ) : (
                      <button
                        className="fs-btn compact"
                        onClick={() => openWriteSheet("publish")}
                      >
                        {t("发布消息…")}
                      </button>
                    )}
                  </div>

                  <WorkbenchSegmented
                    value={topicPage}
                    onChange={setTopicPage}
                    items={[
                      { value: "messages", label: t("消息") },
                      { value: "partitions", label: t("分区") },
                      { value: "configs", label: t("配置") },
                      { value: "plot", label: t("分布") },
                    ]}
                  />

                  {topicPage === "messages" ? (
                    <>
                      <KafkaStreamingSearchBar
                        profileId={profile.id}
                        topic={selectedTopic}
                        onSearchResults={(found) => setRecords(found)}
                        onAttachSchemaText={async (
                          schemaKind,
                          schemaText,
                          protobufMessageType
                        ) => {
                          const normKind =
                            schemaKind === "avsc" ? "avro" : schemaKind;
                          let firstErr: string | null = null;
                          let decodedCount = 0;
                          const next = await Promise.all(
                            records.map(async (rec) => {
                              try {
                                const decoded =
                                  await Backend.kafkaDecodePayload({
                                    profileId: profile.id,
                                    params: {
                                      localSchemaKind: normKind,
                                      localSchemaText: schemaText,
                                      ...(protobufMessageType
                                        ? { protobufMessageType }
                                        : {}),
                                      valueBase64: rec.valueBase64 || null,
                                      value: rec.value || "",
                                    },
                                  });
                                decodedCount += 1;
                                return { ...rec, decodedJson: decoded };
                              } catch (err) {
                                if (!firstErr) firstErr = String(err);
                                return rec;
                              }
                            })
                          );
                          setRecords(next);
                          if (records.length > 0 && decodedCount === 0 && firstErr) {
                            onStatusMessage(firstErr);
                          }
                        }}
                        onStatusMessage={onStatusMessage}
                      />
                      <KafkaTopicMessagesView
                        tabId={tabId}
                        profileId={profile.id}
                        topic={selectedTopic}
                        allTopics={topics.map((tp) => tp.name)}
                        partitions={partitions}
                      fetchPartition={fetchPartition}
                      setFetchPartition={setFetchPartition}
                      fetchStart={fetchStart}
                      setFetchStart={setFetchStart}
                      fetchOffset={fetchOffset}
                      setFetchOffset={setFetchOffset}
                      fetchTimestampInput={fetchTimestampInput}
                      setFetchTimestampInput={setFetchTimestampInput}
                      fetchMax={fetchMax}
                      setFetchMax={setFetchMax}
                      fetching={fetching}
                      livePolling={livePolling}
                      setLivePolling={setLivePolling}
                      fetchTopicMessages={fetchTopicMessages}
                      showMsgFilterPopover={showMsgFilterPopover}
                      setShowMsgFilterPopover={setShowMsgFilterPopover}
                      msgFilter={msgFilter}
                      setMsgFilter={setMsgFilter}
                      msgFilterActive={msgFilterActive}
                      records={records}
                      filteredRecords={filteredRecords}
                      recordFilter={recordFilter}
                      setRecordFilter={setRecordFilter}
                      selectedRecordKey={selectedRecordKey}
                      setSelectedRecordKey={setSelectedRecordKey}
                      inspectedRecord={inspectedRecord}
                      onStatusMessage={onStatusMessage}
                    />
                    </>
                  ) : (
                    <KafkaTopicMetaTabsView
                      topicPage={topicPage}
                      partitions={partitions}
                      topicConfigs={topicConfigs}
                      records={records}
                      isInternalTopic={isInternalTopic}
                      onOpenExpandPartitions={() =>
                        setShowExpandPartitions(true)
                      }
                      onOpenAlterConfigs={() => setShowAlterConfigs(true)}
                    />
                  )}
                </>
              ) : (
                <div style={{ color: "var(--fs-muted)" }}>
                  {t("选择主题后，可读取消息并查看分区和配置。")}
                </div>
              ))}

            {section === "groups" && (
              <KafkaConsumerGroupDetailView
                groups={groups}
                selectedGroup={selectedGroup}
                groupDetail={groupDetail}
                onOpenResetOffsets={() => setShowResetOffsets(true)}
              />
            )}
          </div>
        </div>
      )}

      {writeDraft && (
        <KafkaWriteSheetModal
          profile={profile}
          health={health}
          partitions={partitions}
          writeDraft={writeDraft}
          setWriteDraft={setWriteDraft}
          prepareWriteDraft={prepareWriteDraft}
          executeWriteDraft={executeWriteDraft}
        />
      )}

      <KafkaExpandPartitionsModal
        open={showExpandPartitions && Boolean(selectedTopic)}
        profile={profile}
        topic={selectedTopic}
        currentCount={partitions.length}
        isProd={isProd}
        onClose={() => setShowExpandPartitions(false)}
        onCompleted={reloadActiveTopicDescribe}
        onStatusMessage={onStatusMessage}
      />

      <KafkaAlterConfigsModal
        open={showAlterConfigs && Boolean(selectedTopic)}
        profile={profile}
        topic={selectedTopic}
        existingConfigs={topicConfigs}
        isProd={isProd}
        onClose={() => setShowAlterConfigs(false)}
        onCompleted={reloadActiveTopicDescribe}
        onStatusMessage={onStatusMessage}
      />

      <KafkaResetOffsetsModal
        open={showResetOffsets && Boolean(selectedGroup)}
        profile={profile}
        groupId={selectedGroup}
        groupDetail={groupDetail}
        topics={topics}
        isProd={isProd}
        onClose={() => setShowResetOffsets(false)}
        onCompleted={async () => {
          if (!selectedGroup) return;
          const detail = await callBackend<KafkaGroupDetail>(
            "kafka_describe_group",
            {
              profileId: profile.id,
              groupId: selectedGroup,
            }
          ).catch(() => null);
          if (detail) setGroupDetail(detail);
        }}
        onStatusMessage={onStatusMessage}
      />
    </div>
  );
};
