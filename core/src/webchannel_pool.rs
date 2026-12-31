use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::CoreError;

pub const DEFAULT_MAX_SESSIONS: usize = 3;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PoolSessionEntry {
    pub channel_id: String,
    pub last_used_ms: i64,
    #[serde(default)]
    pub is_audio_playing: bool,
    #[serde(default)]
    pub pinned: bool,
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "webchannel_pool.update" => handle_update(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported webchannel_pool op: {other}"),
        )),
    }
}

fn normalize_sessions(sessions: Vec<PoolSessionEntry>) -> Vec<PoolSessionEntry> {
    let mut map: BTreeMap<String, PoolSessionEntry> = BTreeMap::new();
    for mut entry in sessions {
        entry.channel_id = entry.channel_id.trim().to_string();
        if entry.channel_id.is_empty() {
            continue;
        }
        map.entry(entry.channel_id.clone())
            .and_modify(|existing| {
                if entry.last_used_ms >= existing.last_used_ms {
                    existing.last_used_ms = entry.last_used_ms;
                }
                existing.is_audio_playing |= entry.is_audio_playing;
                existing.pinned |= entry.pinned;
            })
            .or_insert(entry);
    }
    let mut out: Vec<PoolSessionEntry> = map.into_values().collect();
    sort_mru_first(&mut out);
    out
}

fn sort_mru_first(sessions: &mut [PoolSessionEntry]) {
    sessions.sort_by(|a, b| {
        b.last_used_ms
            .cmp(&a.last_used_ms)
            .then_with(|| a.channel_id.cmp(&b.channel_id))
    });
}

fn evict_excess(sessions: &mut Vec<PoolSessionEntry>, max_sessions: usize) -> Vec<String> {
    sort_mru_first(sessions);
    let mut evicted = Vec::new();
    while sessions.len() > max_sessions {
        let Some(pos) = sessions
            .iter()
            .rposition(|s| !s.is_audio_playing && !s.pinned)
        else {
            // All remaining sessions are actively playing audio or pinned.
            break;
        };
        let removed = sessions.remove(pos);
        evicted.push(removed.channel_id);
    }
    evicted
}

fn handle_update(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default = "default_action")]
        action: String,
        #[serde(default)]
        sessions: Vec<PoolSessionEntry>,
        channel_id: Option<String>,
        max_sessions: Option<usize>,
        timestamp_ms: Option<i64>,
        is_audio_playing: Option<bool>,
        pinned: Option<bool>,
    }
    fn default_action() -> String {
        "snapshot".to_string()
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("webchannel_pool.update: {e}")))?;

    let max_sessions = req.max_sessions.unwrap_or(DEFAULT_MAX_SESSIONS).max(1);
    let mut sessions = normalize_sessions(req.sessions);
    let mut evicted_ids = Vec::new();

    match req.action.trim().to_ascii_lowercase().as_str() {
        "snapshot" => {}
        "evict" => {
            evicted_ids = evict_excess(&mut sessions, max_sessions);
        }
        "remove" => {
            let cid = req
                .channel_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    CoreError::new(
                        "invalidPayload",
                        "webchannel_pool.update remove requires channelId",
                    )
                })?;
            if let Some(pos) = sessions.iter().position(|s| s.channel_id == cid) {
                let removed = sessions.remove(pos);
                evicted_ids.push(removed.channel_id);
            }
            sort_mru_first(&mut sessions);
        }
        "touch" => {
            let cid = req
                .channel_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    CoreError::new(
                        "invalidPayload",
                        "webchannel_pool.update touch requires channelId",
                    )
                })?;
            let next_ts = req.timestamp_ms.unwrap_or_else(|| {
                sessions
                    .iter()
                    .map(|s| s.last_used_ms)
                    .max()
                    .unwrap_or(0)
                    .saturating_add(1)
            });
            if let Some(existing) = sessions.iter_mut().find(|s| s.channel_id == cid) {
                existing.last_used_ms = next_ts;
                if let Some(audio) = req.is_audio_playing {
                    existing.is_audio_playing = audio;
                }
                if let Some(pin) = req.pinned {
                    existing.pinned = pin;
                }
            } else {
                sessions.push(PoolSessionEntry {
                    channel_id: cid.to_string(),
                    last_used_ms: next_ts,
                    is_audio_playing: req.is_audio_playing.unwrap_or(false),
                    pinned: req.pinned.unwrap_or(false),
                });
            }
            evicted_ids = evict_excess(&mut sessions, max_sessions);
        }
        other => {
            return Err(CoreError::new(
                "invalidPayload",
                format!("Unsupported webchannel_pool action: {other}"),
            ));
        }
    }

    let active_count = sessions.len();
    Ok(json!({
        "sessions": sessions,
        "evictedIds": evicted_ids,
        "activeCount": active_count,
        "maxSessions": max_sessions
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn touch_evicts_lru_and_exempts_audio_playing_sessions() {
        let initial = json!({
            "action": "touch",
            "maxSessions": 3,
            "channelId": "d",
            "timestampMs": 400,
            "sessions": [
                { "channelId": "a", "lastUsedMs": 100, "isAudioPlaying": true },
                { "channelId": "b", "lastUsedMs": 200 },
                { "channelId": "c", "lastUsedMs": 300 }
            ]
        });
        let res = handle_update(initial).unwrap();
        assert_eq!(res["evictedIds"], json!(["b"]));
        let ids: Vec<&str> = res["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v["channelId"].as_str().unwrap())
            .collect();
        assert_eq!(ids, vec!["d", "c", "a"]);

        let rem = handle_update(json!({
            "action": "remove",
            "channelId": "c",
            "sessions": res["sessions"]
        }))
        .unwrap();
        assert_eq!(rem["evictedIds"], json!(["c"]));
        assert_eq!(rem["activeCount"], 2);
    }
}
