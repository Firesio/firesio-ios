import CryptoKit
@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

@Suite("AuthSession bootstrap")
struct BootstrapTests {
    @Test("whenNeeded: nothing at start; the first call that needs a session makes the account, then is sent with it")
    func lazyBootstrap() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore()
        let attestor = FakeAttestor()
        let auth = makeAuth(backend, store: store, attestor: attestor)
        let recorder = EventRecorder(auth)

        #expect(await auth.start() == nil)
        #expect(backend.requests.isEmpty)

        let app = backend.server.client(tokens: auth)
        let answer = try await app.send(FiresioRequest(path: "api/v1/items"), decoding: OK.self)
        #expect(answer.ok)
        #expect(backend.requests.map(\.path) == ["/api/v1/auth/challenge", "/api/v1/auth/anonymous", "/api/v1/items"])
        #expect(backend.requests[0].header("Authorization") == nil)
        #expect(backend.requests[1].header("Authorization") == nil)
        #expect(backend.requests[2].header("Authorization") == "Bearer a1")

        let body = try #require(backend.requests[1].jsonBody)
        #expect(body["keyId"] as? String == "key1")
        #expect(body["attestation"] as? String == Data("att-key1".utf8).base64EncodedString())
        #expect(body["challenge"] as? String == "ch1")
        #expect(body["channel"] as? String == "sandbox")
        #expect(body["deviceLabel"] as? String == "Test phone")
        #expect(body["profile"] == nil)
        #expect(await attestor.hashes == [Data(SHA256.hash(data: Data("ch1".utf8)))])

        #expect(store.session?.accessToken == "a1")
        #expect(store.session?.refreshToken == "r1")
        #expect(await recorder.events() == [.accountChanged(store.session?.account)])
    }

    @Test("atLaunch: start makes the account at once and returns it")
    func eagerBootstrap() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend, bootstrap: .atLaunch)
        let account = await auth.start()
        #expect(account?.id == "acc_1")
        #expect(account?.authType == .anonymous)
        #expect(backend.requests.count == 2)
    }

    @Test("a stored session is used as is: no request at start")
    func usesStoredSession() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend, bootstrap: .atLaunch, store: InMemorySessionStore(storedSession()))
        #expect(await auth.start()?.id == "acc_1")
        #expect(backend.requests.isEmpty)
        #expect(await auth.accessToken() == "a1")
    }

    @Test("concurrent callers share one bootstrap")
    func sharedBootstrap() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend)
        let tokens = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
            for _ in 0..<5 { group.addTask { await auth.accessToken() } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(tokens == Array(repeating: "a1", count: 5))
        #expect(backend.requests(to: "auth/anonymous").count == 1)
    }

    @Test("key_taken: a new challenge and a NEW key, then the account")
    func keyTakenRetry() async throws {
        let backend = AuthBackend()
        backend.update { $0.anonymousAnswers = [apiError(409, "key_taken")] }
        let attestor = FakeAttestor()
        let auth = makeAuth(backend, attestor: attestor)
        let session = try await auth.bootstrap()
        #expect(session.account.id == "acc_1")
        #expect(await attestor.keys == ["key1", "key2"])
        let sent = backend.requests(to: "auth/anonymous").compactMap { $0.jsonBody }
        #expect(sent.map { $0["keyId"] as? String } == ["key1", "key2"])
        #expect(sent.map { $0["challenge"] as? String } == ["ch1", "ch2"])
    }

    @Test("key_taken on every try gives up with keyTaken and stores nothing")
    func keyTakenExhausted() async throws {
        let backend = AuthBackend()
        backend.update { $0.anonymousAnswers = Array(repeating: apiError(409, "key_taken"), count: 5) }
        let store = InMemorySessionStore()
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.keyTaken) { try await auth.bootstrap() }
        #expect(backend.requests(to: "auth/anonymous").count == 3)
        #expect(store.session == nil)
    }

    @Test("a device without App Attest is told, and no request is sent")
    func unsupported() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend, attestor: FakeAttestor(supported: false))
        let recorder = EventRecorder(auth)
        await #expect(throws: AuthError.attestationUnsupported) { try await auth.bootstrap() }
        #expect(await auth.accessToken() == nil)
        #expect(backend.requests.isEmpty)
        #expect(await recorder.events() == [.bootstrapFailed(.attestationUnsupported), .bootstrapFailed(.attestationUnsupported)])

        let app = backend.server.client(tokens: auth)
        await #expect(throws: FiresioError.notAuthenticated) { try await app.send(FiresioRequest(path: "api/v1/items")) }
    }

    @Test("503 attestation_unavailable and 401 attestation_invalid are their own errors and store nothing")
    func serverRefusals() async throws {
        let backend = AuthBackend()
        backend.update { $0.anonymousAnswers = [apiError(503, "attestation_unavailable"), apiError(401, "attestation_invalid")] }
        let store = InMemorySessionStore()
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.attestationUnavailable) { try await auth.bootstrap() }
        await #expect(throws: AuthError.attestationInvalid) { try await auth.bootstrap() }
        #expect(store.session == nil)
        #expect(backend.requests(to: "auth/refresh").isEmpty)
    }

    @Test("a locked Keychain makes no account in place of the one it may hold")
    func lockedStore() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore(storedSession())
        store.setLocked(true)
        let auth = makeAuth(backend, bootstrap: .atLaunch, store: store)
        #expect(await auth.start() == nil)
        await #expect(throws: AuthError.storeUnreadable) { try await auth.bootstrap() }
        #expect(await auth.accessToken() == nil)
        #expect(backend.requests.isEmpty)

        store.setLocked(false)
        #expect(await auth.accessToken() == "a1")
        #expect(backend.requests.isEmpty)
    }

    @Test("a store that refuses to write still keeps the session for this run: one account, not one per call")
    func refusingStore() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore()
        store.setRefusesWrites(true)
        let auth = makeAuth(backend, store: store)
        #expect(await auth.accessToken() == "a1")
        #expect(await auth.accessToken() == "a1")
        #expect(backend.requests(to: "auth/anonymous").count == 1)
    }

    @Test("startNewAccount replaces a lost session only when the app asks")
    func startNewAccount() async throws {
        let backend = AuthBackend()
        backend.update { $0.refreshAnswer = apiError(401, "unauthorized") }
        let store = InMemorySessionStore(storedSession(account: "acc_old"))
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.sessionLost) { try await auth.refresh() }
        #expect(await auth.accessToken() == nil)
        #expect(backend.requests(to: "auth/anonymous").isEmpty)

        let fresh = try await auth.startNewAccount()
        #expect(fresh.account.id == "acc_1")
        #expect(await auth.isSessionLost == false)
        #expect(store.session?.account.id == "acc_1")
    }
}
