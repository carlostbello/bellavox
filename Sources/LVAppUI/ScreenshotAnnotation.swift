import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ScreenshotAnnotation {
    public enum Failure: Error {
        case unsupportedImage, imageTooLarge, encodingFailed
    }

    public let image: CGImage
    public private(set) var strokes: [[CGPoint]] = []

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
        guard !points.isEmpty else { return }
        strokes.append(points)
    }

    public mutating func undo() {
        _ = strokes.popLast()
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
        context.setStrokeColor(red: 1, green: 0.2, blue: 0.2, alpha: 1)
        context.setFillColor(red: 1, green: 0.2, blue: 0.2, alpha: 1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(Self.lineWidth(in: size))
        for points in strokes {
            context.addPath(Self.path(for: points, in: size))
            context.drawPath(using: points.count == 1 ? .fill : .stroke)
        }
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
        let intro = "Review the attached screenshot. Use any red annotations to identify the areas I’m referring to."
        return task.isEmpty ? intro : "\(intro)\n\nRequest:\n\(task)"
    }
}
