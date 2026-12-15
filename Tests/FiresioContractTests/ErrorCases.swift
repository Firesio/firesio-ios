@testable import FiresioAuth
import FiresioBilling
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

/// `errors/`: one sample per code of the table (ticket 60 §2.1), read by `FiresioHTTPClient`.
let errorCases: [String: ContractCase] = [
    "errors/account_blocked": readsError(.accountBlocked, event: .accountBlocked),
    "errors/internal_error": readsError(.serverError),
    "errors/invalid_request": readsError(.invalidRequest),
    "errors/key_taken": readsError(.conflict) { error in
        // An app's own 409 code: FiresioAuth acts on it (a bootstrap retries with a new key).
        #expect(AuthError(.api(error)) == .keyTaken)
    },
    "errors/method_not_allowed": readsError(.methodNotAllowed),
    "errors/not_found": readsError(.notFound),
    "errors/plan_required": readsError(.planRequired) { #expect($0.feature == "exports") },
    "errors/quota_exceeded": readsError(.quotaExceeded) { #expect($0.feature == "ai_credits") },
    "errors/rate_limited": readsError(.rateLimited) { #expect($0.retryAfter == 30) },
    "errors/request_too_large": readsError(.requestTooLarge) { #expect($0.details?["maxBytes"]?.intValue == 65536) },
    "errors/unauthorized": ContractCase { fixture in
        // Refresh once and retry once; with no fresh token the 401 is the answer.
        let server = FakeServer(answering: fixture)
        let (lost, lostTokens) = server.client(for: fixture, next: nil)
        expectAPIError(await failure { try await lost.send(FiresioRequest(path: "api/v1/items")) }, fixture, kind: .unauthorized)
        #expect(await lostTokens.refreshCount == 1)
        #expect(server.requests.count == 1)

        let (live, liveTokens) = server.client(for: fixture, next: "token-u2")
        expectAPIError(await failure { try await live.send(FiresioRequest(path: "api/v1/items")) }, fixture, kind: .unauthorized)
        #expect(await liveTokens.refreshCount == 1)
        #expect(server.requests.suffix(2).map { $0.header("Authorization") } == ["Bearer token-u1", "Bearer token-u2"])
        return server.requests
    },
    "errors/unavailable": readsError(.unavailable) { #expect($0.retryAfter == 60) },
    "errors/update_required": readsError(.updateRequired, event: .updateRequired(minBuild: 42)) { #expect($0.minBuild == 42) },
]

/// `read-json/` and `version-gate/`: the answers every handler may give before it reads anything.
let gateCases: [String: ContractCase] = [
    "read-json/empty-body": writesJSON(),
    "read-json/malformed-json": writesJSON(),
    "read-json/wrong-content-type": writesJSON(),
    "read-json/schema-mismatch": writesJSON(),
    "read-json/too-large": readsError(.requestTooLarge) { #expect($0.details?["maxBytes"]?.intValue == 65536) },
    "version-gate/below-min-build": ContractCase(.sameRoute("the gate runs before the bearer is read: the sample sends none, the client's /me carries it")) { fixture in
        // GET /me of a build below the minimum: the ForceUpdate event, the session kept.
        let log = EventLog()
        let server = FakeServer(answering: fixture)
        let auth = contractAuth(server, version: "1.3.0", build: "41", events: log.bus, store: InMemorySessionStore(storedSession()))
        let error = await authFailure { try await auth.reloadAccount() }
        expectAPIError(error?.request, fixture, kind: .updateRequired)
        #expect(await log.events() == [.updateRequired(minBuild: 42)])
        #expect(await auth.currentSession == storedSession())
        let sent = try #require(server.requests.first)
        #expect(sent.header("X-App-Build") == "41")
        #expect(sent.header("X-App-Version") == "1.3.0")
        return server.requests
    },
    "version-gate/missing-build": ContractCase(.sameRoute("the client always sends X-App-Build; the sample sends none")) { fixture in
        let log = EventLog()
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture, events: log.bus)
        let error = await failure { try await BillingClient(http: client).snapshot() }
        expectAPIError(error, fixture, kind: .updateRequired)
        #expect(error?.apiError?.requestId == "<minted>")
        #expect(await log.events() == [.updateRequired(minBuild: 42)])
        #expect(server.requests.first?.header("X-App-Build") == "142")
        return server.requests
    },
    "version-gate/not-an-integer": ContractCase(.sameRoute("a refresh carries { refreshToken }; the sample is refused at the gate before any body")) { fixture in
        // A build that is not an integer is sent as it is and refused like an old one: a 426 on
        // refresh is not a refusal of the session.
        let log = EventLog()
        let server = FakeServer(answering: fixture)
        let auth = contractAuth(server, build: "1.4", events: log.bus, store: InMemorySessionStore(storedSession()))
        let error = await authFailure { try await auth.refresh() }
        expectAPIError(error?.request, fixture, kind: .updateRequired)
        #expect(await log.events() == [.updateRequired(minBuild: 42)])
        #expect(await auth.isSessionLost == false)
        #expect(server.requests.first?.header("X-App-Build") == "1.4")
        return server.requests
    },
]

/// The client reads the sample's error from any call, with its kind and the event it publishes.
func readsError(
    _ kind: FiresioAPIError.Kind,
    event: FiresioEvent? = nil,
    then: @escaping @Sendable (FiresioAPIError) -> Void = { _ in }
) -> ContractCase {
    ContractCase { fixture in
        let log = EventLog()
        let server = FakeServer(answering: fixture)
        let (client, tokens) = server.client(for: fixture, events: log.bus)
        let error = await failure { try await client.send(FiresioRequest(path: "api/v1/items")) }
        expectAPIError(error, fixture, kind: kind)
        #expect(await tokens.refreshCount == 0)
        #expect(server.requests.count == 1)
        #expect(await log.events() == (event.map { [$0] } ?? []))
        if let api = error?.apiError { then(api) }
        return server.requests
    }
}

/// `readJson`'s refusals of bodies a client never writes: the client's JSON request to the same
/// route is JSON with `application/json`, and the refusal reads as `invalid_request`.
func writesJSON() -> ContractCase {
    ContractCase(.sameRoute("FiresioRequest.json always writes JSON with application/json; the sample's body is one no client writes")) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let request = try FiresioRequest.json(.post, path: "api/v1/sample", body: ["name": "Ada"], requiresAuth: false)
        expectAPIError(await failure { try await client.send(request) }, fixture, kind: .invalidRequest)
        let sent = try #require(server.requests.first)
        #expect(sent.header("Content-Type") == "application/json")
        #expect(sent.jsonBody?["name"] as? String == "Ada")
        return server.requests
    }
}
