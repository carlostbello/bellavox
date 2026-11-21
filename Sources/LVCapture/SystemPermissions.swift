import ApplicationServices
import AVFoundation
import Foundation
import LVCore

/// Real permission checks. Microphone via `AVCaptureDevice`; Accessibility via
/// `AXIsProcessTrustedWithOptions`. System Audio Recording has no public preflight API, so it is
/// discovered by attempting tap creation on an explicit meeting start (see `MeetingCaptureEngine`).
public struct SystemPermissions: PermissionChecking {
    /// Value of `kAXTrustedCheckOptionPrompt`. Spelled as a literal to avoid importing the
    /// unaudited `Unmanaged<CFString>` global under strict concurrency.
    private static let trustedCheckOptionPrompt = "AXTrustedCheckOptionPrompt"

    public init() {}

    public func microphone() async -> PermissionState {
        Self.map(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    public func requestMicrophone() async -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            return granted ? .granted : .denied
        case let status:
            return Self.map(status)
        }
    }

    public func accessibility() -> PermissionState {
        let options = [Self.trustedCheckOptionPrompt: false] as CFDictionary
        return AXIsProcessTrustedWithOptions(options) ? .granted : .denied
    }

    public func promptAccessibility() {
        let options = [Self.trustedCheckOptionPrompt: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static func map(_ status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }
}
