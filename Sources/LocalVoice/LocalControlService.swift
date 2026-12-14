import AppKit
import BellaVoxControl
import LVCore
import Observation

@MainActor
final class LocalControlService {
    private let model: AppModel
    private let openPane: (DesktopPane) -> Bool
    private var polling: Task<Void, Never>?
    private var active = false

    init(model: AppModel, openPane: @escaping (DesktopPane) -> Bool) {
        self.model = model
        self.openPane = openPane
    }

    func start() {
        active = true
        observeSettings()
    }

    func stop() {
        active = false
        polling?.cancel()
        polling = nil
    }

    private func observeSettings() {
        guard active else { return }
        let enabled = withObservationTracking {
            model.settings.desktopLabs[.localControl]
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSettings() }
        }
        if enabled {
            if polling == nil { startPolling() }
        } else {
            polling?.cancel()
            polling = nil
        }
    }

    private func startPolling() {
        polling = Task { [weak self] in
            // A second running copy can take over once the first releases its lease.
            while !Task.isCancelled {
                if let mailbox = try? LocalControl.Mailbox(), let lease = mailbox.acquire(.app) {
                    defer { withExtendedLifetime(lease) {} }
                    var lastRequest = DispatchTime.now().uptimeNanoseconds
                    while !Task.isCancelled {
                        self?.handleRequest(in: mailbox, after: &lastRequest)
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func handleRequest(in mailbox: LocalControl.Mailbox, after lastRequest: inout UInt64) {
        guard active, model.settings.desktopLabs[.localControl],
              let request = mailbox.readRequest(),
              request.isCurrent(after: lastRequest, now: DispatchTime.now().uptimeNanoseconds) else { return }
        lastRequest = request.issuedAt
        let result: LocalControl.Result
        switch request.command {
        case .status:
            result = .ready
        case .open(let pane):
            let destination: DesktopPane = switch pane {
            case .general: .general
            case .output: .output
            case .labs: .labs
            }
            result = openPane(destination) ? .opened : .busy
        }
        try? mailbox.writeResponse(.init(request: request, result: result))
    }
}
