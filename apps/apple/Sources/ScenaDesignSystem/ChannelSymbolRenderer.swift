import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI

public enum ChannelSVGLineCap: String, Sendable, Equatable {
    case butt
    case round
    case square

    var cgValue: CGLineCap {
        switch self {
        case .butt: return .butt
        case .round: return .round
        case .square: return .square
        }
    }
}

public enum ChannelSVGLineJoin: String, Sendable, Equatable {
    case miter
    case round
    case bevel

    var cgValue: CGLineJoin {
        switch self {
        case .miter: return .miter
        case .round: return .round
        case .bevel: return .bevel
        }
    }
}

public enum ChannelSVGSegment: Sendable, Equatable {
    case move(CGPoint)
    case line(CGPoint)
    case quadCurve(to: CGPoint, control: CGPoint)
    case cubicCurve(to: CGPoint, control1: CGPoint, control2: CGPoint)
    case close
}

public struct ChannelSVGAffine: Sendable, Equatable {
    public var a: CGFloat
    public var b: CGFloat
    public var c: CGFloat
    public var d: CGFloat
    public var tx: CGFloat
    public var ty: CGFloat

    public static let identity = ChannelSVGAffine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)

    public init(a: CGFloat, b: CGFloat, c: CGFloat, d: CGFloat, tx: CGFloat, ty: CGFloat) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.tx = tx
        self.ty = ty
    }

    public var cgTransform: CGAffineTransform {
        CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
    }

    public func concatenating(_ next: ChannelSVGAffine) -> ChannelSVGAffine {
        // SVG applies right-hand transform first: self * next
        let result = next.cgTransform.concatenating(cgTransform)
        return ChannelSVGAffine(a: result.a, b: result.b, c: result.c, d: result.d, tx: result.tx, ty: result.ty)
    }

    public var averageScale: CGFloat {
        let sx = hypot(a, b)
        let sy = hypot(c, d)
        return max(0.001, (sx + sy) * 0.5)
    }
}

public struct ChannelSVGPrimitive: Sendable, Equatable, Identifiable {
    public let id: Int
    public let segments: [ChannelSVGSegment]
    public let fillEnabled: Bool
    public let evenOddFill: Bool
    public let strokeEnabled: Bool
    public let lineWidth: CGFloat
    public let lineCap: ChannelSVGLineCap
    public let lineJoin: ChannelSVGLineJoin
    public let transform: ChannelSVGAffine

    public init(
        id: Int,
        segments: [ChannelSVGSegment],
        fillEnabled: Bool,
        evenOddFill: Bool = false,
        strokeEnabled: Bool,
        lineWidth: CGFloat = 1.7,
        lineCap: ChannelSVGLineCap = .round,
        lineJoin: ChannelSVGLineJoin = .round,
        transform: ChannelSVGAffine = .identity
    ) {
        self.id = id
        self.segments = segments
        self.fillEnabled = fillEnabled
        self.evenOddFill = evenOddFill
        self.strokeEnabled = strokeEnabled
        self.lineWidth = lineWidth
        self.lineCap = lineCap
        self.lineJoin = lineJoin
        self.transform = transform
    }

    public func makePath(in rect: CGRect, viewBox: CGRect) -> Path {
        guard viewBox.width > 0, viewBox.height > 0, rect.width > 0, rect.height > 0 else {
            return Path()
        }
        var path = Path()
        for segment in segments {
            switch segment {
            case .move(let pt):
                path.move(to: pt)
            case .line(let pt):
                path.addLine(to: pt)
            case .quadCurve(let to, let control):
                path.addQuadCurve(to: to, control: control)
            case .cubicCurve(let to, let control1, let control2):
                path.addCurve(to: to, control1: control1, control2: control2)
            case .close:
                path.closeSubpath()
            }
        }

        let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
        let scaledW = viewBox.width * scale
        let scaledH = viewBox.height * scale
        let offsetX = rect.minX + (rect.width - scaledW) * 0.5
        let offsetY = rect.minY + (rect.height - scaledH) * 0.5

        let fitTransform = CGAffineTransform(translationX: -viewBox.minX, y: -viewBox.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))

        let combined = transform.cgTransform.concatenating(fitTransform)
        return path.applying(combined)
    }

    public func effectiveLineWidth(in rect: CGRect, viewBox: CGRect) -> CGFloat {
        guard viewBox.width > 0, viewBox.height > 0 else { return lineWidth }
        let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
        return lineWidth * transform.averageScale * scale
    }
}

public struct ChannelSVGDocument: Sendable, Equatable {
    public let viewBox: CGRect
    public let primitives: [ChannelSVGPrimitive]

    public init(viewBox: CGRect, primitives: [ChannelSVGPrimitive]) {
        self.viewBox = viewBox
        self.primitives = primitives
    }

    /// Computes the union bounding box in `viewBox` coordinates (including stroke half-width).
    public func boundingBox() -> CGRect {
        var union = CGRect.null
        for primitive in primitives {
            let p = primitive.makePath(in: viewBox, viewBox: viewBox)
            let box = p.boundingRect
            guard !box.isNull,
                  box.width >= 0, box.height >= 0,
                  box.minX.isFinite, box.minY.isFinite, box.maxX.isFinite, box.maxY.isFinite else {
                continue
            }
            let expand = primitive.strokeEnabled ? (primitive.lineWidth * primitive.transform.averageScale * 0.5) : 0
            let expanded = box.insetBy(dx: -expand, dy: -expand)
            union = union.isNull ? expanded : union.union(expanded)
        }
        return union
    }
    /// Builds a resolution-independent vector template `NSImage` for native AppKit/SwiftUI vibrancy and emphasis.
    public func makeTemplateNSImage(side: CGFloat) -> NSImage {
        let clamped = max(1, side)
        let doc = self
        let image = NSImage(size: NSSize(width: clamped, height: clamped), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext,
                  doc.viewBox.width > 0, doc.viewBox.height > 0,
                  rect.width > 0, rect.height > 0 else {
                return false
            }
            let scale = min(rect.width / doc.viewBox.width, rect.height / doc.viewBox.height)
            let scaledW = doc.viewBox.width * scale
            let scaledH = doc.viewBox.height * scale
            let offsetX = rect.minX + (rect.width - scaledW) * 0.5
            let offsetY = rect.minY + (rect.height - scaledH) * 0.5

            let fitTransform = CGAffineTransform(translationX: -doc.viewBox.minX, y: -doc.viewBox.minY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY))

            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))

            for primitive in doc.primitives {
                let cgPath = CGMutablePath()
                for segment in primitive.segments {
                    switch segment {
                    case .move(let pt):
                        cgPath.move(to: pt)
                    case .line(let pt):
                        cgPath.addLine(to: pt)
                    case .quadCurve(let to, let control):
                        cgPath.addQuadCurve(to: to, control: control)
                    case .cubicCurve(let to, let control1, let control2):
                        cgPath.addCurve(to: to, control1: control1, control2: control2)
                    case .close:
                        cgPath.closeSubpath()
                    }
                }
                let combined = primitive.transform.cgTransform.concatenating(fitTransform)
                var xform = combined
                let transformed = cgPath.copy(using: &xform) ?? cgPath

                if primitive.fillEnabled {
                    ctx.addPath(transformed)
                    ctx.fillPath(using: primitive.evenOddFill ? .evenOdd : .winding)
                }
                if primitive.strokeEnabled {
                    ctx.addPath(transformed)
                    ctx.setLineWidth(primitive.effectiveLineWidth(in: rect, viewBox: doc.viewBox))
                    ctx.setLineCap(primitive.lineCap.cgValue)
                    ctx.setLineJoin(primitive.lineJoin.cgValue)
                    ctx.strokePath()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Pure-Swift template SVG subset renderer inheriting native AppKit/SwiftUI SF Symbol vibrancy and emphasis.
public struct ChannelSymbolView: View {
    public let document: ChannelSVGDocument

    public init(document: ChannelSVGDocument) {
        self.document = document
    }

    public var body: some View {
        GeometryReader { proxy in
            let side = max(1, min(proxy.size.width, proxy.size.height))
            Image(nsImage: document.makeTemplateNSImage(side: side))
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityHidden(true)
    }
}

/// Pure-Swift SVG parser for monochrome template channel symbols.
public enum ChannelSVGParser {
    public static let maxSVGBytes = 64 * 1024

    public static func parse(data: Data) -> ChannelSVGDocument? {
        guard !data.isEmpty, data.count <= maxSVGBytes else { return nil }
        guard let rawText = String(data: data, encoding: .utf8) else { return nil }
        let lowered = rawText.lowercased()
        if lowered.contains("<!doctype") || lowered.contains("<!entity") {
            return nil
        }

        let delegate = SVGXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed, !delegate.primitives.isEmpty else {
            return nil
        }
        guard delegate.viewBox.width > 0,
              delegate.viewBox.height > 0,
              delegate.viewBox.minX.isFinite,
              delegate.viewBox.minY.isFinite,
              delegate.viewBox.width.isFinite,
              delegate.viewBox.height.isFinite else {
            return nil
        }
        return ChannelSVGDocument(viewBox: delegate.viewBox, primitives: delegate.primitives)
    }

    public static func parse(url: URL) -> ChannelSVGDocument? {
        guard url.isFileURL else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.intValue > 0,
              fileSize.intValue <= maxSVGBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return parse(data: data)
    }

    private struct StyleState {
        var fillEnabled: Bool
        var evenOddFill: Bool
        var strokeEnabled: Bool
        var lineWidth: CGFloat
        var lineCap: ChannelSVGLineCap
        var lineJoin: ChannelSVGLineJoin
        var transform: ChannelSVGAffine
    }

    private final class SVGXMLDelegate: NSObject, XMLParserDelegate {
        var viewBox = CGRect(x: 0, y: 0, width: 24, height: 24)
        var primitives: [ChannelSVGPrimitive] = []
        var failed = false
        private var styleStack: [StyleState] = [
            StyleState(
                fillEnabled: true,
                evenOddFill: false,
                strokeEnabled: false,
                lineWidth: 1.7,
                lineCap: .round,
                lineJoin: .round,
                transform: .identity
            )
        ]

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let tag = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
            let mergedAttrs = Self.mergeInlineStyle(attributes: attributeDict)
            let parent = styleStack.last ?? StyleState(
                fillEnabled: true,
                evenOddFill: false,
                strokeEnabled: false,
                lineWidth: 1.7,
                lineCap: .round,
                lineJoin: .round,
                transform: .identity
            )
            let current = Self.applying(attributes: mergedAttrs, to: parent)
            styleStack.append(current)

            if tag == "svg" {
                if let vb = mergedAttrs["viewbox"] ?? mergedAttrs["viewBox"],
                   let parsed = Self.parseViewBox(vb) {
                    viewBox = parsed
                } else if let wStr = mergedAttrs["width"], let hStr = mergedAttrs["height"],
                          let w = Self.parseLength(wStr), let h = Self.parseLength(hStr),
                          w > 0, h > 0 {
                    viewBox = CGRect(x: 0, y: 0, width: w, height: h)
                }
                return
            }

            if tag == "g" {
                return
            }

            var segments: [ChannelSVGSegment] = []
            switch tag {
            case "path":
                guard let d = mergedAttrs["d"], !d.isEmpty else { return }
                guard let parsed = SVGPathParser.parse(d) else {
                    failed = true
                    return
                }
                segments = parsed
            case "rect":
                let x = Self.parseLength(mergedAttrs["x"]) ?? 0
                let y = Self.parseLength(mergedAttrs["y"]) ?? 0
                guard let w = Self.parseLength(mergedAttrs["width"]),
                      let h = Self.parseLength(mergedAttrs["height"]),
                      w > 0, h > 0 else { return }
                let rawRX = Self.parseLength(mergedAttrs["rx"])
                let rawRY = Self.parseLength(mergedAttrs["ry"])
                let rx = min(w * 0.5, max(0, rawRX ?? rawRY ?? 0))
                let ry = min(h * 0.5, max(0, rawRY ?? rawRX ?? 0))
                segments = Self.rectSegments(x: x, y: y, width: w, height: h, rx: rx, ry: ry)
            case "circle":
                let cx = Self.parseLength(mergedAttrs["cx"]) ?? 0
                let cy = Self.parseLength(mergedAttrs["cy"]) ?? 0
                guard let r = Self.parseLength(mergedAttrs["r"]), r > 0 else { return }
                segments = Self.ellipseSegments(cx: cx, cy: cy, rx: r, ry: r)
            case "ellipse":
                let cx = Self.parseLength(mergedAttrs["cx"]) ?? 0
                let cy = Self.parseLength(mergedAttrs["cy"]) ?? 0
                guard let rx = Self.parseLength(mergedAttrs["rx"]),
                      let ry = Self.parseLength(mergedAttrs["ry"]),
                      rx > 0, ry > 0 else { return }
                segments = Self.ellipseSegments(cx: cx, cy: cy, rx: rx, ry: ry)
            case "line":
                guard let x1 = Self.parseLength(mergedAttrs["x1"]),
                      let y1 = Self.parseLength(mergedAttrs["y1"]),
                      let x2 = Self.parseLength(mergedAttrs["x2"]),
                      let y2 = Self.parseLength(mergedAttrs["y2"]) else { return }
                segments = [.move(CGPoint(x: x1, y: y1)), .line(CGPoint(x: x2, y: y2))]
            case "polyline":
                guard let ptsStr = mergedAttrs["points"],
                      let pts = Self.parsePoints(ptsStr),
                      pts.count >= 2 else { return }
                segments = [.move(pts[0])] + pts.dropFirst().map { .line($0) }
            case "polygon":
                guard let ptsStr = mergedAttrs["points"],
                      let pts = Self.parsePoints(ptsStr),
                      pts.count >= 2 else { return }
                segments = [.move(pts[0])] + pts.dropFirst().map { .line($0) } + [.close]
            default:
                return
            }

            guard !segments.isEmpty, current.fillEnabled || current.strokeEnabled else { return }
            primitives.append(
                ChannelSVGPrimitive(
                    id: primitives.count,
                    segments: segments,
                    fillEnabled: current.fillEnabled,
                    evenOddFill: current.evenOddFill,
                    strokeEnabled: current.strokeEnabled,
                    lineWidth: current.lineWidth,
                    lineCap: current.lineCap,
                    lineJoin: current.lineJoin,
                    transform: current.transform
                )
            )
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if styleStack.count > 1 {
                styleStack.removeLast()
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private static func mergeInlineStyle(attributes: [String: String]) -> [String: String] {
            var out: [String: String] = [:]
            for (k, v) in attributes {
                out[k.lowercased()] = v
            }
            if let style = out["style"] {
                for decl in style.split(separator: ";") {
                    let parts = decl.split(separator: ":", maxSplits: 1)
                    if parts.count == 2 {
                        let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let val = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                        out[key] = val
                    }
                }
            }
            return out
        }

        private static func applying(attributes: [String: String], to base: StyleState) -> StyleState {
            var next = base
            if let fill = attributes["fill"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                next.fillEnabled = (fill != "none" && fill != "transparent")
            }
            if let fillRule = attributes["fill-rule"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                next.evenOddFill = (fillRule == "evenodd")
            }
            if let stroke = attributes["stroke"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                next.strokeEnabled = (stroke != "none" && stroke != "transparent")
            }
            if let sw = parseLength(attributes["stroke-width"]), sw >= 0 {
                next.lineWidth = sw
            }
            if let cap = attributes["stroke-linecap"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let parsed = ChannelSVGLineCap(rawValue: cap) {
                next.lineCap = parsed
            }
            if let join = attributes["stroke-linejoin"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let parsed = ChannelSVGLineJoin(rawValue: join) {
                next.lineJoin = parsed
            }
            if let transformStr = attributes["transform"],
               let local = parseTransform(transformStr) {
                next.transform = base.transform.concatenating(local)
            }
            return next
        }

        private static func parseViewBox(_ raw: String) -> CGRect? {
            let nums = SVGNumberScanner.scanNumbers(raw)
            guard nums.count == 4, nums[2] > 0, nums[3] > 0 else { return nil }
            return CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
        }

        private static func parseLength(_ raw: String?) -> CGFloat? {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                return nil
            }
            if s.hasSuffix("px") {
                s.removeLast(2)
            }
            guard let value = Double(s), value.isFinite else { return nil }
            return CGFloat(value)
        }

        private static func parsePoints(_ raw: String) -> [CGPoint]? {
            let nums = SVGNumberScanner.scanNumbers(raw)
            guard nums.count >= 4, nums.count.isMultiple(of: 2) else { return nil }
            var pts: [CGPoint] = []
            pts.reserveCapacity(nums.count / 2)
            for idx in stride(from: 0, to: nums.count, by: 2) {
                pts.append(CGPoint(x: nums[idx], y: nums[idx + 1]))
            }
            return pts
        }

        private static func parseTransform(_ raw: String) -> ChannelSVGAffine? {
            let scalars = Array(raw.utf8)
            var idx = 0
            var result = ChannelSVGAffine.identity
            var found = false

            while idx < scalars.count {
                while idx < scalars.count && (scalars[idx] <= 32 || scalars[idx] == 44) { idx += 1 }
                let nameStart = idx
                while idx < scalars.count && ((scalars[idx] >= 65 && scalars[idx] <= 90) || (scalars[idx] >= 97 && scalars[idx] <= 122)) {
                    idx += 1
                }
                guard idx > nameStart,
                      let name = String(bytes: scalars[nameStart..<idx], encoding: .utf8)?.lowercased() else {
                    break
                }
                while idx < scalars.count && scalars[idx] <= 32 { idx += 1 }
                guard idx < scalars.count, scalars[idx] == 40 else { break }
                idx += 1
                let argsStart = idx
                while idx < scalars.count && scalars[idx] != 41 { idx += 1 }
                guard idx < scalars.count,
                      let argsStr = String(bytes: scalars[argsStart..<idx], encoding: .utf8) else { break }
                idx += 1

                let args = SVGNumberScanner.scanNumbers(argsStr)
                let mat: ChannelSVGAffine
                switch name {
                case "translate":
                    let tx = args.count >= 1 ? args[0] : 0
                    let ty = args.count >= 2 ? args[1] : 0
                    mat = ChannelSVGAffine(a: 1, b: 0, c: 0, d: 1, tx: tx, ty: ty)
                case "scale":
                    guard !args.isEmpty else { continue }
                    let sx = args[0]
                    let sy = args.count >= 2 ? args[1] : sx
                    mat = ChannelSVGAffine(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: 0)
                case "rotate":
                    guard !args.isEmpty else { continue }
                    let rad = args[0] * .pi / 180.0
                    let c = cos(rad)
                    let s = sin(rad)
                    if args.count >= 3 {
                        let cx = args[1]
                        let cy = args[2]
                        let t1 = CGAffineTransform(translationX: cx, y: cy)
                        let r = CGAffineTransform(rotationAngle: rad)
                        let t2 = CGAffineTransform(translationX: -cx, y: -cy)
                        let m = t2.concatenating(r).concatenating(t1)
                        mat = ChannelSVGAffine(a: m.a, b: m.b, c: m.c, d: m.d, tx: m.tx, ty: m.ty)
                    } else {
                        mat = ChannelSVGAffine(a: c, b: s, c: -s, d: c, tx: 0, ty: 0)
                    }
                default:
                    continue
                }
                result = result.concatenating(mat)
                found = true
            }
            return found ? result : nil
        }

        private static func ellipseSegments(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat) -> [ChannelSVGSegment] {
            let k: CGFloat = 0.5522847498307936
            let kx = rx * k
            let ky = ry * k
            return [
                .move(CGPoint(x: cx + rx, y: cy)),
                .cubicCurve(to: CGPoint(x: cx, y: cy + ry), control1: CGPoint(x: cx + rx, y: cy + ky), control2: CGPoint(x: cx + kx, y: cy + ry)),
                .cubicCurve(to: CGPoint(x: cx - rx, y: cy), control1: CGPoint(x: cx - kx, y: cy + ry), control2: CGPoint(x: cx - rx, y: cy + ky)),
                .cubicCurve(to: CGPoint(x: cx, y: cy - ry), control1: CGPoint(x: cx - rx, y: cy - ky), control2: CGPoint(x: cx - kx, y: cy - ry)),
                .cubicCurve(to: CGPoint(x: cx + rx, y: cy), control1: CGPoint(x: cx + kx, y: cy - ry), control2: CGPoint(x: cx + rx, y: cy - ky)),
                .close
            ]
        }

        private static func rectSegments(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, rx: CGFloat, ry: CGFloat) -> [ChannelSVGSegment] {
            guard rx > 0, ry > 0 else {
                return [
                    .move(CGPoint(x: x, y: y)),
                    .line(CGPoint(x: x + width, y: y)),
                    .line(CGPoint(x: x + width, y: y + height)),
                    .line(CGPoint(x: x, y: y + height)),
                    .close
                ]
            }
            let k: CGFloat = 0.5522847498307936
            let kx = rx * k
            let ky = ry * k
            let x1 = x + width
            let y1 = y + height
            return [
                .move(CGPoint(x: x + rx, y: y)),
                .line(CGPoint(x: x1 - rx, y: y)),
                .cubicCurve(to: CGPoint(x: x1, y: y + ry), control1: CGPoint(x: x1 - rx + kx, y: y), control2: CGPoint(x: x1, y: y + ry - ky)),
                .line(CGPoint(x: x1, y: y1 - ry)),
                .cubicCurve(to: CGPoint(x: x1 - rx, y: y1), control1: CGPoint(x: x1, y: y1 - ry + ky), control2: CGPoint(x: x1 - rx + kx, y: y1)),
                .line(CGPoint(x: x + rx, y: y1)),
                .cubicCurve(to: CGPoint(x: x, y: y1 - ry), control1: CGPoint(x: x + rx - kx, y: y1), control2: CGPoint(x: x, y: y1 - ry + ky)),
                .line(CGPoint(x: x, y: y + ry)),
                .cubicCurve(to: CGPoint(x: x + rx, y: y), control1: CGPoint(x: x, y: y + ry - ky), control2: CGPoint(x: x + rx - kx, y: y)),
                .close
            ]
        }
    }
}

