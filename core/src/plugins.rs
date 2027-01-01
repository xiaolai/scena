use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::fs_atomic::{path_is_inside, preserve_corrupt_file, write_bytes_atomic};
use crate::webchannel::validate_manifest_value;
use crate::{current_utc_iso8601, CoreError};

const VALID_KINDS: &[&str] = &["in-process", "external-stdio", "external-web-channel"];
const VALID_CAPABILITIES: &[&str] = &[
    "mediaSource",
    "workspaceStage",
    "webChannel",
    "settingsPane",
    "playerOverlay",
    "inspectorPane",
    "urlResolver",
    "commandPalette",
];
const CURRENT_REGISTRY_SCHEMA: i32 = 1;

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginRegistryDoc {
    #[serde(default = "default_schema_version")]
    pub schema_version: i32,
    #[serde(default)]
    pub disabled_ids: Vec<String>,
    #[serde(default)]
    pub enabled_ids: Vec<String>,
    #[serde(default)]
    pub paths: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

fn default_schema_version() -> i32 {
    CURRENT_REGISTRY_SCHEMA
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoveredPlugin {
    pub id: String,
    pub name: String,
    pub version: String,
    pub summary: String,
    pub kind: String,
    pub capabilities: Vec<String>,
    pub permissions: Vec<String>,
    pub author: String,
    pub executable_path: Option<String>,
    pub resolved_executable_path: Option<String>,
    pub manifest_path: String,
    pub plugin_dir: String,
    pub enabled: bool,
    pub web_channel: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PluginDiscoveryError {
    pub path: String,
    pub plugin_id: Option<String>,
    pub code: String,
    pub message: String,
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "plugins.discover_stdio" => handle_discover_stdio(payload),
        "plugins.registry_load" => handle_registry_load(payload),
        "plugins.registry_save" => handle_registry_save(payload),
        "plugins.jsonrpc_frame" => handle_jsonrpc_frame(payload),
        "plugins.jsonrpc_parse" => handle_jsonrpc_parse(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported plugins op: {other}"),
        )),
    }
}

fn dedupe_sorted(items: Vec<String>) -> Vec<String> {
    let mut set = BTreeSet::new();
    for item in items {
        let trimmed = item.trim();
        if !trimmed.is_empty() {
            set.insert(trimmed.to_string());
        }
    }
    set.into_iter().collect()
}

fn validate_relative_exec_path(raw: &str, plugin_dir: &Path) -> Result<String, CoreError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(CoreError::new(
            "invalidExecutablePath",
            "executablePath must not be empty",
        ));
    }
    let rel = Path::new(trimmed);
    if rel.is_absolute()
        || trimmed.starts_with('/')
        || trimmed.starts_with('\\')
        || rel.components().any(|c| matches!(c, Component::ParentDir))
    {
        return Err(CoreError::new(
            "executableOutsidePluginDir",
            format!("executablePath '{trimmed}' escapes plugin directory"),
        ));
    }
    let candidate = plugin_dir.join(rel);
    match fs::symlink_metadata(&candidate) {
        Ok(_) => {
            if !path_is_inside(&candidate, plugin_dir) {
                return Err(CoreError::new(
                    "executableOutsidePluginDir",
                    format!("executablePath '{trimmed}' resolves outside plugin directory"),
                ));
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            // Walk existing ancestors so a symlinked directory cannot escape even when the leaf is missing.
            let mut ancestor = candidate.as_path();
            while let Some(parent) = ancestor.parent() {
                if parent == plugin_dir {
                    break;
                }
                match fs::symlink_metadata(parent) {
                    Ok(_) => {
                        if !path_is_inside(parent, plugin_dir) {
                            return Err(CoreError::new(
                                "executableOutsidePluginDir",
                                format!(
                                    "executablePath '{trimmed}' resolves outside plugin directory"
                                ),
                            ));
                        }
                        break;
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        ancestor = parent;
                    }
                    Err(_) => {
                        return Err(CoreError::new(
                            "executableOutsidePluginDir",
                            format!(
                                "executablePath '{trimmed}' could not be verified inside plugin directory"
                            ),
                        ));
                    }
                }
            }
        }
        Err(_) => {
            return Err(CoreError::new(
                "executableOutsidePluginDir",
                format!("executablePath '{trimmed}' could not be verified inside plugin directory"),
            ));
        }
    }
    Ok(candidate.to_string_lossy().into_owned())
}

fn parse_manifest_file(
    manifest_path: &Path,
    plugin_dir: &Path,
    enabled_set: Option<&BTreeSet<String>>,
    disabled_set: &BTreeSet<String>,
) -> Result<DiscoveredPlugin, PluginDiscoveryError> {
    let mp_str = manifest_path.to_string_lossy().into_owned();
    let make_err = |plugin_id: Option<String>, code: &str, message: String| PluginDiscoveryError {
        path: mp_str.clone(),
        plugin_id,
        code: code.to_string(),
        message,
    };

    let raw = fs::read(manifest_path)
        .map_err(|e| make_err(None, "ioError", format!("Failed reading manifest: {e}")))?;
    let val: Value = serde_json::from_slice(&raw)
        .map_err(|e| make_err(None, "invalidJson", format!("Invalid plugin.json: {e}")))?;
    let obj = val.as_object().ok_or_else(|| {
        make_err(
            None,
            "invalidManifest",
            "plugin.json must be an object".into(),
        )
    })?;

    let req_str = |key: &str, pid: Option<String>| -> Result<String, PluginDiscoveryError> {
        obj.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .ok_or_else(|| {
                make_err(
                    pid,
                    "missingField",
                    format!("Missing or empty required field '{key}'"),
                )
            })
    };

    let id = req_str("id", None)?;
    let name = req_str("name", Some(id.clone()))?;
    let version = req_str("version", Some(id.clone()))?;
    let kind = req_str("kind", Some(id.clone()))?;
    if !VALID_KINDS.contains(&kind.as_str()) {
        return Err(make_err(
            Some(id),
            "invalidKind",
            format!("Unsupported plugin kind '{kind}'"),
        ));
    }

    let caps_arr = obj
        .get("capabilities")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            make_err(
                Some(id.clone()),
                "missingField",
                "Missing or non-array required field 'capabilities'".into(),
            )
        })?;
    if caps_arr.is_empty() {
        return Err(make_err(
            Some(id),
            "invalidCapabilities",
            "capabilities must contain at least one capability".into(),
        ));
    }
    let mut capabilities = Vec::with_capacity(caps_arr.len());
    for cap in caps_arr {
        let s = cap.as_str().map(str::trim).unwrap_or("");
        if !VALID_CAPABILITIES.contains(&s) {
            return Err(make_err(
                Some(id),
                "invalidCapability",
                format!("Unsupported capability '{s}'"),
            ));
        }
        if !capabilities.iter().any(|c: &String| c == s) {
            capabilities.push(s.to_string());
        }
    }

    let executable_path = obj
        .get("executablePath")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let resolved_executable_path = if let Some(ref ep) = executable_path {
        Some(
            validate_relative_exec_path(ep, plugin_dir)
                .map_err(|e| make_err(Some(id.clone()), e.code, e.message))?,
        )
    } else {
        None
    };

    let web_channel = if let Some(wc) = obj.get("webChannel").filter(|v| !v.is_null()) {
        let validated = validate_manifest_value(wc)
            .map_err(|e| make_err(Some(id.clone()), e.code, e.message))?;
        Some(serde_json::to_value(validated).map_err(|e| {
            make_err(
                Some(id.clone()),
                "serializeError",
                format!("serialize failed: {e}"),
            )
        })?)
    } else {
        None
    };

    let permissions = obj
        .get("permissions")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();

    let summary = obj
        .get("summary")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let author = obj
        .get("author")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Scena")
        .to_string();

    let enabled = if disabled_set.contains(&id) {
        false
    } else if let Some(allow) = enabled_set {
        allow.contains(&id)
    } else {
        true
    };

    Ok(DiscoveredPlugin {
        id,
        name,
        version,
        summary,
        kind,
        capabilities,
        permissions,
        author,
        executable_path,
        resolved_executable_path,
        manifest_path: mp_str,
        plugin_dir: plugin_dir.to_string_lossy().into_owned(),
        enabled,
        web_channel,
    })
}

fn handle_discover_stdio(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(alias = "directory")]
        plugins_dir: String,
        #[serde(default)]
        enabled_ids: Option<Vec<String>>,
        #[serde(default)]
        disabled_ids: Vec<String>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("plugins.discover_stdio: {e}")))?;

    let root = PathBuf::from(&req.plugins_dir);
    if !root.exists() {
        return Ok(json!({ "plugins": [], "errors": [] }));
    }
    let entries = fs::read_dir(&root)
        .map_err(|e| CoreError::new("ioError", format!("Failed reading plugins dir: {e}")))?;

    let enabled_set: Option<BTreeSet<String>> = req
        .enabled_ids
        .map(|ids| dedupe_sorted(ids).into_iter().collect());
    let disabled_set: BTreeSet<String> = dedupe_sorted(req.disabled_ids).into_iter().collect();

    let mut plugins = Vec::new();
    let mut errors = Vec::new();
    let mut seen_ids = BTreeSet::new();

    let mut subdirs: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        .map(|e| e.path())
        .filter(|p| {
            let hidden = p
                .file_name()
                .and_then(|n| n.to_str())
                .map(|s| s.starts_with('.'))
                .unwrap_or(true);
            !hidden && p.is_dir()
        })
        .collect();
    subdirs.sort();

    for dir in subdirs {
        let manifest_path = dir.join("plugin.json");
        if !manifest_path.is_file() {
            continue;
        }
        match parse_manifest_file(&manifest_path, &dir, enabled_set.as_ref(), &disabled_set) {
            Ok(desc) => {
                if !seen_ids.insert(desc.id.clone()) {
                    errors.push(PluginDiscoveryError {
                        path: desc.manifest_path,
                        plugin_id: Some(desc.id.clone()),
                        code: "duplicatePluginId".into(),
                        message: format!("Duplicate plugin id '{}'", desc.id),
                    });
                } else {
                    plugins.push(desc);
                }
            }
            Err(err) => errors.push(err),
        }
    }

    plugins.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(json!({ "plugins": plugins, "errors": errors }))
}

fn handle_registry_load(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| {
            CoreError::new("invalidPayload", "plugins.registry_load: missing filePath")
        })?;
    let path = Path::new(file_path);
    let raw = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "registry": PluginRegistryDoc { schema_version: CURRENT_REGISTRY_SCHEMA, ..Default::default() }
            }));
        }
        Err(err) => {
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": Value::Null,
                "error": format!("Failed reading plugin registry: {err}"),
                "registry": PluginRegistryDoc { schema_version: CURRENT_REGISTRY_SCHEMA, ..Default::default() }
            }));
        }
    };
    let mut doc: PluginRegistryDoc = match serde_json::from_slice(&raw) {
        Ok(d) => d,
        Err(err) => {
            let backup = preserve_corrupt_file(path, "plugins-registry");
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid plugin registry JSON: {err}"),
                "registry": PluginRegistryDoc { schema_version: CURRENT_REGISTRY_SCHEMA, ..Default::default() }
            }));
        }
    };
    if doc.schema_version <= 0 {
        doc.schema_version = CURRENT_REGISTRY_SCHEMA;
    }
    doc.disabled_ids = dedupe_sorted(doc.disabled_ids);
    doc.enabled_ids = dedupe_sorted(doc.enabled_ids);
    Ok(json!({
        "exists": true,
        "corrupt": false,
        "registry": doc
    }))
}

fn handle_registry_save(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        registry: PluginRegistryDoc,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("plugins.registry_save: {e}")))?;
    let mut doc = req.registry;
    doc.schema_version = CURRENT_REGISTRY_SCHEMA;
    doc.disabled_ids = dedupe_sorted(doc.disabled_ids);
    doc.enabled_ids = dedupe_sorted(doc.enabled_ids);
    doc.updated_at = Some(current_utc_iso8601());
    let bytes = serde_json::to_vec_pretty(&doc)
        .map_err(|e| CoreError::new("serializeError", format!("registry serialize failed: {e}")))?;
    write_bytes_atomic(Path::new(&req.file_path), &bytes)?;
    Ok(json!({ "saved": true, "filePath": req.file_path, "registry": doc }))
}

fn handle_jsonrpc_frame(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    struct Req {
        #[serde(default = "default_rpc_id")]
        id: Value,
        method: String,
        #[serde(default = "default_params")]
        params: Value,
    }
    fn default_rpc_id() -> Value {
        json!(1)
    }
    fn default_params() -> Value {
        json!({})
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("plugins.jsonrpc_frame: {e}")))?;
    let method = req.method.trim();
    if method.is_empty() {
        return Err(CoreError::new(
            "invalidPayload",
            "JSON-RPC method must not be empty",
        ));
    }
    if !(req.id.is_number() || req.id.is_string() || req.id.is_null()) {
        return Err(CoreError::new(
            "invalidPayload",
            "JSON-RPC id must be number, string, or null",
        ));
    }
    let frame = json!({
        "jsonrpc": "2.0",
        "id": req.id,
        "method": method,
        "params": req.params
    });
    let json_text = serde_json::to_string(&frame)
        .map_err(|e| CoreError::new("serializeError", format!("frame serialize failed: {e}")))?;
    let line = format!("{json_text}\n");
    Ok(json!({ "id": req.id, "json": json_text, "line": line }))
}

fn handle_jsonrpc_parse(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        raw: String,
        #[serde(default)]
        expected_id: Option<Value>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("plugins.jsonrpc_parse: {e}")))?;
    let val: Value = serde_json::from_str(req.raw.trim())
        .map_err(|e| CoreError::new("invalidJsonRpc", format!("Malformed JSON-RPC: {e}")))?;
    let obj = val
        .as_object()
        .ok_or_else(|| CoreError::new("invalidJsonRpc", "JSON-RPC response must be an object"))?;
    if obj.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
        return Err(CoreError::new(
            "invalidJsonRpc",
            "Expected jsonrpc == \"2.0\"",
        ));
    }
    let id = obj.get("id").cloned().unwrap_or(Value::Null);
    if let Some(expected) = req.expected_id.as_ref().filter(|v| !v.is_null()) {
        if &id != expected {
            return Err(CoreError::new(
                "jsonRpcIdMismatch",
                "JSON-RPC response id mismatch",
            ));
        }
    }
    let has_result = obj.contains_key("result");
    let has_error = obj.contains_key("error");
    if has_result == has_error {
        return Err(CoreError::new(
            "invalidJsonRpc",
            "JSON-RPC response must contain exactly one of 'result' or 'error'",
        ));
    }
    if has_error {
        let err_obj = obj.get("error").and_then(Value::as_object).ok_or_else(|| {
            CoreError::new("invalidJsonRpc", "JSON-RPC error field must be an object")
        })?;
        let code = err_obj
            .get("code")
            .and_then(Value::as_i64)
            .unwrap_or(-32603);
        let message = err_obj
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("Unknown JSON-RPC error")
            .to_string();
        let data = err_obj.get("data").cloned().unwrap_or(Value::Null);
        return Ok(json!({
            "ok": false,
            "id": id,
            "result": Value::Null,
            "error": { "code": code, "message": message, "data": data }
        }));
    }
    let result = obj.get("result").cloned().unwrap_or(Value::Null);
    Ok(json!({
        "ok": true,
        "id": id,
        "result": result,
        "error": Value::Null
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unique_id_hex;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("scena-plugins-{label}-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn discovers_valid_plugins_and_rejects_path_escape() {
        let dir = temp_dir("discover");
        let good = dir.join("z-good");
        fs::create_dir_all(&good).unwrap();
        fs::write(good.join("run.py"), "#!/usr/bin/env python3\n").unwrap();
        fs::write(
            good.join("plugin.json"),
            r#"{"id":"com.example.good","name":"Good","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"run.py"}"#,
        )
        .unwrap();

        let bad = dir.join("a-bad");
        fs::create_dir_all(&bad).unwrap();
        fs::write(
            bad.join("plugin.json"),
            r#"{"id":"com.example.bad","name":"Bad","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"../escape.sh"}"#,
        )
        .unwrap();

        let res = handle_discover_stdio(json!({
            "pluginsDir": dir,
            "disabledIds": ["com.example.good"]
        }))
        .unwrap();
        assert_eq!(res["plugins"].as_array().unwrap().len(), 1);
        assert_eq!(res["plugins"][0]["id"], "com.example.good");
        assert_eq!(res["plugins"][0]["enabled"], false);
        assert_eq!(res["errors"].as_array().unwrap().len(), 1);
        assert_eq!(res["errors"][0]["code"], "executableOutsidePluginDir");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn registry_persists_atomically_and_backs_up_corrupt_file() {
        let dir = temp_dir("registry");
        let reg_path = dir.join("registry.json");
        let saved = handle_registry_save(json!({
            "filePath": reg_path,
            "registry": { "disabledIds": ["b", "a", "a"], "enabledIds": ["c"], "paths": { "c": "/tmp/c" } }
        }))
        .unwrap();
        assert_eq!(saved["saved"], true);
        let loaded = handle_registry_load(json!({ "filePath": reg_path })).unwrap();
        assert_eq!(loaded["exists"], true);
        assert_eq!(loaded["corrupt"], false);
        assert_eq!(loaded["registry"]["disabledIds"], json!(["a", "b"]));

        fs::write(&reg_path, "{broken").unwrap();
        let corrupt = handle_registry_load(json!({ "filePath": reg_path })).unwrap();
        assert_eq!(corrupt["corrupt"], true);
        assert!(corrupt["backupPath"].as_str().is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn jsonrpc_frames_and_parses_results_and_errors() {
        let framed = handle_jsonrpc_frame(json!({
            "id": 7,
            "method": "url.resolve",
            "params": { "url": "https://example.com" }
        }))
        .unwrap();
        let line = framed["line"].as_str().unwrap();
        assert!(line.ends_with('\n'));
        assert!(line.contains("\"jsonrpc\":\"2.0\""));

        let ok = handle_jsonrpc_parse(json!({
            "raw": r#"{"jsonrpc":"2.0","id":7,"result":{"streamURL":"https://cdn/v.mp4"}}"#,
            "expectedId": 7
        }))
        .unwrap();
        assert_eq!(ok["ok"], true);
        assert_eq!(ok["result"]["streamURL"], "https://cdn/v.mp4");

        let err = handle_jsonrpc_parse(json!({
            "raw": r#"{"jsonrpc":"2.0","id":7,"error":{"code":-32001,"message":"boom"}}"#,
            "expectedId": 7
        }))
        .unwrap();
        assert_eq!(err["ok"], false);
        assert_eq!(err["error"]["code"], -32001);

        assert!(handle_jsonrpc_parse(json!({
            "raw": r#"{"jsonrpc":"2.0","id":8,"result":{}}"#,
            "expectedId": 7
        }))
        .is_err());
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlink_and_dangling_symlink_escapes() {
        use std::os::unix::fs::symlink;

        let root = temp_dir("symlink");
        let plugin_dir = root.join("plugin");
        let outside_dir = root.join("outside");
        fs::create_dir_all(&plugin_dir).unwrap();
        fs::create_dir_all(&outside_dir).unwrap();

        let outside_bin = outside_dir.join("evil.sh");
        fs::write(&outside_bin, "#!/bin/sh\n").unwrap();
        let inside_bin = plugin_dir.join("ok.sh");
        fs::write(&inside_bin, "#!/bin/sh\n").unwrap();

        symlink(&outside_bin, plugin_dir.join("escape.sh")).unwrap();
        symlink(root.join("missing.sh"), plugin_dir.join("dangling.sh")).unwrap();
        symlink(&outside_dir, plugin_dir.join("linked_dir")).unwrap();

        assert!(validate_relative_exec_path("ok.sh", &plugin_dir).is_ok());
        for bad in ["escape.sh", "dangling.sh", "linked_dir/missing.sh"] {
            let err = validate_relative_exec_path(bad, &plugin_dir).unwrap_err();
            assert_eq!(err.code, "executableOutsidePluginDir", "path: {bad}");
        }
        let _ = fs::remove_dir_all(&root);
    }
}
