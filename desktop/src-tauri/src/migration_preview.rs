//! Auto-Sniffing Migration Preview & Selective Commit Engine (`migration_preview.rs`):
//! - Accepts mixed files AND recursive directories (`detect_and_preview_migration(paths)`)
//! - Auto-detects Xshell, FinalShell, Termius (JSON/CSV), SecureCRT (`.ini`/`.xml`), Navicat (`.ncx`),
//!   DBeaver (`data-sources.json` + `credentials-config.json`), AnotherRDM, OpenSSH, FastShell, and `FSBK1`.
//! - Caches deterministic SHA-256 IDs + decrypted secrets under `previewToken` for selective commit.

use crate::sync_migration::{parse_competitor_connections, FSBK1_MAGIC};
use crate::system_and_diagnostics::decrypt_navicat_ncx_password;
use crate::vault::{
    import_connections_archive, parse_navicat_ncx_entries_with_existing, parse_openssh_config,
    read_import_file_lossless, ConnectionGroup, ConnectionProfile, SecretVault, WorkbenchStore,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationDetectedItem {
    pub id: String,
    pub source_kind: String,
    pub source_file: String,
    pub profile: ConnectionProfile,
    pub duplicate_of_id: Option<String>,
    pub has_password: bool,
}

struct CachedMigrationPreview {
    created_at: Instant,
    profiles: Vec<ConnectionProfile>,
    groups: Vec<ConnectionGroup>,
    secrets: Vec<(String, String)>,
    forwards: Vec<serde_json::Value>,
}

static PREVIEW_CACHE: OnceLock<Mutex<HashMap<String, CachedMigrationPreview>>> = OnceLock::new();
static PREVIEW_SEQ: AtomicU64 = AtomicU64::new(1);

fn preview_cache() -> &'static Mutex<HashMap<String, CachedMigrationPreview>> {
    PREVIEW_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn next_preview_token() -> String {
    let seq = PREVIEW_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("migprev-{nanos:x}-{seq:x}")
}

fn deterministic_profile_id(source_kind: &str, p: &ConnectionProfile) -> String {
    let mut h = Sha256::new();
    for f in [
        source_kind, p.kind.as_str(), p.engine.as_str(), p.host.trim().to_ascii_lowercase().as_str(),
        &p.port.to_string(), p.user.trim(), p.database.trim(), p.file_path.trim(), p.name.trim(),
    ] {
        h.update(f.as_bytes());
        h.update([0]);
    }
    format!("mig-{}-{}", source_kind, &hex::encode(h.finalize())[..16])
}

fn deterministic_group_id(name: &str, parent_key: &str) -> String {
    let mut h = Sha256::new();
    h.update(parent_key.as_bytes());
    h.update([0]);
    h.update(name.trim().to_ascii_lowercase().as_bytes());
    format!("mig-grp-{}", &hex::encode(h.finalize())[..14])
}

fn stabilize_parsed_batch(
    source_kind: &str,
    mut profiles: Vec<ConnectionProfile>,
    mut groups: Vec<ConnectionGroup>,
    mut secrets: Vec<(String, String)>,
    mut forwards: Vec<serde_json::Value>,
) -> (Vec<ConnectionProfile>, Vec<ConnectionGroup>, Vec<(String, String)>, Vec<serde_json::Value>) {
    let mut group_id_map: HashMap<String, String> = HashMap::new();
    for _ in 0..8 {
        let mut progress = false;
        for g in &groups {
            if group_id_map.contains_key(&g.id) { continue; }
            match &g.parent_id {
                None => { group_id_map.insert(g.id.clone(), deterministic_group_id(&g.name, "root")); progress = true; }
                Some(pid) => if let Some(mp) = group_id_map.get(pid).cloned() {
                    group_id_map.insert(g.id.clone(), deterministic_group_id(&g.name, &mp));
                    progress = true;
                },
            }
        }
        if !progress { break; }
    }
    for g in &mut groups {
        g.id = group_id_map.entry(g.id.clone()).or_insert_with(|| deterministic_group_id(&g.name, "fallback")).clone();
        if let Some(mp) = g.parent_id.as_ref().and_then(|pid| group_id_map.get(pid)) {
            g.parent_id = Some(mp.clone());
        }
    }
    let mut prof_id_map: HashMap<String, String> = HashMap::new();
    for p in &mut profiles {
        let new_id = deterministic_profile_id(source_kind, p);
        prof_id_map.insert(p.id.clone(), new_id.clone());
        p.id = new_id;
        if let Some(mg) = p.group_id.as_ref().and_then(|gid| group_id_map.get(gid)) {
            p.group_id = Some(mg.clone());
        }
    }
    for p in &mut profiles {
        if let Some(ms) = (!p.ssh_tunnel_profile_id.is_empty()).then(|| prof_id_map.get(&p.ssh_tunnel_profile_id)).flatten() {
            p.ssh_tunnel_profile_id = ms.clone();
        }
    }
    for (acc, _) in &mut secrets {
        if let Some((old_pid, field)) = acc.strip_prefix("profile:").and_then(|r| r.split_once(':')) {
            if let Some(new_pid) = prof_id_map.get(old_pid) {
                *acc = format!("profile:{new_pid}:{field}");
            }
        }
    }
    for fwd in &mut forwards {
        if let Some(old_pid) = fwd.get("profileId").and_then(|v| v.as_str()).map(str::to_owned) {
            if let (Some(new_pid), Some(obj)) = (prof_id_map.get(&old_pid), fwd.as_object_mut()) {
                obj.insert("profileId".into(), serde_json::Value::String(new_pid.clone()));
            }
        }
    }
    (profiles, groups, secrets, forwards)
}

fn sniff_single_file_kind(path: &Path) -> Option<&'static str> {
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("").to_ascii_lowercase();
    let ext = path.extension().and_then(|s| s.to_str()).unwrap_or("").to_ascii_lowercase();
    if matches!(
        fname.as_str(),
        "credentials-config.json" | "__folderdata__.ini" | "default.ini"
    ) || fname.ends_with("_folder_config.json")
    {
        return None;
    }
    match ext.as_str() {
        "xsh" => return Some("xshell"),
        "ncx" => return Some("navicat"),
        "fsbackup" => return Some("fsbk1"),
        _ => {}
    }
    if fname == "data-sources.json" { return Some("dbeaver"); }
    if fname.ends_with("_connect_config.json") { return Some("finalshell"); }
    if fname == "config" || fname.ends_with("ssh_config") { return Some("openssh"); }

    let text = read_import_file_lossless(path).ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() { return None; }
    if ext == "ini" || trimmed.contains("S:\"Protocol Name\"=") || trimmed.contains("S:\"Hostname\"=") {
        return Some("securecrt");
    }
    if trimmed.starts_with("<?xml") || trimmed.starts_with('<') {
        let head = &trimmed[..trimmed.len().min(4096)];
        if head.contains("<VanDyke") || head.contains("name=\"Sessions\"") { return Some("securecrt"); }
        if head.contains("<Connections") || head.contains("ConnType=") { return Some("navicat"); }
    }
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
            if val.get("magic").and_then(|v| v.as_str()) == Some(FSBK1_MAGIC) {
                return Some("fsbk1");
            }
            if val.get("format").and_then(|v| v.as_str()) == Some("FastShell.connections")
                || val.get("databases").is_some()
                || val.get("vectorDBs").is_some()
                || val.get("profiles").and_then(|v| v.as_array()).is_some()
            {
                return Some("fastshell");
            }
            if val.get("connections").and_then(|v| v.as_object()).is_some()
                && (val.get("folders").is_some() || trimmed.contains("\"jdbc:"))
            {
                return Some("dbeaver");
            }
            if val.get("hosts").and_then(|v| v.as_array()).is_some()
                || val.get("identities").is_some()
                || val.get("port_forwarding").is_some()
            {
                return Some("termius");
            }
            let sample = val.as_array().and_then(|a| a.first()).unwrap_or(&val);
            if sample.get("authentication_type").is_some()
                || sample.get("user_name").is_some()
                || sample.get("secret_key_path").is_some()
            {
                return Some("finalshell");
            }
            if sample.get("separator").is_some()
                || sample.get("sentinelOptions").is_some()
                || sample.get("sshOptions").is_some()
                || sample.get("cluster").is_some()
            {
                return Some("ardm");
            }
        }
    }
    if ext == "csv" {
        let first_line = trimmed.lines().next().unwrap_or("").to_ascii_lowercase();
        if first_line.contains("address") || first_line.contains("hostname") || first_line.contains("host") {
            return Some("termius");
        }
    }
    if trimmed.lines().any(|l| l.trim_start().to_ascii_lowercase().starts_with("host "))
        && trimmed.lines().any(|l| l.trim_start().to_ascii_lowercase().starts_with("hostname"))
    {
        return Some("openssh");
    }
    (!trimmed.contains(' ') && trimmed.len() > 24).then_some("ardm")
}

fn expand_migration_targets(raw_paths: &[String]) -> Result<Vec<(PathBuf, &'static str)>, String> {
    let mut targets: Vec<(PathBuf, &'static str)> = Vec::new();
    for raw in raw_paths {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let p = PathBuf::from(trimmed);
        if !p.exists() {
            return Err(format!("Migration path does not exist: {}", p.display()));
        }
        if p.is_file() {
            if let Some(kind) = sniff_single_file_kind(&p) {
                targets.push((p, kind));
            }
            continue;
        }
        if p.join("data-sources.json").is_file() || p.join(".dbeaver").join("data-sources.json").is_file() {
            targets.push((p.clone(), "dbeaver"));
        }
        let (mut has_xsh, mut has_ini, mut has_xml_crt, mut has_fs) = (false, false, false, false);
        let mut standalone = Vec::new();
        let mut stack = vec![p.clone()];
        let mut scanned = 0usize;
        while let Some(dir) = stack.pop() {
            let Ok(rd) = fs::read_dir(&dir) else { continue };
            for entry in rd.flatten() {
                scanned += 1;
                if scanned > 6000 {
                    break;
                }
                let ep = entry.path();
                if ep.is_dir() {
                    if !ep.file_name().and_then(|s| s.to_str()).unwrap_or("").starts_with('.') {
                        stack.push(ep);
                    }
                } else if ep.is_file() {
                    let fname = ep.file_name().and_then(|s| s.to_str()).unwrap_or("").to_ascii_lowercase();
                    let ext = ep.extension().and_then(|s| s.to_str()).unwrap_or("").to_ascii_lowercase();
                    if ext == "xsh" {
                        has_xsh = true;
                    } else if ext == "ini" && fname != "__folderdata__.ini" && fname != "default.ini" {
                        has_ini = true;
                    } else if fname.ends_with("_connect_config.json") {
                        has_fs = true;
                    } else if fname != "data-sources.json" && !fname.ends_with("_folder_config.json") {
                        if let Some(k) = sniff_single_file_kind(&ep) {
                            if k == "securecrt" && ext == "xml" {
                                has_xml_crt = true;
                            } else {
                                standalone.push((ep, k));
                            }
                        }
                    }
                }
            }
        }
        if has_xsh {
            targets.push((p.clone(), "xshell"));
        }
        if has_ini || has_xml_crt {
            targets.push((p.clone(), "securecrt"));
        }
        if has_fs {
            targets.push((p.clone(), "finalshell"));
        }
        targets.extend(standalone);
    }
    Ok(targets)
}

pub fn detect_and_preview_migration(
    store: &WorkbenchStore,
    paths: Vec<String>,
) -> Result<serde_json::Value, String> {
    if paths.is_empty() {
        return Err("At least one file or folder path is required".into());
    }
    let targets = expand_migration_targets(&paths)?;
    if targets.is_empty() {
        return Err("No supported connection configurations could be auto-detected in the selected path(s)".into());
    }

    let existing_profiles = store.load_profiles();
    let existing_groups = store.load_groups();
    let mut all_profiles: Vec<ConnectionProfile> = Vec::new();
    let mut all_groups: Vec<ConnectionGroup> = Vec::new();
    let mut all_secrets: Vec<(String, String)> = Vec::new();
    let mut all_forwards: Vec<serde_json::Value> = Vec::new();
    let mut items: Vec<MigrationDetectedItem> = Vec::new();
    let mut detected_sources: Vec<String> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();

    for (target_path, kind) in targets {
        let path_str = target_path.to_string_lossy().into_owned();
        if kind == "fsbk1" {
            detected_sources.push(format!("FSBK1 Encrypted Backup ({path_str})"));
            warnings.push(format!(
                "'{}' is an encrypted FSBK1 archive; use Encrypted Backup Restore with your Master Password.",
                target_path.file_name().and_then(|s| s.to_str()).unwrap_or(&path_str)
            ));
            continue;
        }

        let parsed_res = match kind {
            "xshell" | "finalshell" | "termius" | "securecrt" | "dbeaver" | "ardm" => {
                parse_competitor_connections(kind, &target_path, &existing_profiles, &existing_groups)
                    .map(|r| (r.profiles, r.groups, r.secrets, r.forwards))
            }
            "openssh" => read_import_file_lossless(&target_path)
                .map(|txt| (parse_openssh_config(&txt), Vec::new(), Vec::new(), Vec::new())),
            "navicat" => read_import_file_lossless(&target_path).and_then(|txt| {
                let entries = parse_navicat_ncx_entries_with_existing(&txt, &existing_profiles)?;
                let mut profs = Vec::with_capacity(entries.len());
                let mut secs = Vec::new();
                for (p, cipher_opt) in entries {
                    if let Some(plain_pw) = cipher_opt.and_then(|h| decrypt_navicat_ncx_password(&h)) {
                        secs.push((format!("profile:{}:password", p.id), plain_pw));
                    }
                    profs.push(p);
                }
                Ok((profs, Vec::new(), secs, Vec::new()))
            }),
            "fastshell" => read_import_file_lossless(&target_path).and_then(|txt| {
                let a = import_connections_archive(&txt)?;
                Ok((a.profiles, a.groups, Vec::new(), a.forwards))
            }),
            _ => continue,
        };

        let (raw_profs, raw_grps, raw_secs, raw_fwds) = match parsed_res {
            Ok(tuple) if !tuple.0.is_empty() => tuple,
            Ok(_) => continue,
            Err(e) => {
                warnings.push(format!("{kind} ({path_str}): {e}"));
                continue;
            }
        };

        let (profs, grps, secs, fwds) =
            stabilize_parsed_batch(kind, raw_profs, raw_grps, raw_secs, raw_fwds);
        let pw_ids: HashSet<String> = secs
            .iter()
            .filter_map(|(acc, _)| {
                acc.strip_prefix("profile:")
                    .and_then(|r| r.split_once(':'))
                    .map(|(pid, _)| pid.to_string())
            })
            .collect();
        detected_sources.push(format!("{} ({})", kind, profs.len()));

        for g in grps {
            if !all_groups.iter().any(|eg| eg.id == g.id) { all_groups.push(g); }
        }
        for mut p in profs {
            if all_profiles.iter().any(|ep| ep.id == p.id) { continue; }
            let has_pw = pw_ids.contains(&p.id) || p.options.get("ncxHasPassword").is_some_and(|v| v == "true");
            if has_pw {
                p.options.insert("migHasPassword".into(), "true".into());
            }
            let duplicate_of_id = existing_profiles
                .iter()
                .find(|ep| ep.id == p.id || (ep.kind == p.kind && ep.engine == p.engine && ep.host.eq_ignore_ascii_case(&p.host) && ep.port == p.port && ep.user == p.user))
                .map(|ep| ep.id.clone());
            items.push(MigrationDetectedItem {
                id: p.id.clone(), source_kind: kind.to_string(), source_file: path_str.clone(),
                profile: p.clone(), duplicate_of_id, has_password: has_pw,
            });
            all_profiles.push(p);
        }
        all_secrets.extend(secs);
        all_forwards.extend(fwds);
    }

    let has_passwords = !all_secrets.is_empty() || items.iter().any(|i| i.has_password);
    let token = next_preview_token();
    {
        let mut cache = preview_cache().lock().unwrap_or_else(|e| e.into_inner());
        cache.retain(|_, v| v.created_at.elapsed() < Duration::from_secs(1800));
        cache.insert(token.clone(), CachedMigrationPreview {
            created_at: Instant::now(), profiles: all_profiles.clone(),
            groups: all_groups.clone(), secrets: all_secrets, forwards: all_forwards,
        });
    }
    Ok(serde_json::json!({
        "previewToken": token, "detectedSources": detected_sources, "items": items,
        "profiles": all_profiles, "groups": all_groups, "warnings": warnings,
        "hasPasswords": has_passwords,
    }))
}

pub fn commit_migration_preview(
    store: &WorkbenchStore,
    preview_token: String,
    selected_profile_ids: Vec<String>,
    destination_group_id: Option<String>,
    save_passwords: bool,
) -> Result<serde_json::Value, String> {
    let cached = {
        let mut cache = preview_cache().lock().unwrap_or_else(|e| e.into_inner());
        cache.retain(|_, v| v.created_at.elapsed() < Duration::from_secs(1800));
        cache
            .remove(preview_token.trim())
            .ok_or_else(|| "Migration preview session expired or invalid; please re-scan".to_string())?
    };

    let mut wanted: HashSet<String> = selected_profile_ids
        .into_iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if wanted.is_empty() {
        return Err("No profiles were selected for import".into());
    }
    let extra_tunnels: Vec<String> = cached
        .profiles
        .iter()
        .filter(|p| wanted.contains(&p.id) && !p.ssh_tunnel_profile_id.trim().is_empty())
        .map(|p| p.ssh_tunnel_profile_id.clone())
        .collect();
    wanted.extend(extra_tunnels);

    let dest_gid = destination_group_id.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let mut existing_groups = store.load_groups();
    let dest_group_name = dest_gid
        .as_ref()
        .and_then(|dg| existing_groups.iter().find(|g| &g.id == dg))
        .map(|g| g.name.clone())
        .unwrap_or_default();

    let mut selected_profiles: Vec<ConnectionProfile> = cached
        .profiles
        .into_iter()
        .filter(|p| wanted.contains(&p.id))
        .collect();

    let mut needed_gids: HashSet<String> = selected_profiles.iter().filter_map(|p| p.group_id.clone()).collect();
    loop {
        let mut added = false;
        for g in &cached.groups {
            if needed_gids.contains(&g.id) {
                if let Some(ref pid) = g.parent_id {
                    added |= needed_gids.insert(pid.clone());
                }
            }
        }
        if !added {
            break;
        }
    }

    for mut g in cached.groups {
        if !needed_gids.contains(&g.id) {
            continue;
        }
        if g.parent_id.is_none() {
            if let Some(ref dg) = dest_gid {
                if &g.id != dg {
                    g.parent_id = Some(dg.clone());
                }
            }
        }
        if !existing_groups.iter().any(|eg| eg.id == g.id) {
            existing_groups.push(g);
        }
    }
    let saved_groups = store.save_groups(&existing_groups)?;

    if let Some(ref dg) = dest_gid {
        for p in &mut selected_profiles {
            if p.group_id.is_none() {
                p.group_id = Some(dg.clone());
                if !dest_group_name.is_empty() {
                    p.group = dest_group_name.clone();
                }
            } else if !dest_group_name.is_empty() && !p.group.is_empty() {
                p.group = format!("{dest_group_name} / {}", p.group);
            }
        }
    }

    for p in &mut selected_profiles {
        p.options.remove("migHasPassword");
        if !save_passwords {
            p.options.remove("ncxHasPassword");
        }
    }

    if save_passwords {
        for (acc, secret) in cached.secrets {
            if acc
                .strip_prefix("profile:")
                .and_then(|r| r.split_once(':'))
                .is_some_and(|(pid, _)| wanted.contains(pid))
                && !secret.is_empty()
            {
                let _ = SecretVault::set(&acc, &secret);
            }
        }
    }

    let kept_forwards: Vec<serde_json::Value> = cached
        .forwards
        .into_iter()
        .filter(|f| {
            f.get("profileId")
                .and_then(|v| v.as_str())
                .is_none_or(|pid| pid.is_empty() || wanted.contains(pid))
        })
        .collect();
    if !kept_forwards.is_empty() {
        let mut settings = store.load_settings();
        if settings.forward_templates_json.trim().is_empty() || settings.forward_templates_json.trim() == "[]" {
            if let Ok(s) = serde_json::to_string(&kept_forwards) {
                settings.forward_templates_json = s;
                let _ = store.save_settings(&settings);
            }
        }
    }

    let imported_count = selected_profiles.len();
    let all_profiles = store.save_profiles_bulk(&selected_profiles)?;
    Ok(serde_json::json!({
        "profiles": all_profiles,
        "groups": saved_groups,
        "importedCount": imported_count,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commit_migration_preview_respects_save_passwords_false() {
        let _env_guard = crate::vault::TEST_ENV_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let tmp_root = std::env::temp_dir().join(format!(
            "fastshell-mig-test-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let test_vault = tmp_root.join("vault");
        std::env::set_var("FASTSHELL_APP_DATA_DIR", &tmp_root);
        std::env::set_var("FASTSHELL_TEST_VAULT_DIR", &test_vault);

        let store = WorkbenchStore::new();
        // Navicat 12+ AES-128-CBC ciphertext for "test" ("15057D7BA390475A1DF35147F88D738B" or FinalShell JSON)
        let fs_file = tmp_root.join("demo_connect_config.json");
        fs::create_dir_all(&tmp_root).unwrap();
        // Use Navicat NCX with valid AES-128-CBC hex for "123456": 7EA2850583256B7787D0CE430F9DF302
        let ncx_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<Connections Ver="1.1">
  <Connection ConnectionName="ProdMySQL" ConnType="MYSQL" Host="10.0.0.5" Port="3306" UserName="root" Password="7EA2850583256B7787D0CE430F9DF302"/>
</Connections>"#;
        let ncx_path = tmp_root.join("export.ncx");
        fs::write(&ncx_path, ncx_xml).unwrap();
        let _ = fs_file;

        let prev = detect_and_preview_migration(&store, vec![ncx_path.to_string_lossy().into_owned()])
            .expect("preview ncx");
        assert_eq!(prev.get("hasPasswords").and_then(|v| v.as_bool()), Some(true));
        let token = prev["previewToken"].as_str().unwrap().to_string();
        let pid = prev["profiles"][0]["id"].as_str().unwrap().to_string();

        commit_migration_preview(&store, token, vec![pid.clone()], None, false)
            .expect("commit without saving passwords");
        assert_eq!(
            SecretVault::get(&format!("profile:{pid}:password")).unwrap(),
            None,
            "Password MUST NOT be written when save_passwords is false"
        );

        let _ = fs::remove_dir_all(&tmp_root);
    }
}
