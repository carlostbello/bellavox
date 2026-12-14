import os
import Foundation
import LVCore

/// Production `TextDelivering`: `GuardedPaster` over the real pasteboard, AX focus inspector and
/// Cmd+V poster. Deliveries are strictly serialized (one at a time, FIFO) even across the
/// actor's suspension points, so two pastes can never interleave their clipboard handshakes.
public actor PasteboardDelivery: TextDelivering {
    private var paster: GuardedPaster
    private let correctionWatch: AXCorrectionWatch?
    private var busy = false
    private var continuation: PasteContinuation?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(settings: AppSettings, correctionWatch: AXCorrectionWatch? = nil) {
        self.correctionWatch = correctionWatch
        self.paster = GuardedPaster(
            pasteboard: SystemPasteboard(),
            focus: AXFocusInspector(),
            poster: CGKeystrokePoster(),
            settings: settings
        )
    }

    /// Dependency-injected initializer (tests, alternative platforms).
    public init(
        settings: AppSettings,
        pasteboard: any PasteboardAccess,
        focus: any FocusInspector,
        poster: any KeystrokePoster,
        sleep: @escaping GuardedPaster.Sleeper = { try? await Task.sleep(for: $0) }
    ) {
        self.correctionWatch = nil
        self.paster = GuardedPaster(pasteboard: pasteboard, focus: focus, poster: poster, settings: settings, sleep: sleep)
    }

    /// Applies new settings (settle delay, restore preference) to later deliveries.
    public func update(settings: AppSettings) async {
        paster.settings = settings
        await correctionWatch?.update(enabled: settings.learnFromCorrections)
    }

    public func deliver(_ text: String, job: JobID, to target: DeliveryTarget, isCurrent: @escaping @Sendable () async -> Bool) async -> DeliveryOutcome {
        await deliver(text, job: job, to: target, allowCorrectionLearning: true, isCurrent: isCurrent, onPastePosted: {})
    }

    public func deliver(_ text: String, job: JobID, to target: DeliveryTarget,
                        allowCorrectionLearning: Bool,
                        isCurrent: @escaping @Sendable () async -> Bool,
                        onPastePosted: @escaping @Sendable () async -> Void) async -> DeliveryOutcome {
        await acquire()
        defer { release() }
        let paster = self.paster
        let (outcome, next) = await paster.deliver(
            text, to: target, after: continuation, isCurrent: isCurrent, onPastePosted: onPastePosted,
            onInserted: { [correctionWatch] inserted in
                if allowCorrectionLearning { correctionWatch?.posted(inserted, pid: target.pid) }
                else { correctionWatch?.supersede() }
            }
        )
        if outcome == .pasted { continuation = next }
        LVLog.delivery.info("delivery job=\(job.description, privacy: .public) outcome=\(Self.describe(outcome), privacy: .public)")
        return outcome
    }

    @discardableResult
    public func copyForRecovery(_ text: String) async -> Bool {
        await acquire()
        defer { release() }
        continuation = nil
        let pasteboard = paster.pasteboard
        _ = await pasteboard.writePlain(text)
        let ok = await pasteboard.holdsPlain(text)
        LVLog.delivery.info("copied ok=\(ok, privacy: .public)")
        return ok
    }

    public func pasteLast(_ text: String) async -> DeliveryOutcome {
        await acquire()
        defer { release() }
        let paster = self.paster
        let focus = paster.focus
        guard let front = await focus.frontmost() else { return .held(.focusChanged) }
        // Never paste into Local Voice's own windows (Settings / Meetings may be frontmost).
        guard front.pid != ProcessInfo.processInfo.processIdentifier else { return .held(.focusChanged) }
        let target = DeliveryTarget(pid: front.pid, bundleID: front.bundleID, launchDate: front.launchDate)
        let (outcome, _) = await paster.deliver(text, to: target, after: nil, isCurrent: { true },
                                                 onInserted: { [correctionWatch] _ in correctionWatch?.supersede() })
        if outcome == .pasted { continuation = nil }
        LVLog.delivery.info("paste last outcome=\(Self.describe(outcome), privacy: .public)")
        return outcome
    }

    // MARK: Serialization

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        // Ownership was handed over by `release()`; `busy` is still true.
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private static func describe(_ outcome: DeliveryOutcome) -> String {
        switch outcome {
        case .pasted: return "pasted"
        case .cancelled: return "cancelled"
        case .held(let reason): return "held.\(reason.rawValue)"
        }
    }
}
