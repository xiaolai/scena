use std::collections::{BTreeMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::webchannel::{
    deterministic_store_uuid, normalize_host_pattern, validate_manifest_value, WebChannelDescriptor,
};
use crate::{unique_id_hex, CoreError};

pub const CURRENT_SCHEMA_VERSION: i32 = 1;
const LEGACY_PLUGIN_PREFIX: &str = "com.scena.plugin.";
const CANONICAL_PLUGIN_PREFIX: &str = "com.scenaplayer.plugin.";

pub fn shared_default_data_store_id() -> String {
    deterministic_store_uuid("scena.profile:default")
}

pub fn shared_secret_data_store_id() -> String {
    deterministic_store_uuid("scena.profile:secret")
}

fn default_schema_version() -> i32 {
    CURRENT_SCHEMA_VERSION
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ChannelsState {
    #[serde(default = "default_schema_version", alias = "schema_version")]
    pub schema_version: i32,
    #[serde(default = "default_true", alias = "master_enabled")]
    pub master_enabled: bool,
    #[serde(default, alias = "enabled_ids")]
    pub enabled_ids: Vec<String>,
    #[serde(
        default,
        alias = "disabled_ids",
        alias = "disabledChannelIDs",
        alias = "disabledChannelIds"
    )]
    pub disabled_ids: Vec<String>,
    #[serde(default, alias = "secret_ids")]
    pub secret_ids: Vec<String>,
    #[serde(
        default,
        alias = "pinned_ids",
        alias = "pinnedChannelIDs",
        alias = "pinnedChannelIds"
    )]
    pub pinned_ids: Vec<String>,
    #[serde(default, alias = "channel_order")]
    pub channel_order: Vec<String>,
    #[serde(default, alias = "extra_allowed_hosts")]
    pub extra_allowed_hosts: BTreeMap<String, Vec<String>>,
    #[serde(default, alias = "custom_channels")]
    pub custom_channels: Vec<WebChannelDescriptor>,
    #[serde(default, alias = "migrated_from_plugins_state")]
    pub migrated_from_plugins_state: bool,
}

impl Default for ChannelsState {
    fn default() -> Self {
        Self {
            schema_version: CURRENT_SCHEMA_VERSION,
            master_enabled: true,
            enabled_ids: Vec::new(),
            disabled_ids: Vec::new(),
            secret_ids: Vec::new(),
            pinned_ids: Vec::new(),
            channel_order: Vec::new(),
            extra_allowed_hosts: BTreeMap::new(),
            custom_channels: Vec::new(),
            migrated_from_plugins_state: false,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChannelsStateDelta {
    #[serde(default, alias = "master_enabled")]
    pub master_enabled: Option<bool>,
    #[serde(default, alias = "enable_ids")]
    pub enable_ids: Vec<String>,
    #[serde(default, alias = "disable_ids")]
    pub disable_ids: Vec<String>,
    #[serde(default, alias = "add_secret_ids")]
    pub add_secret_ids: Vec<String>,
    #[serde(default, alias = "remove_secret_ids")]
    pub remove_secret_ids: Vec<String>,
    #[serde(default, alias = "pin_ids")]
    pub pin_ids: Vec<String>,
    #[serde(default, alias = "unpin_ids")]
    pub unpin_ids: Vec<String>,
    #[serde(default, alias = "pinned_ids")]
    pub pinned_ids: Option<Vec<String>>,
    #[serde(default, alias = "channel_order")]
    pub channel_order: Option<Vec<String>>,
    #[serde(default, alias = "remove_channel_ids")]
    pub remove_channel_ids: Vec<String>,
    #[serde(default, alias = "add_extra_allowed_hosts")]
    pub add_extra_allowed_hosts: BTreeMap<String, Vec<String>>,
    #[serde(default, alias = "remove_extra_allowed_hosts")]
    pub remove_extra_allowed_hosts: BTreeMap<String, Vec<String>>,
    #[serde(default, alias = "upsert_custom_channels")]
    pub upsert_custom_channels: Vec<Value>,
    #[serde(default, alias = "remove_custom_channel_ids")]
    pub remove_custom_channel_ids: Vec<String>,
    #[serde(default, alias = "migrated_from_plugins_state")]
    pub migrated_from_plugins_state: Option<bool>,
}

#[derive(Deserialize)]
struct SchemaHeader {
    #[serde(alias = "schemaVersion", alias = "schema_version")]
    schema_version: i32,
}

#[derive(Deserialize)]
struct LegacyPluginsStateSnapshot {
    #[serde(default, rename = "disabledIds")]
    disabled_ids: Option<Vec<String>>,
    #[serde(default, rename = "pinnedChannelIds")]
    pinned_channel_ids: Option<Vec<String>>,
    #[serde(default, rename = "channelOrder")]
    channel_order: Option<Vec<String>>,
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "channels_state.load" => handle_load(payload),
        "channels_state.save_atomic" => handle_save_atomic(payload),
        "channels_state.merge_delta" => handle_merge_delta(payload),
        "channels_state.validate_descriptor" => handle_validate_descriptor(payload),
        "channels_state.effective_enabled" => handle_effective_enabled(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported op: {other}"),
        )),
    }
}

fn migrate_legacy_id(raw: &str) -> String {
    if let Some(rest) = raw.strip_prefix(LEGACY_PLUGIN_PREFIX) {
        format!("{CANONICAL_PLUGIN_PREFIX}{rest}")
    } else {
        raw.to_string()
    }
}

fn dedupe_sorted(items: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut set = HashSet::new();
    let mut out = Vec::new();
    for raw in items {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if set.insert(trimmed.to_string()) {
            out.push(trimmed.to_string());
        }
    }
    out.sort();
    out
}

fn dedupe_preserving_order(items: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut set = HashSet::new();
    let mut out = Vec::new();
    for raw in items {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if set.insert(trimmed.to_string()) {
            out.push(trimmed.to_string());
        }
    }
    out
}

fn normalize_extra_hosts(raw: BTreeMap<String, Vec<String>>) -> BTreeMap<String, Vec<String>> {
    let mut out = BTreeMap::new();
    for (channel_id, hosts) in raw {
        let cid = channel_id.trim();
        if cid.is_empty() {
            continue;
        }
        let mut norm_set = HashSet::new();
        let mut norm_list = Vec::new();
        for h in hosts {
            if let Some(normalized) = normalize_host_pattern(&h) {
                if norm_set.insert(normalized.clone()) {
                    norm_list.push(normalized);
                }
            }
        }
        if !norm_list.is_empty() {
            norm_list.sort();
            out.insert(cid.to_string(), norm_list);
        }
    }
    out
}

fn canonicalize_state(mut state: ChannelsState) -> ChannelsState {
    state.enabled_ids = dedupe_sorted(state.enabled_ids);
    state.disabled_ids = dedupe_sorted(state.disabled_ids);
    state.secret_ids = dedupe_sorted(state.secret_ids);
    state.pinned_ids = dedupe_preserving_order(state.pinned_ids);
    state.channel_order = dedupe_preserving_order(state.channel_order);
    state.extra_allowed_hosts = normalize_extra_hosts(state.extra_allowed_hosts);
    state
}

fn current_epoch_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

fn write_private_new_file(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(path)?;
    f.write_all(bytes)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        f.set_permissions(fs::Permissions::from_mode(0o600))?;
    }
    f.sync_all()?;
    Ok(())
}

/// Preserves an unreadable/invalid `channels-state.json` beside the original as
/// `<filename>.corrupt.<ms>.bak`, reusing an existing sibling backup when byte-identical
/// so repeated loads never spam duplicate `.bak` files.
pub fn preserve_corrupt_backup_ms(file_path: &Path) -> Result<PathBuf, String> {
    preserve_corrupt_backup_ms_at(file_path, current_epoch_ms())
}

fn preserve_corrupt_backup_ms_at(file_path: &Path, epoch_ms: u128) -> Result<PathBuf, String> {
    let corrupt_bytes = fs::read(file_path).map_err(|e| e.to_string())?;
    let parent = file_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let base_name = file_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("channels-state.json");
    let backup_prefix = format!("{base_name}.corrupt.");

    if let Ok(entries) = fs::read_dir(parent) {
        let mut names: Vec<(String, PathBuf)> = entries
            .filter_map(|res| res.ok())
            .filter_map(|e| {
                let name = e.file_name().to_str()?.to_string();
                if name.starts_with('.') {
                    return None;
                }
                if name.starts_with(&backup_prefix) && name.ends_with(".bak") {
                    Some((name, e.path()))
                } else {
                    None
                }
            })
            .collect();
        names.sort_by(|a, b| a.0.cmp(&b.0));
        for (_, sibling_path) in names {
            if let Ok(existing_bytes) = fs::read(&sibling_path) {
                if existing_bytes == corrupt_bytes {
                    return Ok(sibling_path);
                }
            }
        }
    }

    let mut candidate = parent.join(format!("{backup_prefix}{epoch_ms}.bak"));
    let mut counter = 2u32;
    while candidate.exists() {
        candidate = parent.join(format!("{backup_prefix}{epoch_ms}-{counter}.bak"));
        counter += 1;
    }
    write_private_new_file(&candidate, &corrupt_bytes)
        .map(|()| candidate)
        .map_err(|e| e.to_string())
}

fn corrupt_response(file_path: &Path, message: String) -> Value {
    let backup = preserve_corrupt_backup_ms(file_path);
    // Do not silently re-migrate or overwrite recovered corrupt state on load.
    let state = ChannelsState {
        migrated_from_plugins_state: true,
        ..Default::default()
    };
    json!({
        "exists": true,
        "corrupt": true,
        "unsupportedFutureSchema": false,
        "migratedNow": false,
        "backupSucceeded": backup.is_ok(),
        "backupPath": backup.as_ref().ok().map(|p| p.to_string_lossy().into_owned()),
        "error": message,
        "state": state
    })
}

fn migrate_from_legacy_snapshot(
    legacy_path: &Path,
    known_ids: Option<&HashSet<String>>,
) -> Option<ChannelsState> {
    let raw = fs::read(legacy_path).ok()?;
    let legacy: LegacyPluginsStateSnapshot = serde_json::from_slice(&raw).ok()?;
    let matches_known = |id: &str| match known_ids {
        Some(set) => set.contains(id),
        None => true,
    };
    let state = ChannelsState {
        disabled_ids: dedupe_sorted(
            legacy
                .disabled_ids
                .unwrap_or_default()
                .into_iter()
                .map(|id| migrate_legacy_id(&id))
                .filter(|id| matches_known(id)),
        ),
        pinned_ids: dedupe_preserving_order(
            legacy
                .pinned_channel_ids
                .unwrap_or_default()
                .into_iter()
                .map(|id| migrate_legacy_id(&id))
                .filter(|id| matches_known(id)),
        ),
        channel_order: dedupe_preserving_order(
            legacy
                .channel_order
                .unwrap_or_default()
                .into_iter()
                .map(|id| migrate_legacy_id(&id))
                .filter(|id| matches_known(id)),
        ),
        migrated_from_plugins_state: true,
        ..Default::default()
    };
    Some(state)
}

fn handle_load(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        #[serde(default)]
        legacy_plugins_state_path: Option<String>,
        #[serde(default)]
        known_channel_ids: Option<Vec<String>>,
        #[serde(default = "default_true")]
        auto_migrate: bool,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("channels_state.load: {e}")))?;
    let path = Path::new(&req.file_path);
    let raw = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            if req.auto_migrate {
                if let Some(legacy_str) = req.legacy_plugins_state_path.as_deref() {
                    let legacy_path = Path::new(legacy_str);
                    let known_set: Option<HashSet<String>> = req.known_channel_ids.map(|v| {
                        v.into_iter()
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty())
                            .collect()
                    });
                    if legacy_path.is_file() {
                        if let Some(migrated) =
                            migrate_from_legacy_snapshot(legacy_path, known_set.as_ref())
                        {
                            return Ok(json!({
                                "exists": false,
                                "corrupt": false,
                                "unsupportedFutureSchema": false,
                                "migratedNow": true,
                                "state": migrated
                            }));
                        }
                    }
                }
            }
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "unsupportedFutureSchema": false,
                "migratedNow": false,
                "state": ChannelsState::default()
            }));
        }
        Err(err) => {
            let state = ChannelsState {
                migrated_from_plugins_state: true,
                ..Default::default()
            };
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "unsupportedFutureSchema": false,
                "migratedNow": false,
                "backupSucceeded": false,
                "backupPath": Value::Null,
                "error": format!("Failed reading channels-state.json: {err}"),
                "state": state
            }));
        }
    };

    if let Ok(header) = serde_json::from_slice::<SchemaHeader>(&raw) {
        if header.schema_version > CURRENT_SCHEMA_VERSION {
            let state = ChannelsState {
                schema_version: header.schema_version,
                migrated_from_plugins_state: true,
                ..Default::default()
            };
            return Ok(json!({
                "exists": true,
                "corrupt": false,
                "unsupportedFutureSchema": true,
                "migratedNow": false,
                "error": format!(
                    "Channels state schema v{} is newer than supported v{}; refusing to downgrade or overwrite.",
                    header.schema_version, CURRENT_SCHEMA_VERSION
                ),
                "state": state
            }));
        }
    }

    let parsed: ChannelsState = match serde_json::from_slice(&raw) {
        Ok(s) => s,
        Err(err) => {
            return Ok(corrupt_response(
                path,
                format!("Failed decoding channels-state.json: {err}"),
            ));
        }
    };

    Ok(json!({
        "exists": true,
        "corrupt": false,
        "unsupportedFutureSchema": false,
        "migratedNow": false,
        "state": canonicalize_state(parsed)
    }))
}

fn handle_save_atomic(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        state: ChannelsState,
        #[serde(default)]
        allow_replace_corrupt: bool,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("channels_state.save_atomic: {e}"))
    })?;

    if req.state.schema_version > CURRENT_SCHEMA_VERSION {
        return Err(CoreError::new(
            "unsupportedSchemaVersion",
            format!(
                "Refusing to write unsupported channels state schema v{} (max supported: v{}).",
                req.state.schema_version, CURRENT_SCHEMA_VERSION
            ),
        ));
    }

    let target = Path::new(&req.file_path);
    match fs::read(target) {
        Ok(existing_bytes) => {
            if let Ok(header) = serde_json::from_slice::<SchemaHeader>(&existing_bytes) {
                if header.schema_version > CURRENT_SCHEMA_VERSION {
                    return Err(CoreError::new(
                        "unsupportedSchemaVersion",
                        format!(
                            "Refusing to overwrite channels state with newer schema v{} (max supported: v{}).",
                            header.schema_version, CURRENT_SCHEMA_VERSION
                        ),
                    ));
                }
            }
            if let Err(err) = serde_json::from_slice::<ChannelsState>(&existing_bytes) {
                if req.allow_replace_corrupt {
                    preserve_corrupt_backup_ms(target).map_err(|backup_err| {
                        CoreError::new(
                            "corruptExistingState",
                            format!(
                                "Corrupt channels-state.json backup failed ({backup_err}); refusing to overwrite."
                            ),
                        )
                    })?;
                } else {
                    return Err(CoreError::new(
                        "corruptExistingState",
                        format!(
                            "Refusing to overwrite invalid existing channels-state.json '{}': {err}",
                            req.file_path
                        ),
                    ));
                }
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => {
            return Err(CoreError::new(
                "ioError",
                format!(
                    "Refusing to overwrite channels-state.json because existing file '{}' could not be read: {e}",
                    req.file_path
                ),
            ));
        }
    }

    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .map_err(|e| CoreError::new("ioError", format!("Failed creating parent dir: {e}")))?;

    let canonical = canonicalize_state(req.state);
    let val = serde_json::to_value(&canonical)
        .map_err(|e| CoreError::new("serializeError", format!("Serialize failed: {e}")))?;
    let bytes = serde_json::to_vec_pretty(&val)
        .map_err(|e| CoreError::new("serializeError", format!("JSON encode failed: {e}")))?;

    let tmp_path = parent.join(format!(
        ".{}.{}.tmp",
        target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("channels-state.json"),
        unique_id_hex()
    ));
    let write_res: std::io::Result<()> = (|| {
        write_private_new_file(&tmp_path, &bytes)?;
        fs::rename(&tmp_path, target)?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(CoreError::new(
            "ioError",
            format!("Atomic save failed: {err}"),
        ));
    }

    #[cfg(unix)]
    let permissions = Value::String("0600".to_string());
    #[cfg(not(unix))]
    let permissions = Value::Null;

    Ok(json!({
        "saved": true,
        "filePath": req.file_path,
        "permissions": permissions
    }))
}

fn check_disjoint(a: &[String], b: &[String], a_name: &str, b_name: &str) -> Result<(), CoreError> {
    let set_a: HashSet<&str> = a
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    for item in b {
        let trimmed = item.trim();
        if !trimmed.is_empty() && set_a.contains(trimmed) {
            return Err(CoreError::new(
                "invalidPayload",
                format!("Conflicting channel ID '{trimmed}' in both {a_name} and {b_name}."),
            ));
        }
    }
    Ok(())
}

fn validate_descriptor_value(
    raw: &Value,
    existing_ids: &[String],
    existing_store_ids: &[String],
    reserved_plugin_ids: &[String],
) -> Result<WebChannelDescriptor, CoreError> {
    if let Some(obj) = raw.as_object() {
        for exec_key in ["executablePath", "executable"] {
            if let Some(exec_val) = obj.get(exec_key).and_then(Value::as_str) {
                if !exec_val.trim().is_empty() {
                    return Err(CoreError::new(
                        "invalidManifest",
                        format!("Web channel manifest must not declare '{exec_key}'."),
                    ));
                }
            }
        }
    }

    let desc = validate_manifest_value(raw)?;
    let store_id = desc.isolated_data_store_id.as_deref().ok_or_else(|| {
        CoreError::new("invalidManifest", "Missing resolved isolatedDataStoreID.")
    })?;
    let shared_default = shared_default_data_store_id();
    let shared_secret = shared_secret_data_store_id();
    if store_id.eq_ignore_ascii_case(&shared_default)
        || store_id.eq_ignore_ascii_case(&shared_secret)
    {
        return Err(CoreError::new(
            "reservedDataStoreID",
            "isolatedDataStoreID uses a reserved shared profile UUID.",
        ));
    }

    let manifest_id = raw
        .get("id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let mut check_ids = vec![desc.id.as_str()];
    if let Some(mid) = manifest_id {
        if !mid.eq_ignore_ascii_case(&desc.id) {
            check_ids.push(mid);
        }
    }

    for cid in &check_ids {
        if reserved_plugin_ids
            .iter()
            .any(|r| r.eq_ignore_ascii_case(cid))
        {
            return Err(CoreError::new(
                "reservedPluginID",
                format!("Channel ID '{cid}' conflicts with a registered plugin ID."),
            ));
        }
        if existing_ids.iter().any(|e| e.eq_ignore_ascii_case(cid)) {
            return Err(CoreError::new(
                "duplicateChannelID",
                format!("A web channel with ID '{cid}' is already installed."),
            ));
        }
    }

    if existing_store_ids
        .iter()
        .any(|s| s.eq_ignore_ascii_case(store_id))
    {
        return Err(CoreError::new(
            "duplicateDataStoreID",
            format!("isolatedDataStoreID '{store_id}' conflicts with an existing channel."),
        ));
    }

    Ok(desc)
}

pub fn apply_delta(
    base: &ChannelsState,
    delta: ChannelsStateDelta,
) -> Result<(ChannelsState, bool), CoreError> {
    check_disjoint(
        &delta.enable_ids,
        &delta.disable_ids,
        "enableIds",
        "disableIds",
    )?;
    check_disjoint(
        &delta.add_secret_ids,
        &delta.remove_secret_ids,
        "addSecretIds",
        "removeSecretIds",
    )?;
    check_disjoint(&delta.pin_ids, &delta.unpin_ids, "pinIds", "unpinIds")?;

    let prev = canonicalize_state(base.clone());
    let mut next = prev.clone();

    if let Some(master) = delta.master_enabled {
        next.master_enabled = master;
    }
    if let Some(migrated) = delta.migrated_from_plugins_state {
        next.migrated_from_plugins_state = migrated;
    }

    // Enabled / Disabled sets
    let mut enabled: HashSet<String> = next.enabled_ids.into_iter().collect();
    let mut disabled: HashSet<String> = next.disabled_ids.into_iter().collect();
    for id in delta.enable_ids {
        let t = id.trim();
        if !t.is_empty() {
            disabled.remove(t);
            enabled.insert(t.to_string());
        }
    }
    for id in delta.disable_ids {
        let t = id.trim();
        if !t.is_empty() {
            enabled.remove(t);
            disabled.insert(t.to_string());
        }
    }
    next.enabled_ids = dedupe_sorted(enabled);
    next.disabled_ids = dedupe_sorted(disabled);

    // Secret set
    let mut secret: HashSet<String> = next.secret_ids.into_iter().collect();
    for id in delta.add_secret_ids {
        let t = id.trim();
        if !t.is_empty() {
            secret.insert(t.to_string());
        }
    }
    for id in delta.remove_secret_ids {
        let t = id.trim();
        if !t.is_empty() {
            secret.remove(t);
        }
    }
    next.secret_ids = dedupe_sorted(secret);

    // Pinned list (ordered)
    if let Some(replaced_pins) = delta.pinned_ids {
        next.pinned_ids = dedupe_preserving_order(replaced_pins);
    }
    for id in delta.pin_ids {
        let t = id.trim();
        if !t.is_empty() && !next.pinned_ids.iter().any(|x| x == t) {
            next.pinned_ids.push(t.to_string());
        }
    }
    if !delta.unpin_ids.is_empty() {
        let unpin_set: HashSet<String> = delta
            .unpin_ids
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        next.pinned_ids.retain(|id| !unpin_set.contains(id));
    }

    // Channel order (ordered)
    if let Some(order) = delta.channel_order {
        next.channel_order = dedupe_preserving_order(order);
    }

    // Extra allowed hosts
    for (cid_raw, hosts) in delta.add_extra_allowed_hosts {
        let cid = cid_raw.trim();
        if cid.is_empty() {
            continue;
        }
        let entry = next.extra_allowed_hosts.entry(cid.to_string()).or_default();
        for h in hosts {
            let trimmed = h.trim();
            if trimmed.is_empty() {
                continue;
            }
            let normalized = normalize_host_pattern(trimmed).ok_or_else(|| {
                CoreError::new(
                    "invalidHostPattern",
                    format!("Invalid host pattern '{trimmed}' for channel '{cid}'."),
                )
            })?;
            if !entry.iter().any(|e| e == &normalized) {
                entry.push(normalized);
            }
        }
        entry.sort();
    }
    for (cid_raw, hosts) in delta.remove_extra_allowed_hosts {
        let cid = cid_raw.trim();
        if cid.is_empty() {
            continue;
        }
        let to_remove: HashSet<String> = hosts
            .into_iter()
            .filter_map(|h| {
                normalize_host_pattern(&h).or_else(|| {
                    let t = h.trim().to_ascii_lowercase();
                    if t.is_empty() {
                        None
                    } else {
                        Some(t)
                    }
                })
            })
            .collect();
        if let Some(entry) = next.extra_allowed_hosts.get_mut(cid) {
            entry.retain(|e| !to_remove.contains(e));
            if entry.is_empty() {
                next.extra_allowed_hosts.remove(cid);
            }
        }
    }

    // Custom channels remove then upsert
    if !delta.remove_custom_channel_ids.is_empty() {
        let rm_lower: HashSet<String> = delta
            .remove_custom_channel_ids
            .into_iter()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        next.custom_channels
            .retain(|c| !rm_lower.contains(&c.id.to_ascii_lowercase()));
    }
    for raw_desc in delta.upsert_custom_channels {
        let wc_id = raw_desc
            .get("webChannel")
            .and_then(|w| w.get("id"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let outer_id = raw_desc
            .get("id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let self_id = wc_id.or(outer_id).unwrap_or("");
        let existing_ids: Vec<String> = next
            .custom_channels
            .iter()
            .filter(|c| self_id.is_empty() || !c.id.eq_ignore_ascii_case(self_id))
            .map(|c| c.id.clone())
            .collect();
        let existing_stores: Vec<String> = next
            .custom_channels
            .iter()
            .filter(|c| self_id.is_empty() || !c.id.eq_ignore_ascii_case(self_id))
            .filter_map(|c| c.isolated_data_store_id.clone())
            .collect();
        let validated = validate_descriptor_value(&raw_desc, &existing_ids, &existing_stores, &[])?;
        if let Some(pos) = next
            .custom_channels
            .iter()
            .position(|c| c.id.eq_ignore_ascii_case(&validated.id))
        {
            next.custom_channels[pos] = validated;
        } else {
            next.custom_channels.push(validated);
        }
    }

    // Global removeChannelIds (cleans up all collections for removed channels)
    if !delta.remove_channel_ids.is_empty() {
        let rm_set: HashSet<String> = delta
            .remove_channel_ids
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
        let rm_lower: HashSet<String> = rm_set.iter().map(|s| s.to_ascii_lowercase()).collect();
        next.enabled_ids.retain(|id| !rm_set.contains(id));
        next.disabled_ids.retain(|id| !rm_set.contains(id));
        next.secret_ids.retain(|id| !rm_set.contains(id));
        next.pinned_ids.retain(|id| !rm_set.contains(id));
        next.channel_order.retain(|id| !rm_set.contains(id));
        next.extra_allowed_hosts
            .retain(|cid, _| !rm_set.contains(cid));
        next.custom_channels
            .retain(|c| !rm_lower.contains(&c.id.to_ascii_lowercase()));
    }

    let final_state = canonicalize_state(next);
    let changed = final_state != prev;
    Ok((final_state, changed))
}

fn handle_merge_delta(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        state: ChannelsState,
        delta: ChannelsStateDelta,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("channels_state.merge_delta: {e}"))
    })?;
    let (state, changed) = apply_delta(&req.state, req.delta)?;
    Ok(json!({ "state": state, "changed": changed }))
}

fn handle_validate_descriptor(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        descriptor: Value,
        #[serde(default)]
        existing_ids: Vec<String>,
        #[serde(default)]
        existing_store_ids: Vec<String>,
        #[serde(default)]
        reserved_plugin_ids: Vec<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("channels_state.validate_descriptor: {e}"),
        )
    })?;
    let desc = validate_descriptor_value(
        &req.descriptor,
        &req.existing_ids,
        &req.existing_store_ids,
        &req.reserved_plugin_ids,
    )?;
    Ok(json!({ "valid": true, "descriptor": desc }))
}

fn handle_effective_enabled(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        state: ChannelsState,
        #[serde(alias = "channelID")]
        channel_id: String,
        #[serde(default)]
        is_secret_revealed: bool,
        #[serde(default)]
        known_channel_ids: Option<Vec<String>>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("channels_state.effective_enabled: {e}"),
        )
    })?;
    let cid = req.channel_id.trim();
    let known = match &req.known_channel_ids {
        Some(list) => list.iter().any(|k| k.trim() == cid),
        None => true,
    };
    let is_disabled = req.state.disabled_ids.iter().any(|id| id.trim() == cid);
    let is_secret = req.state.secret_ids.iter().any(|id| id.trim() == cid);
    let is_pinned = req.state.pinned_ids.iter().any(|id| id.trim() == cid);
    let enabled = !cid.is_empty() && known && req.state.master_enabled && !is_disabled;
    let visible = enabled && (!is_secret || req.is_secret_revealed);
    Ok(json!({
        "channelId": cid,
        "masterEnabled": req.state.master_enabled,
        "isDisabled": is_disabled,
        "isSecret": is_secret,
        "isPinned": is_pinned,
        "enabled": enabled,
        "visible": visible
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("scena-cstate-{label}-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn round_trip_compat_with_legacy_macos_channels_state() {
        let dir = temp_dir("macos-compat");
        let file = dir.join("channels-state.json");
        let macos_json = r#"{
  "channelOrder" : [
    "com.scenaplayer.plugin.primevideo",
    "com.scenaplayer.plugin.netflix"
  ],
  "disabledChannelIDs" : [
    "com.scena.plugin.oldsite"
  ],
  "migratedFromPluginsState" : true,
  "pinnedChannelIDs" : [
    "com.scenaplayer.plugin.primevideo"
  ]
}"#;
        fs::write(&file, macos_json).unwrap();

        let loaded = handle_load(json!({ "filePath": file.to_string_lossy() })).unwrap();
        assert_eq!(loaded["exists"], true);
        assert_eq!(loaded["corrupt"], false);
        assert_eq!(loaded["migratedNow"], false);
        assert_eq!(loaded["state"]["schemaVersion"], 1);
        assert_eq!(loaded["state"]["masterEnabled"], true);
        assert_eq!(
            loaded["state"]["disabledIds"],
            json!(["com.scena.plugin.oldsite"])
        );
        assert_eq!(
            loaded["state"]["pinnedIds"],
            json!(["com.scenaplayer.plugin.primevideo"])
        );
        assert_eq!(
            loaded["state"]["channelOrder"],
            json!([
                "com.scenaplayer.plugin.primevideo",
                "com.scenaplayer.plugin.netflix"
            ])
        );
        assert_eq!(loaded["state"]["migratedFromPluginsState"], true);

        let rt_file = dir.join("roundtrip-channels-state.json");
        let saved = handle_save_atomic(json!({
            "filePath": rt_file.to_string_lossy(),
            "state": loaded["state"]
        }))
        .unwrap();
        assert_eq!(saved["saved"], true);
        let reloaded = handle_load(json!({ "filePath": rt_file.to_string_lossy() })).unwrap();
        assert_eq!(reloaded["state"], loaded["state"]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn migration_from_legacy_plugins_state_is_read_only_and_maps_prefix() {
        let dir = temp_dir("migrate");
        let state_file = dir.join("channels-state.json");
        let legacy_file = dir.join("plugins-state.json");
        let legacy_bytes = br#"{
  "enabledIds": ["com.scenaplayer.plugin.library", "com.scenaplayer.plugin.netflix"],
  "disabledIds": ["com.scena.plugin.primevideo", "com.scenaplayer.plugin.unknown"],
  "pinnedChannelIds": ["com.scenaplayer.plugin.netflix"],
  "channelOrder": ["com.scena.plugin.primevideo", "com.scenaplayer.plugin.netflix"]
}"#;
        fs::write(&legacy_file, legacy_bytes).unwrap();

        let loaded = handle_load(json!({
            "filePath": state_file.to_string_lossy(),
            "legacyPluginsStatePath": legacy_file.to_string_lossy(),
            "knownChannelIds": ["com.scenaplayer.plugin.netflix", "com.scenaplayer.plugin.primevideo"]
        }))
        .unwrap();

        assert_eq!(loaded["exists"], false);
        assert_eq!(loaded["migratedNow"], true);
        assert_eq!(
            loaded["state"]["disabledIds"],
            json!(["com.scenaplayer.plugin.primevideo"])
        );
        assert_eq!(
            loaded["state"]["pinnedIds"],
            json!(["com.scenaplayer.plugin.netflix"])
        );
        assert_eq!(
            loaded["state"]["channelOrder"],
            json!([
                "com.scenaplayer.plugin.primevideo",
                "com.scenaplayer.plugin.netflix"
            ])
        );
        assert_eq!(loaded["state"]["migratedFromPluginsState"], true);
        assert!(
            !state_file.exists(),
            "load must not write channels-state.json as a side effect"
        );
        assert_eq!(fs::read(&legacy_file).unwrap(), legacy_bytes);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn corrupt_json_creates_single_shot_bak_backup_and_refuses_overwrite() {
        let dir = temp_dir("corrupt");
        let state_file = dir.join("channels-state.json");
        let bad = b"{not-json";
        fs::write(&state_file, bad).unwrap();

        let r1 = handle_load(json!({ "filePath": state_file.to_string_lossy() })).unwrap();
        let r2 = handle_load(json!({ "filePath": state_file.to_string_lossy() })).unwrap();
        assert_eq!(r1["corrupt"], true);
        assert_eq!(r1["backupSucceeded"], true);
        assert_eq!(r1["state"]["migratedFromPluginsState"], true);
        assert_eq!(r1["backupPath"], r2["backupPath"]);
        let bpath = r1["backupPath"].as_str().unwrap();
        assert!(bpath.contains("channels-state.json.corrupt."));
        assert!(bpath.ends_with(".bak"));
        assert_eq!(fs::read(bpath).unwrap(), bad);
        assert_eq!(fs::read(&state_file).unwrap(), bad);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(bpath).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        let err = handle_save_atomic(json!({
            "filePath": state_file.to_string_lossy(),
            "state": ChannelsState::default()
        }))
        .unwrap_err();
        assert_eq!(err.code, "corruptExistingState");

        let ok = handle_save_atomic(json!({
            "filePath": state_file.to_string_lossy(),
            "state": ChannelsState::default(),
            "allowReplaceCorrupt": true
        }))
        .unwrap();
        assert_eq!(ok["saved"], true);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_atomic_writes_0600_and_rejects_future_schema() {
        let dir = temp_dir("save");
        let state_file = dir.join("channels-state.json");

        let st = ChannelsState {
            disabled_ids: vec!["b".into(), "a".into(), "b".into()],
            migrated_from_plugins_state: true,
            ..Default::default()
        };
        let saved = handle_save_atomic(json!({
            "filePath": state_file.to_string_lossy(),
            "state": st
        }))
        .unwrap();
        assert_eq!(saved["saved"], true);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(saved["permissions"], "0600");
            let mode = fs::metadata(&state_file).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        let reloaded = handle_load(json!({ "filePath": state_file.to_string_lossy() })).unwrap();
        assert_eq!(reloaded["state"]["disabledIds"], json!(["a", "b"]));

        fs::write(&state_file, r#"{"schemaVersion": 99}"#).unwrap();
        let future = handle_load(json!({ "filePath": state_file.to_string_lossy() })).unwrap();
        assert_eq!(future["unsupportedFutureSchema"], true);
        assert_eq!(future["corrupt"], false);

        let err = handle_save_atomic(json!({
            "filePath": state_file.to_string_lossy(),
            "state": ChannelsState::default()
        }))
        .unwrap_err();
        assert_eq!(err.code, "unsupportedSchemaVersion");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn merge_delta_and_effective_enabled_are_deterministic() {
        let base = ChannelsState::default();
        let res = handle_merge_delta(json!({
            "state": base,
            "delta": {
                "masterEnabled": true,
                "disableIds": ["com.example.b", "com.example.a"],
                "addSecretIds": ["com.example.a"],
                "pinIds": ["com.example.c", "com.example.b"],
                "channelOrder": ["com.example.c", "com.example.a", "com.example.b"],
                "addExtraAllowedHosts": {
                    "com.example.a": ["CDN.Example.ORG", "*.media.example.org."]
                },
                "upsertCustomChannels": [{
                    "id": "com.example.custom",
                    "name": "Example",
                    "homeURL": "https://example.org/",
                    "allowedHosts": ["example.org"]
                }]
            }
        }))
        .unwrap();
        assert_eq!(res["changed"], true);
        let st: ChannelsState = serde_json::from_value(res["state"].clone()).unwrap();
        assert_eq!(st.disabled_ids, vec!["com.example.a", "com.example.b"]);
        assert_eq!(st.secret_ids, vec!["com.example.a"]);
        assert_eq!(st.pinned_ids, vec!["com.example.c", "com.example.b"]);
        assert_eq!(
            st.extra_allowed_hosts["com.example.a"],
            vec!["cdn.example.org", "media.example.org"]
        );
        assert_eq!(st.custom_channels.len(), 1);

        // Enable com.example.a and check secret visibility
        let res2 = handle_merge_delta(json!({
            "state": st,
            "delta": { "enableIds": ["com.example.a"] }
        }))
        .unwrap();
        let st2: ChannelsState = serde_json::from_value(res2["state"].clone()).unwrap();
        let hidden = handle_effective_enabled(json!({
            "state": st2,
            "channelId": "com.example.a",
            "isSecretRevealed": false
        }))
        .unwrap();
        assert_eq!(hidden["enabled"], true);
        assert_eq!(hidden["isSecret"], true);
        assert_eq!(hidden["visible"], false);

        let revealed = handle_effective_enabled(json!({
            "state": st2,
            "channelId": "com.example.a",
            "isSecretRevealed": true
        }))
        .unwrap();
        assert_eq!(revealed["visible"], true);

        // Conflicting delta rejected
        let conflict = handle_merge_delta(json!({
            "state": st2,
            "delta": { "enableIds": ["x"], "disableIds": ["x"] }
        }))
        .unwrap_err();
        assert_eq!(conflict.code, "invalidPayload");

        // Full URL rejected as host pattern
        let bad_host = handle_merge_delta(json!({
            "state": st2,
            "delta": { "addExtraAllowedHosts": { "com.example.a": ["https://bad.example.org/path"] } }
        }))
        .unwrap_err();
        assert_eq!(bad_host.code, "invalidHostPattern");

        // Remove channel cleans all collections
        let res3 = handle_merge_delta(json!({
            "state": st2,
            "delta": { "removeChannelIds": ["com.example.a", "com.example.custom"] }
        }))
        .unwrap();
        let st3: ChannelsState = serde_json::from_value(res3["state"].clone()).unwrap();
        assert!(st3.enabled_ids.is_empty());
        assert!(st3.secret_ids.is_empty());
        assert!(!st3.extra_allowed_hosts.contains_key("com.example.a"));
        assert!(st3.custom_channels.is_empty());
    }

    #[test]
    fn validate_descriptor_rejects_executables_reserved_ids_and_conflicts() {
        let exec_err = handle_validate_descriptor(json!({
            "descriptor": {
                "id": "com.example.spoof",
                "name": "Spoof",
                "executablePath": "bin/evil",
                "webChannel": {
                    "homeURL": "https://example.org/",
                    "allowedHosts": ["example.org"]
                }
            }
        }))
        .unwrap_err();
        assert_eq!(exec_err.code, "invalidManifest");

        let shared_err = handle_validate_descriptor(json!({
            "descriptor": {
                "id": "com.example.shared",
                "name": "Shared",
                "homeURL": "https://example.org/",
                "allowedHosts": ["example.org"],
                "isolatedDataStoreID": shared_default_data_store_id()
            }
        }))
        .unwrap_err();
        assert_eq!(shared_err.code, "reservedDataStoreID");

        let res_err = handle_validate_descriptor(json!({
            "descriptor": {
                "id": "com.scenaplayer.plugin.library",
                "name": "Library",
                "homeURL": "https://example.org/",
                "allowedHosts": ["example.org"]
            },
            "reservedPluginIds": ["com.scenaplayer.plugin.library"]
        }))
        .unwrap_err();
        assert_eq!(res_err.code, "reservedPluginID");

        let dup_err = handle_validate_descriptor(json!({
            "descriptor": {
                "id": "com.example.a",
                "name": "A",
                "homeURL": "https://example.org/",
                "allowedHosts": ["example.org"]
            },
            "existingIds": ["COM.EXAMPLE.A"]
        }))
        .unwrap_err();
        assert_eq!(dup_err.code, "duplicateChannelID");
    }

    #[test]
    fn repeated_upsert_of_alias_manifest_updates_in_place() {
        let base = ChannelsState::default();
        let v1 = json!({
            "id": "com.example.plugin.aliasmanifest",
            "name": "Alias V1",
            "webChannel": {
                "id": "com.example.descriptor.alias",
                "homeURL": "https://alias.example.org/v1",
                "allowedHosts": ["alias.example.org"]
            }
        });
        let v2 = json!({
            "id": "com.example.plugin.aliasmanifest",
            "name": "Alias V2",
            "webChannel": {
                "id": "com.example.descriptor.alias",
                "homeURL": "https://alias.example.org/v2",
                "allowedHosts": ["alias.example.org"]
            }
        });
        let r1 = handle_merge_delta(json!({
            "state": base,
            "delta": { "upsertCustomChannels": [v1] }
        }))
        .unwrap();
        let r2 = handle_merge_delta(json!({
            "state": r1["state"],
            "delta": { "upsertCustomChannels": [v2] }
        }))
        .unwrap();
        let st: ChannelsState = serde_json::from_value(r2["state"].clone()).unwrap();
        assert_eq!(st.custom_channels.len(), 1);
        assert_eq!(st.custom_channels[0].id, "com.example.descriptor.alias");
        assert_eq!(st.custom_channels[0].name, "Alias V2");
        assert_eq!(
            st.custom_channels[0].home_url,
            "https://alias.example.org/v2"
        );

        // Distinct channel colliding on another entry's store ID must still fail.
        let alias_store = st.custom_channels[0]
            .isolated_data_store_id
            .clone()
            .unwrap();
        let collision = handle_merge_delta(json!({
            "state": r2["state"],
            "delta": {
                "upsertCustomChannels": [{
                    "id": "com.example.other",
                    "name": "Other",
                    "homeURL": "https://other.example.org/",
                    "allowedHosts": ["other.example.org"],
                    "isolatedDataStoreID": alias_store
                }]
            }
        }))
        .unwrap_err();
        assert_eq!(collision.code, "duplicateDataStoreID");
    }

    #[test]
    fn dispatch_routes_all_five_channels_state_ops() {
        let dir = temp_dir("dispatch");
        let file = dir.join("channels-state.json");
        let call = |op_name: &str, payload: Value| -> Value {
            let cmd = json!({ "op": op_name, "payload": payload });
            let (code, op, out) =
                crate::dispatch::dispatch_bytes(&serde_json::to_vec(&cmd).unwrap());
            assert_eq!(
                code,
                0,
                "op {op_name} failed: {}",
                String::from_utf8_lossy(&out)
            );
            assert_eq!(op.as_deref(), Some(op_name));
            let v: Value = serde_json::from_slice(&out).unwrap();
            assert_eq!(v["ok"], true);
            v["data"].clone()
        };

        let loaded = call(
            "channels_state.load",
            json!({ "filePath": file.to_string_lossy() }),
        );
        assert_eq!(loaded["exists"], false);

        let valid = call(
            "channels_state.validate_descriptor",
            json!({
                "descriptor": {
                    "id": "com.example.dispatch",
                    "name": "Dispatch Test",
                    "homeURL": "https://dispatch.example.org/",
                    "allowedHosts": ["dispatch.example.org"]
                }
            }),
        );
        assert_eq!(valid["valid"], true);

        let merged = call(
            "channels_state.merge_delta",
            json!({
                "state": loaded["state"],
                "delta": { "pinIds": ["com.example.dispatch"], "addSecretIds": ["com.example.dispatch"] }
            }),
        );
        assert_eq!(merged["changed"], true);

        let saved = call(
            "channels_state.save_atomic",
            json!({
                "filePath": file.to_string_lossy(),
                "state": merged["state"]
            }),
        );
        assert_eq!(saved["saved"], true);

        let eff = call(
            "channels_state.effective_enabled",
            json!({
                "state": merged["state"],
                "channelId": "com.example.dispatch",
                "isSecretRevealed": false
            }),
        );
        assert_eq!(eff["enabled"], true);
        assert_eq!(eff["isPinned"], true);
        assert_eq!(eff["isSecret"], true);
        assert_eq!(eff["visible"], false);

        let _ = fs::remove_dir_all(&dir);
    }
}
