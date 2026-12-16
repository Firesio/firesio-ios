@testable import FiresioAuth
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing
import os

/// `identity/`:`AuthSession` against every answer of `/api/v1/auth/*`, `/me` and `/account`.
let identityCases: [String: ContractCase] = [
    "identity/challenge": ContractCase(.sends) { fixture in
        // The challenge is read and App Attest signs the SHA-256 of its UTF-8 bytes.
        let created = try Fixtures.named("identity/anonymous-created")
        let router = Router(["POST /api/v1/auth/challenge": [fixture.answer], "POST /api/v1/auth/anonymous": [created.answer]])
        let attestor = ContractAttestor()
        let auth = contractAuth(router.server, attestor: attestor)
        try await auth.bootstrap()
        let challenge = try #require(fixture.bodyValue("challenge")?.stringValue)
        #expect(await attestor.hashes == [clientDataHash(challenge)])
        let sent = router.requests.first { $0.path == "/api/v1/auth/anonymous" }
        #expect(jsonBody(sent).flatMap { if case .object(let body) = $0 { body["challenge"] } else { nil } } == .string(challenge))
        return router.requests
    },
    "identity/anonymous-created": ContractCase { fixture in
        let router = Router(["POST /api/v1/auth/challenge": [challengeAnswer("ch1")], "POST /api/v1/auth/anonymous": [fixture.answer]])
        let store = InMemorySessionStore()
        let auth = contractAuth(router.server, store: store)
        let session = try await auth.bootstrap()
        expectSession(session, fixture)
        #expect(store.session == session)
        let sent = router.requests.first { $0.path == "/api/v1/auth/anonymous" }
        #expect(sent?.header("Authorization") == nil)
        #expect(jsonBody(sent) == .object([
            "keyId": .string("AAAA"), "attestation": .string("AAAA"), "challenge": .string("ch1"), "channel": .string("app_store"),
        ]))
        return router.requests
    },
    "identity/anonymous-attestation-unavailable": ContractCase(.sends) { fixture in
        let router = Router(["POST /api/v1/auth/challenge": [challengeAnswer("challenge")], "POST /api/v1/auth/anonymous": [fixture.answer]])
        let auth = contractAuth(router.server)
        #expect(await authFailure { try await auth.bootstrap() } == .attestationUnavailable)
        #expect(await auth.currentSession == nil)
        return router.requests
    },
    "identity/anonymous-attestation-invalid": ContractCase { fixture in
        // A 401 of a sign-in call is its own refusal: no refresh, nothing made.
        let router = Router(["POST /api/v1/auth/challenge": [challengeAnswer("ch1")], "POST /api/v1/auth/anonymous": [fixture.answer]])
        let store = InMemorySessionStore()
        let auth = contractAuth(router.server, store: store)
        #expect(await authFailure { try await auth.bootstrap() } == .attestationInvalid)
        #expect(store.session == nil)
        #expect(!router.requests.contains { $0.path == "/api/v1/auth/refresh" })
        return router.requests
    },
    "identity/anonymous-key-taken": ContractCase { fixture in
        // key_taken: a new challenge and a NEW key, then the account.
        let created = try Fixtures.named("identity/anonymous-created")
        let router = Router([
            "POST /api/v1/auth/challenge": [challengeAnswer("ch1"), challengeAnswer("ch2")],
            "POST /api/v1/auth/anonymous": [fixture.answer, created.answer],
        ])
        let attestor = ContractAttestor()
        let auth = contractAuth(router.server, attestor: attestor)
        expectSession(try await auth.bootstrap(), created)
        let keys = router.requests.filter { $0.path == "/api/v1/auth/anonymous" }.compactMap { $0.jsonBody?["keyId"] as? String }
        #expect(keys == ["AAAA", "BBBB"])
        #expect(await attestor.hashes == [clientDataHash("ch1"), clientDataHash("ch2")])
        return router.requests
    },
    "identity/refresh-rotated": ContractCase { fixture in
        let router = Router(["POST /api/v1/auth/refresh": [fixture.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        let fresh = try await auth.refresh()
        expectSession(fresh, fixture)
        #expect(store.session == fresh)
        #expect(router.requests.first?.jsonBody?["refreshToken"] as? String == "sample_r_before")
        return router.requests
    },
    "identity/refresh-replayed": ContractCase { fixture in
        // The answer of the first refresh never arrived: the same token is sent again at once and the
        // server gives the pair again (200). The session is the replayed pair, once, and not lost.
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let server = FakeServer { _ in
            let attempt = attempts.withLock { count in
                count += 1
                return count
            }
            return attempt == 1 ? .failing(.networkConnectionLost) : fixture.answer
        }
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(server, store: store)
        let fresh = try await auth.refresh()
        expectSession(fresh, fixture)
        #expect(store.session == fresh)
        #expect(server.requests.compactMap { $0.jsonBody?["refreshToken"] as? String } == ["sample_r_before", "sample_r_before"])
        #expect(await auth.isSessionLost == false)
        return server.requests
    },
    "identity/refresh-unknown": ContractCase(.sends) { fixture in
        // A 401 on refresh, and only that, is a lost session: told once, nothing new made.
        let token = try #require(fixture.request?.body.flatMap { if case .object(let body) = $0 { body["refreshToken"]?.stringValue } else { nil } })
        let router = Router(["POST /api/v1/auth/refresh": [fixture.answer]])
        let store = InMemorySessionStore(storedSession(refresh: token))
        let auth = contractAuth(router.server, store: store)
        let log = AuthEventLog(auth)
        #expect(await authFailure { try await auth.refresh() } == .sessionLost)
        #expect(await auth.isSessionLost)
        #expect(await log.events() == [.sessionLost])
        #expect(store.session == storedSession(refresh: token))
        #expect(!router.requests.contains { $0.path == "/api/v1/auth/anonymous" })
        return router.requests
    },
    "identity/refresh-conflict": ContractCase { fixture in
        // 409 is NOT a lost session. The process that won stored its pair: it is used as it is.
        let store = InMemorySessionStore(storedSession())
        let winner = storedSession(refresh: "sample_r_winner")
        let server = FakeServer { _ in
            try? store.save(winner)
            return fixture.answer
        }
        let auth = contractAuth(server, store: store)
        let log = AuthEventLog(auth)
        let fresh = try await auth.refresh()
        #expect(fresh == winner)
        #expect(server.requests.count == 1)
        #expect(await auth.isSessionLost == false)
        #expect(await log.events() == [])

        // Nothing newer stored: one retry, then refreshConflict, and the session stays.
        let stuck = FakeServer(answering: fixture)
        let kept = InMemorySessionStore(storedSession())
        let other = contractAuth(stuck, store: kept)
        #expect(await authFailure { try await other.refresh() } == .refreshConflict)
        #expect(stuck.requests.count == 2)
        #expect(await other.isSessionLost == false)
        #expect(await other.currentSession == storedSession())
        return server.requests + stuck.requests
    },
    "identity/apple-link": ContractCase { fixture in
        let router = Router(["POST /api/v1/auth/apple": [fixture.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        let outcome = try await auth.signInWithApple(sampleCredential, nonce: sampleNonce, mode: .link, displayName: "Una")
        expectSession(outcome.session, fixture)
        #expect(outcome.linked)
        #expect(outcome.switchedFrom == nil)
        #expect(store.session == outcome.session)
        let sent = router.requests.first
        #expect(sent?.header("Authorization") == "Bearer token-u1")
        #expect(jsonBody(sent) == .object([
            "identityToken": .string(sampleCredential.identityToken), "nonce": .string(sampleNonce.raw),
            "mode": .string("link"), "displayName": .string("Una"),
        ]))
        return router.requests
    },
    "identity/apple-auto-created": ContractCase { fixture in
        // auto with no session makes an Apple account (201), classified by the channel sent.
        let router = Router(["POST /api/v1/auth/apple": [fixture.answer]])
        let auth = contractAuth(router.server)
        let outcome = try await auth.signInWithApple(sampleCredential, nonce: sampleNonce, mode: .auto, displayName: "Una")
        expectSession(outcome.session, fixture)
        #expect(!outcome.linked)
        #expect(outcome.switchedFrom == nil)
        let sent = router.requests.first
        #expect(sent?.header("Authorization") == nil)
        #expect(jsonBody(sent) == .object([
            "identityToken": .string(sampleCredential.identityToken), "nonce": .string(sampleNonce.raw),
            "mode": .string("auto"), "displayName": .string("Una"), "channel": .string("app_store"),
        ]))
        return router.requests
    },
    "identity/apple-auto-created-full": ContractCase { fixture in
        // What 2.1 sends at a first sign-in: everything Apple's credential gave (the server keeps it), the same answer.
        let router = Router(["POST /api/v1/auth/apple": [fixture.answer]])
        let auth = contractAuth(router.server)
        let full = AppleIDCredential(
            identityToken: sampleCredential.identityToken, authorizationCode: "c0de.apple.sign-in", displayName: "Una Nguyen",
            givenName: "Una", familyName: "Nguyen", email: "una@example.com", realUserStatus: 2
        )
        let outcome = try await auth.signInWithApple(full, nonce: sampleNonce, mode: .auto)
        expectSession(outcome.session, fixture)
        #expect(outcome.session.account.displayName == "Una Nguyen")
        #expect(!outcome.linked)
        let sent = router.requests.first
        #expect(sent?.header("Authorization") == nil)
        #expect(jsonBody(sent) == .object([
            "identityToken": .string(sampleCredential.identityToken), "nonce": .string(sampleNonce.raw),
            "mode": .string("auto"), "displayName": .string("Una Nguyen"), "channel": .string("app_store"),
            "authorizationCode": .string("c0de.apple.sign-in"), "givenName": .string("Una"), "familyName": .string("Nguyen"),
            "email": .string("una@example.com"), "realUserStatus": .number(2),
        ]))
        return router.requests
    },
    "identity/apple-auto-created-profile": ContractCase { fixture in
        // 2.2: auto also sends the app's first-launch profile (the server hands it to onCreated when the call makes the account), the same answer.
        let router = Router(["POST /api/v1/auth/apple": [fixture.answer]])
        let auth = contractAuth(router.server)
        let profile: [String: FiresioJSONValue] = ["shop": .string("Una's Bakery"), "timeZone": .string("Asia/Ho_Chi_Minh")]
        let outcome = try await auth.signInWithApple(sampleCredential, nonce: sampleNonce, mode: .auto, displayName: "Una", profile: profile)
        expectSession(outcome.session, fixture)
        #expect(!outcome.linked)
        let sent = router.requests.first
        #expect(sent?.header("Authorization") == nil)
        #expect(jsonBody(sent) == .object([
            "identityToken": .string(sampleCredential.identityToken), "nonce": .string(sampleNonce.raw),
            "mode": .string("auto"), "displayName": .string("Una"), "channel": .string("app_store"),
            "profile": .object(profile),
        ]))
        return router.requests
    },
    "identity/apple-auto-switched": ContractCase { fixture in
        let router = Router(["POST /api/v1/auth/apple": [fixture.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        let outcome = try await auth.signInWithApple(sampleCredential, nonce: sampleNonce, mode: .auto)
        expectSession(outcome.session, fixture)
        #expect(outcome.switchedFrom == fixture.bodyValue("switchedFrom")?.stringValue)
        #expect(!outcome.linked)
        #expect(store.session == outcome.session)
        #expect(router.requests.first?.header("Authorization") == "Bearer token-u1")
        #expect(router.requests.first?.jsonBody?["channel"] == nil)
        return router.requests
    },
    "identity/apple-account-exists": refusesApple(.link, .accountExists),
    "identity/apple-signin-no-account": refusesApple(.signin, .noAccount),
    "identity/apple-token-invalid": refusesApple(.link, .appleTokenInvalid),
    "identity/me": ContractCase { fixture in
        let router = Router(["GET /api/v1/me": [fixture.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        let account = try await auth.reloadAccount()
        #expect(account.id == sampleAccountId)
        #expect(account.authType == .anonymous)
        #expect(account.displayName == nil)
        #expect(account.createdAt == 1_765_800_000_000)
        #expect(store.session?.extra == [:])
        #expect(router.requests.first?.header("Authorization") == "Bearer token-u1")
        return router.requests
    },
    "identity/me-blocked": ContractCase { fixture in
        // 403 account_blocked: the Blocked event; the session is not lost and not refreshed.
        let log = EventLog()
        let router = Router(["GET /api/v1/me": [fixture.answer]])
        let auth = contractAuth(router.server, events: log.bus, store: InMemorySessionStore(storedSession()))
        let error = await authFailure { try await auth.reloadAccount() }
        expectAPIError(error?.request, fixture, kind: .accountBlocked)
        #expect(await log.events() == [.accountBlocked])
        #expect(await auth.isSessionLost == false)
        #expect(router.requests.count == 1)
        return router.requests
    },
    "identity/logout": ContractCase { fixture in
        let router = Router(["POST /api/v1/auth/logout": [fixture.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        #expect(await auth.logout())
        #expect(store.session == nil)
        #expect(router.requests.first?.header("Authorization") == "Bearer token-u1")
        #expect(router.requests.first?.body.isEmpty == true)
        return router.requests
    },
    "identity/account-deleted": ContractCase { fixture in
        // DELETE /account { confirm: true, appleAuthorizationCode? }: 202, then the session goes.
        let router = Router(["DELETE /api/v1/account": [fixture.answer]])
        let store = InMemorySessionStore(storedSession(authType: .apple))
        let auth = contractAuth(router.server, store: store)
        try await auth.deleteAccount(appleAuthorizationCode: "c0de")
        #expect(store.session == nil)
        let sent = router.requests.first
        #expect(sent?.header("Authorization") == "Bearer token-u1")
        #expect(jsonBody(sent) == .object(["confirm": .bool(true), "appleAuthorizationCode": .string("c0de")]))

        let anonymous = InMemorySessionStore(storedSession())
        try await contractAuth(router.server, store: anonymous).deleteAccount()
        #expect(jsonBody(router.requests.last) == .object(["confirm": .bool(true)]))
        #expect(anonymous.session == nil)
        return router.requests
    },
    "identity/account-unauthorized": ContractCase(.sameRoute("the client sends its bearer; the sample sends none")) { fixture in
        // A 401 on deletion means the account is gone already: done, never "session lost".
        let refused = try Fixtures.named("identity/refresh-unknown")
        let router = Router(["DELETE /api/v1/account": [fixture.answer], "POST /api/v1/auth/refresh": [refused.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        let log = AuthEventLog(auth)
        try await auth.deleteAccount()
        #expect(store.session == nil)
        #expect(await log.events() == [.accountChanged(nil)])
        #expect(jsonBody(router.requests.first) == fixture.request?.body)
        return router.requests
    },
]

/// `POST /auth/apple` refused with an error of its own: read as the `AuthError` the app acts on,
/// never as a lost session (no refresh), and the stored session stays.
func refusesApple(_ mode: AppleSignInMode, _ expected: AuthError) -> ContractCase {
    ContractCase { fixture in
        let router = Router(["POST /api/v1/auth/apple": [fixture.answer]])
        let store = InMemorySessionStore(storedSession())
        let auth = contractAuth(router.server, store: store)
        #expect(await authFailure { try await auth.signInWithApple(sampleCredential, nonce: sampleNonce, mode: mode) } == expected)
        #expect(store.session == storedSession())
        #expect(await auth.isSessionLost == false)
        #expect(router.requests.map(\.path) == ["/api/v1/auth/apple"])
        #expect((router.requests.first?.header("Authorization") != nil) == (mode == .link))
        return router.requests
    }
}
