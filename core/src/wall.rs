use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::CoreError;

pub const DEFAULT_MAX_TILES_PER_PAGE: usize = 16;
pub const DEFAULT_HERO_WIDTH_RATIO: f64 = 0.74;
pub const TARGET_TILE_ASPECT: f64 = 16.0 / 9.0;

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WallRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WallTileFrame {
    pub index: usize,
    pub rect: WallRect,
    pub z_index: f64,
    pub corner_radius: f64,
    pub is_hero: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct HeatmapPoint {
    #[serde(rename = "start_time", alias = "startTime", alias = "startSeconds")]
    pub start_time: f64,
    #[serde(rename = "end_time", alias = "endTime", alias = "endSeconds")]
    pub end_time: f64,
    pub value: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CurveCoord {
    pub x: f64,
    pub y: f64,
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "wall.compute_frames" => handle_compute_frames(payload),
        "wall.compute_crossfade" => handle_compute_crossfade(payload),
        "wall.director_decide" => handle_director_decide(payload),
        "wall.compute_trim_window" => handle_compute_trim_window(payload),
        "wall.taste_load" => crate::wall_stores::handle_taste_load(payload),
        "wall.taste_record_signal" => crate::wall_stores::handle_taste_record_signal(payload),
        "wall.taste_save" => crate::wall_stores::handle_taste_save(payload),
        "wall.feeds_load" => crate::wall_stores::handle_feeds_load(payload),
        "wall.feeds_save" => crate::wall_stores::handle_feeds_save(payload),
        "wall.favorites_load" => crate::wall_stores::handle_favorites_load(payload),
        "wall.favorites_save" => crate::wall_stores::handle_favorites_save(payload),
        "wall.paginate"
        | "wall.shuffle_tiles"
        | "wall.scan_folder"
        | "wall.feed_build_args"
        | "wall.feed_prune_old"
        | "wall.feed_record_run" => crate::wall_feeds::dispatch(op, payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported wall op: {other}"),
        )),
    }
}

fn round_to(value: f64, decimals: i32) -> f64 {
    if !value.is_finite() {
        return 0.0;
    }
    let scale = 10f64.powi(decimals);
    (value * scale).round() / scale
}

pub fn grid_dimensions(
    count: usize,
    canvas_width: f64,
    canvas_height: f64,
    fixed_grid: Option<usize>,
) -> (usize, usize) {
    let clamped = count.clamp(1, DEFAULT_MAX_TILES_PER_PAGE);
    if let Some(fixed) = fixed_grid {
        let side = fixed.clamp(1, 4);
        return (side, side);
    }
    if clamped == 1 {
        return (1, 1);
    }
    if clamped == 2 && canvas_width >= canvas_height {
        return (2, 1);
    }
    let safe_w = canvas_width.max(1.0);
    let safe_h = canvas_height.max(1.0);
    let mut best_cols = 1usize;
    let mut best_rows = clamped;
    let mut best_score = f64::NEG_INFINITY;

    for cols in 1..=4 {
        let rows = clamped.div_ceil(cols);
        if rows > 4 {
            continue;
        }
        let cell_w = safe_w / cols as f64;
        let cell_h = safe_h / rows as f64;
        let cell_aspect = cell_w / cell_h.max(1.0);
        let aspect_ratio = (cell_aspect / TARGET_TILE_ASPECT).max(TARGET_TILE_ASPECT / cell_aspect);
        let fill_area =
            cell_w.min(cell_h * TARGET_TILE_ASPECT) * cell_h.min(cell_w / TARGET_TILE_ASPECT);
        let wasted_cells = (cols * rows - clamped) as f64;
        let score = fill_area / (aspect_ratio * (1.0 + wasted_cells * 0.08));
        if score > best_score {
            best_score = score;
            best_cols = cols;
            best_rows = rows;
        }
    }
    (best_cols, best_rows)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ComputeFramesReq {
    count: usize,
    #[serde(alias = "layout")]
    style: Option<String>,
    canvas_width: f64,
    canvas_height: f64,
    #[serde(default)]
    hero_index: usize,
    fixed_grid: Option<usize>,
    #[serde(default = "default_gutter")]
    gutter: f64,
    #[serde(default = "default_tile_radius")]
    tile_radius: f64,
    #[serde(default = "default_hero_radius")]
    hero_radius: f64,
    #[serde(default = "default_hero_width_ratio")]
    hero_width_ratio: f64,
    #[serde(default = "default_true")]
    full_bleed_spotlight: bool,
}

fn default_gutter() -> f64 {
    10.0
}
fn default_tile_radius() -> f64 {
    12.0
}
fn default_hero_radius() -> f64 {
    14.0
}
fn default_hero_width_ratio() -> f64 {
    DEFAULT_HERO_WIDTH_RATIO
}
fn default_true() -> bool {
    true
}

#[allow(clippy::too_many_arguments)]
pub fn compute_frames(
    count: usize,
    style_raw: &str,
    canvas_width: f64,
    canvas_height: f64,
    hero_index: usize,
    fixed_grid: Option<usize>,
    gutter: f64,
    tile_radius: f64,
    hero_radius: f64,
    hero_width_ratio: f64,
    full_bleed_spotlight: bool,
) -> (Vec<WallTileFrame>, usize, usize) {
    if count == 0
        || !canvas_width.is_finite()
        || !canvas_height.is_finite()
        || canvas_width <= 0.0
        || canvas_height <= 0.0
    {
        return (Vec::new(), 0, 0);
    }
    let safe_hero = hero_index.min(count - 1);
    let safe_gutter = gutter.clamp(0.0, canvas_width.min(canvas_height) * 0.08);
    let style = style_raw.trim().to_ascii_lowercase();

    match style.as_str() {
        "stagerail" | "stage-rail" | "stage_rail" | "stage" => {
            if count == 2 && canvas_width >= canvas_height && full_bleed_spotlight {
                let (frames, cols, rows) = compute_aspect_grid_frames(
                    count,
                    canvas_width,
                    canvas_height,
                    safe_hero,
                    None,
                    safe_gutter,
                    hero_radius,
                );
                return (frames, cols, rows);
            }
            let frames = compute_stage_rail_frames(
                count,
                canvas_width,
                canvas_height,
                safe_hero,
                safe_gutter,
                tile_radius,
                hero_radius,
                hero_width_ratio,
            );
            (
                frames,
                if count == 1 { 1 } else { 2 },
                if count <= 2 { 1 } else { count - 1 },
            )
        }
        "spotlight" | "solo" => {
            let frames = (0..count)
                .map(|idx| {
                    let is_hero = idx == safe_hero;
                    let (rect, z_index, radius) = if full_bleed_spotlight {
                        (
                            WallRect {
                                x: 0.0,
                                y: 0.0,
                                width: canvas_width,
                                height: canvas_height,
                            },
                            if is_hero { 10.0 } else { 0.0 },
                            0.0,
                        )
                    } else {
                        let inner_w = (canvas_width - safe_gutter * 2.0).max(1.0);
                        let inner_h = (canvas_height - safe_gutter * 2.0).max(1.0);
                        (
                            WallRect {
                                x: safe_gutter,
                                y: safe_gutter,
                                width: inner_w,
                                height: inner_h,
                            },
                            if is_hero { 5.0 } else { 0.0 },
                            if is_hero { hero_radius } else { tile_radius },
                        )
                    };
                    WallTileFrame {
                        index: idx,
                        rect,
                        z_index,
                        corner_radius: radius,
                        is_hero,
                    }
                })
                .collect();
            (frames, 1, 1)
        }
        "1x2" | "2x2" | "2x3" => {
            let cols = match style.as_str() {
                "1x2" => 2,
                "2x3" => 3,
                _ => {
                    if count == 1 {
                        1
                    } else {
                        2
                    }
                }
            };
            let rows = count.div_ceil(cols).max(1);
            let cell_w = ((canvas_width - safe_gutter * (cols + 1) as f64) / cols as f64).max(1.0);
            let cell_h = ((canvas_height - safe_gutter * (rows + 1) as f64) / rows as f64).max(1.0);
            let frames = (0..count)
                .map(|idx| {
                    let col = idx % cols;
                    let row = idx / cols;
                    let is_hero = idx == safe_hero;
                    WallTileFrame {
                        index: idx,
                        rect: WallRect {
                            x: safe_gutter + col as f64 * (cell_w + safe_gutter),
                            y: safe_gutter + row as f64 * (cell_h + safe_gutter),
                            width: cell_w,
                            height: cell_h,
                        },
                        z_index: if is_hero { 2.0 } else { 1.0 },
                        corner_radius: tile_radius,
                        is_hero,
                    }
                })
                .collect();
            (frames, cols, rows)
        }
        _ => compute_aspect_grid_frames(
            count,
            canvas_width,
            canvas_height,
            safe_hero,
            fixed_grid,
            safe_gutter,
            tile_radius,
        ),
    }
}

fn compute_aspect_grid_frames(
    count: usize,
    canvas_width: f64,
    canvas_height: f64,
    hero_index: usize,
    fixed_grid: Option<usize>,
    gutter: f64,
    tile_radius: f64,
) -> (Vec<WallTileFrame>, usize, usize) {
    let (cols, rows) = grid_dimensions(count, canvas_width, canvas_height, fixed_grid);
    let cell_w = ((canvas_width - gutter * (cols + 1) as f64) / cols as f64).max(1.0);
    let cell_h = ((canvas_height - gutter * (rows + 1) as f64) / rows as f64).max(1.0);

    let frames = (0..count)
        .map(|idx| {
            let col = idx % cols;
            let row = idx / cols;
            let raw_x = gutter + col as f64 * (cell_w + gutter);
            let raw_y = gutter + row as f64 * (cell_h + gutter);
            let is_hero = idx == hero_index;
            let rect = if count == 2 && cols == 2 && rows == 1 {
                let target_h = cell_h.min(cell_w / TARGET_TILE_ASPECT);
                let target_w = target_h * TARGET_TILE_ASPECT;
                WallRect {
                    x: raw_x + (cell_w - target_w) * 0.5,
                    y: raw_y + (cell_h - target_h) * 0.5,
                    width: target_w,
                    height: target_h,
                }
            } else {
                WallRect {
                    x: raw_x,
                    y: raw_y,
                    width: cell_w,
                    height: cell_h,
                }
            };
            WallTileFrame {
                index: idx,
                rect,
                z_index: if is_hero { 2.0 } else { 1.0 },
                corner_radius: tile_radius,
                is_hero,
            }
        })
        .collect();
    (frames, cols, rows)
}

#[allow(clippy::too_many_arguments)]
fn compute_stage_rail_frames(
    count: usize,
    canvas_width: f64,
    canvas_height: f64,
    hero_index: usize,
    gutter: f64,
    tile_radius: f64,
    hero_radius: f64,
    hero_width_ratio: f64,
) -> Vec<WallTileFrame> {
    let inner_w = (canvas_width - gutter * 2.0).max(1.0);
    let inner_h = (canvas_height - gutter * 2.0).max(1.0);
    if count == 1 {
        return vec![WallTileFrame {
            index: 0,
            rect: WallRect {
                x: gutter,
                y: gutter,
                width: inner_w,
                height: inner_h,
            },
            z_index: 5.0,
            corner_radius: hero_radius,
            is_hero: true,
        }];
    }
    let clamped_ratio = hero_width_ratio.clamp(0.50, 0.85);
    let usable_w = (canvas_width - gutter * 3.0).max(2.0);
    let hero_w = usable_w * clamped_ratio;
    let rail_w = (usable_w - hero_w).max(1.0);
    let rail_x = gutter * 2.0 + hero_w;

    let rail_indices: Vec<usize> = (0..count).filter(|&i| i != hero_index).collect();
    let rail_count = rail_indices.len();
    let total_rail_gap = gutter * rail_count.saturating_sub(1) as f64;
    let rail_tile_h = ((inner_h - total_rail_gap) / rail_count.max(1) as f64).max(1.0);

    let mut rail_pos = vec![0usize; count];
    for (pos, idx) in rail_indices.iter().enumerate() {
        rail_pos[*idx] = pos;
    }

    (0..count)
        .map(|idx| {
            if idx == hero_index {
                WallTileFrame {
                    index: idx,
                    rect: WallRect {
                        x: gutter,
                        y: gutter,
                        width: hero_w,
                        height: inner_h,
                    },
                    z_index: 5.0,
                    corner_radius: hero_radius,
                    is_hero: true,
                }
            } else {
                let y = gutter + rail_pos[idx] as f64 * (rail_tile_h + gutter);
                WallTileFrame {
                    index: idx,
                    rect: WallRect {
                        x: rail_x,
                        y,
                        width: rail_w,
                        height: rail_tile_h,
                    },
                    z_index: 1.0,
                    corner_radius: tile_radius,
                    is_hero: false,
                }
            }
        })
        .collect()
}

fn handle_compute_frames(payload: Value) -> Result<Value, CoreError> {
    let req: ComputeFramesReq = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.compute_frames: {e}")))?;
    let (frames, cols, rows) = compute_frames(
        req.count,
        req.style.as_deref().unwrap_or("grid"),
        req.canvas_width,
        req.canvas_height,
        req.hero_index,
        req.fixed_grid,
        req.gutter,
        req.tile_radius,
        req.hero_radius,
        req.hero_width_ratio,
        req.full_bleed_spotlight,
    );
    Ok(json!({ "frames": frames, "columns": cols, "rows": rows }))
}

pub fn compute_crossfade(t: f64, target_volume_percent: f64) -> (f64, f64) {
    let clamped_t = if t.is_finite() {
        t.clamp(0.0, 1.0)
    } else {
        1.0
    };
    let target = if target_volume_percent.is_finite() {
        target_volume_percent.clamp(0.0, 150.0)
    } else {
        100.0
    };
    let angle = clamped_t * std::f64::consts::FRAC_PI_2;
    let fade_out = round_to(angle.cos() * target, 2);
    let fade_in = round_to(angle.sin() * target, 2);
    (fade_out, fade_in)
}

fn handle_compute_crossfade(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        t: f64,
        #[serde(default = "default_target_vol")]
        target_volume_percent: f64,
    }
    fn default_target_vol() -> f64 {
        100.0
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.compute_crossfade: {e}")))?;
    let (fade_out, fade_in) = compute_crossfade(req.t, req.target_volume_percent);
    Ok(json!({ "fadeOutVolume": fade_out, "fadeInVolume": fade_in }))
}

pub fn pacing_timings(preset: Option<&str>) -> (&'static str, f64, f64, f64) {
    match preset.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("calm") => ("calm", 25.0, 60.0, 60.0),
        Some("energetic") => ("energetic", 6.0, 18.0, 15.0),
        _ => ("balanced", 12.0, 35.0, 35.0),
    }
}

pub fn infer_pacing_preset(min_hold: f64, max_hold: f64, cooldown: f64) -> Option<&'static str> {
    if (min_hold - 25.0).abs() < 0.5
        && (max_hold - 60.0).abs() < 0.5
        && (cooldown - 60.0).abs() < 0.5
    {
        Some("calm")
    } else if (min_hold - 12.0).abs() < 0.5
        && (max_hold - 35.0).abs() < 0.5
        && (cooldown - 35.0).abs() < 0.5
    {
        Some("balanced")
    } else if (min_hold - 6.0).abs() < 0.5
        && (max_hold - 18.0).abs() < 0.5
        && (cooldown - 15.0).abs() < 0.5
    {
        Some("energetic")
    } else {
        None
    }
}

pub fn parse_heatmap_json(raw: &str) -> Vec<HeatmapPoint> {
    let Ok(root) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let Some(arr) = root.get("heatmap").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for el in arr {
        let start = el
            .get("start_time")
            .and_then(Value::as_f64)
            .unwrap_or(0.0)
            .max(0.0);
        let end = el
            .get("end_time")
            .and_then(Value::as_f64)
            .unwrap_or(start + 1.0)
            .max(start);
        let value = el
            .get("value")
            .and_then(Value::as_f64)
            .unwrap_or(0.0)
            .clamp(0.0, 1.0);
        out.push(HeatmapPoint {
            start_time: start,
            end_time: end,
            value,
        });
    }
    out
}

pub fn build_fallback_curve(duration_seconds: f64) -> Vec<HeatmapPoint> {
    let dur = if duration_seconds.is_finite() && duration_seconds > 1.0 {
        duration_seconds
    } else {
        120.0
    };
    const BUCKETS: usize = 24;
    (0..BUCKETS)
        .map(|i| HeatmapPoint {
            start_time: dur * i as f64 / BUCKETS as f64,
            end_time: dur * (i + 1) as f64 / BUCKETS as f64,
            value: 0.25,
        })
        .collect()
}

pub fn find_first_peak(points: &[HeatmapPoint], threshold: f64) -> Option<f64> {
    if points.is_empty() {
        return None;
    }
    if let Some(hit) = points
        .iter()
        .find(|p| p.value >= threshold && p.end_time > p.start_time)
    {
        return Some(hit.start_time);
    }
    let max_pt = points.iter().max_by(|a, b| {
        a.value
            .partial_cmp(&b.value)
            .unwrap_or(std::cmp::Ordering::Equal)
    })?;
    if max_pt.value > 0.3 {
        Some(max_pt.start_time)
    } else {
        None
    }
}

pub fn pick_random_heat_point(points: &[HeatmapPoint], seed: Option<i64>) -> Option<f64> {
    if points.is_empty() {
        return None;
    }
    let hot: Vec<&HeatmapPoint> = points.iter().filter(|p| p.value >= 0.55).collect();
    let pool: Vec<&HeatmapPoint> = if !hot.is_empty() {
        hot
    } else {
        points.iter().collect()
    };
    let idx = if pool.len() == 1 {
        0
    } else if let Some(s) = seed {
        // Deterministic splitmix64 mixing.
        let mut x = (s as u64).wrapping_add(0x9E37_79B9_7F4A_7C15);
        x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        x ^= x >> 31;
        (x as usize) % pool.len()
    } else {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos() as usize)
            .unwrap_or(0);
        nanos % pool.len()
    };
    Some(pool[idx].start_time)
}

pub fn build_curve_coordinates(
    points: &[HeatmapPoint],
    width: f64,
    height: f64,
) -> Vec<CurveCoord> {
    if points.is_empty()
        || !width.is_finite()
        || !height.is_finite()
        || width <= 0.0
        || height <= 0.0
    {
        return Vec::new();
    }
    let total_dur = points.last().map(|p| p.end_time).unwrap_or(1.0).max(1.0);
    points
        .iter()
        .map(|pt| {
            let mid = (pt.start_time + pt.end_time) * 0.5;
            let x = ((mid / total_dur) * width).clamp(0.0, width);
            let y =
                (height - (pt.value * (height - 4.0)) - 2.0).clamp(1.0, (height - 1.0).max(1.0));
            CurveCoord { x, y }
        })
        .collect()
}

pub fn evaluate_switch(
    mode: &str,
    elapsed_seconds: f64,
    min_hold_seconds: f64,
    max_hold_seconds: f64,
    current_heat: f64,
    pick_heat: f64,
) -> &'static str {
    if mode.eq_ignore_ascii_case("off") || elapsed_seconds < min_hold_seconds {
        return "hold";
    }
    if mode.eq_ignore_ascii_case("randomCruise") {
        if elapsed_seconds >= max_hold_seconds {
            return "switchNow";
        }
        return if elapsed_seconds >= max_hold_seconds - 4.0 {
            "markUpNext"
        } else {
            "hold"
        };
    }
    if pick_heat > current_heat + 0.05 || elapsed_seconds >= max_hold_seconds {
        return "switchNow";
    }
    if elapsed_seconds >= max_hold_seconds - 4.0 {
        "markUpNext"
    } else {
        "hold"
    }
}

fn handle_director_decide(payload: Value) -> Result<Value, CoreError> {
    let action = payload
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("evaluate_switch");
    match action {
        "timings" => {
            let preset = payload.get("preset").and_then(Value::as_str);
            let (norm, min_hold, max_hold, cooldown) = pacing_timings(preset);
            Ok(json!({
                "preset": norm,
                "minHoldSec": min_hold,
                "maxHoldSec": max_hold,
                "cooldownSec": cooldown
            }))
        }
        "infer_preset" => {
            let min_hold = payload
                .get("minHoldSec")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let max_hold = payload
                .get("maxHoldSec")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let cooldown = payload
                .get("cooldownSec")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            Ok(json!({ "preset": infer_pacing_preset(min_hold, max_hold, cooldown) }))
        }
        "parse_heatmap" => {
            let raw = payload.get("json").and_then(Value::as_str).unwrap_or("");
            Ok(json!({ "points": parse_heatmap_json(raw) }))
        }
        "fallback_curve" => {
            let dur = payload
                .get("durationSeconds")
                .and_then(Value::as_f64)
                .unwrap_or(120.0);
            Ok(json!({ "points": build_fallback_curve(dur) }))
        }
        "find_first_peak" => {
            let points: Vec<HeatmapPoint> = payload
                .get("points")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|e| {
                    CoreError::new("invalidPayload", format!("wall.director_decide: {e}"))
                })?
                .unwrap_or_default();
            let threshold = payload
                .get("threshold")
                .and_then(Value::as_f64)
                .unwrap_or(0.7);
            Ok(json!({ "peakSeconds": find_first_peak(&points, threshold) }))
        }
        "pick_random_heat_point" => {
            let points: Vec<HeatmapPoint> = payload
                .get("points")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|e| {
                    CoreError::new("invalidPayload", format!("wall.director_decide: {e}"))
                })?
                .unwrap_or_default();
            let seed = payload.get("seed").and_then(Value::as_i64);
            Ok(json!({ "pointSeconds": pick_random_heat_point(&points, seed) }))
        }
        "build_curve_coordinates" => {
            let points: Vec<HeatmapPoint> = payload
                .get("points")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|e| {
                    CoreError::new("invalidPayload", format!("wall.director_decide: {e}"))
                })?
                .unwrap_or_default();
            let width = payload.get("width").and_then(Value::as_f64).unwrap_or(0.0);
            let height = payload.get("height").and_then(Value::as_f64).unwrap_or(0.0);
            Ok(json!({ "coordinates": build_curve_coordinates(&points, width, height) }))
        }
        "evaluate_switch" => {
            let mode = payload
                .get("mode")
                .and_then(Value::as_str)
                .unwrap_or("smartHeat");
            let elapsed = payload
                .get("elapsedSeconds")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let min_hold = payload
                .get("minHoldSeconds")
                .and_then(Value::as_f64)
                .unwrap_or(12.0);
            let max_hold = payload
                .get("maxHoldSeconds")
                .and_then(Value::as_f64)
                .unwrap_or(35.0);
            let current_heat = payload
                .get("currentHeat")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let pick_heat = payload
                .get("pickHeat")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            Ok(json!({
                "decision": evaluate_switch(mode, elapsed, min_hold, max_hold, current_heat, pick_heat)
            }))
        }
        other => Err(CoreError::new(
            "invalidPayload",
            format!("Unknown wall.director_decide action: {other}"),
        )),
    }
}

pub fn compute_trim_window(
    current_seconds: f64,
    total_duration_seconds: f64,
    half_window_seconds: f64,
) -> (f64, f64) {
    let safe_current = if current_seconds.is_finite() {
        current_seconds.max(0.0)
    } else {
        0.0
    };
    let safe_half = if half_window_seconds.is_finite() && half_window_seconds > 0.0 {
        half_window_seconds
    } else {
        30.0
    };
    let start = (safe_current - safe_half).max(0.0);
    let end = if total_duration_seconds.is_finite() && total_duration_seconds > 0.0 {
        (safe_current + safe_half).min(total_duration_seconds)
    } else {
        safe_current + safe_half
    };
    let duration = (end - start).max(1.0);
    (round_to(start, 3), round_to(duration, 3))
}

fn handle_compute_trim_window(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        current_seconds: f64,
        total_duration_seconds: f64,
        #[serde(default = "default_half")]
        half_window_seconds: f64,
    }
    fn default_half() -> f64 {
        30.0
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.compute_trim_window: {e}")))?;
    let (start, duration) = compute_trim_window(
        req.current_seconds,
        req.total_duration_seconds,
        req.half_window_seconds,
    );
    Ok(json!({ "startSeconds": start, "durationSeconds": duration }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stage_rail_spotlight_and_grid_frames_match_cross_os_specs() {
        let (sr, _, _) = compute_frames(
            4,
            "stageRail",
            1030.0,
            600.0,
            0,
            None,
            10.0,
            12.0,
            14.0,
            0.74,
            false,
        );
        assert_eq!(sr.len(), 4);
        assert!(sr[0].is_hero);
        assert!((sr[0].rect.width / 1000.0 - 0.74).abs() < 0.001);
        assert!((sr[1].rect.width / 1000.0 - 0.26).abs() < 0.001);
        assert!(sr[2].rect.y > sr[1].rect.y);

        let (two, cols, rows) = compute_frames(
            2, "grid", 1280.0, 720.0, 0, None, 10.0, 12.0, 14.0, 0.74, true,
        );
        assert_eq!((cols, rows), (2, 1));
        let aspect = two[0].rect.width / two[0].rect.height;
        assert!((aspect - TARGET_TILE_ASPECT).abs() < 0.01);

        let (spot_full, _, _) = compute_frames(
            3,
            "spotlight",
            1000.0,
            600.0,
            1,
            None,
            10.0,
            12.0,
            14.0,
            0.74,
            true,
        );
        assert_eq!(spot_full[1].rect.width, 1000.0);
        assert_eq!(spot_full[1].z_index, 10.0);

        let (spot_inset, _, _) = compute_frames(
            3,
            "spotlight",
            1000.0,
            600.0,
            1,
            None,
            10.0,
            12.0,
            14.0,
            0.74,
            false,
        );
        assert_eq!(spot_inset[1].rect.width, 980.0);
        assert_eq!(spot_inset[1].z_index, 5.0);

        let (g23, c23, r23) = compute_frames(
            5, "2x3", 900.0, 600.0, 0, None, 10.0, 12.0, 14.0, 0.74, false,
        );
        assert_eq!((g23.len(), c23, r23), (5, 3, 2));

        let (g12, c12, r12) = compute_frames(
            2, "1x2", 900.0, 600.0, 0, None, 10.0, 12.0, 14.0, 0.74, false,
        );
        assert_eq!((g12.len(), c12, r12), (2, 2, 1));

        let (g22, c22, r22) = compute_frames(
            4, "2x2", 900.0, 600.0, 0, None, 10.0, 12.0, 14.0, 0.74, false,
        );
        assert_eq!((g22.len(), c22, r22), (4, 2, 2));

        let (gdyn, cdyn, rdyn) = compute_frames(
            9, "grid", 1280.0, 720.0, 0, None, 10.0, 12.0, 14.0, 0.74, false,
        );
        assert_eq!(gdyn.len(), 9);
        assert!(cdyn * rdyn >= 9);
    }

    #[test]
    fn crossfade_trim_and_director_decide_work_deterministically() {
        assert_eq!(compute_crossfade(0.0, 100.0), (100.0, 0.0));
        let (o, i) = compute_crossfade(0.5, 100.0);
        assert!((o - 70.71).abs() < 0.01 && (i - 70.71).abs() < 0.01);
        assert_eq!(compute_crossfade(1.0, 100.0), (0.0, 100.0));

        assert_eq!(pacing_timings(Some("calm")), ("calm", 25.0, 60.0, 60.0));
        assert_eq!(
            pacing_timings(Some("balanced")),
            ("balanced", 12.0, 35.0, 35.0)
        );
        assert_eq!(
            pacing_timings(Some("energetic")),
            ("energetic", 6.0, 18.0, 15.0)
        );
        assert_eq!(infer_pacing_preset(6.0, 18.0, 15.0), Some("energetic"));

        assert_eq!(evaluate_switch("off", 99.0, 12.0, 35.0, 0.1, 0.9), "hold");
        assert_eq!(
            evaluate_switch("smartHeat", 8.0, 12.0, 35.0, 0.1, 0.9),
            "hold"
        );
        assert_eq!(
            evaluate_switch("smartHeat", 12.0, 12.0, 35.0, 0.2, 0.9),
            "switchNow"
        );
        assert_eq!(
            evaluate_switch("smartHeat", 32.0, 12.0, 35.0, 0.5, 0.51),
            "markUpNext"
        );
        assert_eq!(
            evaluate_switch("randomCruise", 35.0, 12.0, 35.0, 0.1, 0.1),
            "switchNow"
        );

        let pts = parse_heatmap_json(
            r#"{"heatmap":[{"start_time":0,"end_time":10,"value":0.2},{"start_time":10,"end_time":20,"value":0.85},{"start_time":20,"end_time":30,"value":0.4}]}"#,
        );
        assert_eq!(find_first_peak(&pts, 0.7), Some(10.0));
        assert_eq!(pick_random_heat_point(&pts, Some(42)), Some(10.0));
        let coords = build_curve_coordinates(&pts, 200.0, 22.0);
        assert_eq!(coords.len(), 3);
        assert!(coords[1].y < coords[0].y);

        assert_eq!(compute_trim_window(10.0, 100.0, 30.0), (0.0, 40.0));
        assert_eq!(compute_trim_window(100.0, 200.0, 60.0), (40.0, 120.0));
    }
}
