// Run from the repository root: swift Scripts/generate-brand.swift
import AppKit
import CoreGraphics

struct ArtworkError: Error {
    let message: String
}

let fs = FileManager.default
let root = URL(fileURLWithPath: fs.currentDirectoryPath, isDirectory: true)
let source = root.appending(path: "Support/Brand")
let artwork = root.appending(path: "Sources/LVBrandAssets/Artwork")
let scratch = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

func render(_ name: String, width: Int, height: Int, output: URL) throws {
    guard let image = NSImage(contentsOf: source.appending(path: "\(name).svg")),
          let context = CGContext(
              data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        throw ArtworkError(message: "Cannot load or rasterize \(name).svg")
    }
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    context.clear(bounds)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    guard let raster = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: raster).representation(using: .png, properties: [:]) else {
        throw ArtworkError(message: "Cannot encode \(name) as PNG")
    }
    try png.write(to: output, options: .atomic)
}

try fs.createDirectory(at: artwork, withIntermediateDirectories: true)
let iconset = scratch.appending(path: "BellaVox.iconset", directoryHint: .isDirectory)
try fs.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fs.removeItem(at: scratch) }

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        try render("AppIcon", width: size * scale, height: size * scale,
                   output: iconset.appending(path: "icon_\(size)x\(size)\(suffix).png"))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
let icns = scratch.appending(path: "AppIcon.icns")
iconutil.arguments = ["--convert", "icns", "--output", icns.path, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { throw ArtworkError(message: "iconutil failed") }
try Data(contentsOf: icns).write(to: root.appending(path: "Support/AppIcon.icns"), options: .atomic)

try render("AppIcon", width: 256, height: 256, output: artwork.appending(path: "AppIcon.png"))
try render("Mark", width: 128, height: 128, output: artwork.appending(path: "Mark.png"))
try render("Wordmark", width: 444, height: 102, output: artwork.appending(path: "Wordmark.png"))
for state in ["Ready", "Recording", "Muted", "Processing", "Attention"] {
    let name = "Menu\(state)"
    try render(name, width: 40, height: 36, output: artwork.appending(path: "\(name).png"))
}
