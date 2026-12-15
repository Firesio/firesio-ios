@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

@Suite("AuthSession refresh, logout and deletion")
struct SessionTests {
    @Test("refresh rotates both tokens, stores them, and sends the newest refresh token next time")
    func rotation() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)

        let first = try await auth.refresh()
        #expect(first.accessToken == "a2")
        #expect(store.session?.accessToken == "a2")
        #expect(store.session?.refreshToken == "r2")
        try await auth.refresh()
        #expect(store.session?.refreshToken == "r3")
        let sent = backend.requests(to: "auth/refresh")
        #expect(sent.map { $0.jsonBody?["refreshToken"] as? String } == ["r1", "r2"])
        #expect(sent.allSatisfy { $0.header("Authorization") == nil })
    }

    @Test("concurrent refreshes share one call")
    func singleFlight() async throws {
        let backend = AuthBackend()
        backend.update { $0.refreshDelayMs = 200 }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        let tokens = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
            for _ in 0..<6 { group.addTask { try? await auth.refresh().accessToken } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(tokens == Array(repeating: "a2", count: 6))
        #expect(backend.requests(to: "auth/refresh").count == 1)
    }

    @Test("the app's client: a 401 refreshes through the session once and retries with the new token")
    func clientRefresh() async throws {
        let backend = AuthBackend()
        backend.update { $0.liveAccess = "a2" }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        let app = backend.server.client(tokens: auth)
        let answer = try await app.send(FiresioRequest(path: "api/v1/items"), decoding: OK.self)
        #expect(answer.ok)
        #expect(backend.requests.map(\.path) == ["/api/v1/items", "/api/v1/auth/refresh", "/api/v1/items"])
        #expect(backend.requests.last?.header("Authorization") == "Bearer a2")
    }

    @Test("an access token about to expire is refreshed before it is sent")
    func proactiveRefresh() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession(accessExpiresAt: longAgo)))
        #expect(await auth.accessToken() == "a2")
        #expect(backend.requests(to: "auth/refresh").count == 1)
    }

    @Test("a refused refresh: sessionLost, no new account, the account is still known")
    func refusedRefresh() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.liveAccess = nil
            $0.refreshAnswer = apiError(401, "unauthorized")
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)
        let app = backend.server.client(tokens: auth)

        await #expect(throws: FiresioError.self) { try await app.send(FiresioRequest(path: "api/v1/items")) }
        #expect(await auth.isSessionLost)
        #expect(await recorder.events() == [.sessionLost])

        await #expect(throws: FiresioError.notAuthenticated) { try await app.send(FiresioRequest(path: "api/v1/items")) }
        #expect(await auth.accessToken() == nil)
        await #expect(throws: AuthError.sessionLost) { try await auth.bootstrap() }
        #expect(backend.requests(to: "auth/anonymous").isEmpty)
        #expect(backend.requests(to: "auth/challenge").isEmpty)
        #expect(backend.requests(to: "auth/refresh").count == 1)
        #expect(await auth.currentAccount?.id == "acc_1")
        #expect(store.session?.account.id == "acc_1")
    }

    @Test("a refresh that fails for another reason keeps the session")
    func transientRefreshFailure() async throws {
        let backend = AuthBackend()
        backend.update { $0.refreshAnswer = apiError(503, "unavailable") }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        let recorder = EventRecorder(auth)
        do {
            try await auth.refresh()
            Issue.record("refresh should fail")
        } catch {
            #expect(error.isUnauthorized == false)
            if case .request(let failure) = error { #expect(failure.apiError?.status == 503) } else { Issue.record("unexpected \(error)") }
        }
        #expect(await auth.isSessionLost == false)
        #expect(await auth.accessToken() == "a1")
        #expect(await recorder.events().isEmpty)
    }

    @Test("logout revokes on the server, then clears the store")
    func logout() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)
        #expect(await auth.logout())
        #expect(backend.requests(to: "auth/logout").first?.header("Authorization") == "Bearer a1")
        #expect(store.session == nil)
        #expect(await auth.currentAccount == nil)
        #expect(await recorder.events() == [.accountChanged(nil)])
    }

    @Test("logout offline still clears the store, and says the server did not confirm")
    func logoutOffline() async throws {
        let backend = AuthBackend()
        backend.update { $0.logout = apiError(500, "internal_error") }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        #expect(await auth.logout() == false)
        #expect(store.session == nil)
    }

    @Test("delete account: confirm and the Apple code are sent, the session goes, nothing is made")
    func deleteAccount() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        try await auth.deleteAccount(appleAuthorizationCode: "code_1")
        let sent = try #require(backend.requests(to: "account").first)
        #expect(sent.method == "DELETE")
        #expect(sent.header("Authorization") == "Bearer a1")
        #expect(sent.jsonBody?["confirm"] as? Bool == true)
        #expect(sent.jsonBody?["appleAuthorizationCode"] as? String == "code_1")
        #expect(store.session == nil)
        #expect(backend.requests(to: "auth/anonymous").isEmpty)
    }

    @Test("delete account answered 401 (already deleted, tokens dead) is done, and no sessionLost is told")
    func deleteAfterDeletion() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.delete = apiError(401, "unauthorized")
            $0.refreshAnswer = apiError(401, "unauthorized")
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)
        try await auth.deleteAccount()
        #expect(store.session == nil)
        #expect(await auth.isSessionLost == false)
        #expect(await recorder.events() == [.accountChanged(nil)])
        #expect(backend.requests(to: "auth/anonymous").isEmpty)
        #expect(backend.requests(to: "account").first?.jsonBody?["appleAuthorizationCode"] == nil)
    }

    @Test("delete account with no session is noSession; a failure keeps the session")
    func deleteFailures() async throws {
        let backend = AuthBackend()
        await #expect(throws: AuthError.noSession) { try await makeAuth(backend).deleteAccount() }

        backend.update { $0.delete = apiError(500, "internal_error") }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.self) { try await auth.deleteAccount() }
        #expect(store.session != nil)
    }

    @Test("reloadAccount stores the account and extra of GET /me")
    func reload() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let account = try await auth.reloadAccount()
        #expect(account.displayName == "Ann")
        #expect(store.session?.extra["shop"] == .string("s1"))
        #expect(store.session?.accessToken == "a1")
    }
}
