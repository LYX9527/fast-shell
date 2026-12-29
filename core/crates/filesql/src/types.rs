use serde::{Deserialize, Serialize};

/// Default maximum preview rows returned to UI grids while keeping 100% full-dataset
/// precision inside DuckDB aggregations, joins, filters, and window functions.
pub const DEFAULT_PREVIEW_MAX_ROWS: usize = 5_000;
pub const HARD_CAP_PREVIEW_MAX_ROWS: usize = 50_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FederatedSourceKind {
    Local,
    Sftp,
    S3,
    Api,
    Db,
}

impl FederatedSourceKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Sftp => "sftp",
            Self::S3 => "s3",
            Self::Api => "api",
            Self::Db => "db",
        }
    }

    pub fn parse_opt(raw: Option<&str>) -> Self {
        match raw.unwrap_or("local").trim().to_ascii_lowercase().as_str() {
            "sftp" => Self::Sftp,
            "s3" | "oss" | "cos" | "r2" | "minio" => Self::S3,
            "api" | "http" | "rest" | "graphql" => Self::Api,
            "db" | "sql" | "database" | "clickhouse" | "mongo" | "mongodb" => Self::Db,
            _ => Self::Local,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSqlColMeta {
    pub name: String,
    pub data_type: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSqlTableMeta {
    /// 1-based ordinal in the federated session (`1` -> `file_1` & `t1`).
    pub ordinal: usize,
    /// Primary sanitized semantic table name (e.g. `orders_2026`, `s3_events`, `api_users`, `db_orders`).
    pub alias: String,
    /// Positional alias `file_N` (`file_1`, `file_2`, ...).
    pub file_alias: String,
    /// Short positional alias `tN` (`t1`, `t2`, ...).
    pub short_alias: String,
    /// All active SQL view aliases bound to this dataset.
    pub aliases: Vec<String>,
    /// Source category: `"local"`, `"sftp"`, `"s3"`, `"api"`, `"db"`.
    pub source_kind: String,
    /// Canonical path or URI (`"/path/to/a.parquet"`, `"s3://bucket/key"`, `"api://users"`, `"db://orders"`).
    pub file_path: String,
    /// Human-readable source badge text.
    pub display_source: String,
    /// Format label (`"Parquet"`, `"CSV"`, `"TSV"`, `"JSON"`, `"JSONL"`, `"Excel"`, `"API JSON"`, `"DB Result"`).
    pub format: String,
    /// Discovered DuckDB column names and logical types.
    pub columns: Vec<FileSqlColMeta>,
    /// Exact row count of the mounted dataset (never silently truncated!).
    pub row_count_hint: Option<usize>,
    /// Available worksheet names when the source is an Excel workbook.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sheets: Vec<String>,
    /// Currently mounted worksheet name when the source is an Excel workbook.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_sheet: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileSqlQueryResult {
    pub columns: Vec<String>,
    pub column_types: Vec<FileSqlColMeta>,
    pub rows: Vec<Vec<serde_json::Value>>,
    pub tables: Vec<FileSqlTableMeta>,
    pub elapsed_ms: u64,
    /// True when the query output had more rows than `max_rows` UI preview limit.
    /// Underlying aggregations (`COUNT`, `SUM`, `AVG`, `GROUP BY`, `JOIN`) ALWAYS run on 100% of rows!
    pub truncated: bool,
    pub result_truncated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub affected_rows: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MountFileOptions {
    pub path: String,
    #[serde(default)]
    pub preferred_alias: Option<String>,
    #[serde(default)]
    pub source_kind: Option<String>,
    #[serde(default)]
    pub display_source: Option<String>,
    #[serde(default)]
    pub sheet_name: Option<String>,
    /// When true, `FederatedDuckSession` takes ownership of `path` as a staged temp file
    /// and deletes it on unmount or session drop.
    #[serde(default)]
    pub owned_temp_file: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DbColumnInput {
    pub name: String,
    #[serde(default)]
    pub data_type: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum SessionRpcRequest {
    #[serde(rename_all = "camelCase")]
    MountFile {
        path: String,
        #[serde(default)]
        preferred_alias: Option<String>,
        #[serde(default)]
        source_kind: Option<String>,
        #[serde(default)]
        display_source: Option<String>,
        #[serde(default)]
        sheet_name: Option<String>,
        #[serde(default)]
        owned_temp_file: bool,
    },
    #[serde(rename_all = "camelCase")]
    MountApiJson {
        name: String,
        json_body: String,
        #[serde(default)]
        display_source: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    MountDbResult {
        name: String,
        columns: Vec<DbColumnInput>,
        rows: Vec<Vec<serde_json::Value>>,
        #[serde(default)]
        display_source: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    Unmount {
        alias: String,
    },
    Clear,
    ListTables,
    #[serde(rename_all = "camelCase")]
    ListExcelSheets {
        path: String,
    },
    #[serde(rename_all = "camelCase")]
    Query {
        sql: String,
        #[serde(default)]
        max_rows: Option<usize>,
        #[serde(default)]
        sync_files: Option<Vec<String>>,
    },
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionRpcResponse<T: Serialize> {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<T>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl<T: Serialize> SessionRpcResponse<T> {
    pub fn success(data: T) -> Self {
        Self {
            ok: true,
            data: Some(data),
            error: None,
        }
    }
}

pub fn error_response_json(msg: impl Into<String>) -> String {
    serde_json::json!({
        "ok": false,
        "error": msg.into(),
    })
    .to_string()
}
