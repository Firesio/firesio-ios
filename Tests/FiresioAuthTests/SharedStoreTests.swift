@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// A server that behaves like the real one about refresh tokens: only the newest works, and an older
/// one coming back is theft, which revokes the whole family (every later call is a 401).
final class StrictServer: Sendable {
    struct State: Sendable {
        var generation = 1
        var revoked = false
        var refreshTokensSent: [String] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let server: FakeServer

    init() {
        let state = state
        server = FakeServer { request in
            if request.path == "/api/v1/auth/refresh" {
                let sent = request.jsonBody?["refreshToken"] as? String ?? ""
                return state.withLock { state in
                    state.refreshTokensSent.append(sent)
                    guard !state.revoked, sent == "r\(state.generation)" else {
                        state.revoked = true
                        return apiError(401, "unauthorized")
                    }
                    state.generation += 1
                    return .json(200, sessionJSON(access: "a\(state.generation)", refresh: "r\(state.generation)"))
                }
            }
            return state.withLock { $0.revoked }
                ? apiError(401, "unauthorized")
                : .json(200, #"{"ok":true}"#)
        }
    }

    var revoked: Bool { state.withLock { $0.revoked } }
    var refreshTokensSent: [String] { state.withLock { $0.refreshTokensSent } }
}

/// Two processes of one app (the app and its share extension) over one Keychain item.
@Suite("AuthSession: another process sharing the store rotated the session")
struct SharedStoreTests {
    @Test("the stored pair is used when its access token is good: the old refresh token is never sent again")
    func adoptsInsteadOfRefreshing() async throws {
        let strict = StrictServer()
        let store = InMemorySessionStore(storedSession())
        let app = makeAuth(strict.server, store: store)
        let share = makeAuth(strict.server, store: store)
        #expect(await app.currentSession?.refreshToken == "r1")
        #expect(await share.currentSession?.refreshToken == "r1")

        _ = try await share.refresh()
        #expect(store.session?.refreshToken == "r2")

        // The app still holds r1 in memory and refreshes (a minute later, past the server's grace).
        let fresh = try await app.refresh()
        #expect(fresh.refreshToken == "r2")
        #expect(fresh.accessToken == "a2")
        #expect(strict.refreshTokensSent == ["r1"])
        #expect(strict.revoked == false)
        #expect(await app.isSessionLost == false)
        #expect(store.session?.refreshToken == "r2")
    }

    @Test("an expired in-memory token meets the stored fresh one at accessToken(), with no call")
    func accessTokenAdopts() async throws {
        let strict = StrictServer()
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let app = makeAuth(strict.server, store: store)
        let share = makeAuth(strict.server, store: store)
        #expect(await app.currentSession?.accessToken == "a1")

        #expect(await share.accessToken() == "a2")
        #expect(await app.accessToken() == "a2")
        #expect(strict.refreshTokensSent == ["r1"])
        #expect(strict.revoked == false)
    }

    @Test("the stored pair is read at every call: a fresh access token is picked up without any 401")
    func accessTokenSeesTheStore() async throws {
        let strict = StrictServer()
        let store = InMemorySessionStore(storedSession())
        let app = makeAuth(strict.server, store: store)
        #expect(await app.accessToken() == "a1")
        try store.save(storedSession(access: "a5", refresh: "r5"))
        #expect(await app.accessToken() == "a5")
        #expect(strict.refreshTokensSent.isEmpty)
    }

    @Test("a stored pair that is expired too is rotated from, not the one in memory")
    func rotatesFromTheStoredPair() async throws {
        let strict = StrictServer()
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let app = makeAuth(strict.server, store: store)
        #expect(await app.currentSession?.refreshToken == "r1")
        // The other process rotated to r2 (its access token already expired: a long background gap).
        try store.save(storedSession(access: "a2", refresh: "r2", accessExpiresAt: longAgo + 1))
        strict.state.withLock { $0.generation = 2 }

        let fresh = try await app.refresh()
        #expect(fresh.refreshToken == "r3")
        #expect(strict.refreshTokensSent == ["r2"])
        #expect(strict.revoked == false)
    }

    @Test("another account in the store is not adopted, and an older pair never replaces a newer one")
    func guards() async throws {
        let strict = StrictServer()
        let store = InMemorySessionStore(storedSession(access: "a1", refresh: "r1"))
        let app = makeAuth(strict.server, store: store)
        #expect(await app.accessToken() == "a1")

        try store.save(storedSession(account: "acc_other", access: "ax", refresh: "rx"))
        #expect(await app.accessToken() == "a1")

        // A write that was refused earlier left an OLDER pair in the store than the one in memory.
        try store.save(storedSession(access: "old", refresh: "r0", accessExpiresAt: farFuture - 1))
        #expect(await app.accessToken() == "a1")
        #expect(await app.currentSession?.refreshToken == "r1")
    }

    @Test("a request rejected with a token that was already replaced takes the current one without rotating")
    func notToldTwice() async throws {
        let strict = StrictServer()
        let auth = makeAuth(strict.server, store: InMemorySessionStore(storedSession()))
        #expect(await auth.refreshToken(replacing: "a0") == .refreshed("a1"))
        #expect(strict.refreshTokensSent.isEmpty)
        #expect(await auth.refreshToken(replacing: "a1") == .refreshed("a2"))
        #expect(strict.refreshTokensSent == ["r1"])
        #expect(await auth.refreshToken(replacing: "a1") == .refreshed("a2"))
        #expect(strict.refreshTokensSent == ["r1"])
    }

    @Test("adopting a pair another process stored writes nothing back to the store")
    func noWriteBack() async throws {
        let store = CountingStore(storedSession())
        let strict = StrictServer()
        let app = makeAuth(strict.server, store: store)
        #expect(await app.accessToken() == "a1")
        try store.save(storedSession(access: "a2", refresh: "r2"))
        let saves = store.saves
        #expect(await app.accessToken() == "a2")
        #expect(store.saves == saves)
    }
}

/// A store that counts how often it is written.
final class CountingStore: SessionStore {
    private let inner: InMemorySessionStore
    private let count = OSAllocatedUnfairLock(initialState: 0)

    init(_ session: FiresioSession? = nil) {
        inner = InMemorySessionStore(session)
    }

    var saves: Int { count.withLock { $0 } }

    func load() throws(SessionStoreError) -> FiresioSession? { try inner.load() }

    func save(_ session: FiresioSession) throws(SessionStoreError) {
        count.withLock { $0 += 1 }
        try inner.save(session)
    }

    func clear() throws(SessionStoreError) { try inner.clear() }
}
