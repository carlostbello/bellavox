import AppKit
import LVCore

/// Captures the delivery target (frontmost app identity) when dictation starts.
public struct FrontmostTargetProbe: DeliveryTargetProbing {
    public init() {}

    @MainActor
    public func currentTarget() -> DeliveryTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return DeliveryTarget(pid: app.processIdentifier, bundleID: app.bundleIdentifier, launchDate: app.launchDate)
    }
}
