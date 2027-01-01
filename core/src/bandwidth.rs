use serde::Deserialize;
use serde_json::{json, Value};

use crate::CoreError;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BandwidthEstimate {
    pub estimated_bps: f64,
    pub sample_bps: f64,
    pub alpha: f64,
}

pub fn estimate_bps(
    previous_bps: f64,
    elapsed_seconds: f64,
    half_life_seconds: f64,
    sample_bytes: u64,
    sample_duration_seconds: f64,
) -> Result<BandwidthEstimate, CoreError> {
    if !previous_bps.is_finite() || previous_bps < 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            "previousBps must be finite and >= 0",
        ));
    }
    if !elapsed_seconds.is_finite() || elapsed_seconds < 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            "elapsedSeconds must be finite and >= 0",
        ));
    }
    if !half_life_seconds.is_finite() || half_life_seconds <= 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            "halfLifeSeconds must be finite and > 0",
        ));
    }
    if !sample_duration_seconds.is_finite() || sample_duration_seconds <= 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            "sampleDurationSeconds must be finite and > 0",
        ));
    }
    let sample_bps = (sample_bytes as f64) * 8.0 / sample_duration_seconds;
    if !sample_bps.is_finite() {
        return Err(CoreError::new(
            "invalidPayload",
            "sample bandwidth overflowed f64",
        ));
    }
    let (estimated_bps, alpha) = if previous_bps == 0.0 {
        (sample_bps, 1.0)
    } else {
        let decay = 0.5_f64.powf(elapsed_seconds / half_life_seconds);
        let alpha = 1.0 - decay;
        (decay * previous_bps + alpha * sample_bps, alpha)
    };
    Ok(BandwidthEstimate {
        estimated_bps,
        sample_bps,
        alpha,
    })
}

pub fn dispatch_raw(op: &str, raw_payload: &str) -> Result<Value, CoreError> {
    match op {
        "bandwidth.estimate_bps" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                previous_bps: f64,
                elapsed_seconds: f64,
                half_life_seconds: f64,
                sample_bytes: u64,
                sample_duration_seconds: f64,
            }
            let req: Req = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("bandwidth.estimate_bps: {e}"))
            })?;
            let est = estimate_bps(
                req.previous_bps,
                req.elapsed_seconds,
                req.half_life_seconds,
                req.sample_bytes,
                req.sample_duration_seconds,
            )?;
            Ok(json!({
                "estimatedBps": est.estimated_bps,
                "sampleBps": est.sample_bps,
                "alpha": est.alpha
            }))
        }
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported bandwidth op: {other}"),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn computes_ewma_with_half_life_decay() {
        let initial = estimate_bps(0.0, 1.0, 10.0, 125_000, 1.0).unwrap();
        assert_eq!(initial.sample_bps, 1_000_000.0);
        assert_eq!(initial.estimated_bps, 1_000_000.0);
        assert_eq!(initial.alpha, 1.0);

        let halved = estimate_bps(1_000_000.0, 10.0, 10.0, 375_000, 1.0).unwrap();
        assert_eq!(halved.sample_bps, 3_000_000.0);
        assert!((halved.alpha - 0.5).abs() < 1e-12);
        assert!((halved.estimated_bps - 2_000_000.0).abs() < 1e-6);

        let same = estimate_bps(1_000_000.0, 0.0, 10.0, 500_000, 1.0).unwrap();
        assert!((same.alpha - 0.0).abs() < 1e-12);
        assert!((same.estimated_bps - 1_000_000.0).abs() < 1e-6);

        assert!(estimate_bps(-1.0, 1.0, 10.0, 100, 1.0).is_err());
        assert!(estimate_bps(100.0, -1.0, 10.0, 100, 1.0).is_err());
        assert!(estimate_bps(100.0, 1.0, 0.0, 100, 1.0).is_err());
        assert!(estimate_bps(100.0, 1.0, 10.0, 100, 0.0).is_err());
        assert!(estimate_bps(f64::NAN, 1.0, 10.0, 100, 1.0).is_err());
    }
}
