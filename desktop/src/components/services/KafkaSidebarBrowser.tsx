import React from "react";
import { Plus, RefreshCw, Search, Trash2 } from "lucide-react";
import { callBackend } from "../../api";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import { WorkbenchSegmented } from "../WorkbenchChrome";
import type {
  KafkaConsumerGroupItem,
  KafkaGroupDetail,
  KafkaHealthInfo,
  KafkaSectionKind,
  KafkaTopicItem,
  KafkaWriteKind,
} from "./ServicePageHeader";

export interface KafkaSidebarBrowserProps {
  profile: ConnectionProfile;
  section: KafkaSectionKind;
  setSection: (s: KafkaSectionKind) => void;
  browseFilter: string;
  setBrowseFilter: (val: string) => void;
  health: KafkaHealthInfo | null;
  selectedBrokerId: string;
  setSelectedBrokerId: (id: string) => void;
  topics: KafkaTopicItem[];
  selectedTopic: string;
  setSelectedTopic: (name: string) => void;
  isInternalTopic: boolean;
  groups: KafkaConsumerGroupItem[];
  selectedGroup: string;
  setSelectedGroup: (id: string) => void;
  setGroupDetail: (detail: KafkaGroupDetail | null) => void;
  setIssue: (msg: string | null) => void;
  connectCluster: () => Promise<void>;
  openWriteSheet: (kind: KafkaWriteKind) => void;
}

/** Left Browser: 节点 | 主题 | 消费组 (`KafkaWorkbench.swift:130-194`) */
export const KafkaSidebarBrowser: React.FC<KafkaSidebarBrowserProps> = ({
  profile,
  section,
  setSection,
  browseFilter,
  setBrowseFilter,
  health,
  selectedBrokerId,
  setSelectedBrokerId,
  topics,
  selectedTopic,
  setSelectedTopic,
  isInternalTopic,
  groups,
  selectedGroup,
  setSelectedGroup,
  setGroupDetail,
  setIssue,
  connectCluster,
  openWriteSheet,
}) => {
  const { t } = useI18n();

  return (
    <div
      style={{
        borderRight: "1px solid var(--fs-track)",
        background: "var(--fs-listing)",
        padding: 9,
        display: "flex",
        flexDirection: "column",
        gap: 7,
        minHeight: 0,
      }}
    >
      <WorkbenchSegmented
        value={section}
        onChange={(s) => {
          setSection(s);
          setBrowseFilter("");
        }}
        items={[
          { value: "brokers", label: t("节点") },
          { value: "topics", label: t("主题") },
          { value: "groups", label: t("消费组") },
        ]}
      />

      <div style={{ display: "flex", gap: 4, alignItems: "center" }}>
        <div className="fs-field-box" style={{ flex: 1 }}>
          <Search size={12} className="fs-field-lead-icon" />
          <input
            placeholder={t("筛选…")}
            value={browseFilter}
            onChange={(e) => setBrowseFilter(e.target.value)}
          />
        </div>
        <button
          className="fs-btn-icon sm"
          style={{ color: "var(--fs-accent)" }}
          title={t("db.refresh")}
          onClick={() => void connectCluster()}
        >
          <RefreshCw size={12} />
        </button>
        {section === "topics" && (
          <button
            className="fs-btn-icon sm"
            style={{ color: "var(--fs-accent)" }}
            title={t("创建主题")}
            onClick={() => openWriteSheet("create")}
          >
            <Plus size={13} />
          </button>
        )}
        {section !== "brokers" && (
          <button
            className="fs-btn-icon sm"
            style={{ color: "var(--fs-accent)" }}
            disabled={
              section === "topics"
                ? !selectedTopic || isInternalTopic
                : !selectedGroup
            }
            title={
              section === "topics" ? t("删除所选主题") : t("删除所选消费组")
            }
            onClick={() =>
              openWriteSheet(
                section === "topics" ? "deleteTopic" : "deleteGroup"
              )
            }
          >
            <Trash2 size={12} />
          </button>
        )}
      </div>

      <div
        style={{
          flex: 1,
          overflowY: "auto",
          display: "flex",
          flexDirection: "column",
          gap: 2,
        }}
      >
        {section === "brokers" &&
          health?.brokers
            .filter(
              (b) =>
                !browseFilter.trim() ||
                `${b.nodeId} ${b.host}:${b.port}`
                  .toLowerCase()
                  .includes(browseFilter.trim().toLowerCase())
            )
            .map((b) => {
              const sel = selectedBrokerId === b.nodeId;
              return (
                <button
                  key={b.nodeId}
                  type="button"
                  onClick={() => setSelectedBrokerId(sel ? "" : b.nodeId)}
                  style={{
                    textAlign: "left",
                    padding: "5px 8px",
                    borderRadius: 4,
                    border: "none",
                    background: sel ? "var(--fs-selected)" : "transparent",
                    color: "var(--fs-ink)",
                    cursor: "pointer",
                  }}
                >
                  <div
                    className="fs-mono"
                    style={{ fontWeight: sel ? 600 : 400 }}
                  >
                    Broker {b.nodeId}
                  </div>
                  <div
                    className="fs-mono"
                    style={{ fontSize: 10, color: "var(--fs-muted)" }}
                  >
                    {b.host}:{b.port}
                  </div>
                </button>
              );
            })}

        {section === "topics" &&
          topics
            .filter(
              (tp) =>
                !browseFilter.trim() ||
                tp.name
                  .toLowerCase()
                  .includes(browseFilter.trim().toLowerCase())
            )
            .map((tp) => {
              const sel = selectedTopic === tp.name;
              return (
                <button
                  key={tp.name}
                  type="button"
                  onClick={() => setSelectedTopic(tp.name)}
                  style={{
                    textAlign: "left",
                    padding: "5px 8px",
                    borderRadius: 4,
                    border: "none",
                    background: sel ? "var(--fs-selected)" : "transparent",
                    color: "var(--fs-ink)",
                    cursor: "pointer",
                  }}
                >
                  <div
                    className="fs-mono"
                    style={{
                      fontWeight: sel ? 600 : 400,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {tp.name}
                  </div>
                  {tp.internal && (
                    <div style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                      {t("内部主题")}
                    </div>
                  )}
                </button>
              );
            })}

        {section === "groups" &&
          groups
            .filter(
              (g) =>
                !browseFilter.trim() ||
                g.groupId
                  .toLowerCase()
                  .includes(browseFilter.trim().toLowerCase())
            )
            .map((g) => {
              const sel = selectedGroup === g.groupId;
              return (
                <button
                  key={g.groupId}
                  type="button"
                  onClick={async () => {
                    setSelectedGroup(g.groupId);
                    try {
                      const d = await callBackend<KafkaGroupDetail | null>(
                        "kafka_describe_group",
                        {
                          profileId: profile.id,
                          groupId: g.groupId,
                        }
                      );
                      setGroupDetail(d);
                    } catch (e) {
                      setIssue(String(e));
                    }
                  }}
                  style={{
                    textAlign: "left",
                    padding: "5px 8px",
                    borderRadius: 4,
                    border: "none",
                    background: sel ? "var(--fs-selected)" : "transparent",
                    color: "var(--fs-ink)",
                    cursor: "pointer",
                  }}
                >
                  <div
                    className="fs-mono"
                    style={{
                      fontWeight: sel ? 600 : 400,
                      overflow: "hidden",
                      textOverflow: "ellipsis",
                      whiteSpace: "nowrap",
                    }}
                  >
                    {g.groupId}
                  </div>
                  <div style={{ fontSize: 10, color: "var(--fs-muted)" }}>
                    {g.state}
                  </div>
                </button>
              );
            })}
      </div>
    </div>
  );
};
