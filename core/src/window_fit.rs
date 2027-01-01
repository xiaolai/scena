use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::CoreError;

pub const DEFAULT_MAX_FILL_FRACTION: f64 = 0.88;
pub const MIN_FILL_FRACTION_EXCLUSIVE: f64 = 0.1;
const MIN_FILL_FRACTION_CLAMPED: f64 = 0.100_001;
pub const DEFAULT_EPSILON: f64 = 0.01;
pub const MIN_CROP_AREA_FRACTION: f64 = 0.40;
const CHANGE_THRESHOLD_PX: f64 = 0.5;

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Insets {
    pub left: f64,
    pub right: f64,
    pub top: f64,
    pub bottom: f64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SizingPolicy {
    #[default]
    PreserveArea,
    #[serde(rename = "scale_1x")]
    Scale1x,
    #[serde(rename = "scale_2x")]
    Scale2x,
    MaxFit,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DraggedEdge {
    Left,
    Right,
    Top,
    Bottom,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    #[default]
    Auto,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FitVideoAspectRequest {
    pub video_dw: f64,
    pub video_dh: f64,
    #[serde(default)]
    pub rotation_deg: i32,
    #[serde(default)]
    pub aspect_override: Option<String>,
    #[serde(default)]
    pub crop_rect: Option<Rect>,
    pub current_window_rect: Rect,
    pub chrome_insets: Insets,
    pub os_border_insets: Size,
    pub work_area_rect: Rect,
    pub min_stage_size: Size,
    #[serde(default)]
    pub max_stage_size: Option<Size>,
    #[serde(default = "default_max_fill_fraction")]
    pub max_fill_fraction: f64,
    #[serde(default)]
    pub sizing_policy: SizingPolicy,
    #[serde(default)]
    pub preferred_stage_area: Option<f64>,
    #[serde(default)]
    pub last_fitted_ratio: Option<f64>,
    #[serde(default = "default_epsilon")]
    pub epsilon: f64,
    #[serde(default)]
    pub force: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FitVideoAspectResponse {
    pub should_resize: bool,
    pub reason: &'static str,
    pub effective_ratio: f64,
    pub target_stage_size: Size,
    pub target_window_rect: Rect,
    pub clamped_by_min_bounds: bool,
    pub clamped_by_screen: bool,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConstrainResizeRequest {
    pub proposed_window_rect: Rect,
    #[serde(default)]
    pub dragged_edge: DraggedEdge,
    pub effective_ratio: f64,
    pub chrome_insets: Insets,
    pub os_border_insets: Size,
    pub work_area_rect: Rect,
    pub min_stage_size: Size,
    #[serde(default)]
    pub max_stage_size: Option<Size>,
    #[serde(default)]
    pub anchor_window_rect: Option<Rect>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ConstrainResizeResponse {
    pub constrained_window_rect: Rect,
    pub stage_size: Size,
    pub clamped_by_min_bounds: bool,
    pub clamped_by_screen: bool,
}

enum AspectOverride {
    Auto,
    Fill,
    Ratio(f64),
}

fn default_max_fill_fraction() -> f64 {
    DEFAULT_MAX_FILL_FRACTION
}

fn default_epsilon() -> f64 {
    DEFAULT_EPSILON
}

fn validate_positive(value: f64, label: &str) -> Result<(), CoreError> {
    if !value.is_finite() || value <= 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            format!("{label} must be finite and > 0"),
        ));
    }
    Ok(())
}

fn validate_nonneg(value: f64, label: &str) -> Result<(), CoreError> {
    if !value.is_finite() || value < 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            format!("{label} must be finite and >= 0"),
        ));
    }
    Ok(())
}

fn validate_finite(value: f64, label: &str) -> Result<(), CoreError> {
    if !value.is_finite() {
        return Err(CoreError::new(
            "invalidPayload",
            format!("{label} must be finite"),
        ));
    }
    Ok(())
}

fn validate_rect(rect: &Rect, label: &str) -> Result<(), CoreError> {
    validate_finite(rect.x, &format!("{label}.x"))?;
    validate_finite(rect.y, &format!("{label}.y"))?;
    validate_positive(rect.width, &format!("{label}.width"))?;
    validate_positive(rect.height, &format!("{label}.height"))
}

fn validate_size_positive(size: &Size, label: &str) -> Result<(), CoreError> {
    validate_positive(size.width, &format!("{label}.width"))?;
    validate_positive(size.height, &format!("{label}.height"))
}

fn validate_size_nonneg(size: &Size, label: &str) -> Result<(), CoreError> {
    validate_nonneg(size.width, &format!("{label}.width"))?;
    validate_nonneg(size.height, &format!("{label}.height"))
}

fn validate_insets_nonneg(insets: &Insets, label: &str) -> Result<(), CoreError> {
    validate_nonneg(insets.left, &format!("{label}.left"))?;
    validate_nonneg(insets.right, &format!("{label}.right"))?;
    validate_nonneg(insets.top, &format!("{label}.top"))?;
    validate_nonneg(insets.bottom, &format!("{label}.bottom"))
}

fn parse_aspect_override(raw: Option<&str>) -> Result<AspectOverride, CoreError> {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(AspectOverride::Auto);
    };
    if text.eq_ignore_ascii_case("auto") {
        return Ok(AspectOverride::Auto);
    }
    if text.eq_ignore_ascii_case("fill") {
        return Ok(AspectOverride::Fill);
    }
    if let Some((w_str, h_str)) = text.split_once(':') {
        if h_str.contains(':') {
            return Err(CoreError::new(
                "invalidPayload",
                format!("aspectOverride '{text}' is not a valid W:H ratio"),
            ));
        }
        let w: f64 = w_str.trim().parse().map_err(|_| {
            CoreError::new(
                "invalidPayload",
                format!("aspectOverride '{text}' has invalid width"),
            )
        })?;
        let h: f64 = h_str.trim().parse().map_err(|_| {
            CoreError::new(
                "invalidPayload",
                format!("aspectOverride '{text}' has invalid height"),
            )
        })?;
        if !w.is_finite() || !h.is_finite() || w <= 0.0 || h <= 0.0 {
            return Err(CoreError::new(
                "invalidPayload",
                format!("aspectOverride '{text}' components must be finite and > 0"),
            ));
        }
        let ratio = w / h;
        validate_positive(ratio, "aspectOverride")?;
        return Ok(AspectOverride::Ratio(ratio));
    }
    let ratio: f64 = text.parse().map_err(|_| {
        CoreError::new(
            "invalidPayload",
            format!("aspectOverride '{text}' is not a valid ratio"),
        )
    })?;
    if !ratio.is_finite() || ratio <= 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            format!("aspectOverride '{text}' must be finite and > 0"),
        ));
    }
    Ok(AspectOverride::Ratio(ratio))
}

fn clamp_fill_fraction(raw: f64) -> f64 {
    if raw <= MIN_FILL_FRACTION_EXCLUSIVE {
        MIN_FILL_FRACTION_CLAMPED
    } else {
        raw.min(1.0)
    }
}

fn valid_crop_rect(crop: Option<Rect>, video_dw: f64, video_dh: f64) -> Option<Rect> {
    let c = crop?;
    let is_valid = c.x.is_finite()
        && c.y.is_finite()
        && c.width.is_finite()
        && c.height.is_finite()
        && c.x >= 0.0
        && c.y >= 0.0
        && c.width > 0.0
        && c.height > 0.0
        && c.x + c.width <= video_dw + 1.0
        && c.y + c.height <= video_dh + 1.0
        && (c.width * c.height) >= MIN_CROP_AREA_FRACTION * (video_dw * video_dh);
    is_valid.then_some(c)
}

fn overhead(chrome: Insets, border: Size) -> (f64, f64) {
    (
        chrome.left + chrome.right + border.width,
        chrome.top + chrome.bottom + border.height,
    )
}

fn round_stage_size(
    w: f64,
    h: f64,
    target_ratio: f64,
    min_w: f64,
    max_w: f64,
    min_h: f64,
    max_h: f64,
) -> Size {
    let hi_w = max_w.floor().max(1.0);
    let hi_h = max_h.floor().max(1.0);
    let lo_w = min_w.ceil().max(1.0).min(hi_w);
    let lo_h = min_h.ceil().max(1.0).min(hi_h);

    let mut best: Option<(f64, f64, f64, f64)> = None;
    let mut consider = |cw: f64, ch: f64| {
        let cw = cw.clamp(lo_w, hi_w);
        let ch = ch.clamp(lo_h, hi_h);
        let err = ((cw / ch) - target_ratio).abs() / target_ratio;
        let dist = (cw - w).abs() + (ch - h).abs();
        match best {
            None => best = Some((err, dist, cw, ch)),
            Some((best_err, best_dist, _, _)) => {
                if err < best_err - 1e-12 || ((err - best_err).abs() <= 1e-12 && dist < best_dist) {
                    best = Some((err, dist, cw, ch));
                }
            }
        }
    };

    for dw in [-1.0, 0.0, 1.0] {
        for base_w in [w.floor(), w.ceil()] {
            let cw = (base_w + dw).clamp(lo_w, hi_w);
            let ideal_h = cw / target_ratio;
            consider(cw, ideal_h.floor());
            consider(cw, ideal_h.ceil());
        }
    }
    for dh in [-1.0, 0.0, 1.0] {
        for base_h in [h.floor(), h.ceil()] {
            let ch = (base_h + dh).clamp(lo_h, hi_h);
            let ideal_w = ch * target_ratio;
            consider(ideal_w.floor(), ch);
            consider(ideal_w.ceil(), ch);
        }
    }

    let (_, _, rw, rh) = best.unwrap_or((
        0.0,
        0.0,
        w.round().clamp(lo_w, hi_w),
        h.round().clamp(lo_h, hi_h),
    ));
    Size {
        width: rw,
        height: rh,
    }
}

fn clamp_stage_size(
    raw_w: f64,
    raw_h: f64,
    effective_ratio: f64,
    min_stage: Size,
    avail_w: f64,
    avail_h: f64,
    hard_max_w: f64,
    hard_max_h: f64,
) -> (Size, bool, bool) {
    let mut w = raw_w;
    let mut h = raw_h;
    let mut clamped_by_screen = false;
    let mut clamped_by_min = false;

    if w > avail_w || h > avail_h {
        let scale = (avail_w / w).min(avail_h / h);
        w *= scale;
        h *= scale;
        clamped_by_screen = true;
    }

    if w < min_stage.width || h < min_stage.height {
        let scale = (min_stage.width / w).max(min_stage.height / h);
        w *= scale;
        h *= scale;
        clamped_by_min = true;
    }

    let mut hard_clamped = false;
    if w > hard_max_w {
        w = hard_max_w;
        clamped_by_screen = true;
        hard_clamped = true;
    }
    if h > hard_max_h {
        h = hard_max_h;
        clamped_by_screen = true;
        hard_clamped = true;
    }

    let eff_min_w = min_stage.width.min(hard_max_w);
    let eff_min_h = min_stage.height.min(hard_max_h);
    if w < eff_min_w {
        w = eff_min_w;
    }
    if h < eff_min_h {
        h = eff_min_h;
    }

    let round_max_w = if clamped_by_min || hard_clamped {
        hard_max_w
    } else {
        avail_w
    };
    let round_max_h = if clamped_by_min || hard_clamped {
        hard_max_h
    } else {
        avail_h
    };
    let stage = round_stage_size(
        w,
        h,
        effective_ratio,
        eff_min_w,
        round_max_w,
        eff_min_h,
        round_max_h,
    );
    (stage, clamped_by_min, clamped_by_screen)
}

fn clamp_rect_inside(rect: Rect, bounds: Rect) -> Rect {
    let w = rect.width.min(bounds.width);
    let h = rect.height.min(bounds.height);
    let max_x = bounds.x + (bounds.width - w);
    let max_y = bounds.y + (bounds.height - h);
    Rect {
        x: rect.x.clamp(bounds.x, max_x),
        y: rect.y.clamp(bounds.y, max_y),
        width: w,
        height: h,
    }
}

pub fn fit_video_aspect(req: &FitVideoAspectRequest) -> Result<FitVideoAspectResponse, CoreError> {
    validate_positive(req.video_dw, "videoDw")?;
    validate_positive(req.video_dh, "videoDh")?;
    validate_rect(&req.current_window_rect, "currentWindowRect")?;
    validate_insets_nonneg(&req.chrome_insets, "chromeInsets")?;
    validate_size_nonneg(&req.os_border_insets, "osBorderInsets")?;
    validate_rect(&req.work_area_rect, "workAreaRect")?;
    validate_size_positive(&req.min_stage_size, "minStageSize")?;
    if let Some(max_s) = &req.max_stage_size {
        validate_size_positive(max_s, "maxStageSize")?;
    }
    validate_finite(req.max_fill_fraction, "maxFillFraction")?;
    validate_nonneg(req.epsilon, "epsilon")?;

    let aspect_override = parse_aspect_override(req.aspect_override.as_deref())?;
    let (overhead_w, overhead_h) = overhead(req.chrome_insets, req.os_border_insets);
    let cur_stage_w = (req.current_window_rect.width - overhead_w).max(1.0);
    let cur_stage_h = (req.current_window_rect.height - overhead_h).max(1.0);
    let cur_stage = Size {
        width: cur_stage_w,
        height: cur_stage_h,
    };

    let (base_dw, base_dh) = match valid_crop_rect(req.crop_rect, req.video_dw, req.video_dh) {
        Some(crop) => (crop.width, crop.height),
        None => (req.video_dw, req.video_dh),
    };
    let rot = req.rotation_deg.rem_euclid(360);
    let (rot_dw, rot_dh) = if rot == 90 || rot == 270 {
        (base_dh, base_dw)
    } else {
        (base_dw, base_dh)
    };
    let source_ratio = rot_dw / rot_dh;

    let (effective_ratio, has_explicit_override) = match aspect_override {
        AspectOverride::Fill => {
            return Ok(FitVideoAspectResponse {
                should_resize: false,
                reason: "fill_mode",
                effective_ratio: source_ratio,
                target_stage_size: cur_stage,
                target_window_rect: req.current_window_rect,
                clamped_by_min_bounds: false,
                clamped_by_screen: false,
            });
        }
        AspectOverride::Ratio(r) => (r, true),
        AspectOverride::Auto => (source_ratio, false),
    };

    if !req.force {
        if let Some(prev) = req.last_fitted_ratio {
            if prev.is_finite()
                && prev > 0.0
                && (effective_ratio - prev).abs() / prev <= req.epsilon
            {
                return Ok(FitVideoAspectResponse {
                    should_resize: false,
                    reason: "within_epsilon",
                    effective_ratio,
                    target_stage_size: cur_stage,
                    target_window_rect: req.current_window_rect,
                    clamped_by_min_bounds: false,
                    clamped_by_screen: false,
                });
            }
        }
    }

    let fill_frac = clamp_fill_fraction(req.max_fill_fraction);
    let hard_avail_w = (req.work_area_rect.width - overhead_w).max(1.0);
    let hard_avail_h = (req.work_area_rect.height - overhead_h).max(1.0);
    let screen_avail_w = (req.work_area_rect.width * fill_frac - overhead_w).max(1.0);
    let screen_avail_h = (req.work_area_rect.height * fill_frac - overhead_h).max(1.0);
    let (avail_w, avail_h, hard_max_w, hard_max_h) = match req.max_stage_size {
        Some(max_s) => (
            screen_avail_w.min(max_s.width),
            screen_avail_h.min(max_s.height),
            hard_avail_w.min(max_s.width),
            hard_avail_h.min(max_s.height),
        ),
        None => (screen_avail_w, screen_avail_h, hard_avail_w, hard_avail_h),
    };

    let (raw_w, raw_h) = match req.sizing_policy {
        SizingPolicy::PreserveArea => {
            let area = req
                .preferred_stage_area
                .filter(|a| a.is_finite() && *a > 0.0)
                .unwrap_or(cur_stage_w * cur_stage_h);
            (
                (area * effective_ratio).sqrt(),
                (area / effective_ratio).sqrt(),
            )
        }
        SizingPolicy::Scale1x => {
            scale_1x_size(rot_dw, rot_dh, effective_ratio, has_explicit_override)
        }
        SizingPolicy::Scale2x => {
            let (w1, h1) = scale_1x_size(rot_dw, rot_dh, effective_ratio, has_explicit_override);
            (w1 * 2.0, h1 * 2.0)
        }
        SizingPolicy::MaxFit => {
            if avail_w / avail_h >= effective_ratio {
                (avail_h * effective_ratio, avail_h)
            } else {
                (avail_w, avail_w / effective_ratio)
            }
        }
    };

    let (target_stage_size, clamped_by_min_bounds, clamped_by_screen) = clamp_stage_size(
        raw_w,
        raw_h,
        effective_ratio,
        req.min_stage_size,
        avail_w,
        avail_h,
        hard_max_w,
        hard_max_h,
    );

    let win_w = target_stage_size.width + overhead_w;
    let win_h = target_stage_size.height + overhead_h;
    let center_x = req.current_window_rect.x + req.current_window_rect.width * 0.5;
    let center_y = req.current_window_rect.y + req.current_window_rect.height * 0.5;
    let target_window_rect = clamp_rect_inside(
        Rect {
            x: center_x - win_w * 0.5,
            y: center_y - win_h * 0.5,
            width: win_w,
            height: win_h,
        },
        req.work_area_rect,
    );

    let changed = (target_window_rect.x - req.current_window_rect.x).abs() > CHANGE_THRESHOLD_PX
        || (target_window_rect.y - req.current_window_rect.y).abs() > CHANGE_THRESHOLD_PX
        || (target_window_rect.width - req.current_window_rect.width).abs() > CHANGE_THRESHOLD_PX
        || (target_window_rect.height - req.current_window_rect.height).abs() > CHANGE_THRESHOLD_PX;
    let should_resize = req.force || changed;
    let reason = if should_resize {
        "fitted"
    } else {
        "already_fitted"
    };

    Ok(FitVideoAspectResponse {
        should_resize,
        reason,
        effective_ratio,
        target_stage_size,
        target_window_rect,
        clamped_by_min_bounds,
        clamped_by_screen,
    })
}

fn scale_1x_size(
    rot_dw: f64,
    rot_dh: f64,
    effective_ratio: f64,
    has_explicit_override: bool,
) -> (f64, f64) {
    if !has_explicit_override {
        (rot_dw, rot_dh)
    } else if effective_ratio >= rot_dw / rot_dh {
        (rot_dh * effective_ratio, rot_dh)
    } else {
        (rot_dw, rot_dw / effective_ratio)
    }
}

pub fn constrain_resize(
    req: &ConstrainResizeRequest,
) -> Result<ConstrainResizeResponse, CoreError> {
    validate_rect(&req.proposed_window_rect, "proposedWindowRect")?;
    validate_positive(req.effective_ratio, "effectiveRatio")?;
    validate_insets_nonneg(&req.chrome_insets, "chromeInsets")?;
    validate_size_nonneg(&req.os_border_insets, "osBorderInsets")?;
    validate_rect(&req.work_area_rect, "workAreaRect")?;
    validate_size_positive(&req.min_stage_size, "minStageSize")?;
    if let Some(max_s) = &req.max_stage_size {
        validate_size_positive(max_s, "maxStageSize")?;
    }
    if let Some(anchor) = &req.anchor_window_rect {
        validate_rect(anchor, "anchorWindowRect")?;
    }

    let anchor = req.anchor_window_rect.unwrap_or(req.proposed_window_rect);
    let (overhead_w, overhead_h) = overhead(req.chrome_insets, req.os_border_insets);
    let prop_stage_w = (req.proposed_window_rect.width - overhead_w).max(1.0);
    let prop_stage_h = (req.proposed_window_rect.height - overhead_h).max(1.0);
    let anchor_stage_w = (anchor.width - overhead_w).max(1.0);
    let anchor_stage_h = (anchor.height - overhead_h).max(1.0);

    let r = req.effective_ratio;
    let (raw_w, raw_h) = match req.dragged_edge {
        DraggedEdge::Left | DraggedEdge::Right => (prop_stage_w, prop_stage_w / r),
        DraggedEdge::Top | DraggedEdge::Bottom => (prop_stage_h * r, prop_stage_h),
        DraggedEdge::TopLeft
        | DraggedEdge::TopRight
        | DraggedEdge::BottomLeft
        | DraggedEdge::BottomRight
        | DraggedEdge::Auto => {
            let dw_rel = (prop_stage_w - anchor_stage_w).abs() / anchor_stage_w;
            let dh_rel = (prop_stage_h - anchor_stage_h).abs() / anchor_stage_h;
            if dh_rel > dw_rel {
                (prop_stage_h * r, prop_stage_h)
            } else {
                (prop_stage_w, prop_stage_w / r)
            }
        }
    };

    let work_left = req.work_area_rect.x;
    let work_top = req.work_area_rect.y;
    let work_right = req.work_area_rect.x + req.work_area_rect.width;
    let work_bottom = req.work_area_rect.y + req.work_area_rect.height;
    let edge_avail_win_w = match req.dragged_edge {
        DraggedEdge::Right | DraggedEdge::TopRight | DraggedEdge::BottomRight => {
            (work_right - anchor.x).clamp(0.0, req.work_area_rect.width)
        }
        DraggedEdge::Left | DraggedEdge::TopLeft | DraggedEdge::BottomLeft => {
            ((anchor.x + anchor.width) - work_left).clamp(0.0, req.work_area_rect.width)
        }
        DraggedEdge::Top | DraggedEdge::Bottom | DraggedEdge::Auto => req.work_area_rect.width,
    };
    let edge_avail_win_h = match req.dragged_edge {
        DraggedEdge::Bottom | DraggedEdge::BottomLeft | DraggedEdge::BottomRight => {
            (work_bottom - anchor.y).clamp(0.0, req.work_area_rect.height)
        }
        DraggedEdge::Top | DraggedEdge::TopLeft | DraggedEdge::TopRight => {
            ((anchor.y + anchor.height) - work_top).clamp(0.0, req.work_area_rect.height)
        }
        DraggedEdge::Left | DraggedEdge::Right | DraggedEdge::Auto => req.work_area_rect.height,
    };
    let hard_avail_w = (edge_avail_win_w - overhead_w).max(1.0);
    let hard_avail_h = (edge_avail_win_h - overhead_h).max(1.0);
    let (max_w, max_h) = match req.max_stage_size {
        Some(max_s) => (
            hard_avail_w.min(max_s.width),
            hard_avail_h.min(max_s.height),
        ),
        None => (hard_avail_w, hard_avail_h),
    };

    let (stage_size, clamped_by_min_bounds, clamped_by_screen) = clamp_stage_size(
        raw_w,
        raw_h,
        r,
        req.min_stage_size,
        max_w,
        max_h,
        max_w,
        max_h,
    );

    let win_w = stage_size.width + overhead_w;
    let win_h = stage_size.height + overhead_h;
    let x = match req.dragged_edge {
        DraggedEdge::Left | DraggedEdge::TopLeft | DraggedEdge::BottomLeft => {
            (anchor.x + anchor.width) - win_w
        }
        DraggedEdge::Right | DraggedEdge::TopRight | DraggedEdge::BottomRight => anchor.x,
        DraggedEdge::Top | DraggedEdge::Bottom | DraggedEdge::Auto => {
            anchor.x + (anchor.width - win_w) * 0.5
        }
    };
    let y = match req.dragged_edge {
        DraggedEdge::Top | DraggedEdge::TopLeft | DraggedEdge::TopRight => {
            (anchor.y + anchor.height) - win_h
        }
        DraggedEdge::Bottom | DraggedEdge::BottomLeft | DraggedEdge::BottomRight => anchor.y,
        DraggedEdge::Left | DraggedEdge::Right | DraggedEdge::Auto => {
            anchor.y + (anchor.height - win_h) * 0.5
        }
    };
    let constrained_window_rect = clamp_rect_inside(
        Rect {
            x,
            y,
            width: win_w,
            height: win_h,
        },
        req.work_area_rect,
    );

    Ok(ConstrainResizeResponse {
        constrained_window_rect,
        stage_size,
        clamped_by_min_bounds,
        clamped_by_screen,
    })
}

pub fn dispatch_raw(op: &str, raw_payload: &str) -> Result<Value, CoreError> {
    match op {
        "window.fit_video_aspect" => {
            let req: FitVideoAspectRequest = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("window.fit_video_aspect: {e}"))
            })?;
            let resp = fit_video_aspect(&req)?;
            serde_json::to_value(resp)
                .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
        }
        "window.constrain_resize" => {
            let req: ConstrainResizeRequest = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("window.constrain_resize: {e}"))
            })?;
            let resp = constrain_resize(&req)?;
            serde_json::to_value(resp)
                .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
        }
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported window op: {other}"),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn base_fit(video_dw: f64, video_dh: f64) -> FitVideoAspectRequest {
        FitVideoAspectRequest {
            video_dw,
            video_dh,
            rotation_deg: 0,
            aspect_override: None,
            crop_rect: None,
            current_window_rect: Rect {
                x: 320.0,
                y: 180.0,
                width: 1280.0,
                height: 720.0,
            },
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 0.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 0.0,
                height: 0.0,
            },
            work_area_rect: Rect {
                x: 0.0,
                y: 0.0,
                width: 1920.0,
                height: 1080.0,
            },
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            max_fill_fraction: DEFAULT_MAX_FILL_FRACTION,
            sizing_policy: SizingPolicy::PreserveArea,
            preferred_stage_area: None,
            last_fitted_ratio: None,
            epsilon: DEFAULT_EPSILON,
            force: false,
        }
    }

    fn ratio_err(stage: Size, expected: f64) -> f64 {
        ((stage.width / stage.height) - expected).abs() / expected
    }

    fn assert_inside(inner: Rect, outer: Rect) {
        assert!(inner.x >= outer.x - 1e-9, "x {} < {}", inner.x, outer.x);
        assert!(inner.y >= outer.y - 1e-9, "y {} < {}", inner.y, outer.y);
        assert!(
            inner.x + inner.width <= outer.x + outer.width + 1e-9,
            "right {} > {}",
            inner.x + inner.width,
            outer.x + outer.width
        );
        assert!(
            inner.y + inner.height <= outer.y + outer.height + 1e-9,
            "bottom {} > {}",
            inner.y + inner.height,
            outer.y + outer.height
        );
    }

    #[test]
    fn fits_16_by_9_from_square_window_preserving_area() {
        let mut req = base_fit(1920.0, 1080.0);
        req.current_window_rect = Rect {
            x: 400.0,
            y: 100.0,
            width: 800.0,
            height: 800.0,
        };
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.should_resize);
        assert_eq!(res.reason, "fitted");
        assert!(ratio_err(res.target_stage_size, 16.0 / 9.0) <= 0.002);
        let target_area = res.target_stage_size.width * res.target_stage_size.height;
        assert!((target_area - 640_000.0).abs() / 640_000.0 < 0.01);
        assert_inside(res.target_window_rect, req.work_area_rect);
    }

    #[test]
    fn fits_239_by_1_cinemascope() {
        let req = base_fit(2390.0, 1000.0);
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.should_resize);
        assert!(!res.clamped_by_screen);
        assert!(!res.clamped_by_min_bounds);
        assert!(ratio_err(res.target_stage_size, 2.39) <= 0.002);
        assert_inside(res.target_window_rect, req.work_area_rect);
    }

    #[test]
    fn fits_4_by_3_standard_ratio() {
        let req = base_fit(1440.0, 1080.0);
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.should_resize);
        assert!(ratio_err(res.target_stage_size, 4.0 / 3.0) <= 0.002);
        assert_inside(res.target_window_rect, req.work_area_rect);
    }

    #[test]
    fn fits_9_by_16_portrait_within_screen_fill_bounds() {
        let mut req = base_fit(1080.0, 1920.0);
        req.current_window_rect = Rect {
            x: 300.0,
            y: 100.0,
            width: 1200.0,
            height: 800.0,
        };
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.should_resize);
        assert!(res.clamped_by_screen);
        assert!(res.target_stage_size.height <= 1080.0 * 0.88);
        assert!(ratio_err(res.target_stage_size, 9.0 / 16.0) <= 0.002);
        assert_inside(res.target_window_rect, req.work_area_rect);
    }

    #[test]
    fn handles_extreme_1_by_4_strip_without_overflowing_work_area() {
        let mut req = base_fit(250.0, 1000.0);
        req.sizing_policy = SizingPolicy::Scale1x;
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.should_resize);
        assert!(res.clamped_by_min_bounds);
        assert!(res.clamped_by_screen);
        assert!(res.target_stage_size.width >= req.min_stage_size.width);
        assert!(res.target_stage_size.height >= req.min_stage_size.height);
        assert_inside(res.target_window_rect, req.work_area_rect);
    }

    #[test]
    fn swaps_ratio_and_native_dims_for_90_and_270_rotation() {
        for rot in [90, 270, -90, 450] {
            let mut req = base_fit(1920.0, 1080.0);
            req.rotation_deg = rot;
            req.sizing_policy = SizingPolicy::Scale1x;
            req.work_area_rect = Rect {
                x: 0.0,
                y: 0.0,
                width: 3000.0,
                height: 3000.0,
            };
            let res = fit_video_aspect(&req).unwrap();
            assert!((res.effective_ratio - 9.0 / 16.0).abs() < 1e-9);
            assert_eq!(res.target_stage_size.width, 1080.0);
            assert_eq!(res.target_stage_size.height, 1920.0);
        }
    }

    #[test]
    fn manual_aspect_override_wins_over_rotation_and_supports_formats() {
        let mut req = base_fit(1440.0, 1080.0);
        req.rotation_deg = 90;
        req.aspect_override = Some("16:9".to_string());
        req.sizing_policy = SizingPolicy::Scale1x;
        req.work_area_rect = Rect {
            x: 0.0,
            y: 0.0,
            width: 3000.0,
            height: 3000.0,
        };
        let res = fit_video_aspect(&req).unwrap();
        assert!((res.effective_ratio - 16.0 / 9.0).abs() < 1e-9);
        assert!(ratio_err(res.target_stage_size, 16.0 / 9.0) <= 0.002);

        for (spec, expected) in [
            ("2.39:1", 2.39),
            ("21:9", 21.0 / 9.0),
            ("1:1", 1.0),
            ("9:16", 9.0 / 16.0),
            ("1.85", 1.85),
        ] {
            let mut r2 = base_fit(1920.0, 1080.0);
            r2.aspect_override = Some(spec.to_string());
            let out = fit_video_aspect(&r2).unwrap();
            assert!((out.effective_ratio - expected).abs() < 1e-6);
        }
    }

    #[test]
    fn fill_mode_pauses_window_resize() {
        let mut req = base_fit(2390.0, 1000.0);
        req.aspect_override = Some("fill".to_string());
        let res = fit_video_aspect(&req).unwrap();
        assert!(!res.should_resize);
        assert_eq!(res.reason, "fill_mode");
        assert_eq!(res.target_window_rect, req.current_window_rect);
        assert!((res.effective_ratio - 2.39).abs() < 1e-9);
    }

    #[test]
    fn valid_crop_rect_overrides_base_ratio_and_small_crop_is_rejected() {
        let mut req = base_fit(1920.0, 1080.0);
        req.crop_rect = Some(Rect {
            x: 0.0,
            y: 138.0,
            width: 1920.0,
            height: 804.0,
        });
        req.sizing_policy = SizingPolicy::Scale1x;
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.clamped_by_screen);
        assert!((res.effective_ratio - (1920.0 / 804.0)).abs() < 1e-9);
        assert!(res.target_stage_size.width <= 1920.0 * 0.88);
        assert!(ratio_err(res.target_stage_size, 1920.0 / 804.0) <= 0.002);

        // Area is 30% (< 40%) so crop must be ignored.
        let mut small = base_fit(1920.0, 1080.0);
        small.crop_rect = Some(Rect {
            x: 0.0,
            y: 378.0,
            width: 1920.0,
            height: 324.0,
        });
        let res_small = fit_video_aspect(&small).unwrap();
        assert!((res_small.effective_ratio - 16.0 / 9.0).abs() < 1e-9);

        // Out-of-bounds crop is also ignored.
        let mut oob = base_fit(1920.0, 1080.0);
        oob.crop_rect = Some(Rect {
            x: 50.0,
            y: 0.0,
            width: 1920.0,
            height: 800.0,
        });
        let res_oob = fit_video_aspect(&oob).unwrap();
        assert!((res_oob.effective_ratio - 16.0 / 9.0).abs() < 1e-9);
    }

    #[test]
    fn abr_720p_to_4k_hits_epsilon_noop_unless_forced() {
        let mut req = base_fit(3840.0, 2160.0);
        req.last_fitted_ratio = Some(1280.0 / 720.0);
        req.epsilon = 0.01;
        req.force = false;
        let res = fit_video_aspect(&req).unwrap();
        assert!(!res.should_resize);
        assert_eq!(res.reason, "within_epsilon");

        req.force = true;
        let forced = fit_video_aspect(&req).unwrap();
        assert!(forced.should_resize);
        assert_eq!(forced.reason, "fitted");
    }

    #[test]
    fn accounts_for_chrome_and_windows_dwm_border_insets() {
        let mut req = base_fit(1920.0, 1080.0);
        req.chrome_insets = Insets {
            left: 248.0,
            right: 288.0,
            top: 44.0,
            bottom: 0.0,
        };
        req.os_border_insets = Size {
            width: 16.0,
            height: 10.0,
        };
        req.current_window_rect = Rect {
            x: 100.0,
            y: 100.0,
            width: 1552.0,
            height: 654.0,
        };
        req.sizing_policy = SizingPolicy::Scale1x;
        let res = fit_video_aspect(&req).unwrap();
        assert_eq!(
            res.target_window_rect.width,
            res.target_stage_size.width + 248.0 + 288.0 + 16.0
        );
        assert_eq!(
            res.target_window_rect.height,
            res.target_stage_size.height + 44.0 + 10.0
        );
        assert!(res.target_window_rect.width <= 1920.0 * 0.88 + 1e-6);
        assert_inside(res.target_window_rect, req.work_area_rect);
    }

    #[test]
    fn supports_negative_multi_monitor_work_area() {
        let mut req = base_fit(1920.0, 1080.0);
        req.work_area_rect = Rect {
            x: -1920.0,
            y: -120.0,
            width: 1920.0,
            height: 1080.0,
        };
        req.current_window_rect = Rect {
            x: -1850.0,
            y: -100.0,
            width: 900.0,
            height: 900.0,
        };
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.should_resize);
        assert_inside(res.target_window_rect, req.work_area_rect);
        assert!(res.target_window_rect.x < 0.0);
    }

    #[test]
    fn supports_scale_1x_scale_2x_max_fit_and_preferred_stage_area() {
        let mut req = base_fit(640.0, 480.0);
        req.work_area_rect = Rect {
            x: 0.0,
            y: 0.0,
            width: 2560.0,
            height: 1440.0,
        };

        req.sizing_policy = SizingPolicy::Scale1x;
        let s1 = fit_video_aspect(&req).unwrap();
        assert_eq!(s1.target_stage_size.width, 640.0);
        assert_eq!(s1.target_stage_size.height, 480.0);

        req.sizing_policy = SizingPolicy::Scale2x;
        let s2 = fit_video_aspect(&req).unwrap();
        assert_eq!(s2.target_stage_size.width, 1280.0);
        assert_eq!(s2.target_stage_size.height, 960.0);

        req.sizing_policy = SizingPolicy::MaxFit;
        let mf = fit_video_aspect(&req).unwrap();
        assert!(mf.target_stage_size.height <= 1440.0 * 0.88);
        assert!(ratio_err(mf.target_stage_size, 4.0 / 3.0) <= 0.002);

        req.sizing_policy = SizingPolicy::PreserveArea;
        req.preferred_stage_area = Some(480_000.0);
        let pa = fit_video_aspect(&req).unwrap();
        let area = pa.target_stage_size.width * pa.target_stage_size.height;
        assert!((area - 480_000.0).abs() / 480_000.0 < 0.01);
        assert!(ratio_err(pa.target_stage_size, 4.0 / 3.0) <= 0.002);
    }

    #[test]
    fn respects_max_stage_size_for_mini_player_bounds() {
        let mut req = base_fit(1920.0, 1080.0);
        req.min_stage_size = Size {
            width: 280.0,
            height: 158.0,
        };
        req.max_stage_size = Some(Size {
            width: 560.0,
            height: 360.0,
        });
        req.sizing_policy = SizingPolicy::MaxFit;
        let res = fit_video_aspect(&req).unwrap();
        assert_eq!(res.target_stage_size.width, 560.0);
        assert_eq!(res.target_stage_size.height, 315.0);
    }

    #[test]
    fn clamps_max_fill_fraction_into_open_lower_bound() {
        let mut req = base_fit(1920.0, 1080.0);
        req.max_fill_fraction = 0.0;
        req.min_stage_size = Size {
            width: 100.0,
            height: 60.0,
        };
        req.sizing_policy = SizingPolicy::MaxFit;
        let res = fit_video_aspect(&req).unwrap();
        assert!(res.target_stage_size.width >= 192.0);
        assert!(res.target_stage_size.width <= 193.0);

        req.max_fill_fraction = 2.5;
        let full = fit_video_aspect(&req).unwrap();
        assert_eq!(full.target_stage_size.width, 1920.0);
        assert_eq!(full.target_stage_size.height, 1080.0);
    }

    #[test]
    fn constrain_resize_anchors_opposite_edges_for_edges_and_corners() {
        let work = Rect {
            x: 0.0,
            y: 0.0,
            width: 1920.0,
            height: 1080.0,
        };
        let anchor = Rect {
            x: 400.0,
            y: 200.0,
            width: 800.0,
            height: 450.0,
        };

        // Dragging bottomRight keeps topLeft pinned.
        let br = constrain_resize(&ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 400.0,
                y: 200.0,
                width: 960.0,
                height: 600.0,
            },
            dragged_edge: DraggedEdge::BottomRight,
            effective_ratio: 16.0 / 9.0,
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 0.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 0.0,
                height: 0.0,
            },
            work_area_rect: work,
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            anchor_window_rect: Some(anchor),
        })
        .unwrap();
        assert_eq!(br.constrained_window_rect.x, anchor.x);
        assert_eq!(br.constrained_window_rect.y, anchor.y);
        assert!(ratio_err(br.stage_size, 16.0 / 9.0) <= 0.002);

        // Dragging topLeft keeps bottomRight pinned.
        let tl = constrain_resize(&ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 240.0,
                y: 120.0,
                width: 960.0,
                height: 530.0,
            },
            dragged_edge: DraggedEdge::TopLeft,
            effective_ratio: 16.0 / 9.0,
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 0.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 0.0,
                height: 0.0,
            },
            work_area_rect: work,
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            anchor_window_rect: Some(anchor),
        })
        .unwrap();
        assert_eq!(
            tl.constrained_window_rect.x + tl.constrained_window_rect.width,
            anchor.x + anchor.width
        );
        assert_eq!(
            tl.constrained_window_rect.y + tl.constrained_window_rect.height,
            anchor.y + anchor.height
        );

        // Dragging left edge keeps right edge and vertical center anchored.
        let left = constrain_resize(&ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 200.0,
                y: 200.0,
                width: 1000.0,
                height: 450.0,
            },
            dragged_edge: DraggedEdge::Left,
            effective_ratio: 16.0 / 9.0,
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 0.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 0.0,
                height: 0.0,
            },
            work_area_rect: work,
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            anchor_window_rect: Some(anchor),
        })
        .unwrap();
        assert_eq!(
            left.constrained_window_rect.x + left.constrained_window_rect.width,
            anchor.x + anchor.width
        );
        assert!(
            ((left.constrained_window_rect.y + left.constrained_window_rect.height * 0.5)
                - (anchor.y + anchor.height * 0.5))
                .abs()
                <= 1.0
        );

        // Dragging top edge is height-driven and keeps bottom edge pinned.
        let top = constrain_resize(&ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 400.0,
                y: 110.0,
                width: 800.0,
                height: 540.0,
            },
            dragged_edge: DraggedEdge::Top,
            effective_ratio: 16.0 / 9.0,
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 0.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 0.0,
                height: 0.0,
            },
            work_area_rect: work,
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            anchor_window_rect: Some(anchor),
        })
        .unwrap();
        assert_eq!(top.stage_size.width, 960.0);
        assert_eq!(top.stage_size.height, 540.0);
        assert_eq!(
            top.constrained_window_rect.y + top.constrained_window_rect.height,
            anchor.y + anchor.height
        );
    }

    #[test]
    fn constrain_resize_enforces_min_max_and_chrome_insets() {
        let res = constrain_resize(&ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 100.0,
                y: 100.0,
                width: 400.0,
                height: 200.0,
            },
            dragged_edge: DraggedEdge::BottomRight,
            effective_ratio: 16.0 / 9.0,
            chrome_insets: Insets {
                left: 200.0,
                right: 0.0,
                top: 40.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 10.0,
                height: 10.0,
            },
            work_area_rect: Rect {
                x: 0.0,
                y: 0.0,
                width: 1920.0,
                height: 1080.0,
            },
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: Some(Size {
                width: 1000.0,
                height: 600.0,
            }),
            anchor_window_rect: None,
        })
        .unwrap();
        assert!(res.clamped_by_min_bounds);
        assert!(res.stage_size.width >= 380.0);
        assert!(res.stage_size.height >= 240.0);
        assert_eq!(
            res.constrained_window_rect.width,
            res.stage_size.width + 210.0
        );
        assert_eq!(
            res.constrained_window_rect.height,
            res.stage_size.height + 50.0
        );
    }

    #[test]
    fn dispatch_raw_round_trips_and_rejects_invalid_payloads() {
        let fit_payload = json!({
            "videoDw": 1920.0,
            "videoDh": 1080.0,
            "currentWindowRect": { "x": 100.0, "y": 100.0, "width": 900.0, "height": 900.0 },
            "chromeInsets": { "left": 0.0, "right": 0.0, "top": 0.0, "bottom": 0.0 },
            "osBorderInsets": { "width": 0.0, "height": 0.0 },
            "workAreaRect": { "x": 0.0, "y": 0.0, "width": 1920.0, "height": 1080.0 },
            "minStageSize": { "width": 380.0, "height": 240.0 }
        })
        .to_string();
        let fit_res = dispatch_raw("window.fit_video_aspect", &fit_payload).unwrap();
        assert_eq!(fit_res["shouldResize"], true);
        assert_eq!(fit_res["reason"], "fitted");

        let bad_payloads = [
            json!({
                "videoDw": 0.0,
                "videoDh": 1080.0,
                "currentWindowRect": { "x": 0.0, "y": 0.0, "width": 800.0, "height": 600.0 },
                "chromeInsets": { "left": 0.0, "right": 0.0, "top": 0.0, "bottom": 0.0 },
                "osBorderInsets": { "width": 0.0, "height": 0.0 },
                "workAreaRect": { "x": 0.0, "y": 0.0, "width": 1920.0, "height": 1080.0 },
                "minStageSize": { "width": 380.0, "height": 240.0 }
            }),
            json!({
                "videoDw": 1920.0,
                "videoDh": 1080.0,
                "aspectOverride": "0:9",
                "currentWindowRect": { "x": 0.0, "y": 0.0, "width": 800.0, "height": 600.0 },
                "chromeInsets": { "left": 0.0, "right": 0.0, "top": 0.0, "bottom": 0.0 },
                "osBorderInsets": { "width": 0.0, "height": 0.0 },
                "workAreaRect": { "x": 0.0, "y": 0.0, "width": 1920.0, "height": 1080.0 },
                "minStageSize": { "width": 380.0, "height": 240.0 }
            }),
            json!({
                "videoDw": 1920.0,
                "videoDh": 1080.0,
                "sizingPolicy": "stretch_magic",
                "currentWindowRect": { "x": 0.0, "y": 0.0, "width": 800.0, "height": 600.0 },
                "chromeInsets": { "left": 0.0, "right": 0.0, "top": 0.0, "bottom": 0.0 },
                "osBorderInsets": { "width": 0.0, "height": 0.0 },
                "workAreaRect": { "x": 0.0, "y": 0.0, "width": 1920.0, "height": 1080.0 },
                "minStageSize": { "width": 380.0, "height": 240.0 }
            }),
            json!({
                "videoDw": 1920.0,
                "videoDh": 1080.0,
                "chromeInsets": { "left": -1.0, "right": 0.0, "top": 0.0, "bottom": 0.0 },
                "osBorderInsets": { "width": 0.0, "height": 0.0 },
                "currentWindowRect": { "x": 0.0, "y": 0.0, "width": 800.0, "height": 600.0 },
                "workAreaRect": { "x": 0.0, "y": 0.0, "width": 1920.0, "height": 1080.0 },
                "minStageSize": { "width": 380.0, "height": 240.0 }
            }),
        ];
        for bad in bad_payloads {
            assert_eq!(
                dispatch_raw("window.fit_video_aspect", &bad.to_string())
                    .unwrap_err()
                    .code,
                "invalidPayload"
            );
        }
        assert_eq!(
            dispatch_raw("window.unknown", "{}").unwrap_err().code,
            "unknownOp"
        );

        let constrain_payload = json!({
            "proposedWindowRect": { "x": 300.0, "y": 200.0, "width": 960.0, "height": 500.0 },
            "draggedEdge": "bottomLeft",
            "effectiveRatio": 16.0 / 9.0,
            "chromeInsets": { "left": 0.0, "right": 0.0, "top": 0.0, "bottom": 0.0 },
            "osBorderInsets": { "width": 0.0, "height": 0.0 },
            "workAreaRect": { "x": -1920.0, "y": 0.0, "width": 3840.0, "height": 1080.0 },
            "minStageSize": { "width": 380.0, "height": 240.0 },
            "anchorWindowRect": { "x": 400.0, "y": 200.0, "width": 800.0, "height": 450.0 }
        })
        .to_string();
        let c_res = dispatch_raw("window.constrain_resize", &constrain_payload).unwrap();
        let c_rect = &c_res["constrainedWindowRect"];
        assert_eq!(c_rect["y"].as_f64().unwrap(), 200.0);
        assert_eq!(
            c_rect["x"].as_f64().unwrap() + c_rect["width"].as_f64().unwrap(),
            1200.0
        );
    }

    #[test]
    fn scale_1x_with_explicit_override_preserves_native_resolution() {
        let mut req = base_fit(1440.0, 1080.0);
        req.aspect_override = Some("16:9".to_string());
        req.sizing_policy = SizingPolicy::Scale1x;
        req.work_area_rect = Rect {
            x: 0.0,
            y: 0.0,
            width: 2560.0,
            height: 1440.0,
        };
        let res = fit_video_aspect(&req).unwrap();
        assert_eq!(res.target_stage_size.width, 1920.0);
        assert_eq!(res.target_stage_size.height, 1080.0);
    }

    #[test]
    fn constrain_resize_bottom_right_preserves_top_left_anchor_at_taskbar() {
        let req = ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 618.0,
                y: 103.0,
                width: 664.0,
                height: 769.0,
            },
            dragged_edge: DraggedEdge::BottomRight,
            effective_ratio: 9.0 / 16.0,
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 44.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 16.0,
                height: 8.0,
            },
            work_area_rect: Rect {
                x: 0.0,
                y: 0.0,
                width: 1440.0,
                height: 852.0,
            },
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            anchor_window_rect: Some(Rect {
                x: 618.0,
                y: 103.0,
                width: 444.0,
                height: 749.0,
            }),
        };
        let res = constrain_resize(&req).unwrap();
        assert_eq!(res.constrained_window_rect.x, 618.0);
        assert_eq!(res.constrained_window_rect.y, 103.0);
        assert!(res.constrained_window_rect.y + res.constrained_window_rect.height <= 852.0);
        assert!(res.clamped_by_screen);
        let stage_ratio = res.stage_size.width / res.stage_size.height;
        assert!((stage_ratio - 9.0 / 16.0).abs() < 0.01);
    }

    #[test]
    fn constrain_resize_top_left_preserves_bottom_right_anchor_at_work_edge() {
        let req = ConstrainResizeRequest {
            proposed_window_rect: Rect {
                x: 10.0,
                y: -40.0,
                width: 900.0,
                height: 600.0,
            },
            dragged_edge: DraggedEdge::TopLeft,
            effective_ratio: 16.0 / 9.0,
            chrome_insets: Insets {
                left: 0.0,
                right: 0.0,
                top: 44.0,
                bottom: 0.0,
            },
            os_border_insets: Size {
                width: 16.0,
                height: 8.0,
            },
            work_area_rect: Rect {
                x: 0.0,
                y: 0.0,
                width: 1440.0,
                height: 852.0,
            },
            min_stage_size: Size {
                width: 380.0,
                height: 240.0,
            },
            max_stage_size: None,
            anchor_window_rect: Some(Rect {
                x: 300.0,
                y: 120.0,
                width: 640.0,
                height: 400.0,
            }),
        };
        let res = constrain_resize(&req).unwrap();
        assert_eq!(
            res.constrained_window_rect.x + res.constrained_window_rect.width,
            940.0
        );
        assert_eq!(
            res.constrained_window_rect.y + res.constrained_window_rect.height,
            520.0
        );
        assert!(res.constrained_window_rect.y >= 0.0);
        assert!(res.clamped_by_screen);
    }
}
