import FiresioCore
import FiresioDiagnostics
import FiresioNews
import FiresioNotifications
import FiresioTestSupport
import Foundation
import Testing

// MARK: - push/

/// The token every push sample sends.
let sampleToken = "aaaaaaaa0123456789abcdef0123456789abcdef0123456789abcdefbbbbbbbb"

/// `push/`: `PushTokenRegistrar` against `PUT` and `DELETE /api/v1/push/token`.
let pushCases: [String: ContractCase] = [
    "push/register": registers(.production, enabled: true),
    "push/register-disabled": registers(.sandbox, enabled: false),
    "push/remove": ContractCase(.sends) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let registrar = PushTokenRegistrar(http: client)
        try await registrar.unregister(token: sampleToken)
        #expect(await registrar.enabled == false)
        return server.requests
    },
    "push/invalid-request": ContractCase(.sameRoute("the client sends { token, environment } with production or sandbox; the sample's environment and extra key are refused")) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let registrar = PushTokenRegistrar(http: client)
        expectAPIError(await failure { try await registrar.register(token: "not-a-token", environment: .production) }, fixture, kind: .invalidRequest)
        #expect(await registrar.enabled == nil)
        #expect(server.requests.first?.jsonBody?.keys.sorted() == ["environment", "token"])
        return server.requests
    },
    "push/method-not-allowed": readsRefusal(.methodNotAllowed, .never("the registrar only PUTs and DELETEs the token")),
    "push/unauthorized": refreshesOnce { client in try await PushTokenRegistrar(http: client).register(token: sampleToken, environment: .production) },
    "push/unavailable": ContractCase(.sends) { fixture in
        // 503: nothing is known about push yet; the app registers again at the next launch.
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let registrar = PushTokenRegistrar(http: client)
        expectAPIError(await failure { try await registrar.register(token: sampleToken, environment: .production) }, fixture, kind: .unavailable)
        #expect(await registrar.enabled == nil)
        #expect(await registrar.registeredToken == nil)
        return server.requests
    },
]

func registers(_ environment: APNsEnvironment, enabled: Bool) -> ContractCase {
    ContractCase(.sends) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let registrar = PushTokenRegistrar(http: client)
        let answer = try await registrar.register(token: sampleToken, environment: environment)
        #expect(answer == enabled)
        #expect(await registrar.enabled == enabled)
        #expect(await registrar.registeredToken == sampleToken)
        return server.requests
    }
}

/// An error answer to a request no client makes, read by any call with its kind.
func readsRefusal(_ kind: FiresioAPIError.Kind, _ decision: RequestDecision) -> ContractCase {
    ContractCase(decision) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        expectAPIError(await failure { try await client.send(FiresioRequest(path: "api/v1/items")) }, fixture, kind: kind)
        return server.requests
    }
}

// MARK: - diagnostics/

/// `diagnostics/`: `DiagnosticsReporter` against `POST /api/v1/diagnostics`.
let diagnosticsCases: [String: ContractCase] = [
    "diagnostics/accepted": reports(.sends) { result, pending, _ in
        #expect(result == .drained)
        #expect(pending.isEmpty)
    },
    "diagnostics/personal-data": reports(.sends, dropped: true),
    "diagnostics/invalid-request": reports(.sameRoute("a DiagnosticReport has exactly the five keys and a known kind; the sample's body is one no client writes"), dropped: true),
    "diagnostics/idempotency-key-reused": reports(.sameRoute("the reporter mints one key per queued report, so it never sends a key with another report; the sample is that refusal"), dropped: true),
    "diagnostics/too-large": reports(nil, summary: String(repeating: "x", count: 9000), dropped: true),
    "diagnostics/rate-limited": reports(.sends) { result, pending, report in
        #expect(result == .waiting(until: diagnosticsNow.addingTimeInterval(60)))
        #expect(pending == [report])
    },
    "diagnostics/unavailable": reports(.sends) { result, pending, report in
        #expect(result == .waiting(until: diagnosticsNow.addingTimeInterval(30)))
        #expect(pending == [report])
    },
    "diagnostics/unauthorized": ContractCase(.sameRoute("the client sends its bearer; the sample is the 401 of a request without one")) { fixture in
        // Refresh once; still refused: the report waits (backoff), never dropped.
        let server = FakeServer(answering: fixture)
        let (client, tokens) = server.client(for: fixture, next: "token-u2")
        let reporter = diagnosticsReporter(client)
        let report = try sampleReport(fixture)
        guard case .waiting = await reporter.submit([report]) else {
            Issue.record("a 401 report should wait")
            return server.requests
        }
        #expect(await reporter.pending == [report])
        #expect(await tokens.refreshCount == 1)
        return server.requests
    },
    "diagnostics/method-not-allowed": readsRefusal(.methodNotAllowed, .never("the reporter only POSTs; a phone never reads reports back")),
]

let diagnosticsNow = Date(timeIntervalSince1970: 1_765_800_000)

func diagnosticsReporter(_ client: FiresioHTTPClient) -> DiagnosticsReporter {
    DiagnosticsReporter(
        http: client,
        fileURL: FileManager.default.temporaryDirectory.appending(path: "firesio-contract-\(UUID().uuidString)").appending(path: "queue.json"),
        autoRetry: false,
        now: { diagnosticsNow }
    )
}

/// The report of the sample's body (the `accepted` one when the sample has no request).
func sampleReport(_ fixture: Fixture, summary: String? = nil) throws -> DiagnosticReport {
    let accepted = try Fixtures.named("diagnostics/accepted")
    guard case .object(let body) = try #require(fixture.request?.body ?? accepted.request?.body) else {
        throw CancellationError()
    }
    return DiagnosticReport(
        kind: DiagnosticKind(rawValue: body["kind"]?.stringValue ?? "") ?? .crash,
        signature: body["signature"]?.stringValue ?? "",
        summary: summary ?? body["summary"]?.stringValue ?? "",
        osVersion: body["osVersion"]?.stringValue ?? "",
        device: body["device"]?.stringValue ?? ""
    )
}

/// The sample's report submitted: what the flush ends with and what still waits. `dropped`: the
/// server refused the report as it is, so it is not kept.
func reports(
    _ decision: RequestDecision?,
    summary: String? = nil,
    dropped: Bool = false,
    then: @escaping @Sendable (DiagnosticsFlushResult, [DiagnosticReport], DiagnosticReport) -> Void = { _, _, _ in }
) -> ContractCase {
    ContractCase(decision) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, tokens) = server.client(for: fixture)
        let reporter = diagnosticsReporter(client)
        let report = try sampleReport(fixture, summary: summary)
        let result = await reporter.submit([report])
        let pending = await reporter.pending
        if dropped {
            #expect(result == .drained)
            #expect(pending.isEmpty)
        }
        then(result, pending, report)
        #expect(await tokens.refreshCount == 0)
        #expect(server.requests.count == 1)
        let key = server.requests.first?.header("Idempotency-Key")
        #expect(key?.hasPrefix("diag-") == true)
        return server.requests
    }
}

// MARK: - news/

/// `news/`: `NewsClient` and `NewsStore` against `GET /api/v1/news` and `POST /api/v1/news/{id}/dismiss`.
let newsCases: [String: ContractCase] = [
    "news/list": ContractCase(.sends) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let items = try await NewsClient(http: client).list()
        #expect(items.map(\.title) == ["Dark mode", "Faster sync"])
        #expect(items.map(\.body) == ["It is here.", "Sync is twice as fast."])
        #expect(items.map(\.link) == [URL(string: "https://example.com/news/dark-mode"), nil])
        #expect(items.allSatisfy { $0.publishedAt == Date(timeIntervalSince1970: 0) })
        return server.requests
    },
    "news/list-empty": ContractCase(.sends) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let items = try await NewsClient(http: client).list()
        #expect(items.isEmpty)
        return server.requests
    },
    "news/dismiss": dismisses(),
    "news/dismiss-not-found": dismisses(),
    "news/unavailable": ContractCase(.sends) { fixture in
        // A failed load keeps the items shown and says why (retry-after).
        let feed = FakeResponse.json(200, #"{"items":[{"id":"n1","title":"T","body":"B","publishedAt":1}]}"#)
        let router = Router(["GET /api/v1/news": [feed, fixture.answer]])
        let (client, _) = router.server.client(for: fixture)
        let store = await NewsStore(client: NewsClient(http: client))
        await store.load()
        await store.load()
        #expect(await store.items.map(\.id) == ["n1"])
        expectAPIError(await store.failure, fixture, kind: .unavailable)
        return router.requests
    },
    "news/method-not-allowed": readsRefusal(.methodNotAllowed, .never("the feed is only read with GET; a dismiss posts to /news/{id}/dismiss")),
    "news/unauthorized": refreshesOnce { client in try await NewsClient(http: client).list() },
]

/// `POST /api/v1/news/{id}/dismiss` from the store: 204 and 404 both leave the item dismissed.
func dismisses() -> ContractCase {
    ContractCase(.sends) { fixture in
        let path = try #require(fixture.request?.path)
        let id = String(path.dropFirst("/api/v1/news/".count).dropLast("/dismiss".count))
        let feed = FakeResponse.json(200, #"{"items":[{"id":"\#(id)","title":"T","body":"B","publishedAt":1}]}"#)
        let router = Router(["GET /api/v1/news": [feed], "POST \(path)": [fixture.answer]])
        let (client, _) = router.server.client(for: fixture)
        let store = await NewsStore(client: NewsClient(http: client))
        await store.load()
        let item = try #require(await store.items.first)
        #expect(await store.dismiss(item))
        #expect(await store.items.isEmpty)
        return router.requests
    }
}
