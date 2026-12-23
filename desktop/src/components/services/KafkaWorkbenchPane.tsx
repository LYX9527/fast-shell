import React, { useEffect, useMemo, useState } from "react";
import { AlertCircle, Info, Layers, Lock } from "lucide-react";
import { callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, PluginStatusItem } from "../../types";
import { formatJsonLossless, WorkbenchSegmented } from "../WorkbenchChrome";
import { KafkaWriteSheetModal } from "./KafkaModals";
import { KafkaDisconnectedSetupCard } from "./KafkaRecordDetailPane";
import { KafkaSidebarBrowser } from "./KafkaSidebarBrowser";
import { KafkaTopicMessagesView } from "./KafkaTopicMessagesView";
import {
  KafkaBrokersDetailView,
  KafkaConsumerGroupDetailView,
  KafkaTopicMetaTabsView,
} from "./KafkaTopicMetaAndGroupView";
import {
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
  profile: ConnectionProfile;
  plugins: PluginStatusItem[];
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
  profile,
  plugins,
  onPluginsChanged,
  onOpenPluginCenter,
  onStatusMessage,
}) => {
  const { t } = useI18n();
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

  const fetchTopicMessages = async () => {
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
      const list = await callBackend<KafkaRecordItem[]>("kafka_fetch_messages", {
        profileId: profile.id,
        topic: selectedTopic,
        partition: fetchPartition ? Number(fetchPartition) : null,
        mode: fetchStart,
        position,
        limit: limitNum,
      });
      setRecords(list);
      setSelectedRecordKey((prev) =>
        prev && list.some((r) => `P${r.partition}/${r.offset}` === prev)
          ? prev
          : list[0]
          ? `P${list[0].partition}/${list[0].offset}`
          : null
      );
    } catch (err) {
      setIssue(String(err));
      setLivePolling(false);
    } finally {
      setFetching(false);
    }
  };

  useEffect(() => {
    if (!connected || !selectedTopic || !livePolling) return;
    const timer = window.setInterval(() => void fetchTopicMessages(), 2500);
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
        (r.headers || "").toLowerCase().includes(q)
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
      pendingSummary:
        kind === "deleteTopic"
          ? `${t("目标主题")}：${targetName}`
          : kind === "deleteGroup"
          ? `${t("目标消费组")}：${targetName}`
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
        const encKey = writeDraft.keyNull
          ? null
          : (() => {
              const r = textToEncodedBytes(writeDraft.key, writeDraft.keyEncoding);
              return r.ok ? r.utf8Lossy : writeDraft.key;
            })();
        const encVal = writeDraft.valueNull
          ? null
          : (() => {
              const r = textToEncodedBytes(writeDraft.value, writeDraft.valueEncoding);
              return r.ok ? r.utf8Lossy : writeDraft.value;
            })();
        await callBackend("kafka_produce_message", {
          profileId: profile.id,
          topic: writeDraft.targetName,
          partition: writeDraft.partition ? Number(writeDraft.partition) : null,
          key: encKey,
          value: encVal,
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
        await callBackend("kafka_delete_group", {
          profileId: profile.id,
          groupId: writeDraft.targetName,
        }).catch(() => {});
        setSelectedGroup("");
        setGroupDetail(null);
        setWriteDraft(null);
        await connectCluster();
      }
    } catch (e) {
      setIssue(String(e));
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
                    <KafkaTopicMessagesView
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
                  ) : (
                    <KafkaTopicMetaTabsView
                      topicPage={topicPage}
                      partitions={partitions}
                      topicConfigs={topicConfigs}
                      records={records}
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
    </div>
  );
};
