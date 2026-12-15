import Foundation
import os

/// Why a `SessionStore` could not do what it was asked.
public enum SessionStoreError: Error, Sendable, Equatable {
    /// The store cannot be read right now although a session may be in it (the Keychain before the
    /// first unlock after a restart). "Nothing there" is not the answer, so nothing may replace it.
    case locked
    /// The store refused (a Keychain status).
    case failed(status: Int32)
    /// What the store holds is not a session.
    case corrupt
}

/// Where `AuthSession` keeps the session between launches. `KeychainSessionStore` in the app,
/// `InMemorySessionStore` in tests and previews.
public protocol SessionStore: Sendable {
    /// The stored session, `nil` when there is none.
    func load() throws(SessionStoreError) -> FiresioSession?
    /// Replaces the stored session.
    func save(_ session: FiresioSession) throws(SessionStoreError)
    /// Removes the stored session; removing nothing is not an error.
    func clear() throws(SessionStoreError)
}

/// A `SessionStore` in memory (tests, previews). It can act locked or refuse writes.
public final class InMemorySessionStore: SessionStore {
    private struct State: Sendable {
        var session: FiresioSession?
        var locked = false
        var refusesWrites = false
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(_ session: FiresioSession? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(session: session))
    }

    /// The session held now, read without the `locked` rule (for tests).
    public var session: FiresioSession? {
        state.withLock { $0.session }
    }

    /// Makes `load` throw `.locked` (as the Keychain before the first unlock).
    public func setLocked(_ locked: Bool) {
        state.withLock { $0.locked = locked }
    }

    /// Makes `save` throw (as a build the Keychain will not write for).
    public func setRefusesWrites(_ refuses: Bool) {
        state.withLock { $0.refusesWrites = refuses }
    }

    public func load() throws(SessionStoreError) -> FiresioSession? {
        let (locked, session) = state.withLock { ($0.locked, $0.session) }
        if locked { throw .locked }
        return session
    }

    public func save(_ session: FiresioSession) throws(SessionStoreError) {
        let refused = state.withLock { state in
            if state.refusesWrites { return true }
            state.session = session
            return false
        }
        if refused { throw .failed(status: -1) }
    }

    public func clear() throws(SessionStoreError) {
        state.withLock { $0.session = nil }
    }
}
