package coreabi

// WindowRect mirrors Rust core window_fit::Rect.
type WindowRect struct {
	X      float64 `json:"x"`
	Y      float64 `json:"y"`
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

// WindowSize mirrors Rust core window_fit::Size.
type WindowSize struct {
	Width  float64 `json:"width"`
	Height float64 `json:"height"`
}

// WindowInsets mirrors Rust core window_fit::Insets.
type WindowInsets struct {
	Left   float64 `json:"left"`
	Right  float64 `json:"right"`
	Top    float64 `json:"top"`
	Bottom float64 `json:"bottom"`
}

// WindowSizingPolicy mirrors Rust core window_fit::SizingPolicy.
type WindowSizingPolicy string

const (
	SizingPolicyPreserveArea WindowSizingPolicy = "preserve_area"
	SizingPolicyScale1x      WindowSizingPolicy = "scale_1x"
	SizingPolicyScale2x      WindowSizingPolicy = "scale_2x"
	SizingPolicyMaxFit       WindowSizingPolicy = "max_fit"
)

// WindowDraggedEdge mirrors Rust core window_fit::DraggedEdge.
type WindowDraggedEdge string

const (
	DraggedEdgeLeft        WindowDraggedEdge = "left"
	DraggedEdgeRight       WindowDraggedEdge = "right"
	DraggedEdgeTop         WindowDraggedEdge = "top"
	DraggedEdgeBottom      WindowDraggedEdge = "bottom"
	DraggedEdgeTopLeft     WindowDraggedEdge = "topLeft"
	DraggedEdgeTopRight    WindowDraggedEdge = "topRight"
	DraggedEdgeBottomLeft  WindowDraggedEdge = "bottomLeft"
	DraggedEdgeBottomRight WindowDraggedEdge = "bottomRight"
	DraggedEdgeAuto        WindowDraggedEdge = "auto"
)

// FitVideoAspectRequest mirrors Rust core window_fit::FitVideoAspectRequest.
type FitVideoAspectRequest struct {
	VideoDW            float64            `json:"videoDw"`
	VideoDH            float64            `json:"videoDh"`
	RotationDeg        int                `json:"rotationDeg,omitempty"`
	AspectOverride     *string            `json:"aspectOverride,omitempty"`
	CropRect           *WindowRect        `json:"cropRect,omitempty"`
	CurrentWindowRect  WindowRect         `json:"currentWindowRect"`
	ChromeInsets       WindowInsets       `json:"chromeInsets"`
	OSBorderInsets     WindowSize         `json:"osBorderInsets"`
	WorkAreaRect       WindowRect         `json:"workAreaRect"`
	MinStageSize       WindowSize         `json:"minStageSize"`
	MaxStageSize       *WindowSize        `json:"maxStageSize,omitempty"`
	MaxFillFraction    float64            `json:"maxFillFraction,omitempty"`
	SizingPolicy       WindowSizingPolicy `json:"sizingPolicy,omitempty"`
	PreferredStageArea *float64           `json:"preferredStageArea,omitempty"`
	LastFittedRatio    *float64           `json:"lastFittedRatio,omitempty"`
	Epsilon            float64            `json:"epsilon,omitempty"`
	Force              bool               `json:"force,omitempty"`
}

// FitVideoAspectResponse mirrors Rust core window_fit::FitVideoAspectResponse.
type FitVideoAspectResponse struct {
	ShouldResize       bool       `json:"shouldResize"`
	Reason             string     `json:"reason"`
	EffectiveRatio     float64    `json:"effectiveRatio"`
	TargetStageSize    WindowSize `json:"targetStageSize"`
	TargetWindowRect   WindowRect `json:"targetWindowRect"`
	ClampedByMinBounds bool       `json:"clampedByMinBounds"`
	ClampedByScreen    bool       `json:"clampedByScreen"`
}

// ConstrainResizeRequest mirrors Rust core window_fit::ConstrainResizeRequest.
type ConstrainResizeRequest struct {
	ProposedWindowRect WindowRect        `json:"proposedWindowRect"`
	DraggedEdge        WindowDraggedEdge `json:"draggedEdge,omitempty"`
	EffectiveRatio     float64           `json:"effectiveRatio"`
	ChromeInsets       WindowInsets      `json:"chromeInsets"`
	OSBorderInsets     WindowSize        `json:"osBorderInsets"`
	WorkAreaRect       WindowRect        `json:"workAreaRect"`
	MinStageSize       WindowSize        `json:"minStageSize"`
	MaxStageSize       *WindowSize       `json:"maxStageSize,omitempty"`
	AnchorWindowRect   *WindowRect       `json:"anchorWindowRect,omitempty"`
}

// ConstrainResizeResponse mirrors Rust core window_fit::ConstrainResizeResponse.
type ConstrainResizeResponse struct {
	ConstrainedWindowRect WindowRect `json:"constrainedWindowRect"`
	StageSize             WindowSize `json:"stageSize"`
	ClampedByMinBounds    bool       `json:"clampedByMinBounds"`
	ClampedByScreen       bool       `json:"clampedByScreen"`
}

// FitVideoAspect delegates aspect-preserving window sizing to Rust op window.fit_video_aspect.
func (k *Kernel) FitVideoAspect(req FitVideoAspectRequest) (FitVideoAspectResponse, error) {
	var resp FitVideoAspectResponse
	err := k.Dispatch("window.fit_video_aspect", req, &resp)
	return resp, err
}

// ConstrainResize delegates aspect-locked resize clamping to Rust op window.constrain_resize.
func (k *Kernel) ConstrainResize(req ConstrainResizeRequest) (ConstrainResizeResponse, error) {
	var resp ConstrainResizeResponse
	err := k.Dispatch("window.constrain_resize", req, &resp)
	return resp, err
}
