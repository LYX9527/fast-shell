import React from "react";
import { save as saveFileDialog } from "@tauri-apps/plugin-dialog";
import { Database, Download, ExternalLink, Eye, Folder, Link2 } from "lucide-react";
import { Backend } from "../../api";
import { useI18n } from "../../i18n";
import type { S3ObjectItem, S3ObjectPreviewResult } from "../../types";
import { WorkbenchCheckbox } from "../common/WorkbenchControls";
import {
  isS3KeyFederatedQueryable,
  mountS3ObjectToFederatedSql,
} from "../filesql/federatedSqlBus";

export const S3ObjectTable: React.FC<{
  profileId: string;
  activeBucket: string;
  objects: S3ObjectItem[];
  selectedKeys: Set<string>;
  onToggleKey: (key: string, checked: boolean) => void;
  onEnterPrefix: (nextPrefix: string) => void;
  onPreview: (pv: S3ObjectPreviewResult) => void;
  onCopyPresignUrl: (key: string) => void;
  onPresignToApi: (key: string) => void;
  onToast: (msg: string) => void;
}> = ({
  profileId,
  activeBucket,
  objects,
  selectedKeys,
  onToggleKey,
  onEnterPrefix,
  onPreview,
  onCopyPresignUrl,
  onPresignToApi,
  onToast,
}) => {
  const { t } = useI18n();
  return (
    <table className="fs-grid-table">
      <thead>
        <tr>
          <th style={{ width: 28 }} />
          <th>Key / Folder</th>
          <th>Size</th>
          <th>Last Modified</th>
          <th style={{ textAlign: "right" }}>Actions</th>
        </tr>
      </thead>
      <tbody>
        {objects.map((obj) => (
          <tr key={obj.key}>
            <td>
              {!obj.isPrefix && (
                <WorkbenchCheckbox
                  checked={selectedKeys.has(obj.key)}
                  onChange={(on) => onToggleKey(obj.key, on)}
                />
              )}
            </td>
            <td className="fs-mono">
              {obj.isPrefix ? (
                <button
                  type="button"
                  className="fs-btn compact"
                  onClick={() => onEnterPrefix(obj.key)}
                >
                  <Folder size={12} color="var(--fs-accent)" />
                  <span>{obj.name || obj.key}</span>
                </button>
              ) : (
                <span>{obj.name || obj.key}</span>
              )}
            </td>
            <td className="fs-mono">
              {obj.isPrefix ? "—" : `${obj.sizeBytes} B`}
            </td>
            <td className="fs-mono">{obj.lastModified || "—"}</td>
            <td style={{ textAlign: "right" }}>
              {!obj.isPrefix && (
                <div style={{ display: "inline-flex", gap: 5 }}>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      const pv = await Backend.s3GetObjectPreview({
                        profileId,
                        bucket: activeBucket,
                        key: obj.key,
                      });
                      onPreview(pv);
                    }}
                  >
                    <Eye size={11} />
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    onClick={async () => {
                      const out = await saveFileDialog({
                        defaultPath: obj.name || obj.key.split("/").pop(),
                      });
                      if (out) {
                        await Backend.s3DownloadObject({
                          profileId,
                          bucket: activeBucket,
                          key: obj.key,
                          localPath: out,
                        });
                        onToast(out);
                      }
                    }}
                  >
                    <Download size={11} />
                  </button>
                  {isS3KeyFederatedQueryable(obj.key) && (
                    <button
                      type="button"
                      className="fs-btn fs-btn-primary compact"
                      title={t("用联邦 SQL (DuckDB) 查询此对象")}
                      onClick={() =>
                        void mountS3ObjectToFederatedSql({
                          profileId,
                          bucket: activeBucket,
                          key: obj.key,
                          onToast,
                        }).catch((e) => onToast(String(e)))
                      }
                    >
                      <Database size={11} />
                      <span>{t("用联邦 SQL (DuckDB) 查询")}</span>
                    </button>
                  )}
                  <button
                    type="button"
                    className="fs-btn compact"
                    title={t("复制预签名 URL (1h)")}
                    onClick={() => onCopyPresignUrl(obj.key)}
                  >
                    <Link2 size={11} />
                    <span>{t("复制预签名 URL")}</span>
                  </button>
                  <button
                    type="button"
                    className="fs-btn compact"
                    title={t("s3.presignToApi")}
                    onClick={() => onPresignToApi(obj.key)}
                  >
                    <ExternalLink size={11} />
                    <span>{t("s3.presignToApi")}</span>
                  </button>
                </div>
              )}
            </td>
          </tr>
        ))}
      </tbody>
    </table>
  );
};
