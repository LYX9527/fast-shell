import React, { createContext, useContext } from "react";
import { useI18n } from "../../i18n";
import type { CrossPaneProbeRequest } from "../../types";
import type { WorkbenchContextMenuItem } from "./workbenchHelpers";

export interface SmartEntityTargetTab {
  tabId: string;
  label: string;
}

export interface SmartEntityLensContextValue {
  openDbTabs: SmartEntityTargetTab[];
  openRedisTabs: SmartEntityTargetTab[];
  openKafkaTabs: SmartEntityTargetTab[];
  activeApiEnvName: string | null;
  probeInSql: (req: CrossPaneProbeRequest) => void;
  locateInRedis: (req: CrossPaneProbeRequest) => void;
  filterInKafka: (req: CrossPaneProbeRequest) => void;
  saveToApiEnv: (req: { value: string; fieldHint?: string }) => void;
}

const NOOP = () => {};

export const SmartEntityLensContext =
  createContext<SmartEntityLensContextValue>({
    openDbTabs: [],
    openRedisTabs: [],
    openKafkaTabs: [],
    activeApiEnvName: null,
    probeInSql: NOOP,
    locateInRedis: NOOP,
    filterInKafka: NOOP,
    saveToApiEnv: NOOP,
  });

export function useSmartEntityLens(): SmartEntityLensContextValue {
  return useContext(SmartEntityLensContext);
}

export function sanitizeApiVarKey(hint?: string | null): string {
  const cleaned = (hint || "")
    .trim()
    .replace(/^\$\.?/, "")
    .replace(/\[\d+\]/g, "")
    .split(".")
    .filter(Boolean)
    .pop();
  if (!cleaned) return "entity_value";
  const safe = cleaned.replace(/[^A-Za-z0-9_.-]/g, "_").replace(/^_+|_+$/g, "");
  return safe || "entity_value";
}

export function inferJsonFieldHintFromText(
  fullText: string,
  selectedValue: string
): string | undefined {
  const trimmedSel = selectedValue.trim().replace(/^"|"$/g, "");
  if (!trimmedSel || trimmedSel.length > 128) return undefined;
  const escaped = trimmedSel.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const re = new RegExp(`"([A-Za-z_][A-Za-z0-9_.-]*)"\\s*:\\s*"?${escaped}"?`);
  const match = re.exec(fullText);
  return match?.[1];
}

export function buildSmartEntityLensWorkbenchItems(params: {
  lens: SmartEntityLensContextValue;
  t: (key: string, ...args: Array<string | number>) => string;
  value: string;
  fieldHint?: string;
  sourceTabId?: string;
  separatorBeforeFirst?: boolean;
}): WorkbenchContextMenuItem[] {
  const {
    lens,
    t,
    value,
    fieldHint,
    sourceTabId,
    separatorBeforeFirst = true,
  } = params;
  const clean = value.trim();
  if (!clean) return [];

  const items: WorkbenchContextMenuItem[] = [];
  const dbTargets = sourceTabId
    ? lens.openDbTabs.filter((x) => x.tabId !== sourceTabId)
    : lens.openDbTabs;
  const redisTargets = sourceTabId
    ? lens.openRedisTabs.filter((x) => x.tabId !== sourceTabId)
    : lens.openRedisTabs;
  const kafkaTargets = sourceTabId
    ? lens.openKafkaTabs.filter((x) => x.tabId !== sourceTabId)
    : lens.openKafkaTabs;

  // 1. Search in SQL
  if (dbTargets.length <= 1) {
    const only = dbTargets[0] ?? lens.openDbTabs[0];
    items.push({
      label:
        only && lens.openDbTabs.length === 1
          ? t("lens.probeInSqlTarget", only.label)
          : t("lens.probeInSql"),
      separatorBefore: separatorBeforeFirst && items.length === 0,
      run: () =>
        lens.probeInSql({
          value: clean,
          fieldHint,
          targetTabId: only?.tabId,
        }),
    });
  } else {
    dbTargets.forEach((target, idx) => {
      items.push({
        label: t("lens.probeInSqlTarget", target.label),
        separatorBefore: separatorBeforeFirst && idx === 0 && items.length === 0,
        run: () =>
          lens.probeInSql({
            value: clean,
            fieldHint,
            targetTabId: target.tabId,
          }),
      });
    });
  }

  // 2. Locate Key in Redis
  if (redisTargets.length <= 1) {
    const only = redisTargets[0] ?? lens.openRedisTabs[0];
    items.push({
      label:
        only && lens.openRedisTabs.length === 1
          ? t("lens.locateInRedisTarget", only.label)
          : t("lens.locateInRedis"),
      run: () =>
        lens.locateInRedis({
          value: clean,
          fieldHint,
          targetTabId: only?.tabId,
        }),
    });
  } else {
    for (const target of redisTargets) {
      items.push({
        label: t("lens.locateInRedisTarget", target.label),
        run: () =>
          lens.locateInRedis({
            value: clean,
            fieldHint,
            targetTabId: target.tabId,
          }),
      });
    }
  }

  // 3. Filter in Kafka Messages
  if (kafkaTargets.length <= 1) {
    const only = kafkaTargets[0] ?? lens.openKafkaTabs[0];
    items.push({
      label:
        only && lens.openKafkaTabs.length === 1
          ? t("lens.filterInKafkaTarget", only.label)
          : t("lens.filterInKafka"),
      run: () =>
        lens.filterInKafka({
          value: clean,
          fieldHint,
          targetTabId: only?.tabId,
        }),
    });
  } else {
    for (const target of kafkaTargets) {
      items.push({
        label: t("lens.filterInKafkaTarget", target.label),
        run: () =>
          lens.filterInKafka({
            value: clean,
            fieldHint,
            targetTabId: target.tabId,
          }),
      });
    }
  }

  // 4. Save to Active API Environment Variable
  const varName = sanitizeApiVarKey(fieldHint);
  items.push({
    label: lens.activeApiEnvName
      ? t("lens.copyToApiEnvNamed", varName, lens.activeApiEnvName)
      : t("lens.copyToApiEnv"),
    run: () => lens.saveToApiEnv({ value: clean, fieldHint }),
  });

  return items;
}

export const SmartEntityLensFloatingItems: React.FC<{
  value: string;
  fieldHint?: string;
  sourceTabId?: string;
  separatorBefore?: boolean;
  onAfterSelect: () => void;
}> = ({
  value,
  fieldHint,
  sourceTabId,
  separatorBefore = true,
  onAfterSelect,
}) => {
  const { t } = useI18n();
  const lens = useSmartEntityLens();
  const items = buildSmartEntityLensWorkbenchItems({
    lens,
    t,
    value,
    fieldHint,
    sourceTabId,
    separatorBeforeFirst: false,
  });
  if (items.length === 0) return null;

  return (
    <>
      {separatorBefore && <div className="fs-ctx-sep" />}
      {items.map((item, idx) => (
        <button
          key={idx}
          type="button"
          className="fs-ctx-item"
          onClick={() => {
            item.run();
            onAfterSelect();
          }}
        >
          <span>{item.label}</span>
        </button>
      ))}
    </>
  );
};
