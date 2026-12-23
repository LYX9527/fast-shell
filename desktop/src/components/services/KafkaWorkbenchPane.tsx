import React, { useEffect, useMemo, useState } from "react";
import { AlertCircle, CheckCircle2, Info, Layers, Lock } from "lucide-react";
import { Backend, callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile, PluginStatusItem } from "../../types";
import { WorkbenchSegmented } from "../WorkbenchChrome";
import { KafkaWriteSheetModal } from "./KafkaModals";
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
  type KafkaTopicConfigItem,
  type KafkaTopicItem,
  type KafkaTopicPageKind,
  type KafkaWriteDraftState,
  type KafkaWriteKind,
  ServicePageHeader,
} from "./ServicePageHeader";

export interface KafkaWorkbenchPaneProps {
  profile: ConnectionProfile;
  plugins: PluginStatusItem[];
  onPluginsChanged?: (next: PluginStatusItem[]) => void;
  onOpenPluginCenter: () => void;
  onStatusMessage: (msg: string) => void;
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

  // Message fetch controls (`KafkaWorkbench.swift:320-421`)
  const [fetchPartition, setFetchPartition] = useState("");
  const [fetchStart, setFetchStart] = useState<
    "earliest" | "latest" | "offset"
  >("earliest");
  const [fetchOffset, setFetchOffset] = useState("0");
  const [fetchMax, setFetchMax] = useState("100");
  const [fetching, setFetching] = useState(false);
  const [records, setRecords] = useState<KafkaRecordItem[]>([]);
  const [recordFilter, setRecordFilter] = useState("");
  const [selectedRecordKey, setSelectedRecordKey] = useState<string | null>(
    null
  );

  // `筛选消息` Popover (`280px`, `KafkaWorkbench.swift:402-421`)
  const [showMsgFilterPopover, setShowMsgFilterPopover] = useState(false);
  const [msgFilter, setMsgFilter] = useState<KafkaMsgFilterState>({
    enabled: false,
    mode: "contains",
    key: "",
    value: "",
  });

  // Consumer groups
  const [groups, setGroups] = useState<KafkaConsumerGroupItem[]>([]);
  const [selectedGroup, setSelectedGroup] = useState<string>("");
  const [groupDetail, setGroupDetail] = useState<KafkaGroupDetail | null>(null);

  // `KafkaWriteSheet` (`460px` 2-step modal, `KafkaWriteSheet.swift:16-181`)
  const [writeDraft, setWriteDraft] = useState<KafkaWriteDraftState | null>(
    null
  );

  const connectCluster = async () => {
    if (!kafkaReady) return;
    setConnecting(true);
    setIssue(null);
    setNotice(null);
    try {
      const [h, tp, gr] = await Promise.all([
        callBackend<KafkaHealthInfo | null>("kafka_health", {
          profileId: profile.id,
        }),
        callBackend<KafkaTopicItem[]>("kafka_list_topics", {
          profileId: profile.id,
        }),
        callBackend<KafkaConsumerGroupItem[]>("kafka_list_groups", {
          profileId: profile.id,
        }).catch(() => []),
      ]);
      setHealth(h);
      setTopics(tp);
      setGroups(gr);
      setConnected(true);
      if (!selectedTopic && tp.length > 0) {
        setSelectedTopic(tp[0].name);
      }
    } catch (err) {
      setIssue(String(err));
      onStatusMessage(String(err));
    } finally {
      setConnecting(false);
    }
  };

  useEffect(() => {
    if (!connected || !selectedTopic) return;
    void callBackend<[KafkaPartitionInfo[], unknown[]]>("kafka_describe_topic", {
      profileId: profile.id,
      topic: selectedTopic,
    })
      .then(([p, rawCfg]) => {
        setPartitions(p);
        if (Array.isArray(rawCfg) && rawCfg.length > 0) {
          const parsed = rawCfg.map((item) => {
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
              name: String(obj.name ?? ""),
              value: String(obj.value ?? ""),
              source: String(obj.source ?? "DEFAULT_CONFIG"),
              sensitive: Boolean(obj.sensitive),
            };
          });
          setTopicConfigs(parsed);
        } else {
          setTopicConfigs([
            {
              name: "cleanup.policy",
              value: "delete",
              source: "DEFAULT_CONFIG",
            },
            {
              name: "retention.ms",
              value: "604800000",
              source: "DEFAULT_CONFIG",
            },
            {
              name: "compression.type",
              value: "producer",
              source: "DEFAULT_CONFIG",
            },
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
      const list = await callBackend<KafkaRecordItem[]>("kafka_fetch_messages", {
        profileId: profile.id,
        topic: selectedTopic,
        partition: fetchPartition ? Number(fetchPartition) : null,
        mode: fetchStart,
        position: fetchStart === "offset" ? fetchOffset.trim() : "",
        limit: limitNum,
      });
      setRecords(list);
      if (list[0]) {
        setSelectedRecordKey(`P${list[0].partition}/${list[0].offset}`);
      }
    } catch (err) {
      setIssue(String(err));
    } finally {
      setFetching(false);
    }
  };

  const isInternalTopic = useMemo(
    () => Boolean(topics.find((tp) => tp.name === selectedTopic)?.internal),
    [topics, selectedTopic]
  );

  const msgFilterActive =
    msgFilter.enabled &&
    (msgFilter.key.length > 0 || msgFilter.value.length > 0);

  const filteredRecords = useMemo(() => {
    const matchStr = (text: string, pat: string) => {
      if (!pat) return true;
      switch (msgFilter.mode) {
        case "contains":
          return text.includes(pat);
        case "equals":
          return text === pat;
        case "startsWith":
          return text.startsWith(pat);
        case "endsWith":
          return text.endsWith(pat);
      }
    };
    const q = recordFilter.trim().toLowerCase();
    return records.filter((r) => {
      if (msgFilterActive) {
        if (msgFilter.key && !matchStr(r.key || "", msgFilter.key))
          return false;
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
    const targetName =
      kind === "deleteGroup" ? selectedGroup : selectedTopic;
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
      valueEncoding: "UTF-8",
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
      const partDesc = writeDraft.partition
        ? `${t("分区")} ${writeDraft.partition}`
        : t("由生产者选择分区");
      const kDesc = writeDraft.keyNull
        ? "null"
        : `${new TextEncoder().encode(writeDraft.key).length} ${t("字节")}`;
      const vDesc = writeDraft.valueNull
        ? "null"
        : `${new TextEncoder().encode(writeDraft.value).length} ${t("字节")}`;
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
        await callBackend("kafka_produce_message", {
          profileId: profile.id,
          topic: writeDraft.targetName,
          partition: writeDraft.partition ? Number(writeDraft.partition) : null,
          key: writeDraft.keyNull ? null : writeDraft.key,
          value: writeDraft.valueNull ? null : writeDraft.value,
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
          setConnected(false);
          setHealth(null);
          setTopics([]);
          setRecords([]);
        }}
      />

      {issue && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "7px 12px",
            background: "var(--fs-listing)",
            borderBottom: "1px solid var(--fs-track)",
            color: "var(--fs-error)",
          }}
        >
          <AlertCircle size={13} />
          <span>{issue}</span>
        </div>
      )}
      {!issue && notice && (
        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            padding: "7px 12px",
            background: "var(--fs-listing)",
            borderBottom: "1px solid var(--fs-track)",
            color: "var(--fs-accent)",
          }}
        >
          <Info size={13} />
          <span>{notice}</span>
        </div>
      )}

      {!connected ? (
        /* 1:1 `KafkaWorkbench.swift` offline view (lines 82-112) */
        <div
          style={{
            padding: 14,
            maxWidth: 600,
            display: "flex",
            flexDirection: "column",
            gap: 9,
          }}
        >
          <div style={{ fontSize: 13, fontWeight: 600 }}>
            {t("Kafka 工作台")}
          </div>
          <div style={{ fontSize: 11.5, color: "var(--fs-muted)" }}>
            {t(
              "连接后可浏览节点、主题和消费组。消息读取不加入消费组，也不会提交偏移量。"
            )}
          </div>
          {installing ? (
            <>
              <div style={{ color: "var(--fs-accent)", fontSize: 12 }}>
                {t("正在安装插件…")}
              </div>
              <div className="fs-activity-line" />
            </>
          ) : kafkaReady ? (
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 6,
                color: "var(--fs-good)",
                fontSize: 12,
              }}
            >
              <CheckCircle2 size={13} />
              <span>{t("wb.plugin.ready")}</span>
            </div>
          ) : (
            <div style={{ color: "var(--fs-warning)", fontSize: 12 }}>
              {t("未安装 Kafka 插件，安装后即可连接。")}
            </div>
          )}
          <div style={{ display: "flex", gap: 8 }}>
            {!kafkaReady && !installing && (
              <button
                className="fs-btn fs-btn-primary compact"
                onClick={async () => {
                  setInstalling(true);
                  try {
                    await Backend.downloadPlugin("kafka");
                    const list = await Backend.listPlugins();
                    onPluginsChanged?.(list);
                  } catch (e) {
                    setIssue(String(e));
                  } finally {
                    setInstalling(false);
                  }
                }}
              >
                {t("安装插件")}
              </button>
            )}
            <button className="fs-btn compact" onClick={onOpenPluginCenter}>
              {t("wb.pluginManager")}
            </button>
          </div>
        </div>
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

          {/* Right Detail Area (`KafkaWorkbench.swift:208-615`) */}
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
                  {/* Topic Header + 4-tab Segmented Control (`消息 | 分区 | 配置 | 分布`) */}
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
                      fetchMax={fetchMax}
                      setFetchMax={setFetchMax}
                      fetching={fetching}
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
