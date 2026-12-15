import Foundation
import os

/// An app-wide event the HTTP client learned from a server answer.
public enum FiresioEvent: Sendable, Equatable {
    /// A 426 `update_required`: this build is below the server's minimum (`details.minBuild`).
    case updateRequired(minBuild: Int?)
    /// A 403 `account_blocked`: the account is blocked by the app or the portal's kill switch.
    case accountBlocked
}

/// Broadcasts `FiresioEvent`s to every listener (the template's ForceUpdate and Blocked screens).
///
/// Each `stream()` is its own subscriber; events published before it was made are not replayed,
/// read `lastEvent` for that. `FiresioHTTPClient` publishes to `FiresioEvents.shared` unless given another.
public final class FiresioEvents: Sendable {
    /// The instance clients publish to by default.
    public static let shared = FiresioEvents()

    private struct State: Sendable {
        var subscribers: [UUID: AsyncStream<FiresioEvent>.Continuation] = [:]
        var last: FiresioEvent?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// A separate event bus (tests, or an app that wants its own instead of `shared`).
    public init() {}

    /// A new stream of the events published from now on. It ends when the task iterating it is cancelled.
    public func stream() -> AsyncStream<FiresioEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: FiresioEvent.self, bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        state.withLock { $0.subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// The most recent event, if any was published.
    public var lastEvent: FiresioEvent? {
        state.withLock { $0.last }
    }

    /// Sends an event to every current stream.
    public func publish(_ event: FiresioEvent) {
        let subscribers = state.withLock { state in
            state.last = event
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers {
            subscriber.yield(event)
        }
    }
}
