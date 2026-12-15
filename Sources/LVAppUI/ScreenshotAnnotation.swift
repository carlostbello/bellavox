import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ScreenshotAnnotation {
    public enum Failure: Error {
        case unsupportedImage, imageTooLarge, encodingFailed
    }

    public enum Tool: String, CaseIterable, Identifiable {
        case pen = "Pen", arrow = "Arrow", rectangle = "Rectangle", redaction = "Redact"

        public var id: Self { self }
    }

    public enum Ink: String, CaseIterable, Identifiable {
        case red = "Red", blue = "Blue", green = "Green", yellow = "Yellow", white = "White", black = "Black"

        public var id: Self { self }

        public var color: CGColor {
            switch self {
            case .red: CGColor(srgbRed: 1, green: 0.2, blue: 0.2, alpha: 1)
            case .blue: CGColor(srgbRed: 0.2, green: 0.5, blue: 1, alpha: 1)
            case .green: CGColor(srgbRed: 0.1, green: 0.8, blue: 0.35, alpha: 1)
            case .yellow: CGColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1)
            case .white: CGColor(gray: 1, alpha: 1)
            case .black: CGColor(gray: 0, alpha: 1)
            }
        }
    }

    public struct Mark {
        public let tool: Tool
        public let ink: Ink
        public let points: [CGPoint]

        public init?(tool: Tool, ink: Ink, points: [CGPoint]) {
            guard !points.isEmpty, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
            let bounded = points.map { CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
            let start = bounded[0]
            let end = bounded[bounded.count - 1]
            switch tool {
            case .pen: break
            case .arrow: guard start != end else { return nil }
            case .rectangle, .redaction: guard start.x != end.x && start.y != end.y else { return nil }
            }
            self.tool = tool
            self.ink = ink
            self.points = tool == .pen ? bounded : [start, end]
        }
    }

    public let image: CGImage
    public private(set) var marks: [Mark] = []
    private var undone: [Mark] = []
    public var canRedo: Bool { !undone.isEmpty }
    public var strokes: [[CGPoint]] { marks.filter { $0.tool == .pen }.map(\.points) }

    public init(image: CGImage) {
        self.image = image
    }

    public init(file url: URL) throws {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, options) else { throw Failure.unsupportedImage }
        try self.init(source: source, allowed: [.png, .jpeg, .heic])
    }

    public init(clipboardImage data: Data) throws {
        guard data.count <= 180_000_000 else { throw Failure.imageTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw Failure.unsupportedImage }
        try self.init(source: source, allowed: [.png, .tiff])
    }

    private init(source: CGImageSource, allowed: [UTType]) throws {
        guard let type = CGImageSourceGetType(source),
              allowed.contains(where: { $0.identifier == type as String }),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw Failure.unsupportedImage }
        guard width <= 40_000_000 / height else { throw Failure.imageTooLarge }
        let decode = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, decode) else {
            throw Failure.unsupportedImage
        }
        self.init(image: image)
    }

    /// Points are normalized from the top-left of the image.
    public mutating func addStroke(_ points: [CGPoint]) {
        guard let mark = Mark(tool: .pen, ink: .red, points: points) else { return }
        add(mark)
    }

    public mutating func add(_ mark: Mark) {
        marks.append(mark)
        undone.removeAll()
    }

    public mutating func redo() {
        if let mark = undone.popLast() { marks.append(mark) }
    }

    public mutating func undo() {
        if let mark = marks.popLast() { undone.append(mark) }
    }

    public static func lineWidth(in size: CGSize) -> CGFloat {
        min(size.width, size.height) * 0.009
    }

    public static func path(for points: [CGPoint], in size: CGSize) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        func scale(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * size.width, y: point.y * size.height)
        }
        let start = scale(first)
        if points.count == 1 {
            let radius = lineWidth(in: size) / 2
            path.addEllipse(in: CGRect(x: start.x - radius, y: start.y - radius,
                                       width: radius * 2, height: radius * 2))
        } else {
            path.move(to: start)
            for point in points.dropFirst() { path.addLine(to: scale(point)) }
        }
        return path
    }

    /// Draws into a top-left coordinate system at the image’s native pixel dimensions.
    public func drawMarks(in context: CGContext, draft: Mark? = nil) {
        let size = CGSize(width: image.width, height: image.height)
        let lineWidth = Self.lineWidth(in: size)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: CGRect(origin: .zero, size: size))
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        func draw(_ mark: Mark) {
            context.setStrokeColor(mark.ink.color)
            context.setFillColor(mark.ink.color)
            let first = mark.points[0]
            let last = mark.points[mark.points.count - 1]
            let start = CGPoint(x: first.x * size.width, y: first.y * size.height)
            let end = CGPoint(x: last.x * size.width, y: last.y * size.height)
            let bounds = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                width: abs(end.x - start.x), height: abs(end.y - start.y))
            switch mark.tool {
            case .pen:
                context.addPath(Self.path(for: mark.points, in: size))
                context.drawPath(using: mark.points.count == 1 ? .fill : .stroke)
            case .rectangle:
                context.stroke(bounds)
            case .redaction:
                context.saveGState()
                context.setShouldAntialias(false)
                context.setBlendMode(.copy)
                context.setFillColor(Ink.black.color)
                context.fill(bounds.integral)
                context.restoreGState()
            case .arrow:
                let dx = end.x - start.x
                let dy = end.y - start.y
                let length = hypot(dx, dy)
                let head = min(lineWidth * 5, length * 0.45)
                let backX = end.x - dx / length * head
                let backY = end.y - dy / length * head
                let wingX = -dy / length * head * 0.55
                let wingY = dx / length * head * 0.55
                context.move(to: start)
                context.addLine(to: end)
                context.move(to: CGPoint(x: backX + wingX, y: backY + wingY))
                context.addLine(to: end)
                context.addLine(to: CGPoint(x: backX - wingX, y: backY - wingY))
                context.strokePath()
            }
        }
        for mark in marks { draw(mark) }
        if let draft { draw(draft) }
    }

    public func png() throws -> Data {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure.encodingFailed
        }
        let size = CGSize(width: image.width, height: image.height)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        drawMarks(in: context)
        let data = NSMutableData()
        guard let rendered = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.encodingFailed }
        CGImageDestinationAddImage(destination, rendered, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.encodingFailed }
        return data as Data
    }

    public static func agentInstructions(notes: String) -> String {
        let task = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let intro = "Review the attached screenshot. Use any annotations to identify the areas I’m referring to."
        return task.isEmpty ? intro : "\(intro)\n\nRequest:\n\(task)"
    }
}
