@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

private let credential = AppleIDCredential(identityToken: "id.token.jwt", authorizationCode: "code", userID: "apple.user.1")
private let nonce = AppleNonce(raw: "raw-nonce")
private let appleSession = sessionJSON(account: "acc_apple", authType: "apple", access: "a7", refresh: "r7")

@Suite("AuthSession: deleting the account")
struct DeleteAccountTests {
    @Test("the access token is expiring and its refresh is refused: sessionLost, nothing sent, the session is kept")
    func refusedPreRefresh() async throws {
        let backend = AuthBackend()
        backend.update { $0.refreshAnswer = apiError(401, "unauthorized") }
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)

        await #expect(throws: AuthError.sessionLost) { try await auth.deleteAccount() }
        #expect(backend.requests(to: "account").isEmpty)
        #expect(store.session != nil)
        #expect(store.session?.account.id == "acc_1")
        #expect(await auth.isSessionLost)
        #expect(await auth.currentAccount?.id == "acc_1")
        // The app is told, so it sends the person through Apple sign-in first.
        #expect(await recorder.events() == [.sessionLost])
    }

    @Test("a refresh that fails for a reason that passes keeps the session and sends nothing")
    func transientPreRefresh() async throws {
        let backend = AuthBackend()
        backend.update { $0.refreshAnswer = apiError(503, "unavailable") }
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.self) { try await auth.deleteAccount() }
        #expect(backend.requests(to: "account").isEmpty)
        #expect(store.session != nil)
        #expect(await auth.isSessionLost == false)
    }

    @Test("an expiring access token is refreshed first, and the DELETE goes with the new one")
    func refreshedFirst() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)
        try await auth.deleteAccount()
        #expect(backend.requests.map(\.path) == ["/api/v1/auth/refresh", "/api/v1/account"])
        #expect(backend.requests(to: "account").first?.header("Authorization") == "Bearer a2")
        #expect(store.session == nil)
    }

    @Test("a 401 to the DELETE itself, sent with a good token, is a deletion that already went through")
    func deleteAnswered401() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.delete = apiError(401, "unauthorized")
            $0.refreshAnswer = apiError(401, "unauthorized")
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        try await auth.deleteAccount()
        #expect(backend.requests(to: "account").count == 1)
        #expect(backend.requests(to: "account").first?.header("Authorization") == "Bearer a1")
        #expect(store.session == nil)
    }
}

@Suite("AuthSession: Sign in with Apple on a session that is gone")
struct StaleAutoTests {
    @Test("auto: the access token is expiring, its refresh is refused: the first tap goes the way a new device does")
    func staleSessionFirstTap() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.refreshAnswer = apiError(401, "unauthorized")
            $0.apple = .json(201, appleSession)
        }
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)

        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto)
        #expect(outcome.session.account.id == "acc_apple")
        let sent = try #require(backend.requests(to: "auth/apple").first)
        #expect(backend.requests(to: "auth/apple").count == 1)
        #expect(sent.header("Authorization") == nil)
        #expect(sent.jsonBody?["channel"] as? String == "sandbox")
        #expect(backend.requests(to: "auth/refresh").count == 1)
        #expect(await auth.isSessionLost == false)
        #expect(store.session?.account.id == "acc_apple")
    }

    @Test("auto: a refresh token known to be expired is never sent")
    func expiredRefreshToken() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(201, appleSession) }
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo, refreshExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)
        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto)
        #expect(outcome.session.account.id == "acc_apple")
        #expect(backend.requests(to: "auth/refresh").isEmpty)
        #expect(backend.requests(to: "auth/apple").first?.header("Authorization") == nil)
    }

    @Test("auto: a refresh that fails for a reason that passes is NOT a reason to make another account")
    func transientRefresh() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.refreshAnswer = apiError(503, "unavailable")
            $0.apple = .json(201, appleSession)
        }
        let store = InMemorySessionStore(storedSession(accessExpiresAt: longAgo))
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.self) { try await auth.signInWithApple(credential, nonce: nonce, mode: .auto) }
        #expect(backend.requests(to: "auth/apple").isEmpty)
        #expect(store.session?.account.id == "acc_1")
        #expect(await auth.isSessionLost == false)
    }

    @Test("auto: a bearer the server refuses, whose refresh is refused too, is sent again without it")
    func refusedBearer() async throws {
        let server = FakeServer { request in
            switch request.path {
            case "/api/v1/auth/refresh": apiError(401, "unauthorized")
            case "/api/v1/auth/apple":
                request.header("Authorization") == nil ? .json(201, appleSession) : apiError(401, "unauthorized")
            default: apiError(404, "not_found")
            }
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(server, store: store)
        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto)
        #expect(outcome.session.account.id == "acc_apple")
        let sent = server.requests.filter { $0.path == "/api/v1/auth/apple" }
        #expect(sent.map { $0.header("Authorization") != nil } == [true, false])
        #expect(sent.last?.jsonBody?["channel"] as? String == "sandbox")
        #expect(sent.last?.jsonBody?["identityToken"] as? String == "id.token.jwt")
        #expect(await auth.isSessionLost == false)
    }

    @Test("link on a lost session still says so (sign in with the Apple ID instead)")
    func linkOnLostSession() async throws {
        let backend = AuthBackend()
        backend.update { $0.refreshAnswer = apiError(401, "unauthorized") }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession(accessExpiresAt: longAgo)))
        await #expect(throws: AuthError.sessionLost) { try await auth.signInWithApple(credential, nonce: nonce, mode: .link) }
        #expect(backend.requests(to: "auth/apple").isEmpty)
    }
}

@Suite("AuthSession: logout hooks and bootstrap backoff")
struct LogoutAndBackoffTests {
    @Test("a hook runs while the session still works, before the server is asked to end it")
    func hookRunsFirst() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        await auth.beforeLogout {
            let live = await auth.currentSession?.accessToken
            let logouts = backend.requests(to: "auth/logout").count
            seen.withLock { $0.append("live=\(live ?? "none") logouts=\(logouts)") }
        }
        #expect(await auth.logout())
        #expect(seen.withLock { $0 } == ["live=a1 logouts=0"])
        #expect(backend.requests(to: "auth/logout").count == 1)
    }

    @Test("a hook that never ends does not hold the logout beyond its timeout")
    func slowHook() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store, configure: { $0.logoutHookTimeout = .milliseconds(100) })
        await auth.beforeLogout { try? await Task.sleep(for: .seconds(30)) }
        let started = ContinuousClock.now
        #expect(await auth.logout())
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(store.session == nil)
    }

    @Test("a logout with no live session runs no hook")
    func noSessionNoHook() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend)
        let ran = OSAllocatedUnfairLock(initialState: false)
        await auth.beforeLogout { ran.withLock { $0 = true } }
        _ = await auth.logout()
        #expect(ran.withLock { $0 } == false)
    }

    @Test("a failed bootstrap that a call started is not repeated at once; an explicit one is, and success resets the wait")
    func bootstrapBackoff() async throws {
        let backend = AuthBackend()
        let clock = TestClock()
        let auth = makeAuth(backend, attestor: RefusingDeviceAttestor(.failed), now: clock.read)
        #expect(await auth.accessToken() == nil)
        #expect(await auth.accessToken() == nil)
        #expect(await auth.accessToken() == nil)
        #expect(backend.requests(to: "auth/challenge").count == 1)

        clock.advance(6)
        #expect(await auth.accessToken() == nil)
        #expect(backend.requests(to: "auth/challenge").count == 2)

        // The wait doubled: 10 seconds now.
        clock.advance(6)
        #expect(await auth.accessToken() == nil)
        #expect(backend.requests(to: "auth/challenge").count == 2)

        await #expect(throws: AuthError.attestationFailed) { try await auth.bootstrap() }
        #expect(backend.requests(to: "auth/challenge").count == 3)
    }

    @Test("a device that cannot attest costs no request, so it is asked again each time")
    func unsupportedIsNotBackedOff() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend, attestor: RefusingDeviceAttestor())
        for _ in 0..<3 { #expect(await auth.accessToken() == nil) }
        #expect(backend.requests.isEmpty)
    }
}

@Suite("AuthSession: the Apple ID's standing")
struct AppleCredentialTests {
    /// Apple, as the test sets it.
    final class FakeApple: AppleCredentialSource {
        private let state = OSAllocatedUnfairLock(initialState: AppleCredentialState.authorized)
        private let asked = OSAllocatedUnfairLock(initialState: [String]())
        private let continuation: AsyncStream<Void>.Continuation
        private let stream: AsyncStream<Void>

        init() {
            (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        }

        var asks: [String] { asked.withLock { $0 } }
        func set(_ value: AppleCredentialState) { state.withLock { $0 = value } }
        func revoke() { continuation.yield() }

        func state(forUserID userID: String) async -> AppleCredentialState {
            asked.withLock { $0.append(userID) }
            return state.withLock { $0 }
        }

        func revocations() -> AsyncStream<Void> { stream }
    }

    private func auth(_ backend: AuthBackend, store: InMemorySessionStore, apple: FakeApple) -> AuthSession {
        makeAuth(backend, store: store, configure: { $0.appleCredentials = apple })
    }

    @Test("the credential's user id is kept with the session (not sent), through a refresh, and read back")
    func keepsTheUserID() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(201, appleSession) }
        let store = InMemorySessionStore()
        let auth = auth(backend, store: store, apple: FakeApple())
        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto)
        #expect(outcome.session.appleUserID == "apple.user.1")
        #expect(store.session?.appleUserID == "apple.user.1")
        #expect(await auth.appleUserID == "apple.user.1")
        let body = try #require(backend.requests(to: "auth/apple").first?.jsonBody)
        #expect(!body.keys.contains("userID") && !body.keys.contains("user"))

        backend.update { $0.refreshAnswer = .json(200, sessionJSON(account: "acc_apple", authType: "apple", access: "a8", refresh: "r8")) }
        try await auth.refresh()
        #expect(store.session?.refreshToken == "r8")
        #expect(store.session?.appleUserID == "apple.user.1")
    }

    @Test("link without an id keeps the one the session had; a switch to another account does not carry it over")
    func linkAndSwitch() async throws {
        let backend = AuthBackend()
        let bare = AppleIDCredential(identityToken: "t")
        backend.update { $0.apple = .json(200, sessionJSON(authType: "apple", access: "a9", refresh: "r9", more: #","linked":true"#)) }
        let linked = auth(backend, store: InMemorySessionStore(storedSession(appleUserID: "apple.user.1")), apple: FakeApple())
        let outcome = try await linked.signInWithApple(bare, nonce: nonce, mode: .link)
        #expect(outcome.session.appleUserID == "apple.user.1")

        backend.update { $0.apple = .json(200, appleSession) }
        let switching = auth(backend, store: InMemorySessionStore(storedSession(appleUserID: "apple.user.1")), apple: FakeApple())
        let switched = try await switching.signInWithApple(bare, nonce: nonce, mode: .auto)
        #expect(switched.session.appleUserID == nil)
    }

    @Test("a revoked Apple ID is published, kept, and mirrored by AuthStatus; the session is not touched")
    @MainActor
    func revoked() async throws {
        let backend = AuthBackend()
        let apple = FakeApple()
        let store = InMemorySessionStore(storedSession(appleUserID: "apple.user.1"))
        let auth = auth(backend, store: store, apple: apple)
        let status = AuthStatus(session: auth)
        let states = auth.appleCredentialStates()
        let received = OSAllocatedUnfairLock(initialState: [AppleCredentialState]())
        let listening = Task { for await state in states { received.withLock { $0.append(state) } } }
        defer { listening.cancel() }

        #expect(await auth.checkAppleCredential() == .authorized)
        apple.set(.revoked)
        #expect(await auth.checkAppleCredential() == .revoked)
        #expect(await auth.appleCredentialState == .revoked)
        #expect(apple.asks == ["apple.user.1", "apple.user.1"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(received.withLock { $0 } == [.authorized, .revoked])
        #expect(status.appleCredentialState == .revoked)
        #expect(status.appleCredentialState?.isRevoked == true)
        #expect(store.session != nil)
        #expect(await auth.isSessionLost == false)
    }

    @Test("an answer of unknown (Apple cannot say) never replaces what was known")
    func unknownKeepsTheLast() async throws {
        let apple = FakeApple()
        apple.set(.revoked)
        let auth = auth(AuthBackend(), store: InMemorySessionStore(storedSession(appleUserID: "u")), apple: apple)
        #expect(await auth.checkAppleCredential() == .revoked)
        apple.set(.unknown)
        #expect(await auth.checkAppleCredential() == .revoked)
        #expect(await auth.appleCredentialState == .revoked)
    }

    @Test("with no Apple ID Apple is not asked")
    func noAppleID() async throws {
        let apple = FakeApple()
        let auth = auth(AuthBackend(), store: InMemorySessionStore(storedSession()), apple: apple)
        #expect(await auth.checkAppleCredential() == nil)
        #expect(apple.asks.isEmpty)
    }

    @Test("start() checks it at launch, and Apple's revocation notification checks it again")
    func atLaunchAndOnNotification() async throws {
        let apple = FakeApple()
        let auth = auth(AuthBackend(), store: InMemorySessionStore(storedSession(appleUserID: "u")), apple: apple)
        await auth.start()
        #expect(await auth.appleCredentialState == .authorized)
        #expect(apple.asks.count == 1)

        apple.set(.revoked)
        apple.revoke()
        for _ in 0..<200 where await auth.appleCredentialState != .revoked {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await auth.appleCredentialState == .revoked)
    }

    @Test("logout forgets the Apple ID's state")
    func logoutForgets() async throws {
        let apple = FakeApple()
        let auth = auth(AuthBackend(), store: InMemorySessionStore(storedSession(appleUserID: "u")), apple: apple)
        await auth.checkAppleCredential()
        #expect(await auth.appleCredentialState == .authorized)
        await auth.logout()
        #expect(await auth.appleCredentialState == nil)
        #expect(await auth.appleUserID == nil)
    }

    @Test("a stored session from before 2.3 (no appleUserID) still decodes, and the id survives a round trip")
    func storedShape() throws {
        let old = Data(sessionJSON(access: "a", refresh: "r").utf8)
        let decoded = try FiresioJSON.makeDecoder().decode(FiresioSession.self, from: old)
        #expect(decoded.appleUserID == nil)
        var withID = decoded
        withID.appleUserID = "u"
        let again = try FiresioJSON.makeDecoder().decode(FiresioSession.self, from: FiresioJSON.makeEncoder().encode(withID))
        #expect(again == withID)
        #expect(!withID.description.contains("u\""))
    }
}
