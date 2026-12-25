//! Pure-Rust Indentation-Aware YAML/JSON `kubeconfig` Parser & Endpoint Resolver (`k8s_kubeconfig.rs`).

use crate::k8s_host::K8sContextInfo;
use crate::proc_util::configure_background_std_command;
use crate::vault::{ConnectionProfile, SecretVault, WorkbenchStore};
use base64::Engine as _;
use std::fs;
use std::path::{Path, PathBuf};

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

fn run_exec_credential(exec_obj: &serde_json::Value) -> Option<(String, String, String)> {
    let cmd_name = exec_obj.get("command")?.as_str()?.trim();
    if cmd_name.is_empty() {
        return None;
    }
    let mut cmd = std::process::Command::new(cmd_name);
    configure_background_std_command(&mut cmd);
    if let Some(args) = exec_obj.get("args").and_then(|v| v.as_array()) {
        for a in args.iter().filter_map(|x| x.as_str()) {
            cmd.arg(a);
        }
    }
    if let Some(envs) = exec_obj.get("env").and_then(|v| v.as_array()) {
        for e in envs {
            if let (Some(n), Some(v)) = (e.get("name").and_then(|x| x.as_str()), e.get("value").and_then(|x| x.as_str())) {
                cmd.env(n, v);
            }
        }
    }
    let out = cmd.output().ok().filter(|o| o.status.success())?;
    let val: serde_json::Value = serde_json::from_slice(&out.stdout).ok()?;
    let st = val.get("status")?;
    Some((
        st.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        st.get("clientCertificateData").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        st.get("clientKeyData").and_then(|v| v.as_str()).unwrap_or("").to_string(),
    ))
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

    let mut server_url = String::new();
    let mut default_ns = profile
        .options
        .get("namespace")
        .cloned()
        .filter(|s| !s.trim().is_empty())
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
        let wanted_ctx = profile
            .options
            .get("context")
            .or_else(|| profile.options.get("kubeContext"))
            .map(String::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| doc.get("current-context").and_then(|v| v.as_str()))
            .unwrap_or("");
        let ctx_entry = doc
            .get("contexts")
            .and_then(|v| v.as_array())
            .and_then(|arr| arr.iter().find(|c| c.get("name").and_then(|n| n.as_str()) == Some(wanted_ctx)).or_else(|| arr.first()))
            .and_then(|c| c.get("context"));
        let cluster_name = ctx_entry.and_then(|c| c.get("cluster")).and_then(|v| v.as_str()).unwrap_or("");
        let user_name = ctx_entry.and_then(|c| c.get("user")).and_then(|v| v.as_str()).unwrap_or("");
        if let Some(ns) = ctx_entry.and_then(|c| c.get("namespace")).and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if profile.options.get("namespace").is_none() && profile.database.trim().is_empty() {
                default_ns = ns.to_string();
            }
        }
        if let Some(cl) = doc
            .get("clusters")
            .and_then(|v| v.as_array())
            .and_then(|arr| arr.iter().find(|c| c.get("name").and_then(|n| n.as_str()) == Some(cluster_name)).or_else(|| arr.first()))
            .and_then(|c| c.get("cluster"))
        {
            if let Some(srv) = cl.get("server").and_then(|v| v.as_str()) {
                server_url = srv.trim().trim_end_matches('/').to_string();
            }
            if ca_pem.trim().is_empty() {
                ca_pem = read_b64_or_file(cl, "certificate-authority-data", "certificate-authority", base_dir.as_deref());
            }
            if cl.get("insecure-skip-tls-verify").and_then(|v| v.as_bool()) == Some(true) {
                skip_verify = true;
            }
        }
        if let Some(usr) = doc
            .get("users")
            .and_then(|v| v.as_array())
            .and_then(|arr| arr.iter().find(|u| u.get("name").and_then(|n| n.as_str()) == Some(user_name)).or_else(|| arr.first()))
            .and_then(|u| u.get("user"))
        {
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
                if let Some((etok, ecert, ekey)) = usr.get("exec").and_then(run_exec_credential) {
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
