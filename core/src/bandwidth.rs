use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::CoreError;

pub const DEFAULT_MAX_SAMPLES: usize = 32;
pub const MIN_MAX_SAMPLES: usize = 1;
pub const MAX_MAX_SAMPLES: usize = 256;
pub const DEFAULT_HALF_LIFE_SECONDS: f64 = 10.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BandwidthEstimate {
    pub estimated_bps: f64,
    pub sample_bps: f64,
    pub alpha: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BandwidthSample {
    pub bytes: u64,
    pub duration_seconds: f64,
    pub timestamp_epoch_seconds: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordSampleResult {
    pub samples: Vec<BandwidthSample>,
    pub sample_bps: f64,
    pub ewma_bps: f64,
    pub sample_count: usize,
}

fn default_max_samples() -> usize {
    DEFAULT_MAX_SAMPLES
}

fn default_half_life_seconds() -> f64 {
    DEFAULT_HALF_LIFE_SECONDS
}

fn validate_sample(sample: &BandwidthSample, label: &str) -> Result<(), CoreError> {
    if !sample.duration_seconds.is_finite() || sample.duration_seconds <= 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            format!("{label}.durationSeconds must be finite and > 0"),
        ));
    }
    if !sample.timestamp_epoch_seconds.is_finite() || sample.timestamp_epoch_seconds < 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            format!("{label}.timestampEpochSeconds must be finite and >= 0"),
        ));
    }
    let sample_bps = (sample.bytes as f64) * 8.0 / sample.duration_seconds;
    if !sample_bps.is_finite() {
        return Err(CoreError::new(
            "invalidPayload",
            format!("{label} bandwidth overflowed f64"),
        ));
    }
    Ok(())
}

pub fn record_sample(
    mut samples: Vec<BandwidthSample>,
    new_sample: BandwidthSample,
    max_samples: usize,
    half_life_seconds: f64,
) -> Result<RecordSampleResult, CoreError> {
    if !half_life_seconds.is_finite() || half_life_seconds <= 0.0 {
        return Err(CoreError::new(
            "invalidPayload",
            "halfLifeSeconds must be finite and > 0",
        ));
    }
    for (idx, sample) in samples.iter().enumerate() {
        validate_sample(sample, &format!("samples[{idx}]"))?;
    }
    validate_sample(&new_sample, "newSample")?;

    samples.push(new_sample);
    let cap = max_samples.clamp(MIN_MAX_SAMPLES, MAX_MAX_SAMPLES);
    if samples.len() > cap {
        let excess = samples.len() - cap;
        samples.drain(0..excess);
    }

    let mut ewma_bps = 0.0;
    let mut sample_bps = 0.0;
    let mut prev_timestamp: Option<f64> = None;
    for sample in &samples {
        let elapsed = prev_timestamp
            .map(|prev| (sample.timestamp_epoch_seconds - prev).max(0.0))
            .unwrap_or(0.0);
        let est = estimate_bps(
            ewma_bps,
            elapsed,
            half_life_seconds,
            sample.bytes,
            sample.duration_seconds,
        )?;
        ewma_bps = est.estimated_bps;
        sample_bps = est.sample_bps;
        prev_timestamp = Some(sample.timestamp_epoch_seconds);
    }

    let sample_count = samples.len();
    Ok(RecordSampleResult {
        samples,
        sample_bps,
        ewma_bps,
        sample_count,
    })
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
        "bandwidth.record_sample" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                #[serde(default)]
                samples: Vec<BandwidthSample>,
                new_sample: BandwidthSample,
                #[serde(default = "default_max_samples")]
                max_samples: usize,
                #[serde(default = "default_half_life_seconds")]
                half_life_seconds: f64,
            }
            let req: Req = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("bandwidth.record_sample: {e}"))
            })?;
            let result = record_sample(
                req.samples,
                req.new_sample,
                req.max_samples,
                req.half_life_seconds,
            )?;
            serde_json::to_value(result)
                .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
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

    fn sample(bytes: u64, duration_seconds: f64, timestamp_epoch_seconds: f64) -> BandwidthSample {
        BandwidthSample {
            bytes,
            duration_seconds,
            timestamp_epoch_seconds,
        }
    }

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

    #[test]
    fn record_sample_handles_empty_history_and_defaults() {
        let payload = json!({
            "newSample": {
                "bytes": 125_000,
                "durationSeconds": 1.0,
                "timestampEpochSeconds": 1000.0
            }
        })
        .to_string();

        let res = dispatch_raw("bandwidth.record_sample", &payload).unwrap();
        assert_eq!(res["sampleCount"], 1);
        assert_eq!(res["sampleBps"], 1_000_000.0);
        assert_eq!(res["ewmaBps"], 1_000_000.0);
        assert_eq!(res["samples"].as_array().unwrap().len(), 1);
        assert_eq!(res["samples"][0]["bytes"], 125_000);
        assert_eq!(res["samples"][0]["durationSeconds"], 1.0);
        assert_eq!(res["samples"][0]["timestampEpochSeconds"], 1000.0);
    }

    #[test]
    fn record_sample_matches_half_life_example_via_dispatch() {
        let payload = json!({
            "samples": [
                { "bytes": 100_000, "durationSeconds": 1.0, "timestampEpochSeconds": 1000.0 }
            ],
            "newSample": { "bytes": 375_000, "durationSeconds": 1.0, "timestampEpochSeconds": 1010.0 },
            "maxSamples": 32,
            "halfLifeSeconds": 10.0
        })
        .to_string();

        let res = dispatch_raw("bandwidth.record_sample", &payload).unwrap();
        assert_eq!(res["sampleCount"], 2);
        assert_eq!(res["sampleBps"], 3_000_000.0);
        assert!((res["ewmaBps"].as_f64().unwrap() - 1_900_000.0).abs() < 1e-6);
        assert_eq!(res["samples"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn record_sample_enforces_rolling_cap_and_clamps_bounds() {
        let history = vec![
            sample(100_000, 1.0, 100.0),
            sample(200_000, 1.0, 110.0),
            sample(300_000, 1.0, 120.0),
        ];
        let trimmed = record_sample(history.clone(), sample(400_000, 1.0, 130.0), 2, 10.0).unwrap();
        assert_eq!(trimmed.sample_count, 2);
        assert_eq!(
            trimmed.samples,
            vec![sample(300_000, 1.0, 120.0), sample(400_000, 1.0, 130.0)]
        );
        assert_eq!(trimmed.sample_bps, 3_200_000.0);
        // Fold over [2_400_000, 3_200_000] with elapsed = 10s, halfLife = 10s -> 2_800_000
        assert!((trimmed.ewma_bps - 2_800_000.0).abs() < 1e-6);

        // maxSamples = 0 clamps to 1
        let clamped_low = record_sample(history, sample(500_000, 2.0, 140.0), 0, 10.0).unwrap();
        assert_eq!(clamped_low.sample_count, 1);
        assert_eq!(clamped_low.samples, vec![sample(500_000, 2.0, 140.0)]);
        assert_eq!(clamped_low.sample_bps, 2_000_000.0);
        assert_eq!(clamped_low.ewma_bps, 2_000_000.0);

        // maxSamples > 256 clamps to 256
        let large_history: Vec<BandwidthSample> = (0..260)
            .map(|i| sample(100_000 + i * 100, 1.0, 1000.0 + i as f64))
            .collect();
        let newest = sample(500_000, 1.0, 1260.0);
        let clamped_high = record_sample(large_history.clone(), newest, 500, 10.0).unwrap();
        assert_eq!(clamped_high.sample_count, MAX_MAX_SAMPLES);
        assert_eq!(clamped_high.samples.len(), MAX_MAX_SAMPLES);
        assert_eq!(clamped_high.samples[0], large_history[5]);
        assert_eq!(*clamped_high.samples.last().unwrap(), newest);
    }

    #[test]
    fn record_sample_clamps_timestamp_regression_to_zero_elapsed() {
        let history = vec![sample(125_000, 1.0, 1000.0)];
        let regressed = sample(500_000, 1.0, 990.0);
        let res = record_sample(history, regressed, 32, 10.0).unwrap();
        assert_eq!(res.sample_count, 2);
        assert_eq!(res.sample_bps, 4_000_000.0);
        // elapsed clamped to 0.0 => decay = 1.0, alpha = 0.0 => ewma stays at 1_000_000.0
        assert!((res.ewma_bps - 1_000_000.0).abs() < 1e-6);

        let equal_ts = record_sample(
            vec![sample(125_000, 1.0, 1000.0)],
            sample(500_000, 1.0, 1000.0),
            32,
            10.0,
        )
        .unwrap();
        assert!((equal_ts.ewma_bps - 1_000_000.0).abs() < 1e-6);

        // Following sample after regression matches sequential fold with (ts[i] - ts[i-1]).max(0.0)
        let after = record_sample(res.samples, sample(375_000, 1.0, 1000.0), 32, 10.0).unwrap();
        assert!((after.ewma_bps - 2_000_000.0).abs() < 1e-6);
    }

    #[test]
    fn record_sample_matches_sequential_estimate_bps_fold() {
        let half_life = 7.5;
        let all = vec![
            sample(0, 1.0, 50.0),
            sample(125_000, 0.5, 52.0),
            sample(250_000, 2.0, 55.25),
            sample(600_000, 1.5, 54.0),
            sample(900_000, 3.0, 70.75),
        ];

        let res = record_sample(all[..4].to_vec(), all[4], 32, half_life).unwrap();
        let mut expected_ewma = 0.0;
        let mut expected_sample_bps = 0.0;
        let mut prev_ts: Option<f64> = None;
        for s in &all {
            let elapsed = prev_ts
                .map(|t| (s.timestamp_epoch_seconds - t).max(0.0))
                .unwrap_or(0.0);
            let est = estimate_bps(
                expected_ewma,
                elapsed,
                half_life,
                s.bytes,
                s.duration_seconds,
            )
            .unwrap();
            expected_ewma = est.estimated_bps;
            expected_sample_bps = est.sample_bps;
            prev_ts = Some(s.timestamp_epoch_seconds);
        }

        assert_eq!(res.sample_count, all.len());
        assert_eq!(res.sample_bps.to_bits(), expected_sample_bps.to_bits());
        assert_eq!(res.ewma_bps.to_bits(), expected_ewma.to_bits());
    }

    #[test]
    fn record_sample_rejects_invalid_inputs() {
        let valid = sample(100_000, 1.0, 100.0);

        // Invalid halfLifeSeconds
        for bad_hl in [0.0, -5.0, f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            assert_eq!(
                record_sample(vec![], valid, 32, bad_hl).unwrap_err().code,
                "invalidPayload"
            );
        }

        // Invalid newSample durationSeconds / timestampEpochSeconds / overflow
        for bad in [
            sample(100, 0.0, 10.0),
            sample(100, -1.0, 10.0),
            sample(100, f64::NAN, 10.0),
            sample(100, f64::INFINITY, 10.0),
            sample(100, 1.0, -0.001),
            sample(100, 1.0, f64::NAN),
            sample(100, 1.0, f64::INFINITY),
            sample(u64::MAX, 1e-308, 10.0),
        ] {
            assert_eq!(
                record_sample(vec![], bad, 32, 10.0).unwrap_err().code,
                "invalidPayload"
            );
            // Also rejected in historical samples even when evicted by maxSamples = 1
            assert_eq!(
                record_sample(vec![bad], valid, 1, 10.0).unwrap_err().code,
                "invalidPayload"
            );
        }

        // Invalid JSON shapes (negative bytes, negative maxSamples, missing newSample, bad halfLife)
        for bad_json in [
            json!({ "newSample": { "bytes": -1, "durationSeconds": 1.0, "timestampEpochSeconds": 1.0 } }),
            json!({ "newSample": { "bytes": 10, "durationSeconds": 0.0, "timestampEpochSeconds": 1.0 } }),
            json!({ "newSample": { "bytes": 10, "durationSeconds": 1.0, "timestampEpochSeconds": -1.0 } }),
            json!({ "newSample": { "bytes": 10, "durationSeconds": 1.0, "timestampEpochSeconds": 1.0 }, "maxSamples": -1 }),
            json!({ "newSample": { "bytes": 10, "durationSeconds": 1.0, "timestampEpochSeconds": 1.0 }, "halfLifeSeconds": 0.0 }),
            json!({ "samples": [] }),
        ] {
            assert_eq!(
                dispatch_raw("bandwidth.record_sample", &bad_json.to_string())
                    .unwrap_err()
                    .code,
                "invalidPayload"
            );
        }
    }
}
