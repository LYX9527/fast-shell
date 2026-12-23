import React from "react";
import { Search } from "lucide-react";
import { useI18n } from "../../i18n";
import { WorkbenchCheckbox, WorkbenchDropdown } from "../WorkbenchChrome";
import type {
  KafkaMsgFilterState,
  KafkaPartitionInfo,
  KafkaRecordItem,
} from "./ServicePageHeader";

export interface KafkaTopicMessagesViewProps {
  partitions: KafkaPartitionInfo[];
  fetchPartition: string;
  setFetchPartition: (val: string) => void;
  fetchStart: "earliest" | "latest" | "offset";
  setFetchStart: (val: "earliest" | "latest" | "offset") => void;
  fetchOffset: string;
  setFetchOffset: (val: string) => void;
  fetchMax: string;
  setFetchMax: (val: string) => void;
  fetching: boolean;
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
}

export const KafkaTopicMessagesView: React.FC<KafkaTopicMessagesViewProps> = ({
  partitions,
  fetchPartition,
  setFetchPartition,
  fetchStart,
  setFetchStart,
  fetchOffset,
  setFetchOffset,
  fetchMax,
  setFetchMax,
  fetching,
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
}) => {
  const { t } = useI18n();

  return (
    <>
      {/* Message Fetch Toolbar (`KafkaWorkbench.swift:320-421`) */}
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
            width: 118,
          }}
        >
          <span style={{ color: "var(--fs-muted)" }}>{t("起点")}</span>
          <WorkbenchDropdown
            ariaLabel={t("读取起点")}
            value={fetchStart}
            onChange={(v) =>
              setFetchStart(v as "earliest" | "latest" | "offset")
            }
            choices={[
              { value: "earliest", label: t("最早消息") },
              { value: "latest", label: t("最新消息") },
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
            gap: 5,
            position: "relative",
          }}
        >
          <button
            className="fs-btn fs-btn-primary compact"
            disabled={fetching}
            onClick={() => void fetchTopicMessages()}
          >
            {t("开始接收")}
          </button>

          <button
            className="fs-btn compact"
            onClick={(e) => {
              e.stopPropagation();
              setShowMsgFilterPopover((v) => !v);
            }}
          >
            {msgFilterActive ? t("筛选已启用") : t("筛选")}
          </button>

          {/* 1:1 `筛选消息` Popover (`280px`, `KafkaWorkbench.swift:404-420`) */}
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
                  setMsgFilter({
                    ...msgFilter,
                    key: e.target.value,
                  })
                }
              />
              <input
                className="fs-input fs-mono"
                placeholder={t("值（可选）")}
                value={msgFilter.value}
                onChange={(e) =>
                  setMsgFilter({
                    ...msgFilter,
                    value: e.target.value,
                  })
                }
              />
              <div
                style={{
                  fontSize: 10.5,
                  color: "var(--fs-muted)",
                }}
              >
                {t(
                  "仅筛选本标签已接收的 UTF-8 消息，区分大小写。填写两项时需同时匹配。"
                )}
              </div>
              <div
                style={{
                  display: "flex",
                  justifyContent: "space-between",
                }}
              >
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

      <div className="fs-rule" />

      {/* Split: Left `消息列表` | Right `消息详情` (`KafkaWorkbench.swift:438-530`) */}
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "1fr 1fr",
          gap: 12,
          flex: 1,
          minHeight: 240,
        }}
      >
        <div
          style={{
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
              <div
                style={{
                  padding: 8,
                  color: "var(--fs-muted)",
                }}
              >
                {records.length === 0
                  ? t("选择起点后，点击「开始接收」。")
                  : t("没有匹配消息。清除筛选条件可查看当前保留的消息。")}
              </div>
            ) : (
              filteredRecords.map((rec) => {
                const rk = `P${rec.partition}/${rec.offset}`;
                const sel = selectedRecordKey === rk;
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
                      minHeight: 25,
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
                  </button>
                );
              })
            )}
          </div>
        </div>

        <div
          style={{
            display: "flex",
            flexDirection: "column",
            gap: 8,
            minHeight: 0,
          }}
        >
          <div
            style={{
              display: "flex",
              alignItems: "center",
              justifyContent: "space-between",
            }}
          >
            <strong style={{ fontSize: 13 }}>{t("消息详情")}</strong>
            {inspectedRecord && (
              <button
                className="fs-btn compact"
                onClick={() => setSelectedRecordKey(null)}
              >
                {t("关闭详情")}
              </button>
            )}
          </div>

          {inspectedRecord ? (
            <div
              style={{
                flex: 1,
                overflowY: "auto",
                padding: 10,
                borderRadius: 5,
                background: "var(--fs-listing)",
                display: "flex",
                flexDirection: "column",
                gap: 7,
              }}
            >
              <div className="fs-mono">
                <strong>
                  P{inspectedRecord.partition} / Offset {inspectedRecord.offset}
                </strong>
                {inspectedRecord.timestampMs > 0 && (
                  <span
                    style={{
                      marginLeft: 8,
                      color: "var(--fs-muted)",
                    }}
                  >
                    {new Date(inspectedRecord.timestampMs).toLocaleString()}
                  </span>
                )}
              </div>
              <div>
                <div style={{ color: "var(--fs-muted)" }}>{t("键")}</div>
                <div className="fs-mono" style={{ userSelect: "text" }}>
                  {inspectedRecord.key ?? "null"}
                </div>
              </div>
              <div>
                <div style={{ color: "var(--fs-muted)" }}>{t("值")}</div>
                <pre
                  className="fs-mono"
                  style={{
                    margin: "4px 0 0",
                    padding: 8,
                    borderRadius: 4,
                    background: "var(--fs-surface)",
                    border: "1px solid var(--fs-track)",
                    whiteSpace: "pre-wrap",
                    wordBreak: "break-word",
                    userSelect: "text",
                  }}
                >
                  {(() => {
                    if (inspectedRecord.value == null) return "null";
                    try {
                      return JSON.stringify(
                        JSON.parse(inspectedRecord.value),
                        null,
                        2
                      );
                    } catch {
                      return inspectedRecord.value;
                    }
                  })()}
                </pre>
              </div>
              {inspectedRecord.headers && (
                <div>
                  <div style={{ color: "var(--fs-muted)" }}>Headers</div>
                  <div className="fs-mono" style={{ userSelect: "text" }}>
                    {inspectedRecord.headers}
                  </div>
                </div>
              )}
            </div>
          ) : (
            <div style={{ color: "var(--fs-muted)" }}>
              {t("从消息列表选择一条记录，即可查看键、值和消息头。")}
            </div>
          )}
        </div>
      </div>
    </>
  );
};
