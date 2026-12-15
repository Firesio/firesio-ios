import FiresioBilling
import FiresioCore
import FiresioTestSupport
import Foundation
import Testing

/// `billing/`: `BillingClient` against `GET /api/v1/billing` and `POST /api/v1/billing/restore`.
let billingCases: [String: ContractCase] = [
    "billing/get-free": readsSnapshot { snapshot in
        #expect(snapshot.plan == BillingSnapshot.Plan(handle: "free", name: "Free"))
        #expect(snapshot.source == .free)
        #expect(snapshot.state == BillingState.none)
        #expect(snapshot.environment == .production)
        #expect(snapshot.periodEndsAt == nil)
        #expect(snapshot.willRenew == nil)
        #expect(snapshot.features["exports"] == BillingFeature(kind: .capability, allowed: false))
        #expect(snapshot.features["projects"] == BillingFeature(kind: .capacity, allowed: false, limit: 3, used: 3))
        #expect(snapshot.features["projects"]?.remaining == 0)
        #expect(snapshot.features["aiRequests"] == BillingFeature(kind: .quota, allowed: true, limit: 5, used: 2, resetsAt: Date(timeIntervalSince1970: 0)))
        #expect(snapshot.features["sms"] == BillingFeature(kind: .metered, allowed: false))
        #expect(!snapshot.allows("exports"))
        #expect(snapshot.allows("aiRequests"))
        #expect(snapshot.extra == ["packCredits": .number(30)])
    },
    "billing/get-grant": readsSnapshot { snapshot in
        #expect(snapshot.plan.handle == "pro")
        #expect(snapshot.source == .grant)
        #expect(snapshot.state == BillingState.none)
        #expect(snapshot.periodEndsAt != nil)
        #expect(snapshot.willRenew == nil)
        #expect(snapshot.features["projects"] == BillingFeature(kind: .capacity, allowed: true, limit: nil, used: 3))
        #expect(snapshot.features.values.allSatisfy { $0.allowed })
    },
    "billing/get-subscription": readsSnapshot { snapshot in
        #expect(snapshot.source == .subscription)
        #expect(snapshot.state == .active)
        #expect(snapshot.state.isPaying)
        #expect(snapshot.environment == .sandbox)
        #expect(snapshot.willRenew == true)
        #expect(snapshot.features["aiRequests"]?.limit == 100)
    },
    "billing/account-blocked": ContractCase(.sends) { fixture in
        let log = EventLog()
        let server = FakeServer(answering: fixture)
        let (client, tokens) = server.client(for: fixture, events: log.bus)
        expectAPIError(await failure { try await BillingClient(http: client).snapshot() }, fixture, kind: .accountBlocked)
        #expect(await log.events() == [.accountBlocked])
        #expect(await tokens.refreshCount == 0)
        return server.requests
    },
    "billing/unauthorized": refreshesOnce { client in try await BillingClient(http: client).snapshot() },
    "billing/unavailable": ContractCase(.sends) { fixture in
        // 503 with retry-after: the engine serves its cache within the grace (unreachable).
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let error = await failure { try await BillingClient(http: client).snapshot() }
        expectAPIError(error, fixture, kind: .unavailable)
        #expect(error?.apiError?.retryAfter == 30)
        return server.requests
    },
    "billing/method-not-allowed": ContractCase(.never("the snapshot is only read with GET; the restore posts to /billing/restore")) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        expectAPIError(await failure { try await client.send(FiresioRequest(.post, path: "api/v1/items")) }, fixture, kind: .methodNotAllowed)
        return server.requests
    },
    "billing/restore": ContractCase { fixture in
        // POST { signedTransactions: [<JWS>] }: the count and the snapshot after the restore.
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let result = try await BillingClient(http: client).restore(signedTransactions: ["eyJ.jws.1"])
        #expect(result.restored == 1)
        #expect(result.billing.source == .purchase)
        #expect(result.billing.plan.handle == "pro")
        #expect(result.billing.periodEndsAt == nil)
        #expect(result.billing.willRenew == nil)
        #expect(result.billing.extra == ["packCredits": .number(30)])
        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.path == "/api/v1/billing/restore")
        #expect(jsonBody(sent) == .object(["signedTransactions": .array([.string("eyJ.jws.1")])]))
        return server.requests
    },
    "billing/restore-not-found": ContractCase(.sends) { fixture in
        // A server without appStoreFeature: 404, read as notFound.
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        expectAPIError(await failure { try await BillingClient(http: client).restore(signedTransactions: []) }, fixture, kind: .notFound)
        return server.requests
    },
    "billing/restore-invalid-request": ContractCase(.sameRoute("the client writes { signedTransactions }; the sample's { transactions } is the body the server refuses")) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let error = await failure { try await BillingClient(http: client).restore(signedTransactions: ["x"]) }
        expectAPIError(error, fixture, kind: .invalidRequest)
        #expect(server.requests.first?.jsonBody?.keys.sorted() == ["signedTransactions"])
        return server.requests
    },
]

/// `GET /api/v1/billing` sent as the sample says and its answer read into a `BillingSnapshot`.
func readsSnapshot(_ then: @escaping @Sendable (BillingSnapshot) -> Void) -> ContractCase {
    ContractCase(.sends) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, _) = server.client(for: fixture)
        let snapshot = try await BillingClient(http: client).snapshot()
        #expect(snapshot.evaluatedAt == Date(timeIntervalSince1970: 0))
        then(snapshot)
        return server.requests
    }
}

/// A handler's `unauthorized` sample: the client sends its bearer, refreshes once and sends again;
/// with no fresh token the 401 is the answer.
func refreshesOnce<T: Sendable>(_ call: @escaping @Sendable (FiresioHTTPClient) async throws -> T) -> ContractCase {
    ContractCase(.sameRoute("the client sends its bearer; the sample is the 401 of a request without one")) { fixture in
        let server = FakeServer(answering: fixture)
        let (client, tokens) = server.client(for: fixture, next: "token-u2")
        expectAPIError(await failure { try await call(client) }, fixture, kind: .unauthorized)
        #expect(await tokens.refreshCount == 1)
        #expect(server.requests.map { $0.header("Authorization") } == ["Bearer token-u1", "Bearer token-u2"])
        return server.requests
    }
}
