import AppKit
import Testing
import LVAppUI

struct ScreenshotAnnotationTests {
    private func image() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 120, height: 80,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        return try #require(context.makeImage())
    }

    @Test func exportFlattensStrokesAtImageCoordinatesAndUndoRestoresPixels() throws {
        var annotation = ScreenshotAnnotation(image: try image())
        annotation.undo()
        annotation.addStroke([])
        #expect(annotation.strokes.isEmpty)
        annotation.addStroke([CGPoint(x: 0.15, y: 0.25), CGPoint(x: 0.8, y: 0.25)])
        annotation.addStroke([CGPoint(x: 0.5, y: 0.75)])
        let marked = try #require(NSBitmapImageRep(data: annotation.png()))
        #expect(marked.pixelsWide == 120)
        #expect(marked.pixelsHigh == 80)
        #expect(try #require(marked.colorAt(x: 40, y: 20)).redComponent > 0.3)
        #expect(try #require(marked.colorAt(x: 60, y: 60)).redComponent > 0)

        annotation.undo()
        let afterUndo = try #require(NSBitmapImageRep(data: annotation.png()))
        #expect(annotation.strokes.count == 1)
        #expect(try #require(afterUndo.colorAt(x: 40, y: 20)).redComponent > 0.3)
        #expect(try #require(afterUndo.colorAt(x: 60, y: 60)).redComponent == 0)
    }

    @Test func acceptsScreenshotBytesWithoutConsultingThePasteboard() throws {
        let data = try ScreenshotAnnotation(image: image()).png()
        let imported = try ScreenshotAnnotation(clipboardImage: data)
        #expect(imported.image.width == 120)
        #expect(throws: ScreenshotAnnotation.Failure.unsupportedImage) {
            try ScreenshotAnnotation(clipboardImage: Data("invalid".utf8))
        }
    }

    @Test func importsSelectedPNGAndRejectsInvalidData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Fixture.png")
        try ScreenshotAnnotation(image: image()).png().write(to: url)
        let imported = try ScreenshotAnnotation(file: url)
        #expect(imported.image.width == 120)
        #expect(imported.image.height == 80)
        #expect(imported.strokes.isEmpty)
        try Data("invalid".utf8).write(to: url)
        #expect(throws: ScreenshotAnnotation.Failure.unsupportedImage) {
            try ScreenshotAnnotation(file: url)
        }
    }

    @Test func handoffIncludesOnlyUserInstructionsAndGenericImageContext() {
        let defaultInstructions = ScreenshotAnnotation.agentInstructions(notes: " \n ")
        #expect(defaultInstructions.contains("attached screenshot"))
        #expect(!defaultInstructions.contains("Request:"))
        #expect(ScreenshotAnnotation.agentInstructions(notes: "  Check this button.\n")
            == defaultInstructions + "\n\nRequest:\nCheck this button.")
    }
}
