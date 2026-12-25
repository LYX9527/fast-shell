import React, { useMemo } from "react";
import { CheckCircle2, Plus, RotateCcw, SlidersHorizontal, Users } from "lucide-react";
import { useI18n } from "../../i18n";
import type { ConnectionProfile } from "../../types";
import type {
  KafkaConsumerGroupItem,
  KafkaGroupDetail,
  KafkaHealthInfo,
  KafkaPartitionInfo,
  KafkaRecordItem,
  KafkaTopicConfigItem,
  KafkaTopicPageKind,
} from "./ServicePageHeader";

export interface KafkaBrokersDetailViewProps {
  profile: ConnectionProfile;
  health: KafkaHealthInfo;
  selectedBrokerId: string;
}

export const KafkaBrokersDetailView: React.FC<KafkaBrokersDetailViewProps> = ({
  profile,
  health,
  selectedBrokerId,
}) => {
  const { t } = useI18n();

  return (
    <>
      <strong style={{ fontSize: 13 }}>{t("集群状态")}</strong>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 6,
          color: "var(--fs-good)",
        }}
      >
        <CheckCircle2 size={13} />
        <span>{t("已读取集群元数据")}</span>
      </div>
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "84px 1fr",
          rowGap: 5,
          columnGap: 8,
        }}
      >
        <span style={{ color: "var(--fs-muted)" }}>{t("集群 ID")}</span>
        <span className="fs-mono">{health.clusterId || "—"}</span>
        <span style={{ color: "var(--fs-muted)" }}>{t("控制器 ID")}</span>
        <span className="fs-mono">{health.controllerId || "—"}</span>
        <span style={{ color: "var(--fs-muted)" }}>{t("引导地址")}</span>
        <span className="fs-mono">
          {profile.host}:{profile.port}
        </span>
        <span style={{ color: "var(--fs-muted)" }}>{t("已发现节点")}</span>
        <span className="fs-mono">{health.brokers.length}</span>
      </div>
      <div className="fs-rule" />
      <strong style={{ fontSize: 13 }}>{t("节点")}</strong>
      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>ID</th>
            <th>{t("主机")}</th>
            <th>{t("端口")}</th>
            <th>{t("机架")}</th>
          </tr>
        </thead>
        <tbody>
          {health.brokers
            .filter((b) => !selectedBrokerId || b.nodeId === selectedBrokerId)
            .map((b) => (
              <tr key={b.nodeId}>
                <td>{b.nodeId}</td>
                <td>{b.host}</td>
                <td>{b.port}</td>
                <td>{b.rack || "—"}</td>
              </tr>
            ))}
        </tbody>
      </table>
    </>
  );
};

export interface KafkaTopicMetaTabsViewProps {
  topicPage: Exclude<KafkaTopicPageKind, "messages">;
  partitions: KafkaPartitionInfo[];
  topicConfigs: KafkaTopicConfigItem[];
  records: KafkaRecordItem[];
  isInternalTopic?: boolean;
  onOpenExpandPartitions?: () => void;
  onOpenAlterConfigs?: () => void;
}

export const KafkaTopicMetaTabsView: React.FC<KafkaTopicMetaTabsViewProps> = ({
  topicPage,
  partitions,
  topicConfigs,
  records,
  isInternalTopic = false,
  onOpenExpandPartitions,
  onOpenAlterConfigs,
}) => {
  const { t } = useI18n();

  const partitionCounts = useMemo(() => {
    const map = new Map<number, number>();
    for (const r of records) {
      map.set(r.partition, (map.get(r.partition) || 0) + 1);
    }
    return Array.from(map.entries()).sort((a, b) => a[0] - b[0]);
  }, [records]);

  const maxPartitionCount = useMemo(
    () => Math.max(1, ...partitionCounts.map(([, c]) => c)),
    [partitionCounts]
  );

  if (topicPage === "partitions") {
    return (
      <>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            gap: 8,
          }}
        >
          <div style={{ color: "var(--fs-muted)" }}>
            {t(
              "末尾偏移量是下一条消息的位置；与起始偏移量的差值不等于消息数。"
            )}
          </div>
          {!isInternalTopic && onOpenExpandPartitions && (
            <button
              type="button"
              className="fs-btn compact"
              onClick={onOpenExpandPartitions}
            >
              <Plus size={11} />
              <span>{t("kafka.expandPartitions")}</span>
            </button>
          )}
        </div>
        <table className="fs-grid-table">
          <thead>
            <tr>
              <th>{t("分区")}</th>
              <th>Leader</th>
              <th>{t("副本")}</th>
              <th>ISR</th>
              <th>{t("起始位点")}</th>
              <th>{t("最新位点")}</th>
            </tr>
          </thead>
          <tbody>
            {partitions.map((p) => (
              <tr key={p.partition}>
                <td>{p.partition}</td>
                <td>{p.leader}</td>
                <td>{p.replicas}</td>
                <td>{p.isr}</td>
                <td className="num-cell">{p.startOffset}</td>
                <td className="num-cell">{p.endOffset}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </>
    );
  }

  if (topicPage === "configs") {
    return (
      <>
        {!isInternalTopic && onOpenAlterConfigs && (
          <div style={{ display: "flex", justifyContent: "flex-end" }}>
            <button
              type="button"
              className="fs-btn compact"
              onClick={onOpenAlterConfigs}
            >
              <SlidersHorizontal size={11} />
              <span>{t("kafka.alterConfigs")}</span>
            </button>
          </div>
        )}
        <table className="fs-grid-table">
          <thead>
            <tr>
              <th>{t("名称")}</th>
              <th>{t("值")}</th>
              <th>{t("来源")}</th>
            </tr>
          </thead>
          <tbody>
            {topicConfigs.map((cfg) => (
              <tr key={cfg.name}>
                <td>{cfg.name}</td>
                <td>
                  {cfg.sensitive ? t("已隐藏（敏感）") : cfg.value || "—"}
                </td>
                <td style={{ color: "var(--fs-muted)" }}>{cfg.source}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </>
    );
  }

  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        gap: 8,
      }}
    >
      <strong style={{ fontSize: 13 }}>{t("当前消息分布")}</strong>
      {partitionCounts.length === 0 ? (
        <div style={{ color: "var(--fs-muted)" }}>
          {t("在消息页开始接收后，即可查看按分区统计的消息数。")}
        </div>
      ) : (
        <>
          <div style={{ color: "var(--fs-muted)" }}>
            {t(
              "按分区统计当前保留的 %@ 条消息；不是主题的全部消息。",
              records.length
            )}
          </div>
          <div
            style={{
              borderRadius: 4,
              background: "var(--fs-listing)",
              padding: "4px 0",
            }}
          >
            {partitionCounts.map(([part, cnt]) => (
              <div
                key={part}
                className="fs-mono"
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 10,
                  padding: "0 9px",
                  height: 27,
                }}
              >
                <span style={{ width: 64 }}>
                  {t("分区")} {part}
                </span>
                <div
                  style={{
                    flex: 1,
                    height: 6,
                    borderRadius: 3,
                    background: "var(--fs-track)",
                    overflow: "hidden",
                  }}
                >
                  <div
                    style={{
                      width: `${Math.round((cnt / maxPartitionCount) * 100)}%`,
                      height: "100%",
                      borderRadius: 3,
                      background: "var(--fs-accent)",
                    }}
                  />
                </div>
                <span style={{ width: 52, textAlign: "right" }}>
                  {cnt} {t("条")}
                </span>
              </div>
            ))}
          </div>
        </>
      )}
    </div>
  );
};

export interface KafkaConsumerGroupDetailViewProps {
  groups: KafkaConsumerGroupItem[];
  selectedGroup: string;
  groupDetail: KafkaGroupDetail | null;
  onOpenResetOffsets?: () => void;
}

export const KafkaConsumerGroupDetailView: React.FC<
  KafkaConsumerGroupDetailViewProps
> = ({ groups, selectedGroup, groupDetail, onOpenResetOffsets }) => {
  const { t } = useI18n();

  if (!selectedGroup || !groupDetail) {
    return (
      <div style={{ color: "var(--fs-muted)" }}>
        {t("选择消费组后，可查看成员和已提交偏移量。")}
      </div>
    );
  }

  return (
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
          {selectedGroup}
        </strong>
        {onOpenResetOffsets && (
          <button
            type="button"
            className="fs-btn compact"
            onClick={onOpenResetOffsets}
          >
            <RotateCcw size={11} />
            <span>{t("kafka.resetOffsetsBtn")}</span>
          </button>
        )}
      </div>
      <div
        style={{
          display: "flex",
          alignItems: "center",
          gap: 5,
          color: "var(--fs-muted)",
        }}
      >
        <Users size={12} />
        <span>
          {groups.find((g) => g.groupId === selectedGroup)?.state}
        </span>
      </div>
      <strong style={{ fontSize: 13 }}>{t("已提交偏移量")}</strong>
      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>{t("主题")}</th>
            <th>{t("分区")}</th>
            <th>{t("已提交位点")}</th>
            <th>{t("最新位点")}</th>
            <th>{t("积压 (Lag)")}</th>
          </tr>
        </thead>
        <tbody>
          {groupDetail.offsets.map((o, idx) => (
            <tr key={idx}>
              <td>{o[0]}</td>
              <td>{o[1]}</td>
              <td className="num-cell">{o[2]}</td>
              <td className="num-cell">{o[3]}</td>
              <td className="num-cell">{o[4]}</td>
            </tr>
          ))}
        </tbody>
      </table>
      <div className="fs-rule" />
      <strong style={{ fontSize: 13 }}>
        {t("活跃成员")}（{groupDetail.members.length}）
      </strong>
      <table className="fs-grid-table">
        <thead>
          <tr>
            <th>{t("成员 ID")}</th>
            <th>{t("客户端 ID")}</th>
            <th>{t("主机")}</th>
            <th>{t("分配分区")}</th>
          </tr>
        </thead>
        <tbody>
          {groupDetail.members.map((m, idx) => (
            <tr key={idx}>
              <td>{m[0]}</td>
              <td>{m[1]}</td>
              <td>{m[2]}</td>
              <td>{m[3]}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </>
  );
};
