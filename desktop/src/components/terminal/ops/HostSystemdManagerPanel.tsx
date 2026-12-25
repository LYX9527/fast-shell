import React, { useEffect, useMemo, useState } from "react";
import {
  FileText,
  Play,
  RefreshCw,
  RotateCw,
  Search,
  Square,
} from "lucide-react";
import { Backend } from "../../../api";
import { useI18n } from "../../../i18n";
import type { SystemdUnitItem } from "../../../types";

export const HostSystemdManagerPanel: React.FC<{
  sessionId: number;
  onToast: (msg: string) => void;
}> = ({ sessionId, onToast }) => {
  const { t } = useI18n();
  const [units, setUnits] = useState<SystemdUnitItem[]>([]);
  const [filter, setFilter] = useState("");
  const [loading, setLoading] = useState(false);
  const [selectedUnit, setSelectedUnit] = useState<string | null>(null);
  const [unitLogs, setUnitLogs] = useState<string>("");

  const loadUnits = async (isCancelled?: () => boolean) => {
    setLoading(true);
    try {
      const res = await Backend.sshSystemdOps({ sessionId, action: "list" });
      if (isCancelled?.()) return;
      setUnits(res.units || []);
    } catch (e) {
      if (!isCancelled?.()) onToast(String(e));
    } finally {
      if (!isCancelled?.()) setLoading(false);
    }
  };

  useEffect(() => {
    let cancelled = false;
    void loadUnits(() => cancelled);
    return () => {
      cancelled = true;
    };
  }, [sessionId]);

  const runUnitAction = async (
    unit: string,
    action: "start" | "stop" | "restart" | "logs"
  ) => {
    setLoading(true);
    try {
      const res = await Backend.sshSystemdOps({ sessionId, action, unit });
      if (action === "logs") {
        setSelectedUnit(unit);
        setUnitLogs(res.logs || res.output || "");
      } else {
        onToast(`${unit}: ${action} OK`);
        await loadUnits();
      }
    } catch (e) {
      onToast(String(e));
    } finally {
      setLoading(false);
    }
  };

  const filtered = useMemo(() => {
    const q = filter.trim().toLowerCase();
    if (!q) return units;
    return units.filter(
      (u) =>
        u.unit.toLowerCase().includes(q) ||
        u.description.toLowerCase().includes(q)
    );
  }, [units, filter]);

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 8, flex: 1, minHeight: 0 }}>
      <div style={{ display: "flex", gap: 6, alignItems: "center" }}>
        <div className="fs-field-box" style={{ flex: 1, height: 27 }}>
          <Search size={12} color="var(--fs-muted)" />
          <input
            value={filter}
            onChange={(e) => setFilter(e.target.value)}
            placeholder="nginx.service / docker / redis…"
          />
        </div>
        <button
          type="button"
          className="fs-btn compact"
          disabled={loading}
          onClick={() => void loadUnits()}
        >
          <RefreshCw size={11} />
          <span>{t("db.refresh")}</span>
        </button>
      </div>

      <div
        style={{
          flex: 1,
          minHeight: 160,
          overflowY: "auto",
          borderRadius: 6,
          background: "var(--fs-listing)",
          padding: 6,
          display: "flex",
          flexDirection: "column",
          gap: 4,
        }}
      >
        {filtered.map((u) => {
          const running = u.activeState === "active";
          return (
            <div
              key={u.unit}
              style={{
                display: "flex",
                alignItems: "center",
                gap: 8,
                padding: "6px 8px",
                borderRadius: 5,
                background: "var(--fs-surface)",
                fontSize: 11.5,
              }}
            >
              <span
                className="fs-status-dot"
                style={{
                  background: running ? "var(--fs-good)" : "var(--fs-muted)",
                }}
              />
              <div style={{ flex: 1, minWidth: 0 }}>
                <div className="fs-mono" style={{ fontWeight: 600 }}>
                  {u.unit}
                </div>
                <div
                  style={{
                    fontSize: 10.5,
                    color: "var(--fs-muted)",
                    overflow: "hidden",
                    textOverflow: "ellipsis",
                    whiteSpace: "nowrap",
                  }}
                >
                  {u.subState} · {u.description}
                </div>
              </div>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => void runUnitAction(u.unit, "start")}
              >
                <Play size={10} />
              </button>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => void runUnitAction(u.unit, "restart")}
              >
                <RotateCw size={10} />
              </button>
              <button
                type="button"
                className="fs-btn compact"
                onClick={() => void runUnitAction(u.unit, "stop")}
              >
                <Square size={10} />
              </button>
              <button
                type="button"
                className="fs-btn compact"
                title={t("ops.systemdLogs")}
                onClick={() => void runUnitAction(u.unit, "logs")}
              >
                <FileText size={10} />
                <span>journalctl</span>
              </button>
            </div>
          );
        })}
      </div>

      {selectedUnit && (
        <div
          style={{
            height: 170,
            borderRadius: 6,
            background: "var(--fs-field)",
            border: "1px solid var(--fs-track)",
            padding: 8,
            display: "flex",
            flexDirection: "column",
            gap: 4,
          }}
        >
          <div style={{ display: "flex", justifyContent: "space-between", fontSize: 11 }}>
            <strong className="fs-mono">journalctl -u {selectedUnit}</strong>
            <button
              type="button"
              className="fs-btn compact"
              onClick={() => setSelectedUnit(null)}
            >
              {t("common.close")}
            </button>
          </div>
          <pre
            className="fs-mono"
            style={{
              flex: 1,
              margin: 0,
              overflow: "auto",
              fontSize: 10.5,
              whiteSpace: "pre-wrap",
            }}
          >
            {unitLogs || "—"}
          </pre>
        </div>
      )}
    </div>
  );
};
