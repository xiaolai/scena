import AppKit
import ScenaDesignSystem
import SwiftUI

public struct TimelineCurveOverlayView: View {
    let overlay: ExternalTimelineOverlay
    let accessibilityTitle: String
    let onSeekFraction: (Double) -> Void

    @State private var renderedWidth: CGFloat = 0

    public init(
        overlay: ExternalTimelineOverlay,
        accessibilityTitle: String = "Timeline",
        onSeekFraction: @escaping (Double) -> Void
    ) {
        self.overlay = overlay
        self.accessibilityTitle = accessibilityTitle
        self.onSeekFraction = onSeekFraction
    }

    public var body: some View {
        Canvas { context, size in
            let pts = overlay.points
            guard pts.count >= 2, size.width > 0, size.height > 0 else { return }

            let dotRadius = ScenaTokens.Space.curveMarkerDot * 0.5
            let padX = dotRadius
            let padTop = dotRadius + ScenaTokens.Space.strokeCurve
            let padBottom = ScenaTokens.Space.strokeCurve
            let usableWidth = max(1, size.width - padX * 2)
            let usableHeight = max(1, size.height - padTop - padBottom)
            let baselineY = size.height - padBottom

            let denom = CGFloat(pts.count - 1)
            let curvePoints: [CGPoint] = pts.enumerated().map { idx, value in
                let x = padX + (CGFloat(idx) / denom) * usableWidth
                let y = baselineY - CGFloat(max(0, min(1, value))) * usableHeight
                return CGPoint(x: x, y: y)
            }

            var fillPath = Path()
            fillPath.move(to: CGPoint(x: curvePoints[0].x, y: baselineY))
            fillPath.addLine(to: curvePoints[0])
            for idx in 1..<curvePoints.count {
                let prev = curvePoints[idx - 1]
                let cur = curvePoints[idx]
                let midX = (prev.x + cur.x) * 0.5
                fillPath.addCurve(
                    to: cur,
                    control1: CGPoint(x: midX, y: prev.y),
                    control2: CGPoint(x: midX, y: cur.y)
                )
            }
            fillPath.addLine(to: CGPoint(x: curvePoints[curvePoints.count - 1].x, y: baselineY))
            fillPath.closeSubpath()

            context.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [
                        ScenaTokens.Palette.curveAccent.opacity(ScenaTokens.Opacity.curveFill),
                        ScenaTokens.Palette.curveAccent.opacity(0)
                    ]),
                    startPoint: CGPoint(x: 0, y: padTop),
                    endPoint: CGPoint(x: 0, y: baselineY)
                )
            )

            var strokePath = Path()
            strokePath.move(to: curvePoints[0])
            for idx in 1..<curvePoints.count {
                let prev = curvePoints[idx - 1]
                let cur = curvePoints[idx]
                let midX = (prev.x + cur.x) * 0.5
                strokePath.addCurve(
                    to: cur,
                    control1: CGPoint(x: midX, y: prev.y),
                    control2: CGPoint(x: midX, y: cur.y)
                )
            }
            context.stroke(
                strokePath,
                with: .color(ScenaTokens.Palette.curveAccent.opacity(ScenaTokens.Opacity.curveStroke)),
                lineWidth: ScenaTokens.Space.strokeCurve
            )

            for marker in overlay.markers ?? [] {
                let nx = max(0, min(1, marker.normalizedX))
                let sampledYValue = Self.interpolate(at: nx, points: pts)
                let px = padX + CGFloat(nx) * usableWidth
                let py = baselineY - CGFloat(sampledYValue) * usableHeight
                let dotRect = CGRect(
                    x: px - dotRadius,
                    y: py - dotRadius,
                    width: ScenaTokens.Space.curveMarkerDot,
                    height: ScenaTokens.Space.curveMarkerDot
                )
                context.fill(Path(ellipseIn: dotRect), with: .color(ScenaTokens.Palette.curveAccent))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: ScenaTokens.Space.timelineCurveHeight)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            renderedWidth = newWidth
        }
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture()
                .onEnded { value in
                    guard renderedWidth > 0 else { return }
                    let fraction = max(0, min(1, Double(value.location.x / renderedWidth)))
                    onSeekFraction(fraction)
                }
        )
        .accessibilityLabel("\(accessibilityTitle) curve, \(overlay.markers?.count ?? 0) markers")
    }

    private static func interpolate(at fraction: Double, points: [Double]) -> Double {
        guard !points.isEmpty else { return 0 }
        guard points.count >= 2 else { return max(0, min(1, points[0])) }
        let scaled = max(0, min(1, fraction)) * Double(points.count - 1)
        let low = Int(floor(scaled))
        let high = min(points.count - 1, low + 1)
        let t = scaled - Double(low)
        let v = points[low] * (1 - t) + points[high] * t
        return max(0, min(1, v))
    }
}

public struct ExternalInspectorPaneView: View {
    let manifest: PluginManifest
    let state: ExternalPluginState
    let onSeekTime: (Double) -> Void
    let onSeekFraction: (Double) -> Void

    public init(
        manifest: PluginManifest,
        state: ExternalPluginState,
        onSeekTime: @escaping (Double) -> Void,
        onSeekFraction: @escaping (Double) -> Void
    ) {
        self.manifest = manifest
        self.state = state
        self.onSeekTime = onSeekTime
        self.onSeekFraction = onSeekFraction
    }

    public var body: some View {
        ZStack(alignment: .top) {
            ScenaTokens.Palette.controlBackground

            Group {
                if state.isInspecting && state.inspector == nil && state.overlay == nil {
                    VStack(spacing: ScenaTokens.Space.sm) {
                        ProgressView()
                        Text(ScenaLocalized.inspectorInspecting)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage = state.errorMessage {
                    ContentUnavailableView {
                        Label(manifest.name, systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    }
                } else if let inspector = state.inspector, (inspector.hasDisplayableContent || state.overlay != nil) {
                    if let sections = inspector.sections?.filter(\.hasContent), !sections.isEmpty {
                        let hasIntensitySection = sections.contains { $0.kind == "intensityList" }
                        List {
                            if !hasIntensitySection,
                               let overlay = state.overlay,
                               overlay.kind == "timelineCurve",
                               overlay.points.count >= 2 {
                                Section(ScenaLocalized.pluginInspectorTimelineCurve) {
                                    curvePreviewBlock(overlay: overlay, title: inspector.title, caption: inspector.caption, systemImage: inspector.systemImage)
                                }
                            }

                            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                                inspectorSectionView(section, inspector: inspector)
                            }
                        }
                        .listStyle(.inset)
                        .scrollContentBackground(.hidden)
                    } else {
                        legacyInspectorContent(inspector)
                    }
                } else {
                    ContentUnavailableView {
                        Label(ScenaLocalized.inspectorNoPluginData, systemImage: manifest.capabilities.first?.systemImage ?? "puzzlepiece.extension")
                    } description: {
                        Text(ScenaLocalized.inspectorNoPluginDataDetail)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private func inspectorSectionView(
        _ section: ExternalInspectorSection,
        inspector: ExternalInspectorPayload
    ) -> some View {
        switch section.kind {
        case "metadata":
            if let rows = section.rows, !rows.isEmpty {
                Section {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        metadataRow(row)
                    }
                } header: {
                    Text(section.title)
                } footer: {
                    if let caption = section.caption, !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case "timelineList":
            if let items = section.items, !items.isEmpty {
                Section {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        timelineRow(item)
                    }
                } header: {
                    Text(section.title)
                } footer: {
                    if let caption = section.caption, !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case "intensityList":
            if let items = section.items, !items.isEmpty {
                Section {
                    if let overlay = state.overlay, overlay.kind == "timelineCurve", overlay.points.count >= 2 {
                        curvePreviewBlock(
                            overlay: overlay,
                            title: section.title,
                            caption: section.caption ?? inspector.caption,
                            systemImage: inspector.systemImage
                        )
                    }
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        intensityRow(item)
                    }
                } header: {
                    Text(section.title)
                }
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func curvePreviewBlock(
        overlay: ExternalTimelineOverlay,
        title: String,
        caption: String?,
        systemImage: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
            TimelineCurveOverlayView(
                overlay: overlay,
                accessibilityTitle: title,
                onSeekFraction: onSeekFraction
            )
            .padding(.vertical, ScenaTokens.Space.xs)
            if let caption, !caption.isEmpty {
                Label(caption, systemImage: systemImage ?? "waveform.path.ecg")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, ScenaTokens.Space.xs)
    }

    @ViewBuilder
    private func legacyInspectorContent(_ inspector: ExternalInspectorPayload) -> some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
            if let overlay = state.overlay, overlay.kind == "timelineCurve", overlay.points.count >= 2 {
                VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                    Text(ScenaLocalized.pluginInspectorTimelineCurve)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                    TimelineCurveOverlayView(
                        overlay: overlay,
                        accessibilityTitle: inspector.title,
                        onSeekFraction: onSeekFraction
                    )
                    .padding(.vertical, ScenaTokens.Space.xs)
                    if let caption = inspector.caption, !caption.isEmpty {
                        Label(caption, systemImage: inspector.systemImage ?? "waveform.path.ecg")
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, ScenaTokens.Space.base)
                .padding(.top, ScenaTokens.Space.md)
            }

            if let items = inspector.items, !items.isEmpty {
                List {
                    Section {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            intensityRow(item)
                        }
                    } header: {
                        Text(inspector.title)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            } else {
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func metadataRow(_ row: ExternalMetadataRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ScenaTokens.Space.sm) {
            Text(row.label)
                .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: ScenaTokens.Space.metadataLabelWidth, alignment: .leading)
                .lineLimit(1)

            Text(row.value)
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let rawURL = row.openURL, let validURL = ExternalStdioPlugin.validatedHTTPURL(rawURL) {
                Button {
                    NSWorkspace.shared.open(validURL)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(validURL.absoluteString)
                .accessibilityLabel("Open \(row.label)")
            }
        }
        .padding(.vertical, ScenaTokens.Space.badgePadV)
    }

    @ViewBuilder
    private func timelineRow(_ item: ExternalInspectorItem) -> some View {
        let primaryText = item.title ?? item.detail ?? ""
        let content = HStack(spacing: ScenaTokens.Space.sm) {
            Text(item.label)
                .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.accentColor)
                .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .leading)

            Text(primaryText)
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if item.seekTo != nil {
                Image(systemName: "arrow.up.right.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, ScenaTokens.Space.rowPadV)
        .contentShape(Rectangle())

        if let seekTo = item.seekTo {
            Button {
                onSeekTime(seekTo)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(item.label), \(primaryText)")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(item.label), \(primaryText)")
        }
    }

    @ViewBuilder
    private func intensityRow(_ item: ExternalInspectorItem) -> some View {
        let detailText = item.detail ?? item.title ?? ""
        let content = HStack(spacing: ScenaTokens.Space.sm) {
            Text(item.label)
                .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold).monospacedDigit())
                .foregroundStyle(ScenaTokens.Palette.curveAccent)
                .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .leading)

            if let intensity = item.intensity {
                let clamped = max(0, min(1, intensity))
                let barWidth = max(ScenaTokens.Space.xs, ScenaTokens.Space.intensityBarMaxWidth * clamped)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(ScenaTokens.Opacity.subtleFill))
                    Capsule()
                        .fill(ScenaTokens.Palette.curveAccent)
                        .frame(width: barWidth)
                }
                .frame(width: ScenaTokens.Space.intensityBarMaxWidth, height: ScenaTokens.Space.intensityBarHeight)
            }

            Spacer()

            if !detailText.isEmpty {
                Text(detailText)
                    .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if item.seekTo != nil {
                Image(systemName: "arrow.up.right.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, ScenaTokens.Space.rowPadV)
        .contentShape(Rectangle())

        if let seekTo = item.seekTo {
            Button {
                onSeekTime(seekTo)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(item.label), \(detailText)")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(item.label), \(detailText)")
        }
    }
}
