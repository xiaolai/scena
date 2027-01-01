package coreabi

// ReleaseURLValidationResult mirrors update.validate_release_url response.
type ReleaseURLValidationResult struct {
	Valid         bool   `json:"valid"`
	NormalizedURL string `json:"normalizedUrl,omitempty"`
	Reason        string `json:"reason,omitempty"`
}

// BandwidthEstimateRequest mirrors bandwidth.estimate_bps request.
type BandwidthEstimateRequest struct {
	PreviousBps           float64 `json:"previousBps"`
	ElapsedSeconds        float64 `json:"elapsedSeconds"`
	HalfLifeSeconds       float64 `json:"halfLifeSeconds"`
	SampleBytes           uint64  `json:"sampleBytes"`
	SampleDurationSeconds float64 `json:"sampleDurationSeconds"`
}

// BandwidthEstimateResult mirrors bandwidth.estimate_bps response.
type BandwidthEstimateResult struct {
	EstimatedBps float64 `json:"estimatedBps"`
	SampleBps    float64 `json:"sampleBps"`
	Alpha        float64 `json:"alpha"`
}

// BandwidthSample mirrors a single sample passed to bandwidth.record_sample.
type BandwidthSample struct {
	Bytes                 uint64  `json:"bytes"`
	DurationSeconds       float64 `json:"durationSeconds"`
	TimestampEpochSeconds float64 `json:"timestampEpochSeconds"`
}

// BandwidthRecordSampleRequest mirrors bandwidth.record_sample request.
type BandwidthRecordSampleRequest struct {
	Samples         []BandwidthSample `json:"samples"`
	NewSample       BandwidthSample   `json:"newSample"`
	MaxSamples      int               `json:"maxSamples,omitempty"`
	HalfLifeSeconds float64           `json:"halfLifeSeconds,omitempty"`
}

// BandwidthRecordSampleResult mirrors bandwidth.record_sample response.
type BandwidthRecordSampleResult struct {
	Samples     []BandwidthSample `json:"samples"`
	SampleBps   float64           `json:"sampleBps"`
	EWMABps     float64           `json:"ewmaBps"`
	SampleCount int               `json:"sampleCount"`
}

// CompareSemver delegates SemVer 2.0.0 comparison to Rust op update.compare_semver.
func (k *Kernel) CompareSemver(lhs, rhs string) (int, error) {
	var resp struct {
		Order int `json:"order"`
	}
	err := k.Dispatch("update.compare_semver", map[string]string{
		"lhs": lhs,
		"rhs": rhs,
	}, &resp)
	return resp.Order, err
}

// ValidateReleaseURL delegates GitHub Releases URL validation to Rust op update.validate_release_url.
func (k *Kernel) ValidateReleaseURL(rawURL string) (ReleaseURLValidationResult, error) {
	var resp ReleaseURLValidationResult
	err := k.Dispatch("update.validate_release_url", map[string]string{
		"url": rawURL,
	}, &resp)
	return resp, err
}

// EstimateBandwidthBps delegates half-life EWMA bandwidth estimation to Rust op bandwidth.estimate_bps.
func (k *Kernel) EstimateBandwidthBps(req BandwidthEstimateRequest) (BandwidthEstimateResult, error) {
	var resp BandwidthEstimateResult
	err := k.Dispatch("bandwidth.estimate_bps", req, &resp)
	return resp, err
}

// RecordBandwidthSample delegates bounded-window bandwidth sample recording to Rust op bandwidth.record_sample.
func (k *Kernel) RecordBandwidthSample(req BandwidthRecordSampleRequest) (BandwidthRecordSampleResult, error) {
	if req.Samples == nil {
		// Rust serde #[serde(default)] rejects JSON null for Vec<BandwidthSample>.
		req.Samples = []BandwidthSample{}
	}
	var resp BandwidthRecordSampleResult
	err := k.Dispatch("bandwidth.record_sample", req, &resp)
	return resp, err
}
