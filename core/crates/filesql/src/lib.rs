//! `fastshell-filesql`: Embedded DuckDB Federated SQL Analytics Engine.
//!
//! Replaces legacy hand-rolled PLAIN-only Parquet + truncated in-memory SQLite loaders with
//! a persistent session-scoped DuckDB engine supporting:
//! - Full Parquet (ZSTD, LZ4_RAW, SNAPPY, GZIP, DataPageV2, DELTA_BINARY_PACKED, Struct/List, Date/Timestamp/Decimal)
//! - CSV / TSV (`read_csv_auto`), JSON / NDJSON (`read_json_auto`), and Excel `.xlsx`/`.xls` (`calamine` + DuckDB `Appender`)
//! - Zero load-time silent truncation (100% exact aggregations across millions of rows; UI preview pagination only)
//! - Triple-alias table binding (`<semantic_name>`, `file_N`, and `tN`)
//! - Cross-source federation (`JOIN` across Local/SFTP files + S3/OSS objects + API JSON responses + SQL/ClickHouse/Mongo results)

pub mod arrow_convert;
pub mod daemon;
pub mod excel_loader;
pub mod json_ingest;
pub mod session;
pub mod types;

pub use excel_loader::{is_excel_file, list_workbook_sheets};
pub use json_ingest::extract_api_json_records;
pub use session::{sanitize_sql_identifier, FederatedDuckSession};
pub use types::{
    DbColumnInput, FederatedSourceKind, FileSqlColMeta, FileSqlQueryResult, FileSqlTableMeta,
    MountFileOptions, SessionRpcRequest, SessionRpcResponse, DEFAULT_PREVIEW_MAX_ROWS,
    HARD_CAP_PREVIEW_MAX_ROWS,
};

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

/// Thread-safe registry of named persistent `FederatedDuckSession`s for multi-tab hosts (Tauri / CLI / MCP).
#[derive(Default)]
pub struct FederatedSessionRegistry {
    sessions: Mutex<HashMap<String, Arc<Mutex<FederatedDuckSession>>>>,
}

impl FederatedSessionRegistry {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
        }
    }

    pub fn global() -> &'static FederatedSessionRegistry {
        static GLOBAL: OnceLock<FederatedSessionRegistry> = OnceLock::new();
        GLOBAL.get_or_init(FederatedSessionRegistry::new)
    }

    pub fn get_or_create(&self, session_key: &str) -> Result<Arc<Mutex<FederatedDuckSession>>, String> {
        let key = if session_key.trim().is_empty() {
            "default"
        } else {
            session_key.trim()
        };
        let mut guard = self
            .sessions
            .lock()
            .map_err(|_| "FederatedSessionRegistry lock poisoned".to_string())?;
        if let Some(existing) = guard.get(key) {
            return Ok(Arc::clone(existing));
        }
        let created = Arc::new(Mutex::new(FederatedDuckSession::new()?));
        guard.insert(key.to_string(), Arc::clone(&created));
        Ok(created)
    }

    pub fn close(&self, session_key: &str) -> bool {
        let key = if session_key.trim().is_empty() {
            "default"
        } else {
            session_key.trim()
        };
        self.sessions
            .lock()
            .ok()
            .and_then(|mut g| g.remove(key))
            .is_some()
    }
}
