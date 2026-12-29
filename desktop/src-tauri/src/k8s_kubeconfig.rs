//! Pure-Rust Indentation-Aware YAML/JSON `kubeconfig` Parser & Endpoint Resolver (`k8s_kubeconfig.rs`).

use crate::k8s_host::K8sContextInfo;
use crate::proc_util::configure_background_std_command;
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use base64::Engine as _;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Clone)]
pub(crate) struct K8sResolvedEndpoint {
    pub server_url: String,
    pub orig_host: String,
    pub orig_port: u16,
    pub is_tls: bool,
    pub default_namespace: String,
    pub ca_pem: String,
    pub insecure_skip_verify: bool,
    pub bearer_token: String,
    pub basic_auth: Option<(String, String)>,
    pub client_cert_pem: String,
    pub client_key_pem: String,
    pub ssh_tunnel_profile_id: String,
}

fn parse_yaml_scalar(s: &str) -> serde_json::Value {
    let t = s.trim();
    if t.is_empty() || t == "~" || t.eq_ignore_ascii_case("null") {
        return serde_json::Value::Null;
    }
    if (t.starts_with('"') && t.ends_with('"') && t.len() >= 2)
        || (t.starts_with('\'') && t.ends_with('\'') && t.len() >= 2)
    {
        return serde_json::Value::String(t[1..t.len() - 1].replace("''", "'"));
    }
    if t == "{}" {
        return serde_json::json!({});
    }
    if t == "[]" {
        return serde_json::json!([]);
    }
    if (t.starts_with('{') && t.ends_with('}')) || (t.starts_with('[') && t.ends_with(']')) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(t) {
            return v;
        }
    }
    if t.eq_ignore_ascii_case("true") {
        return serde_json::Value::Bool(true);
    }
    if t.eq_ignore_ascii_case("false") {
        return serde_json::Value::Bool(false);
    }
    if let Ok(i) = t.parse::<i64>() {
        return serde_json::Value::from(i);
    }
    serde_json::Value::String(t.to_string())
}

fn strip_yaml_comment(line: &str) -> &str {
    let (mut in_s, mut in_d, bytes) = (false, false, line.as_bytes());
    for i in 0..bytes.len() {
        match bytes[i] {
            b'\'' if !in_d => in_s = !in_s,
            b'"' if !in_s => in_d = !in_d,
            b'#' if !in_s && !in_d && (i == 0 || bytes[i - 1].is_ascii_whitespace()) => return &line[..i],
            _ => {}
        }
    }
    line
}

fn split_yaml_kv(s: &str) -> Option<(&str, &str)> {
    let (mut in_s, mut in_d, bytes) = (false, false, s.as_bytes());
    for i in 0..bytes.len() {
        match bytes[i] {
            b'\'' if !in_d => in_s = !in_s,
            b'"' if !in_s => in_d = !in_d,
            b':' if !in_s && !in_d && (i + 1 == bytes.len() || bytes[i + 1].is_ascii_whitespace()) => {
                return Some((s[..i].trim(), s[i + 1..].trim()));
            }
            _ => {}
        }
    }
    None
}

pub(crate) fn parse_yaml_or_json(text: &str) -> Result<serde_json::Value, String> {
    let trimmed = text.trim().trim_start_matches('\u{feff}');
    if trimmed.is_empty() {
        return Err("Empty YAML/JSON document".into());
    }
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        return serde_json::from_str(trimmed).map_err(|e| format!("Invalid JSON: {e}"));
    }
    let mut lines: Vec<(usize, String)> = Vec::new();
    for raw in trimmed.lines() {
        let no_cr = raw.trim_end_matches('\r');
        let st = no_cr.trim();
        if st.is_empty() || st.starts_with('#') || st == "---" || st == "..." {
            continue;
        }
        let indent = no_cr.bytes().take_while(|&b| b == b' ').count();
        lines.push((indent, no_cr[indent..].to_string()));
    }
    let mut idx = 0usize;
    Ok(parse_yaml_node(&lines, &mut idx, 0))
}

fn parse_yaml_node(lines: &[(usize, String)], idx: &mut usize, min_indent: usize) -> serde_json::Value {
    let Some(&(first_indent, ref first_txt)) = lines.get(*idx) else { return serde_json::Value::Null };
    if first_indent < min_indent {
        return serde_json::Value::Null;
    }
    let clean_first = strip_yaml_comment(first_txt).trim();
    if clean_first.starts_with("- ") || clean_first == "-" {
        let mut arr = Vec::new();
        while let Some(&(ind, ref txt)) = lines.get(*idx) {
            if ind != first_indent {
                break;
            }
            let Some(rest) = strip_yaml_comment(txt).trim().strip_prefix('-').map(str::trim_start) else { break };
            *idx += 1;
            if rest.is_empty() {
                arr.push(parse_yaml_node(lines, idx, first_indent + 1));
            } else if let Some((k, v)) = split_yaml_kv(rest) {
                let mut map = serde_json::Map::new();
                let val = read_yaml_value_or_child(v, lines, idx, first_indent + 1);
                map.insert(k.trim_matches(['"', '\'']).to_string(), val);
                parse_yaml_map_into(&mut map, lines, idx, first_indent + 1);
                arr.push(serde_json::Value::Object(map));
            } else {
                arr.push(parse_yaml_scalar(rest));
            }
        }
        serde_json::Value::Array(arr)
    } else {
        let mut map = serde_json::Map::new();
        parse_yaml_map_into(&mut map, lines, idx, first_indent);
        serde_json::Value::Object(map)
    }
}

fn read_yaml_value_or_child(v: &str, lines: &[(usize, String)], idx: &mut usize, child_min: usize) -> serde_json::Value {
    if matches!(v, "|" | "|-" | "|+" | ">" | ">-") {
        let (fold, mut block, mut blk_indent) = (v.starts_with('>'), Vec::new(), None);
        while let Some(&(ind, ref raw)) = lines.get(*idx) {
            if ind < child_min {
                break;
            }
            let bi = *blk_indent.get_or_insert(ind);
            if ind < bi {
                break;
            }
            block.push(format!("{}{raw}", " ".repeat(ind - bi)));
            *idx += 1;
        }
        return serde_json::Value::String(if fold { block.join(" ") } else { block.join("\n") });
    }
    if v.is_empty() {
        if lines.get(*idx).is_some_and(|(ind, _)| *ind >= child_min) {
            parse_yaml_node(lines, idx, child_min)
        } else {
            serde_json::Value::Null
        }
    } else {
        parse_yaml_scalar(v)
    }
}

fn parse_yaml_map_into(map: &mut serde_json::Map<String, serde_json::Value>, lines: &[(usize, String)], idx: &mut usize, min_indent: usize) {
    let Some(&(base_indent, _)) = lines.get(*idx) else { return };
    if base_indent < min_indent {
        return;
    }
    while let Some(&(ind, ref txt)) = lines.get(*idx) {
        if ind < base_indent {
            break;
        }
        if ind > base_indent {
            *idx += 1;
            continue;
        }
        let c = strip_yaml_comment(txt).trim();
        if c.starts_with("- ") || c == "-" {
            break;
        }
        let Some((k, v)) = split_yaml_kv(c) else {
            *idx += 1;
            continue;
        };
        *idx += 1;
        let val = read_yaml_value_or_child(v, lines, idx, base_indent + 1);
        map.insert(k.trim_matches(['"', '\'']).to_string(), val);
    }
}

fn default_kubeconfig_path() -> Option<PathBuf> {
    if let Ok(kc) = std::env::var("KUBECONFIG") {
        let sep = if cfg!(windows) { ';' } else { ':' };
        if let Some(first) = kc.split(sep).map(str::trim).find(|s| !s.is_empty()) {
            let p = PathBuf::from(first);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    let home = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")).ok()?;
    let p = PathBuf::from(home).join(".kube").join("config");
    p.is_file().then_some(p)
}

fn read_b64_or_file(obj: &serde_json::Value, data_key: &str, path_key: &str, base_dir: Option<&Path>) -> String {
    if let Some(b64) = obj.get(data_key).and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
        let clean: String = b64.chars().filter(|c| !c.is_whitespace()).collect();
        if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(clean) {
            return String::from_utf8_lossy(&bytes).into_owned();
        }
    }
    if let Some(fp) = obj.get(path_key).and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
        let p = Path::new(fp);
        let full = if p.is_absolute() { p.to_path_buf() } else { base_dir.map(|bd| bd.join(p)).unwrap_or_else(|| p.to_path_buf()) };
        if let Ok(txt) = fs::read_to_string(full) {
            return txt;
        }
    }
    String::new()
}

#[derive(Clone)]
struct CachedExecCred {
    token: String,
    cert: String,
    key: String,
    expires_at: Instant,
}

fn exec_cred_cache() -> &'static Mutex<HashMap<String, CachedExecCred>> {
    static CACHE: OnceLock<Mutex<HashMap<String, CachedExecCred>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn parse_rfc3339_epoch_secs(ts: &str) -> Option<i64> {
    let s = ts.trim();
    if s.len() < 20 {
        return None;
    }
    let t_pos = s.find(['T', 't', ' '])?;
    let date_part = &s[..t_pos];
    let rest = &s[t_pos + 1..];
    let mut d_it = date_part.split('-');
    let year: i64 = d_it.next()?.parse().ok()?;
    let month: i64 = d_it.next()?.parse().ok()?;
    let day: i64 = d_it.next()?.parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }

    let (time_part, tz_offset_secs) = if let Some(stripped) = rest.strip_suffix(['Z', 'z']) {
        (stripped, 0i64)
    } else if let Some(pos) = rest.rfind(['+', '-']) {
        let sign = if rest.as_bytes()[pos] == b'-' { -1i64 } else { 1i64 };
        let tz_str = &rest[pos + 1..];
        let (tz_h, tz_m) = if let Some((h, m)) = tz_str.split_once(':') {
            (h.parse::<i64>().ok()?, m.parse::<i64>().ok()?)
        } else if tz_str.len() == 4 {
            (tz_str[..2].parse::<i64>().ok()?, tz_str[2..].parse::<i64>().ok()?)
        } else {
            return None;
        };
        (&rest[..pos], sign * (tz_h * 3600 + tz_m * 60))
    } else {
        return None;
    };

    let main_time = time_part.split('.').next().unwrap_or(time_part);
    let mut t_it = main_time.split(':');
    let hour: i64 = t_it.next()?.parse().ok()?;
    let min: i64 = t_it.next()?.parse().ok()?;
    let sec: i64 = t_it.next()?.parse().ok()?;
    if hour > 23 || min > 59 || sec > 60 {
        return None;
    }

    // Howard Hinnant civil-from-days formula
    let y = year - i64::from(month <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m_adj = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * m_adj + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;

    Some(days * 86_400 + hour * 3600 + min * 60 + sec - tz_offset_secs)
}

fn compute_exec_cred_ttl(expiration_timestamp: Option<&str>) -> Duration {
    const DEFAULT_TTL: Duration = Duration::from_secs(60);
    const MIN_TTL: Duration = Duration::from_secs(5);
    const MAX_TTL: Duration = Duration::from_secs(3600);
    const SKEW_MARGIN_SECS: i64 = 30;

    let Some(exp_str) = expiration_timestamp.map(str::trim).filter(|s| !s.is_empty()) else {
        return DEFAULT_TTL;
    };
    let Some(exp_epoch) = parse_rfc3339_epoch_secs(exp_str) else {
        return DEFAULT_TTL;
    };
    let now_epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let remaining = exp_epoch - now_epoch - SKEW_MARGIN_SECS;
    if remaining <= 0 {
        MIN_TTL
    } else {
        Duration::from_secs((remaining as u64).min(MAX_TTL.as_secs()))
    }
}

fn run_exec_credential(cache_scope: &str, exec_obj: &serde_json::Value) -> Result<(String, String, String), String> {
    let cmd_name = exec_obj
        .get("command")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "kubeconfig user.exec is missing 'command'".to_string())?;

    let mut args_vec = Vec::new();
    if let Some(args) = exec_obj.get("args").and_then(|v| v.as_array()) {
        for a in args.iter().filter_map(|x| x.as_str()) {
            args_vec.push(a.to_string());
        }
    }
    let mut env_vec = Vec::new();
    if let Some(envs) = exec_obj.get("env").and_then(|v| v.as_array()) {
        for e in envs {
            if let (Some(n), Some(v)) = (
                e.get("name").and_then(|x| x.as_str()),
                e.get("value").and_then(|x| x.as_str()),
            ) {
                env_vec.push((n.to_string(), v.to_string()));
            }
        }
    }

    let cache_key = format!(
        "{cache_scope}|{cmd_name}|{}|{}",
        args_vec.join("\x1f"),
        env_vec
            .iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect::<Vec<_>>()
            .join("\x1f")
    );

    if let Some(hit) = exec_cred_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&cache_key)
        .filter(|c| Instant::now() < c.expires_at)
        .cloned()
    {
        return Ok((hit.token, hit.cert, hit.key));
    }

    let mut cmd = std::process::Command::new(cmd_name);
    configure_background_std_command(&mut cmd);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    for a in &args_vec {
        cmd.arg(a);
    }
    for (n, v) in &env_vec {
        cmd.env(n, v);
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Failed to spawn kubeconfig exec plugin '{cmd_name}': {e}"))?;
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(format!(
                        "kubeconfig exec credential plugin '{cmd_name}' timed out after 15s"
                    ));
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(e) => {
                let _ = child.kill();
                return Err(format!("kubeconfig exec plugin '{cmd_name}' wait error: {e}"));
            }
        }
    }

    let out = child
        .wait_with_output()
        .map_err(|e| format!("Failed to read kubeconfig exec plugin output: {e}"))?;
    if !out.status.success() {
        let stderr_txt = String::from_utf8_lossy(&out.stderr);
        return Err(format!(
            "kubeconfig exec plugin '{cmd_name}' exited with {}: {}",
            out.status,
            stderr_txt.trim()
        ));
    }

    let val: serde_json::Value = serde_json::from_slice(&out.stdout)
        .map_err(|e| format!("Invalid ExecCredential JSON from '{cmd_name}': {e}"))?;
    let st = val
        .get("status")
        .ok_or_else(|| format!("ExecCredential from '{cmd_name}' missing 'status' field"))?;
    let token = st
        .get("token")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let cert = st
        .get("clientCertificateData")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let key = st
        .get("clientKeyData")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let ttl = compute_exec_cred_ttl(st.get("expirationTimestamp").and_then(|v| v.as_str()));

    if !token.is_empty() || (!cert.is_empty() && !key.is_empty()) {
        exec_cred_cache()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                cache_key,
                CachedExecCred {
                    token: token.clone(),
                    cert: cert.clone(),
                    key: key.clone(),
                    expires_at: Instant::now() + ttl,
                },
            );
    }

    Ok((token, cert, key))
}

pub fn list_kubeconfig_contexts(kubeconfig_path: Option<String>) -> Result<Vec<K8sContextInfo>, String> {
    let path = match kubeconfig_path.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) {
        Some(p) => PathBuf::from(p),
        None => default_kubeconfig_path().ok_or("No kubeconfig found at ~/.kube/config")?,
    };
    let text = fs::read_to_string(&path).map_err(|e| format!("Failed to read kubeconfig '{}': {e}", path.display()))?;
    let doc = parse_yaml_or_json(&text)?;
    let current = doc.get("current-context").and_then(|v| v.as_str()).unwrap_or("");
    let mut out = Vec::new();
    if let Some(ctxs) = doc.get("contexts").and_then(|v| v.as_array()) {
        for item in ctxs {
            let Some(name) = item.get("name").and_then(|v| v.as_str()) else { continue };
            let c = item.get("context").unwrap_or(&serde_json::Value::Null);
            out.push(K8sContextInfo {
                name: name.to_string(),
                cluster: c.get("cluster").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                user: c.get("user").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                namespace: c.get("namespace").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(str::to_owned),
                is_current: name == current,
            });
        }
    }
    Ok(out)
}

pub(crate) fn resolve_k8s_profile(store: &WorkbenchStore, profile_id: &str) -> Result<K8sResolvedEndpoint, String> {
    let profile = store.load_profiles().into_iter().find(|p| p.id == profile_id).ok_or_else(|| format!("Kubernetes profile '{profile_id}' not found"))?;
    resolve_k8s_from_profile(&profile)
}

pub(crate) fn resolve_k8s_from_profile(profile: &ConnectionProfile) -> Result<K8sResolvedEndpoint, String> {
    let vault_secret = SecretVault::get(&format!("profile:{}:password", profile.id)).ok().flatten().unwrap_or_default();
    let inline_kc = profile.options.get("kubeconfigContent").or_else(|| profile.options.get("kubeconfig")).cloned().unwrap_or_default();
    let kc_path_str = profile.options.get("kubeconfigPath").cloned().filter(|s| !s.trim().is_empty()).unwrap_or_else(|| profile.file_path.trim().to_string());

    let explicit_ns = profile
        .options
        .get("k8sNamespace")
        .or_else(|| profile.options.get("namespace"))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let mut server_url = String::new();
    let mut default_ns = explicit_ns
        .clone()
        .or_else(|| (!profile.database.trim().is_empty()).then(|| profile.database.trim().to_string()))
        .unwrap_or_else(|| "default".into());
    let mut ca_pem = profile.ca_pem.clone();
    let mut skip_verify = profile.tls_mode == "encryptOnly" || profile.options.get("insecureSkipVerify").is_some_and(|v| v == "true");
    let mut bearer = profile.options.get("bearerToken").cloned().filter(|s| !s.trim().is_empty()).unwrap_or(vault_secret);
    let mut basic_auth = None;
    let mut client_cert = profile.options.get("clientCertPem").cloned().unwrap_or_default();
    let mut client_key = profile.options.get("clientKeyPem").cloned().unwrap_or_default();

    let kc_doc_and_dir = if !inline_kc.trim().is_empty() {
        Some((parse_yaml_or_json(&inline_kc)?, None))
    } else if !kc_path_str.is_empty() {
        let p = PathBuf::from(&kc_path_str);
        let txt = fs::read_to_string(&p).map_err(|e| format!("Failed to read kubeconfig '{}': {e}", p.display()))?;
        Some((parse_yaml_or_json(&txt)?, p.parent().map(Path::to_path_buf)))
    } else if profile.host.trim().is_empty() {
        default_kubeconfig_path()
            .and_then(|p| fs::read_to_string(&p).ok().and_then(|t| parse_yaml_or_json(&t).ok().map(|d| (d, p.parent().map(Path::to_path_buf)))))
    } else {
        None
    };

    if let Some((doc, base_dir)) = kc_doc_and_dir {
        let explicit_ctx = profile
            .options
            .get("k8sContext")
            .or_else(|| profile.options.get("context"))
            .or_else(|| profile.options.get("kubeContext"))
            .map(String::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let current_ctx = doc
            .get("current-context")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let contexts_arr = doc
            .get("contexts")
            .and_then(|v| v.as_array())
            .ok_or_else(|| "Invalid kubeconfig: missing 'contexts' array".to_string())?;
        if contexts_arr.is_empty() {
            return Err("Invalid kubeconfig: 'contexts' list is empty".into());
        }

        let wanted_ctx = match explicit_ctx.or(current_ctx) {
            Some(name) => name,
            None if contexts_arr.len() == 1 => contexts_arr[0]
                .get("name")
                .and_then(|n| n.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "Invalid kubeconfig: single context entry has no name".to_string())?,
            None => {
                return Err(
                    "No Kubernetes context specified and kubeconfig has no current-context; refusing to guess among multiple contexts".into(),
                );
            }
        };

        let ctx_entry = contexts_arr
            .iter()
            .find(|c| c.get("name").and_then(|n| n.as_str()).map(str::trim) == Some(wanted_ctx))
            .ok_or_else(|| {
                format!(
                    "Kubernetes context '{wanted_ctx}' not found in kubeconfig (refusing unsafe fallback to first cluster)"
                )
            })?
            .get("context")
            .ok_or_else(|| format!("Kubernetes context '{wanted_ctx}' is missing its 'context' body"))?;

        let cluster_name = ctx_entry
            .get("cluster")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| format!("Kubernetes context '{wanted_ctx}' does not specify a cluster"))?;
        let user_name = ctx_entry
            .get("user")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");

        if let Some(ns) = ctx_entry.get("namespace").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            if explicit_ns.is_none() && profile.database.trim().is_empty() {
                default_ns = ns.to_string();
            }
        }

        let clusters_arr = doc
            .get("clusters")
            .and_then(|v| v.as_array())
            .ok_or_else(|| "Invalid kubeconfig: missing 'clusters' array".to_string())?;
        let cl = clusters_arr
            .iter()
            .find(|c| c.get("name").and_then(|n| n.as_str()).map(str::trim) == Some(cluster_name))
            .ok_or_else(|| {
                format!(
                    "Kubernetes cluster '{cluster_name}' (from context '{wanted_ctx}') not found in kubeconfig"
                )
            })?
            .get("cluster")
            .ok_or_else(|| format!("Kubernetes cluster '{cluster_name}' is missing its 'cluster' body"))?;

        if let Some(srv) = cl.get("server").and_then(|v| v.as_str()) {
            server_url = srv.trim().trim_end_matches('/').to_string();
        }
        if ca_pem.trim().is_empty() {
            ca_pem = read_b64_or_file(cl, "certificate-authority-data", "certificate-authority", base_dir.as_deref());
        }
        if cl.get("insecure-skip-tls-verify").and_then(|v| v.as_bool()) == Some(true) {
            skip_verify = true;
        }

        if !user_name.is_empty() {
            let users_arr = doc
                .get("users")
                .and_then(|v| v.as_array())
                .ok_or_else(|| "Invalid kubeconfig: missing 'users' array".to_string())?;
            let usr = users_arr
                .iter()
                .find(|u| u.get("name").and_then(|n| n.as_str()).map(str::trim) == Some(user_name))
                .ok_or_else(|| {
                    format!(
                        "Kubernetes user '{user_name}' (from context '{wanted_ctx}') not found in kubeconfig"
                    )
                })?
                .get("user")
                .ok_or_else(|| format!("Kubernetes user '{user_name}' is missing its 'user' body"))?;

            if bearer.is_empty() {
                if let Some(t) = usr.get("token").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    bearer = t.trim().to_string();
                } else if let Some(tf) = usr.get("tokenFile").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    bearer = fs::read_to_string(tf).unwrap_or_default().trim().to_string();
                }
            }
            if client_cert.is_empty() {
                client_cert = read_b64_or_file(usr, "client-certificate-data", "client-certificate", base_dir.as_deref());
            }
            if client_key.is_empty() {
                client_key = read_b64_or_file(usr, "client-key-data", "client-key", base_dir.as_deref());
            }
            if let (Some(u), Some(pw)) = (
                usr.get("username").and_then(|v| v.as_str()).filter(|s| !s.is_empty()),
                usr.get("password").and_then(|v| v.as_str()).filter(|s| !s.is_empty()),
            ) {
                basic_auth = Some((u.to_string(), pw.to_string()));
            }
            if bearer.is_empty() && client_cert.is_empty() {
                if let Some(exec_obj) = usr.get("exec") {
                    let cache_scope = format!("{}:{wanted_ctx}:{user_name}", profile.id);
                    let (etok, ecert, ekey) = run_exec_credential(&cache_scope, exec_obj)?;
                    if !etok.is_empty() {
                        bearer = etok;
                    }
                    if !ecert.is_empty() && !ekey.is_empty() {
                        client_cert = ecert;
                        client_key = ekey;
                    }
                }
            }
        }
    }

    if server_url.is_empty() {
        let h = profile.host.trim();
        if h.is_empty() {
            return Err("Kubernetes API server URL or kubeconfig is required".into());
        }
        server_url = if h.starts_with("https://") || h.starts_with("http://") {
            h.trim_end_matches('/').to_string()
        } else {
            let pt = if profile.port == 0 { 6443 } else { profile.port };
            format!("{}://{h}:{pt}", if profile.tls_mode == "plain" { "http" } else { "https" })
        };
    }

    let parsed = url::Url::parse(&server_url).map_err(|e| format!("Invalid Kubernetes API URL '{server_url}': {e}"))?;
    let is_tls = parsed.scheme() != "http";
    let orig_host = parsed.host_str().ok_or("Kubernetes URL missing host")?.to_string();
    let orig_port = parsed.port_or_known_default().unwrap_or(if is_tls { 6443 } else { 8080 });

    Ok(K8sResolvedEndpoint {
        server_url,
        orig_host,
        orig_port,
        is_tls,
        default_namespace: default_ns,
        ca_pem,
        insecure_skip_verify: skip_verify,
        bearer_token: bearer,
        basic_auth,
        client_cert_pem: client_cert,
        client_key_pem: client_key,
        ssh_tunnel_profile_id: profile.ssh_tunnel_profile_id.trim().to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_multi_cluster_kubeconfig() -> &'static str {
        r#"
apiVersion: v1
kind: Config
current-context: prod-ctx
clusters:
  - name: prod-cluster
    cluster:
      server: https://prod.k8s.example.com:6443
  - name: dev-cluster
    cluster:
      server: https://dev.k8s.example.com:6443
users:
  - name: prod-user
    user:
      token: prod-secret-token
  - name: dev-user
    user:
      token: dev-secret-token
contexts:
  - name: prod-ctx
    context:
      cluster: prod-cluster
      user: prod-user
      namespace: prod-ns
  - name: dev-ctx
    context:
      cluster: dev-cluster
      user: dev-user
      namespace: dev-ns
"#
    }

    fn test_profile(id: &str) -> ConnectionProfile {
        serde_json::from_value(serde_json::json!({
            "id": id,
            "name": id,
            "kind": "kubernetes"
        }))
        .expect("valid ConnectionProfile")
    }

    #[test]
    fn k8s_context_and_namespace_options_are_honored() {
        let mut p = test_profile("k8s-test-1");
        p.options.insert("kubeconfigContent".into(), sample_multi_cluster_kubeconfig().into());
        p.options.insert("k8sContext".into(), "dev-ctx".into());
        p.options.insert("k8sNamespace".into(), "custom-dev-ns".into());

        let ep = resolve_k8s_from_profile(&p).expect("should resolve dev-ctx");
        assert_eq!(ep.server_url, "https://dev.k8s.example.com:6443");
        assert_eq!(ep.bearer_token, "dev-secret-token");
        assert_eq!(ep.default_namespace, "custom-dev-ns");
    }

    #[test]
    fn missing_context_cluster_or_user_never_falls_back_to_first_cluster() {
        let mut p = test_profile("k8s-test-missing");
        p.options.insert("kubeconfigContent".into(), sample_multi_cluster_kubeconfig().into());
        p.options.insert("k8sContext".into(), "staging-nonexistent".into());

        let err = resolve_k8s_from_profile(&p).err().expect("missing context must fail");
        assert!(err.contains("staging-nonexistent"));

        // Missing cluster must also fail rather than connecting to prod-cluster
        let broken_cluster_kc = r#"
apiVersion: v1
kind: Config
current-context: broken-ctx
clusters:
  - name: prod-cluster
    cluster:
      server: https://prod.k8s.example.com:6443
users:
  - name: dev-user
    user:
      token: dev-tok
contexts:
  - name: broken-ctx
    context:
      cluster: typo-cluster
      user: dev-user
"#;
        p.options.insert("kubeconfigContent".into(), broken_cluster_kc.into());
        p.options.remove("k8sContext");
        let err2 = resolve_k8s_from_profile(&p).err().expect("missing cluster must fail");
        assert!(err2.contains("typo-cluster"));
    }

    #[test]
    fn rfc3339_timestamp_parsing_works() {
        assert_eq!(parse_rfc3339_epoch_secs("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(parse_rfc3339_epoch_secs("2025-01-01T00:00:00Z"), Some(1_735_689_600));
        assert_eq!(parse_rfc3339_epoch_secs("2025-01-01T08:00:00+08:00"), Some(1_735_689_600));
    }
}
