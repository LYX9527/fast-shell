//! Kubernetes REST API & Service->Ready Pod Resolver (`k8s_host.rs`).

pub use crate::k8s_kubeconfig::list_kubeconfig_contexts;
use crate::k8s_kubeconfig::{parse_yaml_or_json, resolve_k8s_profile, K8sResolvedEndpoint};
use crate::k8s_ws::ActiveK8sPortForward;
use crate::terminal_ssh::{EphemeralTunnel, TerminalManager};
use crate::vault::WorkbenchStore;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct K8sTunnelSpec {
    pub k8s_profile_id: String,
    #[serde(default = "default_ns")]
    pub namespace: String,
    #[serde(default = "default_svc_kind")]
    pub target_kind: String,
    pub target_name: String,
    pub remote_port: u16,
}

fn default_ns() -> String { "default".into() }
fn default_svc_kind() -> String { "service".into() }

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct K8sContextInfo {
    pub name: String,
    pub cluster: String,
    pub user: String,
    pub namespace: Option<String>,
    pub is_current: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct K8sResourceItem {
    pub kind: String,
    pub name: String,
    pub namespace: String,
    pub status: String,
    pub ready: Option<String>,
    pub restarts: Option<u32>,
    pub age: Option<String>,
    pub ip_or_cluster_ip: Option<String>,
    pub ports: Option<String>,
    pub containers: Option<Vec<String>>,
    pub labels: Option<BTreeMap<String, String>>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct K8sPortForwardItem {
    pub forward_id: String,
    pub profile_id: String,
    pub namespace: String,
    pub target_kind: String,
    pub target_name: String,
    pub local_port: u16,
    pub remote_port: u16,
    pub active: bool,
}

pub struct K8sHost {
    pub(crate) forwards: Mutex<HashMap<String, ActiveK8sPortForward>>,
    pub(crate) auto_bridges: Mutex<HashMap<String, String>>,
    pub(crate) next_id: AtomicU64,
}

impl K8sHost {
    pub fn new() -> Self {
        Self {
            forwards: Mutex::new(HashMap::new()),
            auto_bridges: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
        }
    }
}

async fn build_k8s_http_client(
    ep: &K8sResolvedEndpoint,
    term_mgr: &Arc<TerminalManager>,
) -> Result<(reqwest::Client, String, Option<EphemeralTunnel>), String> {
    let mut b = reqwest::Client::builder().timeout(Duration::from_secs(30));
    let (mut skip_verify, mut tun, mut base_url) = (ep.insecure_skip_verify, None, ep.server_url.clone());

    if !ep.ssh_tunnel_profile_id.is_empty() {
        let t = term_mgr.open_ephemeral_tunnel(&ep.ssh_tunnel_profile_id, &ep.orig_host, ep.orig_port).await?;
        let lp = t.local_port;
        tun = Some(t);
        let mut u = url::Url::parse(&ep.server_url).map_err(|e| e.to_string())?;
        if ep.orig_host.parse::<IpAddr>().is_err() {
            b = b.resolve(&ep.orig_host, SocketAddr::from(([127, 0, 0, 1], lp)));
            let _ = u.set_port(Some(lp));
        } else {
            let _ = u.set_host(Some("127.0.0.1"));
            let _ = u.set_port(Some(lp));
            skip_verify = true;
        }
        base_url = u.to_string().trim_end_matches('/').to_string();
    }
    if skip_verify {
        b = b.danger_accept_invalid_certs(true);
    } else if !ep.ca_pem.trim().is_empty() {
        for der in crate::services_host::parse_all_pem_cert_ders(&ep.ca_pem)? {
            if let Ok(cert) = reqwest::Certificate::from_der(&der) {
                b = b.add_root_certificate(cert);
            }
        }
    }
    if !ep.client_cert_pem.trim().is_empty() && !ep.client_key_pem.trim().is_empty() {
        let combined = format!("{}\n{}", ep.client_cert_pem.trim(), ep.client_key_pem.trim());
        b = b.identity(reqwest::Identity::from_pem(combined.as_bytes()).map_err(|e| format!("Invalid K8s client cert PEM: {e}"))?);
    }
    Ok((b.build().map_err(|e| format!("K8s HTTP client error: {e}"))?, base_url, tun))
}

fn apply_k8s_auth(req: reqwest::RequestBuilder, ep: &K8sResolvedEndpoint) -> reqwest::RequestBuilder {
    if !ep.bearer_token.is_empty() {
        req.bearer_auth(&ep.bearer_token)
    } else if let Some((ref u, ref pw)) = ep.basic_auth {
        req.basic_auth(u, Some(pw))
    } else {
        req
    }
}

fn k8s_resource_api_path(kind: &str, namespace: Option<&str>, name: Option<&str>) -> Result<(String, &'static str), String> {
    let (group_prefix, plural, namespaced, canonical) = match kind.trim().to_ascii_lowercase().as_str() {
        "pod" | "pods" | "po" => ("/api/v1", "pods", true, "Pod"),
        "service" | "services" | "svc" => ("/api/v1", "services", true, "Service"),
        "configmap" | "configmaps" | "cm" => ("/api/v1", "configmaps", true, "ConfigMap"),
        "secret" | "secrets" => ("/api/v1", "secrets", true, "Secret"),
        "event" | "events" | "ev" => ("/api/v1", "events", true, "Event"),
        "namespace" | "namespaces" | "ns" => ("/api/v1", "namespaces", false, "Namespace"),
        "node" | "nodes" | "no" => ("/api/v1", "nodes", false, "Node"),
        "deployment" | "deployments" | "deploy" => ("/apis/apps/v1", "deployments", true, "Deployment"),
        "statefulset" | "statefulsets" | "sts" => ("/apis/apps/v1", "statefulsets", true, "StatefulSet"),
        "daemonset" | "daemonsets" | "ds" => ("/apis/apps/v1", "daemonsets", true, "DaemonSet"),
        "ingress" | "ingresses" | "ing" => ("/apis/networking.k8s.io/v1", "ingresses", true, "Ingress"),
        "job" | "jobs" => ("/apis/batch/v1", "jobs", true, "Job"),
        "cronjob" | "cronjobs" | "cj" => ("/apis/batch/v1", "cronjobs", true, "CronJob"),
        other => return Err(format!("Unsupported Kubernetes resource kind '{other}'")),
    };
    let ns_clean = namespace.map(str::trim).filter(|s| !s.is_empty() && *s != "*" && !s.eq_ignore_ascii_case("all"));
    let path = if namespaced {
        match (ns_clean, name) {
            (Some(ns), Some(nm)) => format!("{group_prefix}/namespaces/{ns}/{plural}/{nm}"),
            (Some(ns), None) => format!("{group_prefix}/namespaces/{ns}/{plural}"),
            (None, None) => format!("{group_prefix}/{plural}"),
            (None, Some(_)) => return Err(format!("Namespace is required for {canonical}")),
        }
    } else if let Some(nm) = name {
        format!("{group_prefix}/{plural}/{nm}")
    } else {
        format!("{group_prefix}/{plural}")
    };
    Ok((path, canonical))
}

impl K8sHost {
    pub async fn list_resources(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        kind: &str,
        namespace: Option<String>,
    ) -> Result<Vec<K8sResourceItem>, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns_eff = namespace.or_else(|| Some(ep.default_namespace.clone()));
        let (api_path, canonical) = k8s_resource_api_path(kind, ns_eff.as_deref(), None)?;
        let (cl, base, _tun) = build_k8s_http_client(&ep, term_mgr).await?;
        let resp = apply_k8s_auth(cl.get(format!("{base}{api_path}")), &ep).send().await.map_err(|e| format!("K8s request failed: {e}"))?;
        if !resp.status().is_success() {
            return Err(format!("K8s HTTP {}: {}", resp.status(), resp.text().await.unwrap_or_default()));
        }
        let val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        let items = val.get("items").and_then(|v| v.as_array()).cloned().unwrap_or_default();
        Ok(items.iter().map(|it| summarize_k8s_item(canonical, it)).collect())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn pod_logs(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        namespace: &str,
        pod: &str,
        container: Option<String>,
        tail_lines: Option<u32>,
    ) -> Result<String, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns = if namespace.trim().is_empty() { &ep.default_namespace } else { namespace.trim() };
        let tail = tail_lines.unwrap_or(250).clamp(1, 20_000);
        let mut url_path = format!("/api/v1/namespaces/{ns}/pods/{}/log?tailLines={tail}&timestamps=true", pod.trim());
        if let Some(c) = container.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) {
            url_path.push_str(&format!("&container={c}"));
        }
        let (cl, base, _tun) = build_k8s_http_client(&ep, term_mgr).await?;
        let resp = apply_k8s_auth(cl.get(format!("{base}{url_path}")), &ep).send().await.map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            return Err(format!("K8s logs HTTP {}: {}", resp.status(), resp.text().await.unwrap_or_default()));
        }
        resp.text().await.map_err(|e| e.to_string())
    }

    pub async fn get_manifest(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        kind: &str,
        namespace: &str,
        name: &str,
    ) -> Result<String, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns = if namespace.trim().is_empty() { &ep.default_namespace } else { namespace.trim() };
        let (api_path, _) = k8s_resource_api_path(kind, Some(ns), Some(name.trim()))?;
        let (cl, base, _tun) = build_k8s_http_client(&ep, term_mgr).await?;
        let resp = apply_k8s_auth(cl.get(format!("{base}{api_path}")), &ep).send().await.map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            return Err(format!("K8s get manifest HTTP {}: {}", resp.status(), resp.text().await.unwrap_or_default()));
        }
        let mut val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        if let Some(meta) = val.get_mut("metadata").and_then(|m| m.as_object_mut()) {
            meta.remove("managedFields");
        }
        serde_json::to_string_pretty(&val).map_err(|e| e.to_string())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn apply_manifest(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        kind: &str,
        namespace: &str,
        name: &str,
        manifest_json: &str,
        dry_run: bool,
        force: bool,
    ) -> Result<String, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let doc = parse_yaml_or_json(manifest_json)?;
        let eff_kind = doc.get("kind").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(kind);
        let eff_name = doc.get("metadata").and_then(|m| m.get("name")).and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(name.trim());
        let eff_ns = doc
            .get("metadata")
            .and_then(|m| m.get("namespace"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(if namespace.trim().is_empty() { &ep.default_namespace } else { namespace.trim() });
        let (api_path, _) = k8s_resource_api_path(eff_kind, Some(eff_ns), Some(eff_name))?;
        let (cl, base, _tun) = build_k8s_http_client(&ep, term_mgr).await?;
        let body_str = serde_json::to_string(&doc).map_err(|e| e.to_string())?;

        let mut patch_qp = vec!["fieldManager=fastshell"];
        if force {
            patch_qp.push("force=true");
        }
        if dry_run {
            patch_qp.push("dryRun=All");
        }
        let patch_url = format!("{base}{api_path}?{}", patch_qp.join("&"));

        let resp = apply_k8s_auth(
            cl.patch(&patch_url)
                .header("Content-Type", "application/apply-patch+json")
                .body(body_str.clone()),
            &ep,
        )
        .send()
        .await
        .map_err(|e| e.to_string())?;
        if resp.status().is_success() {
            let mut v: serde_json::Value = resp.json().await.unwrap_or(doc);
            if let Some(meta) = v.get_mut("metadata").and_then(|m| m.as_object_mut()) {
                meta.remove("managedFields");
            }
            return serde_json::to_string_pretty(&v).map_err(|e| e.to_string());
        }
        let patch_status = resp.status();
        let patch_err_txt = resp.text().await.unwrap_or_default();
        // Only fall back to PUT when server does not support Server-Side Apply (HTTP 415);
        // never silently overwrite field ownership conflicts (409) or validation errors (400/422)!
        if patch_status.as_u16() != 415 {
            return Err(format!("K8s apply failed (HTTP {patch_status}): {patch_err_txt}"));
        }

        let put_url = if dry_run {
            format!("{base}{api_path}?dryRun=All")
        } else {
            format!("{base}{api_path}")
        };
        let put_resp = apply_k8s_auth(
            cl.put(&put_url).header("Content-Type", "application/json").body(body_str),
            &ep,
        )
        .send()
        .await
        .map_err(|e| e.to_string())?;
        if !put_resp.status().is_success() {
            return Err(format!("K8s apply failed (HTTP {}): {}", put_resp.status(), put_resp.text().await.unwrap_or_default()));
        }
        serde_json::to_string_pretty(&put_resp.json::<serde_json::Value>().await.unwrap_or_default()).map_err(|e| e.to_string())
    }

    pub async fn restart_deployment(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        namespace: &str,
        name: &str,
    ) -> Result<String, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns = if namespace.trim().is_empty() { &ep.default_namespace } else { namespace.trim() };
        let (ts, _) = crate::sync_migration::format_utc_amz_timestamps(
            SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0),
        );
        let patch = serde_json::json!({ "spec": { "template": { "metadata": { "annotations": { "kubectl.kubernetes.io/restartedAt": ts } } } } });
        let (cl, base, _tun) = build_k8s_http_client(&ep, term_mgr).await?;
        let resp = apply_k8s_auth(
            cl.patch(format!("{base}/apis/apps/v1/namespaces/{ns}/deployments/{}", name.trim()))
                .header("Content-Type", "application/strategic-merge-patch+json")
                .body(patch.to_string()),
            &ep,
        )
        .send()
        .await
        .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            return Err(format!("K8s rollout restart failed: {}", resp.text().await.unwrap_or_default()));
        }
        Ok(format!("Rollout restart triggered for deployment/{} in {ns}", name.trim()))
    }

    pub async fn delete_pod(
        &self,
        store: &WorkbenchStore,
        term_mgr: &Arc<TerminalManager>,
        profile_id: &str,
        namespace: &str,
        name: &str,
    ) -> Result<String, String> {
        let ep = resolve_k8s_profile(store, profile_id)?;
        let ns = if namespace.trim().is_empty() { &ep.default_namespace } else { namespace.trim() };
        let (cl, base, _tun) = build_k8s_http_client(&ep, term_mgr).await?;
        let resp = apply_k8s_auth(cl.delete(format!("{base}/api/v1/namespaces/{ns}/pods/{}", name.trim())), &ep)
            .send()
            .await
            .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            return Err(format!("K8s delete pod failed: {}", resp.text().await.unwrap_or_default()));
        }
        Ok(format!("Deleted pod/{} in {ns}", name.trim()))
    }

    pub(crate) async fn resolve_service_to_ready_pod(
        &self,
        ep: &K8sResolvedEndpoint,
        term_mgr: &Arc<TerminalManager>,
        namespace: &str,
        svc_name: &str,
        service_port: u16,
    ) -> Result<(String, u16), String> {
        let (cl, base, _tun) = build_k8s_http_client(ep, term_mgr).await?;
        let sresp = apply_k8s_auth(cl.get(format!("{base}/api/v1/namespaces/{namespace}/services/{svc_name}")), ep)
            .send()
            .await
            .map_err(|e| e.to_string())?;
        if !sresp.status().is_success() {
            return Err(format!("K8s service '{namespace}/{svc_name}' not found (HTTP {})", sresp.status()));
        }
        let svc: serde_json::Value = sresp.json().await.map_err(|e| e.to_string())?;
        let selector = svc.get("spec").and_then(|s| s.get("selector")).and_then(|s| s.as_object()).filter(|m| !m.is_empty())
            .ok_or_else(|| format!("Service '{namespace}/{svc_name}' has no Pod label selector"))?;
        let sel_query = selector.iter().filter_map(|(k, v)| v.as_str().map(|vs| format!("{k}={vs}"))).collect::<Vec<_>>().join(",");

        let (mut target_num, mut target_named) = (service_port, None);
        if let Some(ports) = svc.get("spec").and_then(|s| s.get("ports")).and_then(|p| p.as_array()) {
            if let Some(matched) = ports.iter().find(|p| p.get("port").and_then(|x| x.as_u64()) == Some(u64::from(service_port))).or_else(|| ports.first()) {
                if let Some(tp) = matched.get("targetPort") {
                    if let Some(n) = tp.as_u64().and_then(|x| u16::try_from(x).ok()) {
                        target_num = n;
                    } else if let Some(s) = tp.as_str() {
                        match s.parse::<u16>() {
                            Ok(n) => target_num = n,
                            Err(_) => target_named = Some(s.to_string()),
                        }
                    }
                }
            }
        }

        let mut pods_url = url::Url::parse(&format!("{base}/api/v1/namespaces/{namespace}/pods")).map_err(|e| e.to_string())?;
        pods_url.query_pairs_mut().append_pair("labelSelector", &sel_query);
        let presp = apply_k8s_auth(cl.get(pods_url), ep).send().await.map_err(|e| e.to_string())?;
        let pval: serde_json::Value = presp.json().await.map_err(|e| e.to_string())?;
        for pod in pval.get("items").and_then(|v| v.as_array()).ok_or("Invalid K8s PodList")? {
            if pod.get("status").and_then(|s| s.get("phase")).and_then(|v| v.as_str()) != Some("Running") {
                continue;
            }
            let Some(pname) = pod.get("metadata").and_then(|m| m.get("name")).and_then(|v| v.as_str()) else { continue };
            if let Some(ref named) = target_named {
                if let Some(cs) = pod.get("spec").and_then(|s| s.get("containers")).and_then(|v| v.as_array()) {
                    for c in cs {
                        if let Some(cp) = c.get("ports").and_then(|v| v.as_array()).and_then(|arr| {
                            arr.iter()
                                .find(|p| p.get("name").and_then(|n| n.as_str()) == Some(named.as_str()))
                                .and_then(|p| p.get("containerPort").and_then(|x| x.as_u64()))
                        }) {
                            target_num = cp as u16;
                        }
                    }
                }
            }
            return Ok((pname.to_string(), target_num));
        }
        Err(format!("No running Pod matched service '{namespace}/{svc_name}' ({sel_query})"))
    }
}

fn summarize_k8s_item(kind: &str, it: &serde_json::Value) -> K8sResourceItem {
    let (meta, spec, st) = (
        it.get("metadata").unwrap_or(&serde_json::Value::Null),
        it.get("spec").unwrap_or(&serde_json::Value::Null),
        it.get("status").unwrap_or(&serde_json::Value::Null),
    );
    let name = meta.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let ns = meta.get("namespace").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let age = meta.get("creationTimestamp").and_then(|v| v.as_str()).map(str::to_owned);
    let labels = meta.get("labels").and_then(|v| v.as_object()).map(|m| {
        m.iter().filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string()))).collect::<BTreeMap<_, _>>()
    });
    let mut status = st.get("phase").and_then(|v| v.as_str()).unwrap_or("Active").to_string();
    let (mut ready, mut restarts, mut ports, mut containers) = (None, None, None, None);
    let mut ip = st.get("podIP").or_else(|| spec.get("clusterIP")).and_then(|v| v.as_str()).map(str::to_owned);

    match kind {
        "Pod" => {
            let cs = spec.get("containers").and_then(|v| v.as_array()).map(|arr| {
                arr.iter().filter_map(|c| c.get("name").and_then(|n| n.as_str()).map(str::to_owned)).collect::<Vec<_>>()
            });
            let total = cs.as_ref().map_or(0, Vec::len);
            containers = cs;
            let (mut rdy, mut rst) = (0usize, 0u32);
            if let Some(cstats) = st.get("containerStatuses").and_then(|v| v.as_array()) {
                for c in cstats {
                    rdy += usize::from(c.get("ready").and_then(|b| b.as_bool()) == Some(true));
                    rst += c.get("restartCount").and_then(|n| n.as_u64()).unwrap_or(0) as u32;
                }
            }
            ready = Some(format!("{rdy}/{total}"));
            restarts = Some(rst);
        }
        "Deployment" | "StatefulSet" => {
            let desired = spec.get("replicas").and_then(|n| n.as_u64()).unwrap_or(1);
            let rdy = st.get("readyReplicas").and_then(|n| n.as_u64()).unwrap_or(0);
            ready = Some(format!("{rdy}/{desired}"));
            status = if rdy >= desired { "Ready".into() } else { "Progressing".into() };
        }
        "Service" => {
            status = spec.get("type").and_then(|v| v.as_str()).unwrap_or("ClusterIP").to_string();
            ports = spec.get("ports").and_then(|v| v.as_array()).map(|parr| {
                parr.iter()
                    .filter_map(|p| Some(format!("{}/{}", p.get("port")?.as_u64()?, p.get("protocol").and_then(|v| v.as_str()).unwrap_or("TCP"))))
                    .collect::<Vec<_>>()
                    .join(", ")
            });
        }
        "Node" => {
            ip = st.get("addresses").and_then(|v| v.as_array()).and_then(|a| a.first()).and_then(|a| a.get("address")).and_then(|v| v.as_str()).map(str::to_owned);
            let is_rdy = st.get("conditions").and_then(|v| v.as_array()).is_some_and(|arr| {
                arr.iter().any(|c| c.get("type").and_then(|t| t.as_str()) == Some("Ready") && c.get("status").and_then(|s| s.as_str()) == Some("True"))
            });
            status = if is_rdy { "Ready".into() } else { "NotReady".into() };
            ports = st
                .get("nodeInfo")
                .and_then(|ni| ni.get("kubeletVersion"))
                .and_then(|v| v.as_str())
                .map(str::to_owned);
        }
        "Job" => {
            let completions = spec.get("completions").and_then(|n| n.as_u64()).unwrap_or(1);
            let succeeded = st.get("succeeded").and_then(|n| n.as_u64()).unwrap_or(0);
            let failed = st.get("failed").and_then(|n| n.as_u64()).unwrap_or(0);
            ready = Some(format!("{succeeded}/{completions}"));
            status = if succeeded >= completions {
                "Complete".into()
            } else if failed > 0 {
                "Failed".into()
            } else {
                "Running".into()
            };
        }
        "Ingress" => {
            let hosts = spec
                .get("rules")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|r| r.get("host").and_then(|h| h.as_str()))
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .filter(|s| !s.is_empty());
            let lb_ip = st
                .get("loadBalancer")
                .and_then(|lb| lb.get("ingress"))
                .and_then(|v| v.as_array())
                .and_then(|arr| arr.first())
                .and_then(|i| i.get("ip").or_else(|| i.get("hostname")))
                .and_then(|v| v.as_str())
                .map(str::to_owned);
            ip = lb_ip;
            ports = hosts;
            status = spec
                .get("ingressClassName")
                .and_then(|v| v.as_str())
                .unwrap_or("Active")
                .to_string();
        }
        "Event" => {
            let ev_type = it.get("type").and_then(|v| v.as_str()).unwrap_or("Normal");
            let reason = it.get("reason").and_then(|v| v.as_str()).unwrap_or("");
            status = if reason.is_empty() {
                ev_type.to_string()
            } else {
                format!("{ev_type}: {reason}")
            };
            let inv = it.get("involvedObject").unwrap_or(&serde_json::Value::Null);
            let inv_kind = inv.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let inv_name = inv.get("name").and_then(|v| v.as_str()).unwrap_or("");
            if !inv_kind.is_empty() || !inv_name.is_empty() {
                ip = Some(format!("{inv_kind}/{inv_name}"));
            }
            if let Some(cnt) = it.get("count").and_then(|v| v.as_u64()) {
                ready = Some(format!("×{cnt}"));
                restarts = Some(cnt as u32);
            }
            ports = it
                .get("message")
                .or_else(|| it.get("note"))
                .and_then(|v| v.as_str())
                .map(|m| m.trim().to_string());
        }
        _ => {}
    }

    let eff_age = if kind == "Event" {
        it.get("lastTimestamp")
            .or_else(|| it.get("eventTime"))
            .and_then(|v| v.as_str())
            .map(str::to_owned)
            .or(age)
    } else {
        age
    };

    K8sResourceItem { kind: kind.to_string(), name, namespace: ns, status, ready, restarts, age: eff_age, ip_or_cluster_ip: ip, ports, containers, labels }
}
