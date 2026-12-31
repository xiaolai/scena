use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::{current_utc_iso8601, CoreError};

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "cli.parse_args" => handle_parse_args(payload),
        "cli.doctor_report" => handle_doctor_report(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported cli op: {other}"),
        )),
    }
}

fn split_csv(raw: Option<String>) -> Vec<String> {
    raw.unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn take_value(
    args: &[String],
    idx: &mut usize,
    flag: &str,
    errors: &mut Vec<String>,
) -> Option<String> {
    if *idx + 1 < args.len() && !args[*idx + 1].starts_with("--") {
        *idx += 1;
        Some(args[*idx].clone())
    } else {
        errors.push(format!("{flag} requires a value"));
        None
    }
}

fn handle_parse_args(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        args: Vec<String>,
        #[serde(default)]
        strip_program_name: bool,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("cli.parse_args: {e}")))?;

    let slice = if req.strip_program_name && !req.args.is_empty() {
        &req.args[1..]
    } else {
        &req.args[..]
    };

    let mut wants_json = false;
    let mut action: Option<&str> = None;
    let mut force = false;
    let mut options = BTreeMap::<String, Value>::new();
    let mut appearance: Option<String> = None;
    let mut language: Option<String> = None;
    let mut open_settings = false;
    let mut settings_tab: Option<String> = None;
    let mut positional: Vec<String> = Vec::new();
    let mut errors: Vec<String> = Vec::new();
    let mut hosts_csv: Option<String> = None;
    let mut auth_hosts_csv: Option<String> = None;
    let mut history_csv: Option<String> = None;

    let mut i = 0usize;
    while i < slice.len() {
        let arg = slice[i].as_str();
        match arg {
            "--json" => wants_json = true,
            "--version" | "-v" => action = Some("version"),
            "--help" | "-h" => action = Some("help"),
            "--doctor" => action = Some("doctor"),
            "--podcasts-list" => action = Some("podcasts_list"),
            "--audio-devices" => action = Some("audio_devices"),
            "--refresh-imdb-ratings" => action = Some("refresh_imdb_ratings"),
            "--force" => force = true,
            "--ratings" => {
                action = Some("ratings");
                if let Some(v) = take_value(slice, &mut i, "--ratings", &mut errors) {
                    options.insert("query".into(), json!(v));
                }
            }
            "--year" => {
                if let Some(v) = take_value(slice, &mut i, "--year", &mut errors) {
                    match v.parse::<i32>() {
                        Ok(y) => {
                            options.insert("year".into(), json!(y));
                        }
                        Err(_) => errors.push(format!("--year must be an integer, got '{v}'")),
                    }
                }
            }
            "--type" => {
                if let Some(v) = take_value(slice, &mut i, "--type", &mut errors) {
                    let norm = v.trim().to_ascii_lowercase();
                    if norm == "movie" || norm == "tv" {
                        options.insert("type".into(), json!(norm));
                    } else {
                        errors.push(format!("--type must be 'movie' or 'tv', got '{v}'"));
                    }
                }
            }
            "--imdb-id" => {
                if let Some(v) = take_value(slice, &mut i, "--imdb-id", &mut errors) {
                    options.insert("imdbId".into(), json!(v));
                }
            }
            "--library-scan" => {
                action = Some("library_scan");
                if let Some(v) = take_value(slice, &mut i, "--library-scan", &mut errors) {
                    options.insert("dir".into(), json!(v));
                }
            }
            "--subscribe-podcast" => {
                action = Some("subscribe_podcast");
                if let Some(v) = take_value(slice, &mut i, "--subscribe-podcast", &mut errors) {
                    options.insert("url".into(), json!(v));
                }
            }
            "--import-opml" => {
                action = Some("import_opml");
                if let Some(v) = take_value(slice, &mut i, "--import-opml", &mut errors) {
                    options.insert("path".into(), json!(v));
                }
            }
            "--import-plugin" => {
                action = Some("import_plugin");
                if let Some(v) = take_value(slice, &mut i, "--import-plugin", &mut errors) {
                    options.insert("path".into(), json!(v));
                }
            }
            "--remove-plugin" => {
                action = Some("remove_plugin");
                if let Some(v) = take_value(slice, &mut i, "--remove-plugin", &mut errors) {
                    options.insert("id".into(), json!(v));
                }
            }
            "--add-channel" => {
                action = Some("add_channel");
                if i + 2 < slice.len()
                    && !slice[i + 1].starts_with("--")
                    && !slice[i + 2].starts_with("--")
                {
                    options.insert("name".into(), json!(slice[i + 1]));
                    options.insert("homeUrl".into(), json!(slice[i + 2]));
                    i += 2;
                } else {
                    errors.push("--add-channel requires <name> <https-url>".into());
                }
            }
            "--icon" => {
                if let Some(v) = take_value(slice, &mut i, "--icon", &mut errors) {
                    options.insert("icon".into(), json!(v));
                }
            }
            "--hosts" => hosts_csv = take_value(slice, &mut i, "--hosts", &mut errors),
            "--auth-hosts" => {
                auth_hosts_csv = take_value(slice, &mut i, "--auth-hosts", &mut errors);
            }
            "--history" => history_csv = take_value(slice, &mut i, "--history", &mut errors),
            "--summary" => {
                if let Some(v) = take_value(slice, &mut i, "--summary", &mut errors) {
                    options.insert("summary".into(), json!(v));
                }
            }
            "--appearance" => {
                appearance = take_value(slice, &mut i, "--appearance", &mut errors);
            }
            "--language" => {
                language = take_value(slice, &mut i, "--language", &mut errors);
            }
            "--settings-tab" | "--open-settings" => {
                open_settings = true;
                settings_tab = take_value(slice, &mut i, arg, &mut errors);
            }
            "--" => {
                positional.extend(slice[i + 1..].iter().cloned());
                break;
            }
            other => {
                positional.push(other.to_string());
            }
        }
        i += 1;
    }

    if force {
        options.insert("force".into(), json!(true));
    }
    if hosts_csv.is_some() {
        options.insert("hosts".into(), json!(split_csv(hosts_csv)));
    }
    if auth_hosts_csv.is_some() {
        options.insert("authHosts".into(), json!(split_csv(auth_hosts_csv)));
    }
    if history_csv.is_some() {
        options.insert("history".into(), json!(split_csv(history_csv)));
    }

    let is_headless = action.is_some() || !errors.is_empty();
    let exit_code = if !errors.is_empty() {
        Some(2)
    } else if matches!(action, Some("version") | Some("help")) {
        Some(0)
    } else {
        None
    };

    Ok(json!({
        "mode": if is_headless { "headless" } else { "gui" },
        "wantsJson": wants_json,
        "action": action,
        "exitCode": exit_code,
        "options": options,
        "uiFlags": {
            "appearance": appearance,
            "language": language,
            "openSettings": open_settings,
            "settingsTab": settings_tab
        },
        "positional": positional,
        "errors": errors
    }))
}

fn handle_doctor_report(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        platform: String,
        #[serde(default = "default_app")]
        app: String,
        version: String,
        #[serde(default)]
        architecture: Option<String>,
        #[serde(default)]
        os_version: Option<String>,
        #[serde(default = "default_true")]
        core_ok: bool,
        #[serde(default)]
        core_abi_version: Option<u32>,
        #[serde(default)]
        core_path: Option<String>,
        #[serde(default)]
        core_error: Option<String>,
        #[serde(default)]
        support_directory: Option<String>,
        #[serde(default)]
        plugins_directory: Option<String>,
        #[serde(default)]
        registered_plugins: usize,
        #[serde(default)]
        enabled_plugins: usize,
        #[serde(default)]
        plugin_errors: BTreeMap<String, String>,
        #[serde(default)]
        playback_backend: Value,
        #[serde(default)]
        extras: Value,
    }
    fn default_app() -> String {
        "Scena".to_string()
    }
    fn default_true() -> bool {
        true
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("cli.doctor_report: {e}")))?;

    let healthy = req.core_ok && req.plugin_errors.is_empty();
    Ok(json!({
        "schemaVersion": 1,
        "healthy": healthy,
        "app": req.app,
        "platform": req.platform.trim().to_ascii_lowercase(),
        "version": req.version,
        "architecture": req.architecture,
        "osVersion": req.os_version,
        "generatedAt": current_utc_iso8601(),
        "core": {
            "ok": req.core_ok,
            "abiVersion": req.core_abi_version,
            "path": req.core_path,
            "error": req.core_error
        },
        "directories": {
            "support": req.support_directory,
            "plugins": req.plugins_directory
        },
        "plugins": {
            "registered": req.registered_plugins,
            "enabled": req.enabled_plugins,
            "errors": req.plugin_errors
        },
        "playbackBackend": if req.playback_backend.is_null() { json!({}) } else { req.playback_backend },
        "extras": if req.extras.is_null() { json!({}) } else { req.extras }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_headless_and_ui_flags_and_reports_errors() {
        let parsed = handle_parse_args(json!({
            "args": [
                "--add-channel", "Test", "https://example.com",
                "--hosts", "example.com, cdn.example.com",
                "--appearance", "dark",
                "--language", "zh-Hans",
                "--settings-tab", "videowall",
                "--json"
            ]
        }))
        .unwrap();
        assert_eq!(parsed["mode"], "headless");
        assert_eq!(parsed["action"], "add_channel");
        assert_eq!(parsed["wantsJson"], true);
        assert_eq!(parsed["options"]["name"], "Test");
        assert_eq!(
            parsed["options"]["hosts"],
            json!(["example.com", "cdn.example.com"])
        );
        assert_eq!(parsed["uiFlags"]["appearance"], "dark");
        assert_eq!(parsed["uiFlags"]["language"], "zh-Hans");
        assert_eq!(parsed["uiFlags"]["openSettings"], true);
        assert_eq!(parsed["uiFlags"]["settingsTab"], "videowall");

        let gui = handle_parse_args(json!({
            "args": ["--open-settings", "playback", "/tmp/movie.mp4"]
        }))
        .unwrap();
        assert_eq!(gui["mode"], "gui");
        assert_eq!(gui["positional"], json!(["/tmp/movie.mp4"]));

        let bad = handle_parse_args(json!({
            "args": ["--ratings", "--json"]
        }))
        .unwrap();
        assert_eq!(bad["exitCode"], 2);
        assert!(!bad["errors"].as_array().unwrap().is_empty());
    }

    #[test]
    fn builds_canonical_doctor_report_envelope() {
        let rep = handle_doctor_report(json!({
            "platform": "macOS",
            "version": "0.2.0",
            "coreOk": true,
            "coreAbiVersion": 1,
            "registeredPlugins": 4,
            "enabledPlugins": 3
        }))
        .unwrap();
        assert_eq!(rep["schemaVersion"], 1);
        assert_eq!(rep["healthy"], true);
        assert_eq!(rep["platform"], "macos");
        assert_eq!(rep["core"]["abiVersion"], 1);
        assert_eq!(rep["plugins"]["registered"], 4);
    }
}
