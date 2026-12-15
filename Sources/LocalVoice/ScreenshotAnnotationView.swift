import AppKit
import LVAppUI
import SwiftUI
import UniformTypeIdentifiers

struct ScreenshotAnnotationView: View {
    static let windowID = "screenshot-annotation"

    @ViewState private var annotation: ScreenshotAnnotation? = nil
    @ViewState private var draft: [CGPoint] = []
    @ViewState private var tool: ScreenshotAnnotation.Tool = .pen
    @ViewState private var ink: ScreenshotAnnotation.Ink = .red
    @ViewState private var zoom: CGFloat = 1
    @ViewState private var notes = ""
    @ViewState private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Screenshot Annotation").font(.headline)
                Spacer()
                Button("Open…", action: openScreenshot)
                Button("Paste Image", action: pasteScreenshot)
                Button("Undo") {
                    annotation?.undo()
                    status = ""
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(annotation?.marks.isEmpty != false)
                Button("Redo") {
                    annotation?.redo()
                    status = ""
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(annotation?.canRedo != true)
            }
            if annotation != nil {
                HStack {
                    Picker("Tool", selection: $tool) {
                        ForEach(ScreenshotAnnotation.Tool.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Color", selection: $ink) {
                        ForEach(ScreenshotAnnotation.Ink.allCases) { color in
                            Label(color.rawValue, systemImage: "circle.fill")
                                .foregroundStyle(Color(cgColor: color.color))
                                .tag(color)
                        }
                    }
                    .fixedSize()
                    .disabled(tool == .redaction)
                    Picker("Zoom", selection: $zoom) {
                        Text("Fit").tag(CGFloat(1))
                        Text("2× Fit").tag(CGFloat(2))
                        Text("4× Fit").tag(CGFloat(4))
                    }
                    .fixedSize()
                }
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
            Text(status.isEmpty && annotation != nil
                 ? (tool == .redaction ? "Drag over the pixels to cover with solid black." : "Draw on the image.")
                 : status)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .padding(.top, 24)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard (event.object as? NSWindow)?.identifier?.rawValue == Self.windowID else { return }
            annotation = nil
            draft = []
            zoom = 1
            notes = ""
            status = ""
        }
    }

    private func canvas(_ annotation: ScreenshotAnnotation) -> some View {
        let image = annotation.image
        return GeometryReader { geometry in
            let scale = min(geometry.size.width / CGFloat(image.width),
                            geometry.size.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale * zoom
            let height = CGFloat(image.height) * scale * zoom
            let drawing = Canvas { context, size in
                context.draw(Image(decorative: image, scale: 1), in: CGRect(origin: .zero, size: size))
                let preview = ScreenshotAnnotation.Mark(tool: tool, ink: ink, points: draft)
                context.withCGContext { cgContext in
                    cgContext.scaleBy(x: size.width / CGFloat(image.width), y: size.height / CGFloat(image.height))
                    annotation.drawMarks(in: cgContext, draft: preview)
                }
            }
            .frame(width: width, height: height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { event in
                    guard width > 0, height > 0 else { return }
                    let start = CGPoint(x: event.startLocation.x / width, y: event.startLocation.y / height)
                    let point = CGPoint(x: event.location.x / width, y: event.location.y / height)
                    if tool == .pen {
                        if draft.isEmpty { draft = [start] }
                        if draft.last != point { draft.append(point) }
                    } else {
                        draft = [start, point]
                    }
                }
                .onEnded { event in
                    defer { draft = [] }
                    guard width > 0, height > 0 else { return }
                    let start = CGPoint(x: event.startLocation.x / width, y: event.startLocation.y / height)
                    let end = CGPoint(x: event.location.x / width, y: event.location.y / height)
                    var points = tool == .pen && !draft.isEmpty ? draft : [start]
                    if points.last != end { points.append(end) }
                    guard let mark = ScreenshotAnnotation.Mark(tool: tool, ink: ink, points: points) else { return }
                    self.annotation?.add(mark)
                    status = ""
                })
            .accessibilityLabel("Screenshot drawing canvas")
            if zoom == 1 {
                drawing.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    drawing.frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
                }
            }
        }
    }

    private func pasteScreenshot() {
        let board = NSPasteboard.general
        guard let data = board.data(forType: .png) ?? board.data(forType: .tiff),
              let image = try? ScreenshotAnnotation(clipboardImage: data) else {
            status = "Copy a screenshot first. Images must be 40 megapixels or smaller."
            return
        }
        if annotation?.marks.isEmpty == false || annotation?.canRedo == true || !notes.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Replace this screenshot and discard your annotations?"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Replace")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        annotation = image
        draft = []
        zoom = 1
        notes = ""
        status = ""
    }

    private func openScreenshot() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic]
        panel.canChooseDirectories = false
        panel.message = annotation == nil ? "Choose a screenshot to annotate." :
            "Opening another screenshot replaces the current image, annotations, and instructions."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            annotation = try ScreenshotAnnotation(file: url)
            draft = []
            zoom = 1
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
