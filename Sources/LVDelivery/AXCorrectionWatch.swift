import AppKit
import Foundation

/// One watch per posted dictation. Field snapshots live only in the watch task.
@MainActor
public final class AXCorrectionWatch {
    public typealias OnEdit = @MainActor @Sendable (_ baseline: String, _ inserted: String, _ edited: String) -> Void

    public var onEdit: OnEdit?
    private var enabled = true
    private var disableGeneration = 0
    private var current: Task<Void, Never>?

    public init() {}

    func update(enabled: Bool) {
        self.enabled = enabled
        if !enabled {
            disableGeneration += 1
            supersede()
        }
    }

    func supersede() {
        current?.cancel()
        current = nil
    }

    func posted(_ text: String, pid: pid_t) {
        supersede()
        guard enabled, onEdit != nil else { return }
        let inserted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inserted.isEmpty, isFrontmost(pid) else { return }

        let generation = disableGeneration
        current = Task { [weak self] in
            guard !Task.isCancelled, self?.isFrontmost(pid) == true,
                  let focus = await Task.detached(operation: { AXDictationText.PasteFocus.capture(pid: pid) }).value,
                  !Task.isCancelled else { return }
            let landing = ContinuousClock.now + .seconds(1)
            var baseline: String?
            while !Task.isCancelled, ContinuousClock.now < landing, self?.isFrontmost(pid) == true {
                let reading = await Task.detached { focus.read() }.value
                guard !Task.isCancelled, reading.focused, self?.isFrontmost(pid) == true else { return }
                if let text = reading.text, text.contains(inserted) {
                    baseline = text
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let baseline else { return }
            var latest = baseline
            let deadline = ContinuousClock.now + .seconds(300)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, ContinuousClock.now < deadline, self?.isFrontmost(pid) == true else { break }
                let reading = await Task.detached { focus.read() }.value
                guard !Task.isCancelled, reading.focused, self?.isFrontmost(pid) == true,
                      let text = reading.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }
                latest = text
            }
            if let self, self.enabled, self.disableGeneration == generation, latest != baseline {
                self.onEdit?(baseline, inserted, latest)
            }
        }
    }

    private func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
}
