import AppKit
import LVBrandAssets
import SwiftUI

enum BrandMenuState: String, CaseIterable {
    case ready = "MenuReady"
    case recording = "MenuRecording"
    case muted = "MenuMuted"
    case processing = "MenuProcessing"
    case attention = "MenuAttention"

    var accessibilityStatus: String {
        switch self {
        case .ready: "Ready"
        case .recording: "Recording dictation"
        case .muted: "Microphone muted"
        case .processing: "Processing dictation"
        case .attention: "Attention needed"
        }
    }
}

@MainActor
enum Brand {
    static let name = "BellaVox"
    static let tagline = "Private dictation and meeting notes for Mac."

    static let appIcon = load("AppIcon", size: NSSize(width: 128, height: 128))
    static let wordmark = load("Wordmark", size: NSSize(width: 148, height: 34), template: true)
    static let mark = load("Mark", size: NSSize(width: 16, height: 16), template: true)
    static let menuImages = Dictionary(uniqueKeysWithValues: BrandMenuState.allCases.map { state in
        (state, load(state.rawValue, size: NSSize(width: 20, height: 18), template: true))
    })

    private static func load(_ name: String, size: NSSize, template: Bool = false) -> NSImage {
        let image = BrandResources.directory.flatMap { NSImage(contentsOf: $0.appending(path: "\(name).png")) }
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
            ?? NSImage(size: size)
        image.size = size
        image.isTemplate = template
        return image
    }

    static func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: name,
            .applicationIcon: appIcon,
            .credits: NSAttributedString(string: tagline),
        ])
        NSApp.activate()
    }
}

struct BrandHeader: View {
    let iconSize: CGFloat
    let wordmarkHeight: CGFloat
    var subtitleFont: Font = .callout

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: Brand.appIcon)
                .resizable()
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Image(nsImage: Brand.wordmark)
                    .resizable()
                    .scaledToFit()
                    .frame(height: wordmarkHeight)
                    .foregroundStyle(.primary)
                    .accessibilityLabel(Brand.name)
                    .accessibilityAddTraits(.isHeader)
                Text(Brand.tagline)
                    .font(subtitleFont)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
