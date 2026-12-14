import AppKit
import LVAppUI
import SwiftUI
import UniformTypeIdentifiers

struct ScreenshotAnnotationView: View {
    static let windowID = "screenshot-annotation"

    @ViewState private var annotation: ScreenshotAnnotation? = nil
    @ViewState private var draft: [CGPoint] = []
    @ViewState private var notes = ""
    @ViewState private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Screenshot Annotation").font(.headline)
                Spacer()
                Button("Open…", action: openScreenshot)
                Button("Paste Image", action: pasteScreenshot)
                Button("Undo Stroke") {
                    annotation?.undo()
                    status = ""
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(annotation?.strokes.isEmpty != false)
            }
            Group {
                if let annotation {
                    canvas(annotation)
                } else {
                    ContentUnavailableView("Annotate a screenshot", systemImage: "photo", description:
                        Text("Press Control-Shift-Command-4, select an area, then click Paste Image. Or open a saved screenshot."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
            TextField("Instructions for the agent (optional)", text: $notes, axis: .vertical)
                .lineLimit(2...4)
                .disabled(annotation == nil)
            Text("Paste the image into your agent’s chat, then copy and paste the instructions. You can also attach an exported PNG.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Button("Export PNG…", action: exportPNG)
                Button("Copy Image", action: copyImage)
                Button("Copy Instructions", action: copyInstructions)
            }
            .disabled(annotation == nil)
            Text(status.isEmpty ? "Draw by clicking or dragging on the image." : status)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .padding(.top, 24)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard (event.object as? NSWindow)?.identifier?.rawValue == Self.windowID else { return }
            annotation = nil
            draft = []
            notes = ""
            status = ""
        }
    }

    private func canvas(_ annotation: ScreenshotAnnotation) -> some View {
        let image = annotation.image
        return GeometryReader { geometry in
            let scale = min(geometry.size.width / CGFloat(image.width),
                            geometry.size.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale
            let height = CGFloat(image.height) * scale
            Canvas { context, size in
                context.draw(Image(decorative: image, scale: 1), in: CGRect(origin: .zero, size: size))
                for points in annotation.strokes + [draft] where !points.isEmpty {
                    let path = Path(ScreenshotAnnotation.path(for: points, in: size))
                    let ink = Color(red: 1, green: 0.2, blue: 0.2)
                    if points.count == 1 {
                        context.fill(path, with: .color(ink))
                    } else {
                        context.stroke(path, with: .color(ink), style: StrokeStyle(
                            lineWidth: ScreenshotAnnotation.lineWidth(in: size), lineCap: .round, lineJoin: .round
                        ))
                    }
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .frame(width: width, height: height)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { event in
                    guard width > 0, height > 0 else { return }
                    let point = CGPoint(x: min(1, max(0, event.location.x / width)),
                                        y: min(1, max(0, event.location.y / height)))
                    if draft.last != point { draft.append(point) }
                }
                .onEnded { _ in
                    self.annotation?.addStroke(draft)
                    draft = []
                    status = ""
                })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("Screenshot drawing canvas")
        }
    }

    private func pasteScreenshot() {
        let board = NSPasteboard.general
        guard let data = board.data(forType: .png) ?? board.data(forType: .tiff),
              let image = try? ScreenshotAnnotation(clipboardImage: data) else {
            status = "Copy a screenshot first. Images must be 40 megapixels or smaller."
            return
        }
        if annotation?.strokes.isEmpty == false || !notes.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Replace this screenshot and discard your annotations?"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Replace")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        annotation = image
        draft = []
        notes = ""
        status = ""
    }

    private func openScreenshot() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic]
        panel.canChooseDirectories = false
        panel.message = annotation == nil ? "Choose a screenshot to annotate." :
            "Opening another screenshot replaces the current image, strokes, and instructions."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            annotation = try ScreenshotAnnotation(file: url)
            draft = []
            notes = ""
            status = ""
        } catch ScreenshotAnnotation.Failure.imageTooLarge {
            status = "Choose an image of 40 megapixels or smaller."
        } catch {
            status = "Couldn’t open the screenshot. Choose a PNG, JPEG, or HEIC image."
        }
    }

    private func exportPNG() {
        guard let annotation else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Annotated Screenshot.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try annotation.png().write(to: url, options: .atomic)
            status = "PNG saved."
        } catch {
            status = "Couldn’t save the PNG."
        }
    }

    private func copyImage() {
        guard let annotation else { return }
        do {
            let data = try annotation.png()
            let item = NSPasteboardItem()
            guard item.setData(data, forType: .png) else {
                status = "Couldn’t copy the image."
                return
            }
            let pasteboard = NSPasteboard.general
            _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
            status = pasteboard.writeObjects([item]) ? "Image copied. Paste it before copying instructions." :
                "Couldn’t copy the image."
        } catch {
            status = "Couldn’t copy the image."
        }
    }

    private func copyInstructions() {
        let pasteboard = NSPasteboard.general
        _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
        status = pasteboard.setString(ScreenshotAnnotation.agentInstructions(notes: notes), forType: .string)
            ? "Instructions copied." : "Couldn’t copy the instructions."
    }
}
