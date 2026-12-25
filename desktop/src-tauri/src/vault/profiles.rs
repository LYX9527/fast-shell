//! `WorkbenchStore` Persistence: Profiles, Settings, Groups, Workspaces, Snippets, API Library, Tombstones & KV SQLite.

use super::{
    app_data_root, now_epoch_secs, read_json_or_default, write_json_atomic, ApiSavedRequest,
    CommandSnippet, ConnectionGroup, ConnectionProfile, SavedWorkspaceLayout, SecretVault,
    SyncStatusInfo, SyncTombstone, WorkbenchSettings, WorkbenchStore,
};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

impl WorkbenchStore {
    pub fn new() -> Self {
        let root = app_data_root();
        let _ = fs::create_dir_all(&root);
        Self {
            root,
            lock: Mutex::new(()),
        }
    }

    pub fn root_dir(&self) -> &Path {
        &self.root
    }

    fn profiles_path(&self) -> PathBuf {
        self.root.join("desktop_profiles.json")
    }

    fn settings_path(&self) -> PathBuf {
        self.root.join("desktop_settings.json")
    }

    fn snippets_path(&self) -> PathBuf {
        self.root.join("desktop_snippets.json")
    }

    fn api_requests_path(&self) -> PathBuf {
        self.root.join("desktop_api_requests.json")
    }

    fn groups_path(&self) -> PathBuf {
        self.root.join("desktop_groups.json")
    }

    fn workspaces_path(&self) -> PathBuf {
        self.root.join("desktop_workspaces.json")
    }

    fn api_library_path(&self) -> PathBuf {
        self.root.join("desktop_api_library.json")
    }

    fn known_hosts_path(&self) -> PathBuf {
        self.root.join("desktop_known_hosts.json")
    }

    fn tombstones_path(&self) -> PathBuf {
        self.root.join("desktop_tombstones.json")
    }

    fn sync_status_path(&self) -> PathBuf {
        self.root.join("desktop_sync_status.json")
    }

    fn kv_db_path(&self) -> PathBuf {
        self.root.join("desktop_kv.sqlite3")
    }

    fn open_kv_conn(&self) -> Result<rusqlite::Connection, String> {
        let conn = rusqlite::Connection::open(self.kv_db_path())
            .map_err(|e| format!("Failed to open KV store: {e}"))?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS kv (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            );",
        )
        .map_err(|e| format!("Failed to initialize KV table: {e}"))?;
        Ok(conn)
    }

    pub fn kv_get(&self, key: &str) -> Result<Option<String>, String> {
        let trimmed = key.trim();
        if trimmed.is_empty() {
            return Err("KV key cannot be empty".into());
        }
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.open_kv_conn()?;
        use rusqlite::OptionalExtension as _;
        conn.query_row("SELECT value FROM kv WHERE key = ?1", [trimmed], |row| {
            row.get::<_, String>(0)
        })
        .optional()
        .map_err(|e| format!("KV read error: {e}"))
    }

    pub fn kv_set(&self, key: &str, value: &str) -> Result<(), String> {
        let trimmed = key.trim();
        if trimmed.is_empty() {
            return Err("KV key cannot be empty".into());
        }
        if value.len() > 16 * 1024 * 1024 {
            return Err("KV value exceeds 16 MiB safety limit".into());
        }
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.open_kv_conn()?;
        conn.execute(
            "INSERT INTO kv (key, value, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            rusqlite::params![trimmed, value, now_epoch_secs() as i64],
        )
        .map_err(|e| format!("KV write error: {e}"))?;
        Ok(())
    }

    pub fn kv_dump_all(&self) -> Result<BTreeMap<String, String>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.open_kv_conn()?;
        let mut stmt = conn
            .prepare("SELECT key, value FROM kv ORDER BY key")
            .map_err(|e| e.to_string())?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .map_err(|e| e.to_string())?;
        let mut map = BTreeMap::new();
        for item in rows {
            let (k, v) = item.map_err(|e| e.to_string())?;
            map.insert(k, v);
        }
        Ok(map)
    }

    pub fn kv_restore_all(&self, entries: &BTreeMap<String, String>) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut conn = self.open_kv_conn()?;
        let tx = conn.transaction().map_err(|e| e.to_string())?;
        let ts = now_epoch_secs() as i64;
        for (k, v) in entries {
            let kt = k.trim();
            if kt.is_empty() {
                continue;
            }
            tx.execute(
                "INSERT INTO kv (key, value, updated_at) VALUES (?1, ?2, ?3)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
                rusqlite::params![kt, v, ts],
            )
            .map_err(|e| e.to_string())?;
        }
        tx.commit().map_err(|e| e.to_string())
    }

    fn load_tombstones_locked(&self) -> Vec<SyncTombstone> {
        const TOMBSTONE_RETENTION_SECS: u64 = 90 * 86_400;
        let now = now_epoch_secs();
        let raw: Vec<SyncTombstone> = read_json_or_default(&self.tombstones_path());
        let orig_len = raw.len();
        let mut dedup: BTreeMap<(String, String), SyncTombstone> = BTreeMap::new();
        for t in raw {
            let id = t.id.trim().to_string();
            let kind = t.kind.trim().to_ascii_lowercase();
            if id.is_empty() || kind.is_empty() {
                continue;
            }
            if now.saturating_sub(t.deleted_at) > TOMBSTONE_RETENTION_SECS {
                continue;
            }
            let key = (kind.clone(), id.clone());
            match dedup.get_mut(&key) {
                Some(existing) if t.deleted_at > existing.deleted_at => {
                    existing.deleted_at = t.deleted_at;
                }
                None => {
                    dedup.insert(
                        key,
                        SyncTombstone {
                            id,
                            kind,
                            deleted_at: t.deleted_at,
                        },
                    );
                }
                _ => {}
            }
        }
        let pruned: Vec<SyncTombstone> = dedup.into_values().collect();
        if pruned.len() != orig_len {
            let _ = write_json_atomic(&self.tombstones_path(), &pruned);
        }
        pruned
    }

    fn record_tombstones_locked(&self, entries: &[(String, String, u64)]) -> Result<Vec<SyncTombstone>, String> {
        let mut list = self.load_tombstones_locked();
        let mut changed = false;
        for (id, kind, ts) in entries {
            let clean_id = id.trim();
            let clean_kind = kind.trim().to_ascii_lowercase();
            if clean_id.is_empty() || clean_kind.is_empty() {
                continue;
            }
            let del_at = if *ts == 0 { now_epoch_secs() } else { *ts };
            if let Some(existing) = list
                .iter_mut()
                .find(|t| t.id == clean_id && t.kind == clean_kind)
            {
                if del_at > existing.deleted_at {
                    existing.deleted_at = del_at;
                    changed = true;
                }
            } else {
                list.push(SyncTombstone {
                    id: clean_id.to_string(),
                    kind: clean_kind,
                    deleted_at: del_at,
                });
                changed = true;
            }
        }
        if changed {
            write_json_atomic(&self.tombstones_path(), &list)?;
        }
        Ok(list)
    }

    fn clear_stale_tombstone_locked(&self, id: &str, kind: &str, updated_at: u64) {
        let clean_kind = kind.trim().to_ascii_lowercase();
        let mut list = self.load_tombstones_locked();
        let before = list.len();
        list.retain(|t| !(t.id == id && t.kind == clean_kind && updated_at > t.deleted_at));
        if list.len() != before {
            let _ = write_json_atomic(&self.tombstones_path(), &list);
        }
    }

    pub fn load_tombstones(&self) -> Vec<SyncTombstone> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        self.load_tombstones_locked()
    }

    pub fn record_tombstone(&self, id: &str, kind: &str) -> Result<Vec<SyncTombstone>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let ts = now_epoch_secs();
        self.record_tombstones_locked(&[(id.to_string(), kind.to_string(), ts)])
    }

    pub fn merge_tombstones(&self, incoming: &[SyncTombstone]) -> Result<Vec<SyncTombstone>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let pairs: Vec<(String, String, u64)> = incoming
            .iter()
            .map(|t| (t.id.clone(), t.kind.clone(), t.deleted_at))
            .collect();
        self.record_tombstones_locked(&pairs)
    }

    pub fn get_sync_status(&self) -> SyncStatusInfo {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut status: SyncStatusInfo = read_json_or_default(&self.sync_status_path());
        let settings: WorkbenchSettings = read_json_or_default(&self.settings_path());
        let profiles: Vec<ConnectionProfile> = read_json_or_default(&self.profiles_path());
        let groups: Vec<ConnectionGroup> = read_json_or_default(&self.groups_path());
        let snippets: Vec<CommandSnippet> = read_json_or_default(&self.snippets_path());
        let workspaces: Vec<SavedWorkspaceLayout> = read_json_or_default(&self.workspaces_path());
        let tombs = self.load_tombstones_locked();
        status.tombstone_count = tombs.len();
        status.profile_count = profiles.len();
        status.group_count = groups.len();
        status.snippet_count = snippets.len();
        status.workspace_count = workspaces.len();
        status.auto_pull_on_startup = settings.sync_auto_pull_on_startup;
        status.auto_push_on_change = settings.sync_auto_push_on_change;
        status
    }

    pub fn update_sync_status<F: FnOnce(&mut SyncStatusInfo)>(&self, updater: F) -> Result<SyncStatusInfo, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut status: SyncStatusInfo = read_json_or_default(&self.sync_status_path());
        updater(&mut status);
        write_json_atomic(&self.sync_status_path(), &status)?;
        Ok(status)
    }

    pub fn save_profiles_bulk(&self, profiles: &[ConnectionProfile]) -> Result<Vec<ConnectionProfile>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<ConnectionProfile> = read_json_or_default(&self.profiles_path());
        let tombs = self.load_tombstones_locked();
        let tomb_for = |id: &str| -> Option<u64> {
            tombs
                .iter()
                .find(|t| t.kind == "profile" && t.id == id)
                .map(|t| t.deleted_at)
        };
        let now = now_epoch_secs();
        for p in profiles {
            let mut item = p.clone();
            if item.updated_at == 0 {
                item.updated_at = now;
            }
            if let Some(del_at) = tomb_for(&item.id) {
                if del_at >= item.updated_at {
                    list.retain(|x| x.id != item.id);
                    continue;
                }
            }
            self.clear_stale_tombstone_locked(&item.id, "profile", item.updated_at);
            if let Some(existing) = list.iter_mut().find(|x| x.id == item.id) {
                if item.updated_at >= existing.updated_at {
                    *existing = item;
                }
            } else {
                list.push(item);
            }
        }
        list.retain(|x| tomb_for(&x.id).is_none_or(|del_at| x.updated_at > del_at));
        write_json_atomic(&self.profiles_path(), &list)?;
        Ok(list)
    }

    pub fn load_profiles(&self) -> Vec<ConnectionProfile> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.profiles_path())
    }

    pub fn save_profile(&self, mut profile: ConnectionProfile) -> Result<Vec<ConnectionProfile>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<ConnectionProfile> = read_json_or_default(&self.profiles_path());
        profile.updated_at = now_epoch_secs();
        self.clear_stale_tombstone_locked(&profile.id, "profile", profile.updated_at);
        if let Some(existing) = list.iter_mut().find(|p| p.id == profile.id) {
            *existing = profile;
        } else {
            list.push(profile);
        }
        write_json_atomic(&self.profiles_path(), &list)?;
        Ok(list)
    }

    pub fn delete_profile(&self, id: &str) -> Result<Vec<ConnectionProfile>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<ConnectionProfile> = read_json_or_default(&self.profiles_path());
        list.retain(|p| p.id != id);
        write_json_atomic(&self.profiles_path(), &list)?;
        let _ = self.record_tombstones_locked(&[(id.to_string(), "profile".to_string(), now_epoch_secs())]);
        let _ = SecretVault::delete(&format!("profile:{id}:password"));
        let _ = SecretVault::delete(&format!("profile:{id}:passphrase"));
        Ok(list)
    }

    pub fn load_settings(&self) -> WorkbenchSettings {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.settings_path())
    }

    pub fn save_settings(&self, settings: &WorkbenchSettings) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.settings_path(), settings)
    }

    pub fn load_snippets(&self) -> Vec<CommandSnippet> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.snippets_path())
    }

    pub fn save_snippets(&self, snippets: &[CommandSnippet]) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let prev: Vec<CommandSnippet> = read_json_or_default(&self.snippets_path());
        let now = now_epoch_secs();
        let mut normalized: Vec<CommandSnippet> = snippets.to_vec();
        for s in &mut normalized {
            if s.updated_at == 0 {
                s.updated_at = now;
            }
            self.clear_stale_tombstone_locked(&s.id, "snippet", s.updated_at);
        }
        let removed: Vec<(String, String, u64)> = prev
            .iter()
            .filter(|old| !normalized.iter().any(|cur| cur.id == old.id))
            .map(|old| (old.id.clone(), "snippet".to_string(), now))
            .collect();
        if !removed.is_empty() {
            let _ = self.record_tombstones_locked(&removed);
        }
        write_json_atomic(&self.snippets_path(), &normalized)
    }

    pub fn delete_snippet(&self, id: &str) -> Result<Vec<CommandSnippet>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<CommandSnippet> = read_json_or_default(&self.snippets_path());
        list.retain(|s| s.id != id);
        write_json_atomic(&self.snippets_path(), &list)?;
        let _ = self.record_tombstones_locked(&[(id.to_string(), "snippet".to_string(), now_epoch_secs())]);
        Ok(list)
    }

    pub fn replace_snippets_merged(&self, snippets: &[CommandSnippet]) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.snippets_path(), &snippets)
    }

    pub fn load_api_requests(&self) -> Vec<ApiSavedRequest> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.api_requests_path())
    }

    pub fn save_api_requests(&self, reqs: &[ApiSavedRequest]) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.api_requests_path(), &reqs)
    }

    pub fn load_groups(&self) -> Vec<ConnectionGroup> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.groups_path())
    }

    pub fn save_groups(&self, groups: &[ConnectionGroup]) -> Result<Vec<ConnectionGroup>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let prev: Vec<ConnectionGroup> = read_json_or_default(&self.groups_path());
        let now = now_epoch_secs();
        let mut normalized = groups.to_vec();
        for g in &mut normalized {
            if g.updated_at == 0 {
                g.updated_at = now;
            }
            self.clear_stale_tombstone_locked(&g.id, "group", g.updated_at);
        }
        let removed: Vec<(String, String, u64)> = prev
            .iter()
            .filter(|old| !normalized.iter().any(|cur| cur.id == old.id))
            .map(|old| (old.id.clone(), "group".to_string(), now))
            .collect();
        if !removed.is_empty() {
            let _ = self.record_tombstones_locked(&removed);
        }
        write_json_atomic(&self.groups_path(), &normalized)?;
        Ok(normalized)
    }

    pub fn replace_groups_merged(&self, groups: &[ConnectionGroup]) -> Result<Vec<ConnectionGroup>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.groups_path(), &groups)?;
        Ok(groups.to_vec())
    }

    pub fn load_workspaces(&self) -> Vec<SavedWorkspaceLayout> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.workspaces_path())
    }

    pub fn save_workspaces(
        &self,
        workspaces: &[SavedWorkspaceLayout],
    ) -> Result<Vec<SavedWorkspaceLayout>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let prev: Vec<SavedWorkspaceLayout> = read_json_or_default(&self.workspaces_path());
        let now = now_epoch_secs();
        let mut normalized = workspaces.to_vec();
        for w in &mut normalized {
            if w.updated_at == 0 {
                w.updated_at = now;
            }
            self.clear_stale_tombstone_locked(&w.id, "workspace", w.updated_at);
        }
        let removed: Vec<(String, String, u64)> = prev
            .iter()
            .filter(|old| !normalized.iter().any(|cur| cur.id == old.id))
            .map(|old| (old.id.clone(), "workspace".to_string(), now))
            .collect();
        if !removed.is_empty() {
            let _ = self.record_tombstones_locked(&removed);
        }
        write_json_atomic(&self.workspaces_path(), &normalized)?;
        Ok(normalized)
    }

    pub fn delete_workspace(&self, id: &str) -> Result<Vec<SavedWorkspaceLayout>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut list: Vec<SavedWorkspaceLayout> = read_json_or_default(&self.workspaces_path());
        list.retain(|w| w.id != id);
        write_json_atomic(&self.workspaces_path(), &list)?;
        let _ = self.record_tombstones_locked(&[(id.to_string(), "workspace".to_string(), now_epoch_secs())]);
        Ok(list)
    }

    pub fn replace_workspaces_merged(
        &self,
        workspaces: &[SavedWorkspaceLayout],
    ) -> Result<Vec<SavedWorkspaceLayout>, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.workspaces_path(), &workspaces)?;
        Ok(workspaces.to_vec())
    }

    pub fn load_api_library(&self) -> serde_json::Value {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        fs::read(self.api_library_path())
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_else(|| serde_json::Value::Null)
    }

    pub fn save_api_library(&self, value: &serde_json::Value) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        write_json_atomic(&self.api_library_path(), value)
    }

    pub fn load_known_hosts(&self) -> BTreeMap<String, String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        read_json_or_default(&self.known_hosts_path())
    }

    pub fn record_known_host(&self, host_port: &str, fingerprint: &str) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut map: BTreeMap<String, String> = read_json_or_default(&self.known_hosts_path());
        map.insert(host_port.to_string(), fingerprint.to_string());
        write_json_atomic(&self.known_hosts_path(), &map)
    }
}

