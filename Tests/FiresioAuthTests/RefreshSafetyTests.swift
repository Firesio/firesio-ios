@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// A `BackgroundExecution` that records what ran inside it.
final class RecordingExecution: BackgroundExecution {
    struct State: Sendable {
        var names: [String] = []
        var active = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    var names: [String] { state.withLock { $0.names } }
    var isActive: Bool { state.withLock { $0.active > 0 } }

    func perform<T: Sendable>(_ name: String, _ operation: @Sendable () async -> T) async -> T {
        state.withLock { state in
            state.names.append(name)
            state.active += 1
        }
        let result = await operation()
        state.withLock { $0.active -= 1 }
        return result
    }
}

/// A store that says whether a background task was open when the session was written.
final class ObservingStore: SessionStore {
    private let inner: InMemorySessionStore
    private let execution: RecordingExecution
    private let writes = OSAllocatedUnfairLock(initialState: [Bool]())

    init(_ session: FiresioSession?, execution: RecordingExecution) {
        inner = InMemorySessionStore(session)
        self.execution = execution
    }

    var writesInsideTheTask: [Bool] { writes.withLock { $0 } }
    var session: FiresioSession? { inner.session }

    func load() throws(SessionStoreError) -> FiresioSession? { try inner.load() }

    func save(_ session: FiresioSession) throws(SessionStoreError) {
        writes.withLock { $0.append(execution.isActive) }
        try inner.save(session)
    }

    func clear() throws(SessionStoreError) { try inner.clear() }
}

@Suite("AuthSession: a refresh is not cut in two, and does not lose a session it did not mean to")
struct RefreshSafetyTests {
    @Test("the refresh and the store write run inside the background task; a session read from the store opens none")
    func backgroundTask() async throws {
        let backend = AuthBackend()
        let execution = RecordingExecution()
        let store = ObservingStore(storedSession(), execution: execution)
        let session = AuthSession(
            configuration: backend.server.configuration(),
            bootstrap: .whenNeeded,
            store: store,
            attestor: FakeAttestor(),
            options: AuthSession.Options(channel: { .sandbox }, now: { Date(timeIntervalSince1970: 1_800_000_000) }, backgroundExecution: execution),
            events: FiresioEvents(),
            urlSession: backend.server.session
        )
        _ = try await session.refresh()
        #expect(execution.names == ["firesio.session.refresh"])
        #expect(store.writesInsideTheTask == [true])
        #expect(execution.isActive == false)
        #expect(store.session?.refreshToken == "r2")
    }

    @Test("an answer lost on the way is asked again at once with the same refresh token, and the pair is stored")
    func lostAnswer() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let server = FakeServer { _ in
            let attempt = attempts.withLock { count in
                count += 1
                return count
            }
            // The server rotated on the first call; its answer never arrived. The second, with the
            // same token, is answered with the same pair (the server's replay inside its grace).
            return attempt == 1 ? .failing(.networkConnectionLost) : .json(200, sessionJSON(access: "a2", refresh: "r2"))
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(server, store: store)
        let fresh = try await auth.refresh()
        #expect(fresh.refreshToken == "r2")
        #expect(store.session?.refreshToken == "r2")
        #expect(server.requests.compactMap { $0.jsonBody?["refreshToken"] as? String } == ["r1", "r1"])
        #expect(await auth.isSessionLost == false)
    }

    @Test("offline (the request never left) is not asked again at once, and the session stays")
    func offline() async throws {
        let server = FakeServer { _ in .failing(.notConnectedToInternet) }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(server, store: store)
        await #expect(throws: AuthError.request(.transport(.notConnectedToInternet))) { try await auth.refresh() }
        #expect(server.requests.count == 1)
        #expect(await auth.isSessionLost == false)
        #expect(store.session == storedSession())
    }

    @Test("a refused refresh does not mark lost a session that replaced the one it was sent for")
    func movedOnDuringRefresh() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.refreshAnswer = apiError(401, "unauthorized").delayed(by: 0.4)
            $0.apple = .json(200, sessionJSON(account: "acc_apple", authType: "apple", access: "a7", refresh: "r7"))
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)

        let refreshing = Task { try? await auth.refresh() }
        for _ in 0..<200 where backend.requests(to: "auth/refresh").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backend.requests(to: "auth/refresh").count == 1)
        let outcome = try await auth.signInWithApple(AppleIDCredential(identityToken: "t"), nonce: AppleNonce(raw: "n"), mode: .signin)
        #expect(outcome.session.account.id == "acc_apple")

        let finished = await refreshing.value
        #expect(finished?.refreshToken == "r7")
        #expect(await auth.isSessionLost == false)
        #expect(await auth.accessToken() == "a7")
        #expect(store.session?.account.id == "acc_apple")
        #expect(await recorder.events().contains(.sessionLost) == false)
    }

    @Test("a refresh that succeeds after the session moved on does not overwrite the newer session")
    func movedOnThenAnswered() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.refreshAnswer = .json(200, sessionJSON(access: "a2", refresh: "r2")).delayed(by: 0.4)
            $0.apple = .json(200, sessionJSON(account: "acc_apple", authType: "apple", access: "a7", refresh: "r7"))
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let refreshing = Task { try? await auth.refresh() }
        for _ in 0..<200 where backend.requests(to: "auth/refresh").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await auth.signInWithApple(AppleIDCredential(identityToken: "t"), nonce: AppleNonce(raw: "n"), mode: .signin)
        #expect(await refreshing.value?.account.id == "acc_apple")
        #expect(store.session?.account.id == "acc_apple")
        #expect(store.session?.refreshToken == "r7")
    }

    @Test("a refresh token past its expiry is not sent: the session is lost at once")
    func expiredRefreshToken() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo, refreshExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)
        await #expect(throws: AuthError.sessionLost) { try await auth.refresh() }
        #expect(backend.requests.isEmpty)
        #expect(await auth.isSessionLost)
        #expect(await recorder.events() == [.sessionLost])
        #expect(store.session != nil)
    }

    @Test("through the app's client: a refresh that cannot be made now surfaces why, not a 401, and the session stays")
    func transientThroughTheClient() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.liveAccess = "a2"
            $0.refreshAnswer = apiError(503, "unavailable")
        }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        let app = backend.server.client(tokens: auth)
        do {
            _ = try await app.send(FiresioRequest(path: "api/v1/items"))
            Issue.record("expected the refresh's failure")
        } catch {
            #expect(error.apiError?.status == 503)
            #expect(error.isTransient)
        }
        #expect(await auth.isSessionLost == false)
    }

    @Test("a stored session that cannot be read is dropped, said so, and exposed")
    func corruptStore() async throws {
        let backend = AuthBackend()
        let corrupt = makeAuth(backend.server, store: CorruptStore())
        #expect(await corrupt.droppedUnreadableSession == false)
        #expect(await corrupt.currentAccount == nil)
        #expect(await corrupt.droppedUnreadableSession)
    }
}

/// A store whose item is not a session.
struct CorruptStore: SessionStore {
    func load() throws(SessionStoreError) -> FiresioSession? { throw .corrupt }
    func save(_ session: FiresioSession) throws(SessionStoreError) {}
    func clear() throws(SessionStoreError) {}
}
