//! Master-Password E2EE Backup (`FSBK1`: Argon2id + AES-256-GCM) & LWW Tombstone State Merge.

use super::{json_id_str, now_epoch_secs, write_bytes_atomic};
use crate::ssh_ops_vault::{
    keys_dir, load_private_key_bytes_from_path_or_vault, vault_ssh_key_uri, SshVaultKeyItem,
    SSH_KEY_VAULT_KV_KEY,
};
use crate::vault::{
    ApiSavedRequest, CommandSnippet, ConnectionGroup, ConnectionProfile, SavedWorkspaceLayout,
    SecretVault, SyncTombstone, WorkbenchSettings, WorkbenchStore,
};
use aes_gcm::{
    aead::{Aead, KeyInit as AeadKeyInit},
    Aes256Gcm, Key, Nonce,
};
use argon2::Argon2;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use ssh_key::{getrandom::SysRng, rand_core::TryRng};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::Path;

// ============================================================================
// 2. MASTER-PASSWORD E2EE BACKUP (`FSBK1`) & MULTI-CLOUD ZERO-KNOWLEDGE SYNC
// ============================================================================

pub const FSBK1_MAGIC: &str = "FSBK1";
pub const DEFAULT_SYNC_FILENAME: &str = "fastshell-sync.fsbackup";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Fsbk1Envelope {
    pub magic: String,
    pub kdf: String,
    pub salt_base64: String,
    pub nonce_base64: String,
    pub ciphertext_base64: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FsBackupSshVaultKey {
    pub id: String,
    pub name: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub public_key: String,
    #[serde(default)]
    pub private_key_pem: String,
    #[serde(default)]
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FsBackupPayload {
    pub version: u32,
    #[serde(default)]
    pub exported_at: u64,
    #[serde(default)]
    pub created_at: u64,
    #[serde(default)]
    pub groups: Vec<ConnectionGroup>,
    #[serde(default)]
    pub profiles: Vec<ConnectionProfile>,
    #[serde(default)]
    pub secrets: BTreeMap<String, String>,
    #[serde(default)]
    pub ssh_vault_keys: Vec<FsBackupSshVaultKey>,
    #[serde(default)]
    pub api_collections: Vec<serde_json::Value>,
    #[serde(default)]
    pub api_environments: Vec<serde_json::Value>,
    #[serde(default)]
    pub saved_sql_queries: Vec<serde_json::Value>,
    #[serde(default)]
    pub snippets: Vec<CommandSnippet>,
    #[serde(default)]
    pub workspaces: Vec<SavedWorkspaceLayout>,
    #[serde(default)]
    pub tombstones: Vec<SyncTombstone>,
    #[serde(default)]
    pub settings: WorkbenchSettings,
    #[serde(default)]
    pub api_requests: Vec<ApiSavedRequest>,
    #[serde(default)]
    pub api_library: serde_json::Value,
    #[serde(default)]
    pub kv: BTreeMap<String, String>,
    #[serde(default)]
    pub managed_ssh_keys: BTreeMap<String, String>,
    #[serde(default)]
    pub extra_state_json: Option<String>,
}

fn derive_argon2id_key(master_password: &str, salt: &[u8]) -> Result<[u8; 32], String> {
    if master_password.is_empty() {
        return Err("Master password cannot be empty".into());
    }
    let mut key_bytes = [0u8; 32];
    Argon2::default()
        .hash_password_into(master_password.as_bytes(), salt, &mut key_bytes)
        .map_err(|e| format!("Argon2id key derivation failed: {e}"))?;
    Ok(key_bytes)
}

fn collect_api_secret_ids(value: &serde_json::Value, out: &mut HashSet<String>) {
    match value {
        serde_json::Value::Object(map) => {
            for (k, v) in map {
                if (k.eq_ignore_ascii_case("secretId") || k.eq_ignore_ascii_case("secret_id"))
                    && v.as_str().is_some_and(|s| !s.trim().is_empty())
                {
                    out.insert(v.as_str().unwrap().trim().to_string());
                } else {
                    collect_api_secret_ids(v, out);
                }
            }
        }
        serde_json::Value::Array(arr) => {
            for item in arr {
                collect_api_secret_ids(item, out);
            }
        }
        _ => {}
    }
}

const SAVED_SQL_KV_KEYS: &[&str] = &["saved_sql_queries", "db_saved_queries", "sql_saved_queries"];

fn extract_saved_sql_queries_from_sources(
    kv: &BTreeMap<String, String>,
    extra_state_json: Option<&str>,
) -> Vec<serde_json::Value> {
    let mut by_id: BTreeMap<String, serde_json::Value> = BTreeMap::new();
    let mut anon = Vec::new();
    let mut push_arr = |arr: &[serde_json::Value]| {
        for item in arr {
            if let Some(id) = json_id_str(item, &["id"]) {
                by_id.insert(id, item.clone());
            } else {
                anon.push(item.clone());
            }
        }
    };
    for k in SAVED_SQL_KV_KEYS {
        if let Some(raw) = kv.get(*k) {
            if let Ok(serde_json::Value::Array(arr)) = serde_json::from_str::<serde_json::Value>(raw) {
                push_arr(&arr);
            }
        }
    }
    if let Some(extra_raw) = extra_state_json {
        if let Ok(val) = serde_json::from_str::<serde_json::Value>(extra_raw) {
            if let Some(arr) = val
                .get("savedSqlQueries")
                .or_else(|| val.get("sqlQueries"))
                .and_then(|v| v.as_array())
            {
                push_arr(arr);
            }
        }
    }
    let mut out: Vec<serde_json::Value> = by_id.into_values().collect();
    out.extend(anon);
    out
}

fn json_item_updated_at(val: &serde_json::Value) -> u64 {
    val.get("updatedAt")
        .or_else(|| val.get("updated_at"))
        .or_else(|| val.get("timestamp"))
        .and_then(|v| v.as_u64())
        .unwrap_or(0)
}

fn tomb_deleted_at(tombs: &[SyncTombstone], kinds: &[&str], id: &str) -> Option<u64> {
    tombs
        .iter()
        .filter(|t| t.id == id && kinds.iter().any(|k| t.kind.eq_ignore_ascii_case(k)))
        .map(|t| t.deleted_at)
        .max()
}

fn merge_json_entities_lww(
    local: &[serde_json::Value],
    incoming: &[serde_json::Value],
    tombs: &[SyncTombstone],
    tomb_kinds: &[&str],
) -> Vec<serde_json::Value> {
    let mut order: Vec<String> = Vec::new();
    let mut map: HashMap<String, serde_json::Value> = HashMap::new();
    let mut unkeyed: Vec<serde_json::Value> = Vec::new();

    for item in local {
        if let Some(id) = json_id_str(item, &["id"]) {
            let ts = json_item_updated_at(item);
            if tomb_deleted_at(tombs, tomb_kinds, &id).is_some_and(|del| del >= ts && del > 0) {
                continue;
            }
            order.push(id.clone());
            map.insert(id, item.clone());
        } else {
            unkeyed.push(item.clone());
        }
    }

    for item in incoming {
        if let Some(id) = json_id_str(item, &["id"]) {
            let inc_ts = json_item_updated_at(item);
            if tomb_deleted_at(tombs, tomb_kinds, &id).is_some_and(|del| del >= inc_ts && del > 0) {
                map.remove(&id);
                continue;
            }
            if let Some(existing) = map.get(&id) {
                let loc_ts = json_item_updated_at(existing);
                if inc_ts >= loc_ts {
                    map.insert(id, item.clone());
                }
            } else {
                order.push(id.clone());
                map.insert(id, item.clone());
            }
        } else if !unkeyed.contains(item) {
            unkeyed.push(item.clone());
        }
    }

    let mut out = Vec::with_capacity(order.len() + unkeyed.len());
    for id in order {
        if let Some(v) = map.remove(&id) {
            out.push(v);
        }
    }
    out.extend(unkeyed);
    out
}

fn merge_api_collection_tree_lww(
    local: &[serde_json::Value],
    incoming: &[serde_json::Value],
    tombs: &[SyncTombstone],
) -> Vec<serde_json::Value> {
    let mut order: Vec<String> = Vec::new();
    let mut local_map: HashMap<String, serde_json::Value> = HashMap::new();
    for c in local {
        if let Some(id) = json_id_str(c, &["id"]) {
            let ts = json_item_updated_at(c);
            if tomb_deleted_at(tombs, &["api_collection", "apicollection"], &id)
                .is_some_and(|del| del >= ts && del > 0)
            {
                continue;
            }
            order.push(id.clone());
            local_map.insert(id, c.clone());
        }
    }

    for inc in incoming {
        let Some(id) = json_id_str(inc, &["id"]) else {
            continue;
        };
        let inc_ts = json_item_updated_at(inc);
        if tomb_deleted_at(tombs, &["api_collection", "apicollection"], &id)
            .is_some_and(|del| del >= inc_ts && del > 0)
        {
            local_map.remove(&id);
            continue;
        }
        if let Some(loc) = local_map.get(&id).cloned() {
            let loc_ts = json_item_updated_at(&loc);
            let mut base = if inc_ts >= loc_ts { inc.clone() } else { loc.clone() };
            let loc_reqs = loc
                .get("requests")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let inc_reqs = inc
                .get("requests")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let merged_reqs = merge_json_entities_lww(
                &loc_reqs,
                &inc_reqs,
                tombs,
                &["api_request", "apirequest"],
            );
            let loc_folders = loc
                .get("folders")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let inc_folders = inc
                .get("folders")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let merged_folders = merge_api_collection_tree_lww(&loc_folders, &inc_folders, tombs);
            if let Some(obj) = base.as_object_mut() {
                obj.insert("requests".into(), serde_json::Value::Array(merged_reqs));
                obj.insert("folders".into(), serde_json::Value::Array(merged_folders));
            }
            local_map.insert(id, base);
        } else {
            // Also prune tombstoned nested requests on newly arrived collection
            let mut clean_inc = inc.clone();
            if let Some(inc_reqs) = inc.get("requests").and_then(|v| v.as_array()) {
                let filtered =
                    merge_json_entities_lww(&[], inc_reqs, tombs, &["api_request", "apirequest"]);
                if let Some(obj) = clean_inc.as_object_mut() {
                    obj.insert("requests".into(), serde_json::Value::Array(filtered));
                }
            }
            order.push(id.clone());
            local_map.insert(id, clean_inc);
        }
    }

    let mut out = Vec::with_capacity(order.len());
    for id in order {
        if let Some(v) = local_map.remove(&id) {
            out.push(v);
        }
    }
    out
}

pub(super) fn build_encrypted_fsbackup_bytes(
    store: &WorkbenchStore,
    master_password: &str,
    extra_state_json: Option<String>,
) -> Result<Vec<u8>, String> {
    if master_password.trim().is_empty() {
        return Err("Master password is required to encrypt backup".into());
    }

    let profiles = store.load_profiles();
    let groups = store.load_groups();
    let settings = store.load_settings();
    let workspaces = store.load_workspaces();
    let snippets = store.load_snippets();
    let api_requests = store.load_api_requests();
    let api_library = store.load_api_library();
    let tombstones = store.load_tombstones();
    let kv = store.kv_dump_all().unwrap_or_default();

    let api_collections = api_library
        .get("collections")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let api_environments = api_library
        .get("environments")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let saved_sql_queries =
        extract_saved_sql_queries_from_sources(&kv, extra_state_json.as_deref());

    let mut secret_accounts: HashSet<String> = HashSet::new();
    secret_accounts.insert("global:ai_api_key".into());
    secret_accounts.insert("global:embedding_api_key".into());
    secret_accounts.insert("api_secret:sync_webdav_password".into());
    secret_accounts.insert("api_secret:sync_s3_secret_key".into());
    for p in &profiles {
        secret_accounts.insert(format!("profile:{}:password", p.id));
        secret_accounts.insert(format!("profile:{}:passphrase", p.id));
        secret_accounts.insert(format!("profile:{}:sentinelPassword", p.id));
        secret_accounts.insert(format!("profile:{}:schemaRegistryPassword", p.id));
        secret_accounts.insert(format!("profile:{}:schemaRegistryBearerToken", p.id));
        for hop in &p.ssh_hops {
            let sid = hop.secret_id.trim();
            if !sid.is_empty() {
                secret_accounts.insert(sid.to_string());
                secret_accounts.insert(format!("profile:{sid}:password"));
                secret_accounts.insert(format!("profile:{sid}:passphrase"));
            }
        }
    }

    let mut api_sec_ids = HashSet::new();
    collect_api_secret_ids(&api_library, &mut api_sec_ids);
    for id in api_sec_ids {
        secret_accounts.insert(format!("api_secret:{id}"));
    }

    let mut managed_ssh_keys = BTreeMap::new();
    let mut ssh_vault_keys = Vec::new();
    if let Some(vault_json) = kv.get(SSH_KEY_VAULT_KV_KEY) {
        if let Ok(items) = serde_json::from_str::<Vec<SshVaultKeyItem>>(vault_json) {
            for item in items {
                let vault_acc = format!("ssh_key_vault:{}:private_key", item.id);
                secret_accounts.insert(vault_acc.clone());
                let key_content = SecretVault::get(&vault_acc)
                    .ok()
                    .flatten()
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| {
                        load_private_key_bytes_from_path_or_vault(&item.private_key_path)
                            .ok()
                            .and_then(|b| String::from_utf8(b).ok())
                    })
                    .unwrap_or_default();
                if !key_content.trim().is_empty() {
                    managed_ssh_keys.insert(item.id.clone(), key_content.clone());
                }
                ssh_vault_keys.push(FsBackupSshVaultKey {
                    id: item.id,
                    name: item.name,
                    algorithm: item.algorithm,
                    fingerprint: item.fingerprint,
                    public_key: item.public_key,
                    private_key_pem: key_content,
                    created_at: item.created_at,
                });
            }
        }
    }

    let mut secrets = BTreeMap::new();
    for acc in secret_accounts {
        if let Ok(Some(val)) = SecretVault::get(&acc) {
            if !val.is_empty() {
                secrets.insert(acc, val);
            }
        }
    }

    let now_ts = now_epoch_secs();
    let payload = FsBackupPayload {
        version: 2,
        exported_at: now_ts,
        created_at: now_ts,
        groups,
        profiles,
        secrets,
        ssh_vault_keys,
        api_collections,
        api_environments,
        saved_sql_queries,
        snippets,
        workspaces,
        tombstones,
        settings,
        api_requests,
        api_library,
        kv,
        managed_ssh_keys,
        extra_state_json,
    };

    let plaintext =
        serde_json::to_vec(&payload).map_err(|e| format!("Backup serialization failed: {e}"))?;

    let mut salt = [0u8; 16];
    let mut nonce_bytes = [0u8; 12];
    let mut rng = SysRng;
    rng.try_fill_bytes(&mut salt)
        .map_err(|e| format!("OS CSPRNG error: {e}"))?;
    rng.try_fill_bytes(&mut nonce_bytes)
        .map_err(|e| format!("OS CSPRNG error: {e}"))?;

    let key_bytes = derive_argon2id_key(master_password, &salt)?;
    let key = Key::<Aes256Gcm>::from(key_bytes);
    let cipher = Aes256Gcm::new(&key);
    let nonce = Nonce::from(nonce_bytes);
    let ciphertext = cipher
        .encrypt(&nonce, plaintext.as_slice())
        .map_err(|_| "AES-256-GCM encryption failed".to_string())?;

    let b64 = base64::engine::general_purpose::STANDARD;
    let envelope = Fsbk1Envelope {
        magic: FSBK1_MAGIC.to_string(),
        kdf: "argon2id".to_string(),
        salt_base64: b64.encode(salt),
        nonce_base64: b64.encode(nonce_bytes),
        ciphertext_base64: b64.encode(ciphertext),
    };

    serde_json::to_vec_pretty(&envelope)
        .map_err(|e| format!("Failed to encode FSBK1 envelope: {e}"))
}

pub(super) fn decrypt_and_restore_fsbackup_bytes(
    store: &WorkbenchStore,
    envelope_bytes: &[u8],
    master_password: &str,
) -> Result<serde_json::Value, String> {
    if master_password.trim().is_empty() {
        return Err("Master password is required to decrypt backup".into());
    }
    let envelope: Fsbk1Envelope = serde_json::from_slice(envelope_bytes)
        .map_err(|e| format!("Invalid .fsbackup FSBK1 envelope JSON: {e}"))?;
    if envelope.magic != FSBK1_MAGIC {
        return Err(format!(
            "Unsupported backup envelope magic '{}' (expected '{FSBK1_MAGIC}')",
            envelope.magic
        ));
    }
    if !envelope.kdf.eq_ignore_ascii_case("argon2id") {
        return Err(format!("Unsupported KDF '{}' in FSBK1 envelope", envelope.kdf));
    }

    let b64 = base64::engine::general_purpose::STANDARD;
    let salt = b64
        .decode(envelope.salt_base64.trim())
        .map_err(|e| format!("Invalid saltBase64 in backup: {e}"))?;
    if salt.len() < 8 {
        return Err("Salt in FSBK1 envelope is too short".into());
    }
    let nonce_vec = b64
        .decode(envelope.nonce_base64.trim())
        .map_err(|e| format!("Invalid nonceBase64 in backup: {e}"))?;
    let nonce_bytes: [u8; 12] = nonce_vec
        .try_into()
        .map_err(|_| "Invalid AES-256-GCM nonce length (expected 12 bytes)".to_string())?;
    let ciphertext = b64
        .decode(envelope.ciphertext_base64.trim())
        .map_err(|e| format!("Invalid ciphertextBase64 in backup: {e}"))?;

    let key_bytes = derive_argon2id_key(master_password, &salt)?;
    let key = Key::<Aes256Gcm>::from(key_bytes);
    let cipher = Aes256Gcm::new(&key);
    let nonce = Nonce::from(nonce_bytes);
    let plaintext = cipher
        .decrypt(&nonce, ciphertext.as_slice())
        .map_err(|_| "Decryption failed: incorrect master password or tampered backup".to_string())?;

    let mut payload: FsBackupPayload = serde_json::from_slice(&plaintext)
        .map_err(|e| format!("Decrypted backup payload JSON is malformed: {e}"))?;

    // 1. Merge tombstones first (auto-pruning > 90 days) so all subsequent entity merges respect deletions
    let tombs = store.merge_tombstones(&payload.tombstones)?;

    // Fold v2 `sshVaultKeys` into `managed_ssh_keys` & KV metadata seamlessly (while supporting v1 archives!)
    for vk in &payload.ssh_vault_keys {
        if !vk.private_key_pem.trim().is_empty() {
            payload
                .managed_ssh_keys
                .entry(vk.id.clone())
                .or_insert_with(|| vk.private_key_pem.clone());
        }
    }

    // 2. Restore managed SSH keys directly into encrypted `SecretVault` (`vault://ssh_key_vault/<id>`)
    //    without writing plaintext `.key` files on disk, and remap `private_key_path` across machines/OSes!
    let local_keys_dir = keys_dir(store);
    let mut remapped_key_paths: HashMap<String, String> = HashMap::new();
    if !payload.managed_ssh_keys.is_empty() {
        for (id, pem) in &payload.managed_ssh_keys {
            if tomb_deleted_at(&tombs, &["ssh_key", "sshkey"], id).is_some() {
                continue;
            }
            let safe_id: String = id
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
                .collect();
            if safe_id.is_empty() {
                continue;
            }
            if SecretVault::set(&format!("ssh_key_vault:{safe_id}:private_key"), pem).is_ok() {
                let legacy_file = local_keys_dir.join(format!("{safe_id}.key"));
                if legacy_file.is_file() {
                    let _ = fs::remove_file(&legacy_file);
                }
                remapped_key_paths.insert(safe_id.clone(), vault_ssh_key_uri(&safe_id));
            }
        }
    }

    let local_kv = store.kv_dump_all().unwrap_or_default();
    let mut merged_ssh_items: Vec<SshVaultKeyItem> = local_kv
        .get(SSH_KEY_VAULT_KV_KEY)
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    let mut incoming_ssh_items: Vec<SshVaultKeyItem> = payload
        .kv
        .get(SSH_KEY_VAULT_KV_KEY)
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    for vk in &payload.ssh_vault_keys {
        if !incoming_ssh_items.iter().any(|x| x.id == vk.id) {
            let kp = remapped_key_paths
                .get(&vk.id)
                .cloned()
                .unwrap_or_else(|| vault_ssh_key_uri(&vk.id));
            incoming_ssh_items.push(SshVaultKeyItem {
                id: vk.id.clone(),
                name: vk.name.clone(),
                algorithm: vk.algorithm.clone(),
                fingerprint: vk.fingerprint.clone(),
                public_key: vk.public_key.clone(),
                private_key_path: kp,
                created_at: vk.created_at,
            });
        }
    }
    let mut old_to_new: HashMap<String, String> = HashMap::new();
    for mut item in incoming_ssh_items {
        if let Some(new_path) = remapped_key_paths.get(&item.id) {
            if item.private_key_path != *new_path {
                old_to_new.insert(item.private_key_path.clone(), new_path.clone());
                item.private_key_path = new_path.clone();
            }
        }
        if let Some(existing) = merged_ssh_items.iter_mut().find(|x| x.id == item.id) {
            if item.created_at >= existing.created_at {
                *existing = item;
            }
        } else {
            merged_ssh_items.push(item);
        }
    }
    merged_ssh_items.retain(|k| {
        tomb_deleted_at(&tombs, &["ssh_key", "sshkey"], &k.id)
            .is_none_or(|del| k.created_at > del)
    });
    for prof in &mut payload.profiles {
        if let Some(np) = old_to_new.get(&prof.file_path) {
            prof.file_path = np.clone();
        }
    }

    // 3. Entity-level LWW + Tombstone merge for ConnectionGroups
    let mut merged_groups = store.load_groups();
    for g in &payload.groups {
        if tomb_deleted_at(&tombs, &["group"], &g.id)
            .is_some_and(|del| del >= g.updated_at && del > 0)
        {
            merged_groups.retain(|eg| eg.id != g.id);
            continue;
        }
        if let Some(existing) = merged_groups.iter_mut().find(|eg| eg.id == g.id) {
            if g.updated_at >= existing.updated_at {
                *existing = g.clone();
            }
        } else {
            merged_groups.push(g.clone());
        }
    }
    merged_groups.retain(|g| {
        tomb_deleted_at(&tombs, &["group"], &g.id)
            .is_none_or(|del| g.updated_at > del || del == 0)
    });
    store.replace_groups_merged(&merged_groups)?;

    // 4. Entity-level LWW + Tombstone merge for ConnectionProfiles
    let merged_profiles = store.save_profiles_bulk(&payload.profiles)?;

    // 5. Entity-level LWW + Tombstone merge for CommandSnippets (never wipe local unsynced!)
    let mut merged_snippets = store.load_snippets();
    for s in &payload.snippets {
        if tomb_deleted_at(&tombs, &["snippet"], &s.id)
            .is_some_and(|del| del >= s.updated_at && del > 0)
        {
            merged_snippets.retain(|es| es.id != s.id);
            continue;
        }
        if let Some(existing) = merged_snippets.iter_mut().find(|es| es.id == s.id) {
            if s.updated_at >= existing.updated_at {
                *existing = s.clone();
            }
        } else {
            merged_snippets.push(s.clone());
        }
    }
    merged_snippets.retain(|s| {
        tomb_deleted_at(&tombs, &["snippet"], &s.id)
            .is_none_or(|del| s.updated_at > del || del == 0)
    });
    store.replace_snippets_merged(&merged_snippets)?;

    // 6. Entity-level LWW + Tombstone merge for SavedWorkspaceLayouts (never wipe local unsynced!)
    let mut merged_workspaces = store.load_workspaces();
    for w in &payload.workspaces {
        if tomb_deleted_at(&tombs, &["workspace"], &w.id)
            .is_some_and(|del| del >= w.updated_at && del > 0)
        {
            merged_workspaces.retain(|ew| ew.id != w.id);
            continue;
        }
        if let Some(existing) = merged_workspaces.iter_mut().find(|ew| ew.id == w.id) {
            if w.updated_at >= existing.updated_at {
                *existing = w.clone();
            }
        } else {
            merged_workspaces.push(w.clone());
        }
    }
    merged_workspaces.retain(|w| {
        tomb_deleted_at(&tombs, &["workspace"], &w.id)
            .is_none_or(|del| w.updated_at > del || del == 0)
    });
    store.replace_workspaces_merged(&merged_workspaces)?;

    // 7. Entity-level LWW + Tombstone merge for API Collections, Environments & Saved Requests (never wipe local unsynced!)
    let local_api_lib = store.load_api_library();
    let loc_colls = local_api_lib
        .get("collections")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let inc_colls = if !payload.api_collections.is_empty() {
        payload.api_collections.clone()
    } else {
        payload
            .api_library
            .get("collections")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default()
    };
    let merged_colls = merge_api_collection_tree_lww(&loc_colls, &inc_colls, &tombs);

    let loc_envs = local_api_lib
        .get("environments")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let inc_envs = if !payload.api_environments.is_empty() {
        payload.api_environments.clone()
    } else {
        payload
            .api_library
            .get("environments")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default()
    };
    let merged_envs = merge_json_entities_lww(
        &loc_envs,
        &inc_envs,
        &tombs,
        &["api_environment", "apienvironment"],
    );

    let loc_hist = local_api_lib
        .get("history")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let inc_hist = payload
        .api_library
        .get("history")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let mut merged_hist = merge_json_entities_lww(&loc_hist, &inc_hist, &tombs, &["api_history"]);
    if merged_hist.len() > 200 {
        merged_hist.truncate(200);
    }
    if !merged_colls.is_empty() || !merged_envs.is_empty() || !merged_hist.is_empty() || !local_api_lib.is_null() {
        let _ = store.save_api_library(&serde_json::json!({
            "collections": merged_colls,
            "environments": merged_envs,
            "history": merged_hist,
        }));
    }

    let mut merged_api_reqs = store.load_api_requests();
    for r in &payload.api_requests {
        if tomb_deleted_at(&tombs, &["api_request", "apirequest"], &r.id).is_some() {
            merged_api_reqs.retain(|er| er.id != r.id);
            continue;
        }
        if let Some(existing) = merged_api_reqs.iter_mut().find(|er| er.id == r.id) {
            *existing = r.clone();
        } else {
            merged_api_reqs.push(r.clone());
        }
    }
    merged_api_reqs.retain(|r| tomb_deleted_at(&tombs, &["api_request", "apirequest"], &r.id).is_none());
    let _ = store.save_api_requests(&merged_api_reqs);

    // 8. Entity-level LWW + Tombstone merge for Saved SQL Queries & KV (never wipe local unsynced SQL queries!)
    let local_sql_queries = extract_saved_sql_queries_from_sources(&local_kv, None);
    let incoming_sql_queries = if !payload.saved_sql_queries.is_empty() {
        payload.saved_sql_queries.clone()
    } else {
        extract_saved_sql_queries_from_sources(&payload.kv, payload.extra_state_json.as_deref())
    };
    let merged_sql_queries = merge_json_entities_lww(
        &local_sql_queries,
        &incoming_sql_queries,
        &tombs,
        &["sql_query", "saved_sql_query", "sqlquery"],
    );

    let mut kv_to_write = payload.kv.clone();
    if !merged_ssh_items.is_empty() {
        if let Ok(ssh_json) = serde_json::to_string(&merged_ssh_items) {
            kv_to_write.insert(SSH_KEY_VAULT_KV_KEY.to_string(), ssh_json);
        }
    }
    if !merged_sql_queries.is_empty() {
        if let Ok(sql_json) = serde_json::to_string(&merged_sql_queries) {
            kv_to_write.insert("saved_sql_queries".to_string(), sql_json.clone());
            for k in SAVED_SQL_KV_KEYS {
                if local_kv.contains_key(*k) || payload.kv.contains_key(*k) {
                    kv_to_write.insert((*k).to_string(), sql_json.clone());
                }
            }
        }
    }
    // Scrub any legacy plaintext WebDAV/S3 secrets from synced KV entries into `SecretVault`
    for sync_key in ["e2ee_sync_config_v1", "e2ee_sync_config"] {
        if let Some(raw_cfg) = kv_to_write.get(sync_key).cloned() {
            if let Ok(mut cfg_val) = serde_json::from_str::<serde_json::Value>(&raw_cfg) {
                let mut scrubbed = false;
                if let Some(obj) = cfg_val.as_object_mut() {
                    if let Some(pw) = obj
                        .get("password")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                    {
                        let _ = SecretVault::set("api_secret:sync_webdav_password", &pw);
                        obj.insert("password".into(), serde_json::Value::String(String::new()));
                        scrubbed = true;
                    }
                    if let Some(sk) = obj
                        .get("secretKey")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                    {
                        let _ = SecretVault::set("api_secret:sync_s3_secret_key", &sk);
                        obj.insert("secretKey".into(), serde_json::Value::String(String::new()));
                        scrubbed = true;
                    }
                }
                if scrubbed {
                    if let Ok(clean_json) = serde_json::to_string(&cfg_val) {
                        kv_to_write.insert(sync_key.to_string(), clean_json);
                    }
                }
            }
        }
    }
    if !kv_to_write.is_empty() {
        store.kv_restore_all(&kv_to_write)?;
    }

    let mut secrets_restored = 0usize;
    for (acc, sec) in &payload.secrets {
        if !sec.is_empty() && SecretVault::set(acc, sec).is_ok() {
            secrets_restored += 1;
        }
    }

    let mut parsed_extra = payload
        .extra_state_json
        .as_deref()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
        .unwrap_or_else(|| serde_json::json!({}));
    if let Some(obj) = parsed_extra.as_object_mut() {
        if !merged_sql_queries.is_empty() {
            obj.insert(
                "savedSqlQueries".into(),
                serde_json::Value::Array(merged_sql_queries.clone()),
            );
        }
    }

    let ts = if payload.exported_at > 0 {
        payload.exported_at
    } else {
        payload.created_at
    };

    Ok(serde_json::json!({
        "ok": true,
        "version": payload.version,
        "exportedAt": ts,
        "createdAt": ts,
        "profilesImported": payload.profiles.len(),
        "profilesRestored": merged_profiles.len(),
        "groupsRestored": merged_groups.len(),
        "snippetsRestored": merged_snippets.len(),
        "workspacesRestored": merged_workspaces.len(),
        "apiCollectionsRestored": merged_colls.len(),
        "apiEnvironmentsRestored": merged_envs.len(),
        "savedSqlQueriesRestored": merged_sql_queries.len(),
        "savedSqlQueries": merged_sql_queries,
        "tombstonesMerged": tombs.len(),
        "secretsRestored": secrets_restored,
        "extraStateJson": serde_json::to_string(&parsed_extra).ok().or(payload.extra_state_json),
        "extraState": parsed_extra,
    }))
}

pub fn export_encrypted_backup_file(
    store: &WorkbenchStore,
    file_path: &str,
    master_password: &str,
    extra_state_json: Option<String>,
) -> Result<(), String> {
    let fp = file_path.trim();
    if fp.is_empty() {
        return Err("Backup file path is required".into());
    }
    let bytes = build_encrypted_fsbackup_bytes(store, master_password, extra_state_json)?;
    write_bytes_atomic(Path::new(fp), &bytes)
}

pub fn import_encrypted_backup_file(
    store: &WorkbenchStore,
    file_path: &str,
    master_password: &str,
) -> Result<serde_json::Value, String> {
    let fp = file_path.trim();
    if fp.is_empty() {
        return Err("Backup file path is required".into());
    }
    let bytes = fs::read(fp).map_err(|e| format!("Failed to read backup file '{fp}': {e}"))?;
    decrypt_and_restore_fsbackup_bytes(store, &bytes, master_password)
}
