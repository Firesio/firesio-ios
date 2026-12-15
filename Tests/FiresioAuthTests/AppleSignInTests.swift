@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

private let credential = AppleIDCredential(identityToken: "id.token.jwt", authorizationCode: "code", displayName: "Ann Lee")
private let nonce = AppleNonce(raw: "raw-nonce")

@Suite("AuthSession Sign in with Apple")
struct AppleSignInTests {
    @Test("link: the bearer, the raw nonce and the mode are sent; the upgraded account is stored")
    func link() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(200, sessionJSON(authType: "apple", access: "a9", refresh: "r9", more: #","linked":true"#)) }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)

        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .link)
        #expect(outcome.linked)
        #expect(outcome.switchedFrom == nil)
        #expect(outcome.session.account.authType == .apple)

        let sent = try #require(backend.requests(to: "auth/apple").first)
        #expect(sent.header("Authorization") == "Bearer a1")
        let body = try #require(sent.jsonBody)
        #expect(body["identityToken"] as? String == "id.token.jwt")
        #expect(body["nonce"] as? String == "raw-nonce")
        #expect(body["mode"] as? String == "link")
        #expect(body["displayName"] as? String == "Ann Lee")
        #expect(body["authorizationCode"] as? String == "code")
        // Nothing else of Apple's credential was given: nothing else is sent (a nil is left out).
        #expect(Set(body.keys) == ["identityToken", "nonce", "mode", "displayName", "authorizationCode"])
        #expect(store.session?.accessToken == "a9")
        #expect(store.session?.account.authType == .apple)
        #expect(await recorder.events() == [.accountChanged(store.session?.account)])
    }

    @Test("sends everything Apple's credential gave: the code, the name in parts, the address, the real-user status")
    func sendsAppleData() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(201, sessionJSON(authType: "apple", access: "a9", refresh: "r9")) }
        let auth = makeAuth(backend)
        let full = AppleIDCredential(
            identityToken: "id.token.jwt", authorizationCode: "c0de", displayName: "Una Nguyen",
            givenName: "Una", familyName: "Nguyen", email: "una@privaterelay.appleid.com", realUserStatus: 2
        )
        _ = try await auth.signInWithApple(full, nonce: nonce, mode: .auto)
        let body = try #require(backend.requests(to: "auth/apple").first?.jsonBody)
        #expect(body["authorizationCode"] as? String == "c0de")
        #expect(body["givenName"] as? String == "Una")
        #expect(body["familyName"] as? String == "Nguyen")
        #expect(body["email"] as? String == "una@privaterelay.appleid.com")
        #expect(body["realUserStatus"] as? Int == 2)
        #expect(body["displayName"] as? String == "Una Nguyen")
    }

    @Test("auto sends the first-launch profile (the one given, else options.profile); link and signin never do")
    func sendsProfileWithAuto() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(201, sessionJSON(authType: "apple", access: "a9", refresh: "r9")) }
        let auth = makeAuth(backend, profile: ["shop": .string("Default Shop")])
        _ = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto)
        _ = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto, profile: ["shop": .string("Una's Bakery")])
        _ = try await auth.signInWithApple(credential, nonce: nonce, mode: .signin, profile: ["shop": .string("Una's Bakery")])
        _ = try await auth.signInWithApple(credential, nonce: nonce, mode: .link, profile: ["shop": .string("Una's Bakery")])
        let bodies = backend.requests(to: "auth/apple").map { $0.jsonBody?["profile"] as? [String: String] }
        #expect(bodies == [["shop": "Default Shop"], ["shop": "Una's Bakery"], nil, nil])
    }

    @Test("link without a session makes the anonymous account first")
    func linkBootstraps() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(200, sessionJSON(authType: "apple", access: "a9", refresh: "r9", more: #","linked":true"#)) }
        let auth = makeAuth(backend)
        _ = try await auth.signInWithApple(credential, nonce: nonce, mode: .link)
        #expect(backend.requests.map(\.path) == ["/api/v1/auth/challenge", "/api/v1/auth/anonymous", "/api/v1/auth/apple"])
        #expect(backend.requests.last?.header("Authorization") == "Bearer a1")
    }

    @Test("link to an Apple ID another account has: accountExists, the session is kept")
    func linkConflict() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = apiError(409, "account_exists") }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.accountExists) { try await auth.signInWithApple(credential, nonce: nonce, mode: .link) }
        #expect(store.session == storedSession())
    }

    @Test("signin sends no bearer; no_account is noAccount")
    func signinNoAccount() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = apiError(404, "no_account") }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        await #expect(throws: AuthError.noAccount) { try await auth.signInWithApple(credential, nonce: nonce, mode: .signin) }
        let sent = try #require(backend.requests(to: "auth/apple").first)
        #expect(sent.header("Authorization") == nil)
        #expect(sent.jsonBody?["mode"] as? String == "signin")
    }

    @Test("signin after sessionLost recovers the account and clears the loss")
    func signinRecovers() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.refreshAnswer = apiError(401, "unauthorized")
            $0.apple = .json(200, sessionJSON(account: "acc_apple", authType: "apple", access: "a7", refresh: "r7"))
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        await #expect(throws: AuthError.sessionLost) { try await auth.refresh() }
        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .signin)
        #expect(outcome.session.account.id == "acc_apple")
        #expect(await auth.isSessionLost == false)
        #expect(await auth.accessToken() == "a7")
        #expect(store.session?.account.id == "acc_apple")
    }

    @Test("auto: an Apple ID another account has switches to it and names the account left")
    func autoSwitch() async throws {
        let backend = AuthBackend()
        backend.update {
            $0.apple = .json(200, sessionJSON(account: "acc_apple", authType: "apple", access: "a8", refresh: "r8", more: #","switchedFrom":"acc_1""#))
        }
        let store = InMemorySessionStore(storedSession())
        let auth = makeAuth(backend, store: store)
        let recorder = EventRecorder(auth)
        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto, displayName: "Ann")
        #expect(outcome.switchedFrom == "acc_1")
        #expect(outcome.linked == false)
        #expect(store.session?.account.id == "acc_apple")
        let sent = try #require(backend.requests(to: "auth/apple").first)
        #expect(sent.header("Authorization") == "Bearer a1")
        #expect(sent.jsonBody?["mode"] as? String == "auto")
        #expect(sent.jsonBody?["displayName"] as? String == "Ann")
        #expect(await recorder.events() == [.accountChanged(store.session?.account)])
    }

    @Test("auto with no session sends no bearer and makes no anonymous account first")
    func autoWithoutSession() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = .json(201, sessionJSON(account: "acc_new", authType: "apple", access: "a5", refresh: "r5")) }
        let auth = makeAuth(backend)
        let outcome = try await auth.signInWithApple(credential, nonce: nonce, mode: .auto)
        #expect(outcome.session.account.id == "acc_new")
        #expect(backend.requests.map(\.path) == ["/api/v1/auth/apple"])
        #expect(backend.requests[0].header("Authorization") == nil)
    }

    @Test("apple_token_invalid is its own error, and no refresh is tried for it")
    func invalidToken() async throws {
        let backend = AuthBackend()
        backend.update { $0.apple = apiError(401, "apple_token_invalid") }
        let auth = makeAuth(backend, store: InMemorySessionStore(storedSession()))
        await #expect(throws: AuthError.appleTokenInvalid) { try await auth.signInWithApple(credential, nonce: nonce, mode: .link) }
        #expect(backend.requests(to: "auth/refresh").isEmpty)
        #expect(backend.requests(to: "auth/apple").count == 1)
    }
}

@Suite("Auth values")
struct AuthValueTests {
    @Test("the nonce: Apple gets the SHA-256 hex of the raw value the server gets")
    func nonceHash() {
        #expect(AppleNonce(raw: "abc").hashed == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let first = AppleNonce.make()
        let second = AppleNonce.make()
        #expect(first.raw.count == 43)
        #expect(first.raw != second.raw)
        #expect(first.raw.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(first.hashed == AppleNonce.sha256Hex(first.raw))
    }

    @Test("a session answer decodes without extra, and its description shows no token")
    func sessionDecoding() throws {
        let text = #"{"account":{"id":"u1","authType":"passkey","displayName":"A","createdAt":5},"accessToken":"secret_a","accessExpiresAt":10,"refreshToken":"secret_r","refreshExpiresAt":20}"#
        let session = try FiresioJSON.makeDecoder().decode(FiresioSession.self, from: Data(text.utf8))
        #expect(session.extra.isEmpty)
        #expect(session.account.authType.rawValue == "passkey")
        #expect(!session.description.contains("secret"))
        #expect(!String(reflecting: session).contains("secret"))
        let again = try FiresioJSON.makeDecoder().decode(FiresioSession.self, from: FiresioJSON.makeEncoder().encode(session))
        #expect(again == session)
    }

    @Test("access expiry with a leeway")
    func expiry() {
        let session = storedSession(accessExpiresAt: 1_000_000)
        #expect(session.accessExpired(at: Date(timeIntervalSince1970: 1_000), leeway: 0))
        #expect(!session.accessExpired(at: Date(timeIntervalSince1970: 900), leeway: 0))
        #expect(session.accessExpired(at: Date(timeIntervalSince1970: 950), leeway: 60))
    }

    @Test("the channel: Production is app_store, anything else sandbox; TestFlight's receipt is sandbox")
    func channel() async {
        #expect(AppStoreChannel.channel(ofEnvironment: "Production") == .appStore)
        #expect(AppStoreChannel.channel(ofEnvironment: "Sandbox") == .sandbox)
        #expect(AppStoreChannel.channel(ofEnvironment: "Xcode") == .sandbox)
        #expect(AppStoreChannel.channel(receiptName: "sandboxReceipt") == .sandbox)
        #expect(AppStoreChannel.channel(receiptName: "receipt") == .appStore)
        #expect(await AppStoreChannel.detect() == .sandbox)
    }

    @Test("the refusing attestor: unsupported sends nothing, failed asks the challenge and fails; neither makes an account")
    func refusingAttestor() async throws {
        let backend = AuthBackend()
        let store = InMemorySessionStore()
        let unsupported = makeAuth(backend, store: store, attestor: RefusingDeviceAttestor())
        await #expect(throws: AuthError.attestationUnsupported) { try await unsupported.bootstrap() }
        #expect(backend.requests.isEmpty)

        let failing = makeAuth(backend, store: store, attestor: RefusingDeviceAttestor(.failed))
        let recorder = EventRecorder(failing)
        await #expect(throws: AuthError.attestationFailed) { try await failing.bootstrap() }
        #expect(backend.requests.map(\.path) == ["/api/v1/auth/challenge"])
        #expect(backend.requests(to: "auth/anonymous").isEmpty)
        #expect(store.session == nil)
        #expect(await recorder.events() == [.bootstrapFailed(.attestationFailed)])
        #expect(!RefusingDeviceAttestor().isSupported)
        #expect(RefusingDeviceAttestor(.failed).isSupported)
    }

    @Test("the development attestor exists only in Debug and attests without Apple")
    func developmentAttestor() async throws {
        let attestor = UnattestedDevelopmentAttestor()
        #expect(attestor.isSupported)
        let key = try await attestor.generateKey()
        #expect(Data(base64Encoded: key)?.count == 32)
        #expect(try await attestor.attestKey(key, clientDataHash: Data()) == Data("development".utf8))
    }

    @Test("AuthStatus follows the session")
    @MainActor
    func status() async throws {
        let backend = AuthBackend()
        let auth = makeAuth(backend)
        let status = AuthStatus(session: auth)
        try await auth.bootstrap()
        try await Task.sleep(for: .milliseconds(100))
        #expect(status.account?.id == "acc_1")
        await auth.logout()
        try await Task.sleep(for: .milliseconds(100))
        #expect(status.account == nil)
    }
}
