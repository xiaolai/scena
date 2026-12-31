use serde::Deserialize;
use serde_json::{json, Value};

use crate::CoreError;

pub const DEFAULT_FADE_DURATION_SECONDS: f64 = 5.0;
pub const DEFAULT_FADE_STEPS: usize = 20;

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "playback.handle_eof" => handle_eof(payload),
        "playback.sleep_fade" => handle_sleep_fade(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported playback op: {other}"),
        )),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EofDecision {
    pub action: &'static str,
    pub next_index: Option<usize>,
    pub should_advance: bool,
    pub should_pause: bool,
    pub should_stop: bool,
}

/// Deterministic EOF policy: sleep-at-end always beats repeat/loop and auto-next.
pub fn decide_eof(
    sleep_at_end_of_item: bool,
    auto_next_episode: bool,
    loop_enabled: bool,
    playlist_length: usize,
    current_index: Option<usize>,
    repeat_playlist: bool,
) -> EofDecision {
    if sleep_at_end_of_item {
        return EofDecision {
            action: "sleepPause",
            next_index: current_index,
            should_advance: false,
            should_pause: true,
            should_stop: true,
        };
    }
    if loop_enabled && playlist_length > 0 {
        let idx = current_index.unwrap_or(0).min(playlist_length - 1);
        return EofDecision {
            action: "repeatCurrent",
            next_index: Some(idx),
            should_advance: false,
            should_pause: false,
            should_stop: false,
        };
    }
    if auto_next_episode && playlist_length > 0 {
        let cur = current_index.unwrap_or(0);
        if cur + 1 < playlist_length {
            return EofDecision {
                action: "advance",
                next_index: Some(cur + 1),
                should_advance: true,
                should_pause: false,
                should_stop: false,
            };
        }
        if repeat_playlist && playlist_length > 1 {
            return EofDecision {
                action: "advance",
                next_index: Some(0),
                should_advance: true,
                should_pause: false,
                should_stop: false,
            };
        }
    }
    EofDecision {
        action: "stop",
        next_index: None,
        should_advance: false,
        should_pause: false,
        should_stop: true,
    }
}

fn handle_eof(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        sleep_at_end_of_item: bool,
        #[serde(default)]
        auto_next_episode: bool,
        #[serde(default)]
        loop_enabled: bool,
        #[serde(default)]
        playlist_length: usize,
        current_index: Option<usize>,
        #[serde(default)]
        repeat_playlist: bool,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("playback.handle_eof: {e}")))?;
    let d = decide_eof(
        req.sleep_at_end_of_item,
        req.auto_next_episode,
        req.loop_enabled,
        req.playlist_length,
        req.current_index,
        req.repeat_playlist,
    );
    Ok(json!({
        "action": d.action,
        "nextIndex": d.next_index,
        "shouldAdvance": d.should_advance,
        "shouldPause": d.should_pause,
        "shouldStop": d.should_stop
    }))
}

#[derive(Debug, Clone, PartialEq)]
pub struct SleepFadePlan {
    pub effective_fade_seconds: f64,
    pub wait_before_fade_seconds: f64,
    pub step_seconds: f64,
    pub steps: Vec<f64>,
    pub should_restore_volume: bool,
    pub restore_volume: Option<f64>,
}

pub fn compute_sleep_fade(
    total_seconds: f64,
    initial_volume: f64,
    fade_duration_seconds: f64,
    fade_steps: usize,
    was_fading: bool,
    user_modified_volume: bool,
    should_fade: bool,
) -> SleepFadePlan {
    let total = if total_seconds.is_finite() {
        total_seconds.max(0.0)
    } else {
        0.0
    };
    let init_vol = if initial_volume.is_finite() {
        initial_volume.max(0.0)
    } else {
        0.0
    };
    let base_fade = if fade_duration_seconds.is_finite() {
        fade_duration_seconds.max(0.0)
    } else {
        DEFAULT_FADE_DURATION_SECONDS
    };
    let n_steps = fade_steps.max(1);

    let effective_fade = if !should_fade || total <= 0.0 || base_fade <= 0.0 {
        0.0
    } else if total >= base_fade * 2.0 {
        base_fade
    } else {
        base_fade.min(total * 0.5)
    };
    let wait_before_fade = (total - effective_fade).max(0.0);
    let step_seconds = if effective_fade > 0.0 {
        effective_fade / n_steps as f64
    } else {
        0.0
    };
    let steps = if effective_fade > 0.0 {
        (1..=n_steps)
            .map(|step| {
                let fraction = 1.0 - (step as f64 / n_steps as f64);
                (init_vol * fraction).max(0.0)
            })
            .collect()
    } else {
        Vec::new()
    };
    let should_restore = was_fading && !user_modified_volume;
    SleepFadePlan {
        effective_fade_seconds: effective_fade,
        wait_before_fade_seconds: wait_before_fade,
        step_seconds,
        steps,
        should_restore_volume: should_restore,
        restore_volume: if should_restore { Some(init_vol) } else { None },
    }
}

fn handle_sleep_fade(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        total_seconds: f64,
        #[serde(default = "default_vol")]
        initial_volume: f64,
        #[serde(default = "default_fade")]
        fade_duration_seconds: f64,
        #[serde(default = "default_steps")]
        fade_steps: usize,
        #[serde(default)]
        was_fading: bool,
        #[serde(default)]
        user_modified_volume: bool,
        #[serde(default = "default_true")]
        should_fade: bool,
    }
    fn default_vol() -> f64 {
        1.0
    }
    fn default_fade() -> f64 {
        DEFAULT_FADE_DURATION_SECONDS
    }
    fn default_steps() -> usize {
        DEFAULT_FADE_STEPS
    }
    fn default_true() -> bool {
        true
    }

    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("playback.sleep_fade: {e}")))?;
    let plan = compute_sleep_fade(
        req.total_seconds,
        req.initial_volume,
        req.fade_duration_seconds,
        req.fade_steps,
        req.was_fading,
        req.user_modified_volume,
        req.should_fade,
    );
    Ok(json!({
        "effectiveFadeSeconds": plan.effective_fade_seconds,
        "waitBeforeFadeSeconds": plan.wait_before_fade_seconds,
        "stepSeconds": plan.step_seconds,
        "steps": plan.steps,
        "shouldRestoreVolume": plan.should_restore_volume,
        "restoreVolume": plan.restore_volume
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sleep_at_end_always_beats_loop_and_auto_next() {
        let d = decide_eof(true, true, true, 5, Some(1), true);
        assert_eq!(d.action, "sleepPause");
        assert!(d.should_pause && d.should_stop && !d.should_advance);

        let lp = decide_eof(false, true, true, 5, Some(2), false);
        assert_eq!(lp.action, "repeatCurrent");
        assert_eq!(lp.next_index, Some(2));

        let adv = decide_eof(false, true, false, 3, Some(1), false);
        assert_eq!(adv.action, "advance");
        assert_eq!(adv.next_index, Some(2));
        assert!(adv.should_advance && !adv.should_stop);

        let end = decide_eof(false, true, false, 3, Some(2), false);
        assert_eq!(end.action, "stop");
        assert!(end.should_stop);

        let wrap = decide_eof(false, true, false, 3, Some(2), true);
        assert_eq!(wrap.action, "advance");
        assert_eq!(wrap.next_index, Some(0));
    }

    #[test]
    fn sleep_fade_generates_20_step_curve_and_guards_user_volume_override() {
        let plan = compute_sleep_fade(60.0, 0.8, 5.0, 20, true, false, true);
        assert_eq!(plan.effective_fade_seconds, 5.0);
        assert_eq!(plan.wait_before_fade_seconds, 55.0);
        assert!((plan.step_seconds - 0.25).abs() < 1e-9);
        assert_eq!(plan.steps.len(), 20);
        assert!((plan.steps[0] - 0.76).abs() < 1e-9);
        assert!((plan.steps[19] - 0.0).abs() < 1e-9);
        assert!(plan.should_restore_volume);
        assert_eq!(plan.restore_volume, Some(0.8));

        let short = compute_sleep_fade(6.0, 1.0, 5.0, 20, true, true, true);
        assert_eq!(short.effective_fade_seconds, 3.0);
        assert_eq!(short.wait_before_fade_seconds, 3.0);
        assert!(!short.should_restore_volume);
        assert_eq!(short.restore_volume, None);
    }
}
