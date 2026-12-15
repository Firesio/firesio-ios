import FiresioBilling
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// The sample answer of ticket 60, section 2.3, with every feature kind.
let snapshotJSON = """
{
  "plan": { "handle": "pro", "name": "Pro" },
  "source": "subscription",
  "state": "cancel_scheduled",
  "environment": "sandbox",
  "periodEndsAt": 1767225600000,
  "willRenew": false,
  "features": {
    "exports": { "kind": "capability", "allowed": true, "limit": null, "used": null, "resetsAt": null },
    "projects": { "kind": "capacity", "allowed": true, "limit": 50, "used": 12, "resetsAt": null },
    "ai": { "kind": "quota", "allowed": false, "limit": 100, "used": 100, "resetsAt": 1767225600000 },
    "storage": { "kind": "metered", "allowed": true, "limit": null, "used": 2048, "resetsAt": null }
  },
  "evaluatedAt": 1765800000000,
  "extra": { "credits": 30, "shop": { "name": "Bay 1" } }
}
"""

let freeJSON = """
{"plan":{"handle":"free","name":"Free"},"source":"free","state":"none","environment":"production","periodEndsAt":null,"willRenew":null,"features":{},"evaluatedAt":1765800000000,"extra":{}}
"""

let restoreJSON = #"{"restored":1,"billing":\#(snapshotJSON)}"#

func signedIn(_ server: FakeServer) -> FiresioHTTPClient {
    server.client(tokens: FakeTokens(current: "tok", next: nil))
}

/// A clock tests move by hand.
final class TestClock: Sendable {
    private let current = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_765_800_000))

    func advance(hours: Double) {
        current.withLock { $0 = $0.addingTimeInterval(hours * 3600) }
    }

    var read: @Sendable () -> Date { { [current] in current.withLock { $0 } } }
}

@Suite("BillingSnapshot")
struct BillingSnapshotTests {
    @Test("decodes the section 2.3 sample")
    func decodesSample() throws {
        let snapshot = try JSONDecoder().decode(BillingSnapshot.self, from: Data(snapshotJSON.utf8))
        #expect(snapshot.plan == .init(handle: "pro", name: "Pro"))
        #expect(snapshot.source == .subscription)
        #expect(snapshot.state == .cancelScheduled)
        #expect(snapshot.state.isPaying)
        #expect(snapshot.environment == .sandbox)
        #expect(snapshot.periodEndsAt == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(snapshot.willRenew == false)
        #expect(snapshot.evaluatedAt == Date(timeIntervalSince1970: 1_765_800_000))
        #expect(snapshot.features.count == 4)
        #expect(snapshot.allows("exports"))
        #expect(!snapshot.allows("ai"))
        #expect(!snapshot.allows("undeclared"))
        #expect(snapshot.feature("projects") == BillingFeature(kind: .capacity, allowed: true, limit: 50, used: 12))
        #expect(snapshot.feature("projects")?.remaining == 38)
        #expect(snapshot.feature("ai")?.kind == .quota)
        #expect(snapshot.feature("ai")?.resetsAt == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(snapshot.feature("storage")?.kind == .metered)
        #expect(snapshot.feature("storage")?.remaining == nil)
        #expect(snapshot.extra["credits"]?.intValue == 30)
        #expect(snapshot.extra["shop"] == .object(["name": .string("Bay 1")]))
    }

    @Test("decodes the free plan with nulls")
    func decodesFree() throws {
        let snapshot = try JSONDecoder().decode(BillingSnapshot.self, from: Data(freeJSON.utf8))
        #expect(snapshot.source == .free)
        #expect(snapshot.state == .none)
        #expect(!snapshot.state.isPaying)
        #expect(snapshot.periodEndsAt == nil)
        #expect(snapshot.willRenew == nil)
        #expect(snapshot.features.isEmpty)
    }

    @Test("every contract state decodes; an unknown word is unknown, not a failure")
    func states() throws {
        let words = ["none", "trial", "active", "grace", "on_hold", "paused", "cancel_scheduled", "canceled", "expired", "unknown"]
        for word in words {
            let json = freeJSON.replacingOccurrences(of: #""state":"none""#, with: #""state":"\#(word)""#)
            let snapshot = try JSONDecoder().decode(BillingSnapshot.self, from: Data(json.utf8))
            #expect(snapshot.state.rawValue == word)
        }
        #expect(BillingState.allCases.filter(\.isPaying) == [.active, .grace, .cancelScheduled])
        let odd = freeJSON
            .replacingOccurrences(of: #""state":"none""#, with: #""state":"frozen""#)
            .replacingOccurrences(of: #""source":"free""#, with: #""source":"trade_in""#)
        let snapshot = try JSONDecoder().decode(BillingSnapshot.self, from: Data(odd.utf8))
        #expect(snapshot.state == .unknown)
        #expect(snapshot.source == .unknown)
    }

    @Test("encodes back to the same JSON shape (epoch milliseconds)")
    func roundTrip() throws {
        let snapshot = try JSONDecoder().decode(BillingSnapshot.self, from: Data(snapshotJSON.utf8))
        let data = try JSONEncoder().encode(snapshot)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["evaluatedAt"] as? Double == 1_765_800_000_000)
        #expect(object["periodEndsAt"] as? Double == 1_767_225_600_000)
        #expect(try JSONDecoder().decode(BillingSnapshot.self, from: data) == snapshot)
    }
}

@Suite("BillingClient")
struct BillingClientTests {
    @Test("GET /api/v1/billing with the bearer token")
    func snapshot() async throws {
        let server = FakeServer { _ in .json(200, snapshotJSON) }
        let snapshot = try await BillingClient(http: signedIn(server)).snapshot()
        #expect(snapshot.plan.handle == "pro")
        let sent = try #require(server.requests.first)
        #expect(sent.method == "GET")
        #expect(sent.path == "/api/v1/billing")
        #expect(sent.header("Authorization") == "Bearer tok")
        #expect(sent.header("X-App-Build") == "42")
    }

    @Test("POST /api/v1/billing/restore with signedTransactions, decodes restored and billing")
    func restore() async throws {
        let server = FakeServer { _ in .json(200, restoreJSON) }
        let result = try await BillingClient(http: signedIn(server)).restore(signedTransactions: ["a.b.c", "d.e.f"])
        #expect(result.restored == 1)
        #expect(result.billing.state == .cancelScheduled)
        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.path == "/api/v1/billing/restore")
        #expect(sent.header("Content-Type") == "application/json")
        #expect(sent.jsonBody?["signedTransactions"] as? [String] == ["a.b.c", "d.e.f"])
        #expect(sent.jsonBody?.count == 1)
    }

    @Test("sends at most 100 signed transactions")
    func capped() async throws {
        let server = FakeServer { _ in .json(200, restoreJSON) }
        _ = try await BillingClient(http: signedIn(server)).restore(signedTransactions: (0..<130).map { "jws\($0)" })
        #expect((server.requests.first?.jsonBody?["signedTransactions"] as? [String])?.count == 100)
    }

    @Test("an error envelope is thrown as the API error")
    func envelope() async {
        let server = FakeServer { _ in
            .json(402, #"{"code":"plan_required","requestId":"req_1","details":{"feature":"ai"}}"#, headers: ["x-request-id": "req_1"])
        }
        do {
            _ = try await BillingClient(http: signedIn(server)).snapshot()
            Issue.record("expected an error")
        } catch {
            #expect(error.apiError?.kind == .planRequired)
            #expect(error.apiError?.feature == "ai")
            #expect(error.apiError?.requestId == "req_1")
        }
    }

    @Test("a body that is not a snapshot is a decoding error")
    func decoding() async {
        let server = FakeServer { _ in .json(200, #"{"plan":"pro"}"#) }
        do {
            _ = try await BillingClient(http: signedIn(server)).snapshot()
            Issue.record("expected an error")
        } catch {
            #expect(error == .decoding)
        }
    }
}
