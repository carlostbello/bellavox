import AppKit
import Testing
import LVAppUI

struct ScreenshotAnnotationTests {
    private func image(red: CGFloat = 0, alpha: CGFloat = 1) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 120, height: 80,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red, green: 0, blue: 0, alpha: alpha)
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

    @Test func redactionReplacesEveryTouchedSourcePixelInFlattenedPNG() throws {
        let source = try ScreenshotAnnotation(image: image(red: 1, alpha: 0.5)).png()
        var annotation = try ScreenshotAnnotation(clipboardImage: source)
        let mark = try #require(ScreenshotAnnotation.Mark(tool: .redaction, ink: .yellow, points: [
            CGPoint(x: 32.75 / 120, y: 24.5 / 80),
            CGPoint(x: 9.2 / 120, y: 7.25 / 80),
        ]))
        annotation.add(mark)
        let png = try annotation.png()
        let flattened = try #require(NSBitmapImageRep(data: png))
        #expect(flattened.pixelsWide == 120)
        #expect(flattened.pixelsHigh == 80)
        for y in 7..<25 {
            for x in 9..<33 {
                let pixel = try #require(flattened.colorAt(x: x, y: y))
                #expect(pixel.redComponent == 0)
                #expect(pixel.greenComponent == 0)
                #expect(pixel.blueComponent == 0)
                #expect(pixel.alphaComponent == 1)
            }
        }
        for (x, y) in [(8, 7), (33, 24), (9, 6), (32, 25)] {
            let pixel = try #require(flattened.colorAt(x: x, y: y))
            #expect(pixel.redComponent > 0.9)
            #expect(pixel.alphaComponent < 0.6)
        }
        annotation.undo()
        let restored = try #require(NSBitmapImageRep(data: annotation.png()))
        #expect(try #require(restored.colorAt(x: 9, y: 7)).redComponent > 0.9)
        annotation.redo()
        #expect(try annotation.png() == png)
    }

    @Test func exportsColoredShapesAndClearsRedoAfterNewMark() throws {
        var annotation = ScreenshotAnnotation(image: try image())
        let start = CGPoint(x: 0.2, y: 0.25)
        let arrow = try #require(ScreenshotAnnotation.Mark(tool: .arrow, ink: .blue, points: [
            start, CGPoint(x: 0.8, y: 0.25),
        ]))
        let rectangle = try #require(ScreenshotAnnotation.Mark(tool: .rectangle, ink: .green, points: [
            CGPoint(x: 0.8, y: 0.8), CGPoint(x: 0.25, y: 0.5),
        ]))
        annotation.add(arrow)
        annotation.add(rectangle)
        let flattened = try #require(NSBitmapImageRep(data: annotation.png()))
        #expect(try #require(flattened.colorAt(x: 60, y: 20)).blueComponent > 0.25)
        #expect(try #require(flattened.colorAt(x: 60, y: 40)).greenComponent > 0.15)
        #expect(try #require(flattened.colorAt(x: 60, y: 52)).greenComponent == 0)

        annotation.undo()
        annotation.undo()
        #expect(annotation.marks.isEmpty)
        annotation.redo()
        #expect(annotation.marks.map(\.tool) == [.arrow])
        #expect(annotation.canRedo)
        #expect(ScreenshotAnnotation.Mark(tool: .redaction, ink: .black, points: [start]) == nil)
        annotation.addStroke([start])
        #expect(!annotation.canRedo)
        annotation.redo()
        #expect(annotation.marks.map(\.tool) == [.arrow, .pen])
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
