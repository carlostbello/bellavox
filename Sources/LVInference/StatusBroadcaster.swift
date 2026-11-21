import Foundation
import LVCore
import Synchronization

/// Fan-out of `SchedulerStatus` to any number of `AsyncStream` subscribers. A new subscriber
/// immediately receives the current status. Thread-safe; publishes come from the worker thread.
final class StatusBroadcaster: Sendable {
    private struct State {
        var current: SchedulerStatus = .cold
        var nextID: UInt64 = 0
        var subscribers: [UInt64: AsyncStream<SchedulerStatus>.Continuation] = [:]
        var finished = false
    }

    private let state = Mutex(State())

    var current: SchedulerStatus { state.withLock { $0.current } }

    func publish(_ status: SchedulerStatus) {
        state.withLock { s in
            guard !s.finished else { return }
            s.current = status
            // Yielding never re-enters this object, so doing it under the lock keeps order.
            for continuation in s.subscribers.values { continuation.yield(status) }
        }
    }

    func subscribe() -> AsyncStream<SchedulerStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: SchedulerStatus.self, bufferingPolicy: .bufferingNewest(32))
        let registered: UInt64? = state.withLock { s in
            if s.finished { return nil }
            let id = s.nextID
            s.nextID += 1
            s.subscribers[id] = continuation
            continuation.yield(s.current)
            return id
        }
        guard let id = registered else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// Finishes every stream. Later subscribers receive an already-finished stream.
    func finishAll() {
        let continuations: [AsyncStream<SchedulerStatus>.Continuation] = state.withLock { s in
            s.finished = true
            let all = Array(s.subscribers.values)
            s.subscribers.removeAll()
            return all
        }
        // Outside the lock: finish() may synchronously invoke onTermination, which locks.
        for continuation in continuations { continuation.finish() }
    }

    private func remove(_ id: UInt64) {
        _ = state.withLock { s in s.subscribers.removeValue(forKey: id) }
    }
}
