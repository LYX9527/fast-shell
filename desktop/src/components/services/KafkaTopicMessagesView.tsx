import React, { useRef, useState } from "react";
import { Pause, Play, Radio, Search } from "lucide-react";
import { base64ToUint8Array } from "../../api";
import { useI18n } from "../../i18n";
import {
  WorkbenchCheckbox,
  WorkbenchDropdown,
  WorkbenchSwitch,
} from "../WorkbenchChrome";
import { KafkaRecordDetailPane } from "./KafkaRecordDetailPane";
import { KafkaDlqReplayModal } from "./KafkaSearchAndReplayBar";
import type {
  KafkaMsgFilterState,
  KafkaPartitionInfo,
  KafkaRecordItem,
  KafkaStartMode,
} from "./ServicePageHeader";

export interface KafkaTopicMessagesViewProps {
  tabId?: string;
  profileId?: string;
  topic?: string;
  allTopics?: string[];
  partitions: KafkaPartitionInfo[];
  fetchPartition: string;
  setFetchPartition: (val: string) => void;
  fetchStart: KafkaStartMode;
  setFetchStart: (val: KafkaStartMode) => void;
  fetchOffset: string;
  setFetchOffset: (val: string) => void;
  fetchTimestampInput: string;
  setFetchTimestampInput: (val: string) => void;
  fetchMax: string;
  setFetchMax: (val: string) => void;
  fetching: boolean;
  livePolling: boolean;
  setLivePolling: (val: boolean) => void;
  fetchTopicMessages: () => Promise<void>;
  showMsgFilterPopover: boolean;
  setShowMsgFilterPopover: React.Dispatch<React.SetStateAction<boolean>>;
  msgFilter: KafkaMsgFilterState;
  setMsgFilter: (next: KafkaMsgFilterState) => void;
  msgFilterActive: boolean;
  records: KafkaRecordItem[];
  filteredRecords: KafkaRecordItem[];
  recordFilter: string;
  setRecordFilter: (val: string) => void;
  selectedRecordKey: string | null;
  setSelectedRecordKey: (key: string | null) => void;
  inspectedRecord: KafkaRecordItem | null;
  onStatusMessage: (msg: string) => void;
}

export const KafkaTopicMessagesView: React.FC<KafkaTopicMessagesViewProps> = ({
  tabId,
  profileId = "",
  topic = "",
  allTopics = [],
  partitions,
  fetchPartition,
  setFetchPartition,
  fetchStart,
  setFetchStart,
  fetchOffset,
  setFetchOffset,
  fetchTimestampInput,
  setFetchTimestampInput,
  fetchMax,
  setFetchMax,
  fetching,
  livePolling,
  setLivePolling,
  fetchTopicMessages,
  showMsgFilterPopover,
  setShowMsgFilterPopover,
  msgFilter,
  setMsgFilter,
  msgFilterActive,
  records,
  filteredRecords,
  recordFilter,
  setRecordFilter,
  selectedRecordKey,
  setSelectedRecordKey,
  inspectedRecord,
  onStatusMessage,
}) => {
  const { t } = useI18n();
  const [splitFraction, setSplitFraction] = useState(0.46);
  const [replayRecord, setReplayRecord] = useState<KafkaRecordItem | null>(null);
  const splitContainerRef = useRef<HTMLDivElement | null>(null);

  return (
    <>
      <div
        style={{
          display: "flex",
          alignItems: "flex-end",
          gap: 6,
          flexWrap: "wrap",
        }}
      >
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 4,
            width: 118,
          }}
        >
          <span style={{ color: "var(--fs-muted)" }}>{t("分区")}</span>
          <WorkbenchDropdown
            ariaLabel={t("读取分区")}
            value={fetchPartition}
            onChange={setFetchPartition}
            choices={[
              { value: "", label: t("所有分区") },
              ...partitions.map((p) => ({
                value: String(p.partition),
                label: `${t("分区")} ${p.partition}`,
              })),
            ]}
          />
        </div>

        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 4,
            width: 122,
          }}
        >
          <span style={{ color: "var(--fs-muted)" }}>{t("起点")}</span>
          <WorkbenchDropdown
            ariaLabel={t("读取起点")}
            value={fetchStart}
            onChange={(v) => setFetchStart(v as KafkaStartMode)}
            choices={[
              { value: "earliest", label: t("最早消息") },
              { value: "latest", label: t("最新消息") },
              { value: "time", label: t("按时间") },
              { value: "offset", label: t("指定偏移量") },
            ]}
          />
        </div>

        {fetchStart === "offset" && (
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 4,
              width: 96,
            }}
          >
            <span style={{ color: "var(--fs-muted)" }}>Offset</span>
            <input
              className="fs-input fs-mono"
              value={fetchOffset}
              onChange={(e) => setFetchOffset(e.target.value)}
            />
          </div>
        )}

        {fetchStart === "time" && (
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              gap: 4,
              width: 192,
            }}
          >
            <span style={{ color: "var(--fs-muted)" }}>
              {t("起始时间 / 毫秒时间戳")}
            </span>
            <input
              type="datetime-local"
              className="fs-input fs-mono"
              value={fetchTimestampInput}
              onChange={(e) => setFetchTimestampInput(e.target.value)}
            />
          </div>
        )}

        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 4,
            width: 78,
          }}
        >
          <span style={{ color: "var(--fs-muted)" }}>{t("保留上限")}</span>
          <input
            className="fs-input fs-mono"
            value={fetchMax}
            onChange={(e) => setFetchMax(e.target.value)}
          />
        </div>

        <div
          style={{
            display: "flex",
            alignItems: "center",
            gap: 6,
            position: "relative",
          }}
        >
          <button
            className="fs-btn fs-btn-primary compact"
            disabled={fetching}
            onClick={() => void fetchTopicMessages()}
          >
            <Play size={11} /> {t("开始接收")}
          </button>

          <button
            type="button"
            className={`fs-btn compact ${livePolling ? "fs-btn-primary" : ""}`}
            onClick={() => setLivePolling(!livePolling)}
          >
            {livePolling ? <Pause size={11} /> : <Radio size={11} />}
            <span>{livePolling ? t("暂停") : t("继续接收")}</span>
          </button>

          <WorkbenchSwitch
            checked={livePolling}
            onChange={setLivePolling}
            label={t("实时轮询")}
          />

          <button
            className="fs-btn compact"
            onClick={(e) => {
              e.stopPropagation();
              setShowMsgFilterPopover((v) => !v);
            }}
          >
            {msgFilterActive ? t("筛选已启用") : t("筛选")}
          </button>

          {showMsgFilterPopover && (
            <div
              onClick={(e) => e.stopPropagation()}
              style={{
                position: "absolute",
                top: 30,
                right: 0,
                width: 280,
                padding: 12,
                borderRadius: 7,
                background: "var(--fs-popup)",
                border: "1px solid var(--fs-popup-border)",
                boxShadow: "0 14px 32px rgba(0,0,0,0.5)",
                zIndex: 90,
                display: "flex",
                flexDirection: "column",
                gap: 9,
              }}
            >
              <strong style={{ fontSize: 13 }}>{t("筛选消息")}</strong>
              <WorkbenchCheckbox
                checked={msgFilter.enabled}
                onChange={(enabled) => setMsgFilter({ ...msgFilter, enabled })}
                label={t("启用键 / 值筛选")}
              />
              <WorkbenchDropdown
                ariaLabel={t("匹配方式")}
                value={msgFilter.mode}
                onChange={(mode) =>
                  setMsgFilter({
                    ...msgFilter,
                    mode: mode as KafkaMsgFilterState["mode"],
                  })
                }
                choices={[
                  { value: "contains", label: t("包含") },
                  { value: "equals", label: t("等于") },
                  { value: "startsWith", label: t("开头是") },
                  { value: "endsWith", label: t("结尾是") },
                ]}
              />
              <input
                className="fs-input fs-mono"
                placeholder={t("键（可选）")}
                value={msgFilter.key}
                onChange={(e) =>
                  setMsgFilter({ ...msgFilter, key: e.target.value })
                }
              />
              <input
                className="fs-input fs-mono"
                placeholder={t("值（可选）")}
                value={msgFilter.value}
                onChange={(e) =>
                  setMsgFilter({ ...msgFilter, value: e.target.value })
                }
              />
              <div style={{ fontSize: 10.5, color: "var(--fs-muted)" }}>
                {t(
                  "仅筛选本标签已接收的 UTF-8 消息，区分大小写。填写两项时需同时匹配。"
                )}
              </div>
              <div style={{ display: "flex", justifyContent: "space-between" }}>
                <button
                  className="fs-btn compact"
                  onClick={() =>
                    setMsgFilter({
                      enabled: false,
                      mode: "contains",
                      key: "",
                      value: "",
                    })
                  }
                >
                  {t("清除")}
                </button>
                <button
                  className="fs-btn fs-btn-primary compact"
                  onClick={() => setShowMsgFilterPopover(false)}
                >
                  {t("完成")}
                </button>
              </div>
            </div>
          )}
        </div>
      </div>

      <div style={{ color: "var(--fs-muted)", fontSize: 11 }}>
        {t(
          "只在当前标签保留最近消息（最多 8 MiB），不加入消费组或提交偏移量。"
        )}
      </div>

      {fetching && <div className="fs-activity-line" />}
      <div className="fs-rule" />

      <div
        ref={splitContainerRef}
        style={{
          display: "flex",
          flex: 1,
          minHeight: 280,
          minWidth: 0,
        }}
      >
        <div
          style={{
            flex: `0 0 ${Math.round(splitFraction * 100)}%`,
            minWidth: 190,
            paddingRight: 8,
            display: "flex",
            flexDirection: "column",
            gap: 7,
            minHeight: 0,
          }}
        >
          <strong style={{ fontSize: 13 }}>{t("消息列表")}</strong>
          <div className="fs-field-box">
            <Search size={12} className="fs-field-lead-icon" />
            <input
              placeholder={t("筛选偏移量、键、值或消息头")}
              value={recordFilter}
              onChange={(e) => setRecordFilter(e.target.value)}
            />
          </div>
          <div style={{ color: "var(--fs-muted)", fontSize: 11 }}>
            {recordFilter.trim() || msgFilterActive
              ? `${t("匹配")} ${filteredRecords.length} / ${records.length}`
              : `${t("当前保留")} ${records.length} ${t("条")}`}
          </div>

          <div
            style={{
              flex: 1,
              overflowY: "auto",
              padding: 4,
              borderRadius: 4,
              background: "var(--fs-listing)",
              display: "flex",
              flexDirection: "column",
              gap: 2,
            }}
          >
            {filteredRecords.length === 0 ? (
              <div style={{ padding: 8, color: "var(--fs-muted)" }}>
                {records.length === 0
                  ? t("选择起点后，点击「开始接收」。")
                  : t("没有匹配消息。清除筛选条件可查看当前保留的消息。")}
              </div>
            ) : (
              filteredRecords.map((rec) => {
                const rk = `P${rec.partition}/${rec.offset}`;
                const sel = selectedRecordKey === rk;
                const valBytes = rec.valueBase64
                  ? (() => {
                      try {
                        return base64ToUint8Array(rec.valueBase64).length;
                      } catch {
                        return rec.value != null
                          ? new TextEncoder().encode(rec.value).length
                          : 0;
                      }
                    })()
                  : rec.value != null
                  ? new TextEncoder().encode(rec.value).length
                  : 0;
                return (
                  <button
                    key={rk}
                    type="button"
                    onClick={() => setSelectedRecordKey(rk)}
                    style={{
                      display: "flex",
                      alignItems: "center",
                      gap: 8,
                      padding: "4px 7px",
                      minHeight: 26,
                      borderRadius: 4,
                      border: "none",
                      background: sel ? "var(--fs-selected)" : "transparent",
                      color: "var(--fs-ink)",
                      cursor: "pointer",
                      textAlign: "left",
                    }}
                  >
                    <span className="fs-mono" style={{ fontWeight: 500 }}>
                      P{rec.partition} / {rec.offset}
                    </span>
                    <span
                      style={{
                        flex: 1,
                        color: "var(--fs-muted)",
                        overflow: "hidden",
                        textOverflow: "ellipsis",
                        whiteSpace: "nowrap",
                      }}
                    >
                      {(rec.key ?? rec.value ?? "null").replace(/\s+/g, " ")}
                    </span>
                    <span
                      className="fs-mono"
                      style={{ fontSize: 10, color: "var(--fs-muted)" }}
                    >
                      {rec.value == null ? "null" : `${valBytes} B`}
                    </span>
                  </button>
                );
              })
            )}
          </div>
        </div>

        <div
          className="fs-pane-divider"
          onDoubleClick={() => setSplitFraction(0.46)}
          onMouseDown={(e) => {
            const startX = e.clientX;
            const startFrac = splitFraction;
            const totalW =
              splitContainerRef.current?.getBoundingClientRect().width || 700;
            const onMove = (ev: MouseEvent) => {
              const delta = (ev.clientX - startX) / totalW;
              setSplitFraction(Math.min(0.75, Math.max(0.24, startFrac + delta)));
            };
            const onUp = () => {
              window.removeEventListener("mousemove", onMove);
              window.removeEventListener("mouseup", onUp);
            };
            window.addEventListener("mousemove", onMove);
            window.addEventListener("mouseup", onUp);
          }}
        />

        <KafkaRecordDetailPane
          tabId={tabId}
          inspectedRecord={inspectedRecord}
          onRequestReplay={
            profileId && topic ? (rec) => setReplayRecord(rec) : undefined
          }
          onClose={() => setSelectedRecordKey(null)}
          onStatusMessage={onStatusMessage}
        />
      </div>

      <KafkaDlqReplayModal
        open={Boolean(replayRecord)}
        profileId={profileId}
        sourceTopic={topic}
        allTopics={allTopics}
        record={replayRecord}
        onClose={() => setReplayRecord(null)}
        onStatusMessage={onStatusMessage}
      />
    </>
  );
};
