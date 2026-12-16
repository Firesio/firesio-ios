@testable import FiresioBilling
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

/// A server whose answer the test changes between calls.
final class ScriptedServer: Sendable {
    private let answer = OSAllocatedUnfairLock(initialState: FakeResponse.json(200, snapshotJSON))
    let server: FakeServer

    init() {
        let answer = answer
        server = FakeServer { request in
            let current = answer.withLock { $0 }
            // A restore answers `{ restored, billing }` around the same snapshot.
            if current.status == 200, request.path.hasSuffix("/restore") {
                return .json(200, #"{"restored":1,"billing":\#(String(decoding: current.body, as: UTF8.self))}"#)
            }
            return current
        }
    }

    func answer(_ response: FakeResponse) {
        answer.withLock { $0 = response }
    }

    var restores: [RecordedRequest] { server.requests.filter { $0.path == "/api/v1/billing/restore" } }
}

struct EngineHarness {
    let scripted = ScriptedServer()
    let store = FakeStore()
    let cache = MemoryBillingCache()
    let clock = TestClock()

    func engine(grace: TimeInterval = BillingEngine.defaultOfflineGrace, handler: BillingEngine.TransactionHandler? = nil) -> BillingEngine {
        BillingEngine(http: signedIn(scripted.server), store: store, cache: cache, offlineGrace: grace, handler: handler, now: clock.read)
    }
}

@Suite("BillingEngine transactions")
struct BillingEngineTransactionTests {
    @Test("start sends each unfinished transaction to restore and finishes it after the server took it")
    func unfinishedAtStart() async throws {
        let h = EngineHarness()
        h.store.set { $0.unfinished = [h.store.transaction(1), h.store.transaction(2)] }
        let engine = h.engine()
        await engine.start()
        #expect(h.store.finished == [1, 2])
        // 2.3: one request for both (the endpoint takes up to 100), no longer one after the other.
        #expect(h.scripted.restores.map { $0.jsonBody?["signedTransactions"] as? [String] } == [["jws.1", "jws.2"]])
        #expect(await engine.cached()?.snapshot.plan.handle == "pro")
        await engine.stop()
    }

    @Test("a transaction the server did not take stays unfinished, and is finished on the next start")
    func serverDown() async throws {
        let h = EngineHarness()
        h.scripted.answer(.json(503, #"{"code":"unavailable","requestId":"r"}"#, headers: ["retry-after": "5"]))
        h.store.set { $0.unfinished = [h.store.transaction(7)] }
        let engine = h.engine()
        await engine.start()
        #expect(h.store.finished.isEmpty)
        await engine.stop()

        h.scripted.answer(.json(200, snapshotJSON))
        await engine.start()
        #expect(h.store.finished == [7])
        await engine.stop()
    }

    @Test("without a session nothing is sent and nothing finished")
    func noSession() async {
        let h = EngineHarness()
        h.store.set { $0.unfinished = [h.store.transaction(3)] }
        let engine = BillingEngine(http: h.scripted.server.client(tokens: FakeTokens(current: nil, next: nil)), store: h.store, cache: h.cache)
        let result = await engine.process(h.store.transaction(3))
        #expect(result == .deferred(.notAuthenticated))
        #expect(h.store.finished.isEmpty)
        #expect(h.scripted.server.requests.isEmpty)
    }

    @Test("Transaction.updates: delivered, finished, then told to snapshots()")
    func updates() async throws {
        let h = EngineHarness()
        let engine = h.engine()
        await engine.start()
        let stream = engine.snapshots()
        h.store.emitUpdate(h.store.transaction(11))
        var iterator = stream.makeAsyncIterator()
        let snapshot = await iterator.next()
        #expect(snapshot?.plan.handle == "pro")
        #expect(h.store.finished == [11])
        await engine.stop()
    }

    @Test("an unverified transaction is neither sent nor finished")
    func unverified() async {
        let h = EngineHarness()
        let engine = h.engine()
        let result = await engine.process(.unverified(productID: "pro.monthly", transactionID: 9, reason: "bad signature"))
        #expect(result == .unverified)
        #expect(h.store.finished.isEmpty)
        #expect(h.scripted.server.requests.isEmpty)
    }

    @Test("the app's handler: handled finishes without the server, later leaves it, standard goes to the server")
    func handler() async {
        let h = EngineHarness()
        let engine = h.engine(handler: { transaction in
            switch transaction.productID {
            case "pack30": .handled
            case "pack60": .later
            default: .standard
            }
        })
        #expect(await engine.process(h.store.transaction(1, product: "pack30", kind: .consumable)) == .delivered(nil))
        #expect(await engine.process(h.store.transaction(2, product: "pack60", kind: .consumable)) == .deferred(nil))
        #expect(await engine.process(h.store.transaction(3)).billing?.plan.handle == "pro")
        #expect(h.store.finished == [1, 3])
        #expect(h.scripted.restores.count == 1)
    }
}

@Suite("BillingEngine purchase and restore")
struct BillingEnginePurchaseTests {
    @Test("purchase passes the account's appAccountToken and returns the server's snapshot")
    func purchase() async throws {
        let h = EngineHarness()
        let token = UUID()
        h.store.set { $0.purchaseResult = .success(.success(h.store.transaction(21))) }
        let outcome = try await h.engine().purchase("pro.monthly", appAccountToken: token)
        guard case .purchased(let transaction, let billing) = outcome else {
            Issue.record("expected purchased, got \(outcome)")
            return
        }
        #expect(transaction.id == 21)
        #expect(billing?.plan.handle == "pro")
        #expect(h.store.state.withLock { $0.purchases.first?.token } == token)
        #expect(h.store.state.withLock { $0.purchases.first?.productID } == "pro.monthly")
        #expect(h.store.finished == [21])
    }

    @Test("a purchase the server did not take is still purchased, unfinished, billing nil")
    func purchaseOffline() async throws {
        let h = EngineHarness()
        h.scripted.answer(.json(500, #"{"code":"internal_error","requestId":"r"}"#))
        h.store.set { $0.purchaseResult = .success(.success(h.store.transaction(22))) }
        let outcome = try await h.engine().purchase("pro.monthly", appAccountToken: UUID())
        guard case .purchased(_, let billing) = outcome else {
            Issue.record("expected purchased")
            return
        }
        #expect(billing == nil)
        #expect(h.store.finished.isEmpty)
    }

    @Test("pending, cancelled, unverified and store failures")
    func otherOutcomes() async {
        let h = EngineHarness()
        let engine = h.engine()
        h.store.set { $0.purchaseResult = .success(.pending) }
        if case .pending = try? await engine.purchase("pro.monthly", appAccountToken: UUID()) {} else { Issue.record("expected pending") }
        h.store.set { $0.purchaseResult = .success(.userCancelled) }
        if case .userCancelled = try? await engine.purchase("pro.monthly", appAccountToken: UUID()) {} else { Issue.record("expected cancelled") }

        h.store.set { $0.purchaseResult = .success(.success(.unverified(productID: "pro.monthly", transactionID: 5, reason: "x"))) }
        await #expect(throws: BillingError.unverified(productID: "pro.monthly")) {
            try await engine.purchase("pro.monthly", appAccountToken: UUID())
        }
        h.store.set { $0.purchaseResult = .failure(.notAllowed) }
        await #expect(throws: BillingError.store(.notAllowed)) {
            try await engine.purchase("pro.monthly", appAccountToken: UUID())
        }
        #expect(h.scripted.server.requests.isEmpty)
    }

    @Test("products come back in the order asked; unknown ids are left out")
    func products() async throws {
        let h = EngineHarness()
        h.store.set {
            $0.products = [
                StoreProduct(id: "pro.monthly", kind: .autoRenewable, displayName: "Monthly", displayPrice: "$4.99", price: 4.99, period: .init(unit: .month, value: 1)),
                StoreProduct(id: "pro.yearly", kind: .autoRenewable, displayName: "Yearly", displayPrice: "$39.99", price: 39.99, period: .init(unit: .year, value: 1)),
            ]
        }
        let products = try await h.engine().products(["pro.yearly", "missing", "pro.monthly"])
        #expect(products.map(\.id) == ["pro.yearly", "pro.monthly"])
    }

    @Test("restorePurchases syncs the App Store, then sends every current entitlement")
    func restorePurchases() async throws {
        let h = EngineHarness()
        h.store.set {
            $0.entitlements = [
                h.store.transaction(31),
                .unverified(productID: "pro.yearly", transactionID: 32, reason: "x"),
                h.store.transaction(33, product: "lifetime", kind: .nonConsumable),
            ]
        }
        let result = try await h.engine().restorePurchases()
        #expect(result.restored == 1)
        #expect(h.store.state.withLock { $0.syncCount } == 1)
        #expect(h.scripted.restores.first?.jsonBody?["signedTransactions"] as? [String] == ["jws.31", "jws.33"])
    }

    @Test("a cancelled sign-in throws userCancelled and sends nothing")
    func restoreCancelled() async {
        let h = EngineHarness()
        h.store.set {
            $0.syncFailure = .userCancelled
            $0.entitlements = [h.store.transaction(41)]
        }
        await #expect(throws: BillingError.store(.userCancelled)) {
            try await h.engine().restorePurchases()
        }
        #expect(h.scripted.server.requests.isEmpty)
    }

    @Test("a failed sync still sends what the device holds; no entitlement reads GET /billing")
    func restoreAfterFailedSync() async throws {
        let h = EngineHarness()
        h.store.set { $0.syncFailure = .network }
        h.scripted.answer(.json(200, freeJSON))
        let result = try await h.engine().restorePurchases()
        #expect(result.restored == 0)
        #expect(result.billing.source == .free)
        #expect(h.scripted.server.requests.map(\.path) == ["/api/v1/billing"])
    }
}

@Suite("BillingEngine offline cache")
struct BillingEngineCacheTests {
    @Test("load reads the server and keeps the snapshot")
    func live() async {
        let h = EngineHarness()
        let reading = await h.engine().load()
        #expect(reading.snapshot?.plan.handle == "pro")
        if case .live = reading {} else { Issue.record("expected live") }
        #expect(h.cache.load()?.snapshot.plan.handle == "pro")
    }

    @Test("offline within the grace: the kept snapshot; past the grace: unavailable")
    func grace() async throws {
        let h = EngineHarness()
        let engine = h.engine(grace: 72 * 3600)
        _ = await engine.load()
        let savedAt = h.clock.read()

        h.scripted.answer(FakeResponse(status: 503, headers: ["retry-after": "5"]))
        h.clock.advance(hours: 71)
        let kept = try #require(h.cache.load()?.snapshot)
        #expect(await engine.load() == .cached(kept, savedAt: savedAt))
        #expect(await engine.current().snapshot != nil)

        h.clock.advance(hours: 2)
        let late = await engine.load()
        #expect(late.snapshot == nil)
        if case .unavailable(.server(let error)) = late {
            #expect(error.apiError?.kind == .unavailable)
        } else {
            Issue.record("expected unavailable, got \(late)")
        }
        #expect(await engine.current() == .unavailable(nil))
    }

    @Test("the app chooses the grace")
    func shortGrace() async {
        let h = EngineHarness()
        let engine = h.engine(grace: 3600)
        _ = await engine.load()
        h.scripted.answer(.json(500, #"{"code":"internal_error","requestId":"r"}"#))
        h.clock.advance(hours: 2)
        #expect(await engine.load().snapshot == nil)
    }

    @Test("a refusal (401, 403) is never covered by the cache")
    func refusal() async {
        let h = EngineHarness()
        let engine = h.engine()
        _ = await engine.load()
        h.scripted.answer(.json(403, #"{"code":"account_blocked","requestId":"r"}"#))
        let reading = await engine.load()
        #expect(reading.snapshot == nil)
        if case .unavailable(.server(let error)) = reading {
            #expect(error.apiError?.kind == .accountBlocked)
        } else {
            Issue.record("expected unavailable")
        }
    }

    @Test("a kept snapshot survives a new engine (cold start offline)")
    func coldStart() async {
        let h = EngineHarness()
        _ = await h.engine().load()
        h.scripted.answer(FakeResponse(status: 502))
        let fresh = h.engine()
        #expect(await fresh.current().snapshot?.plan.handle == "pro")
        #expect(await fresh.load().snapshot?.plan.handle == "pro")
    }

    @Test("a clock set back before the receipt does not extend the grace")
    func clockBack() {
        let snapshot = CachedBilling(snapshot: BillingSnapshot(plan: .init(handle: "pro", name: "Pro"), source: .grant, state: .active, environment: .production, evaluatedAt: Date(timeIntervalSince1970: 0)), savedAt: Date(timeIntervalSince1970: 1000))
        #expect(snapshot.isWithinGrace(100, now: Date(timeIntervalSince1970: 1050)))
        #expect(!snapshot.isWithinGrace(100, now: Date(timeIntervalSince1970: 1101)))
        #expect(!snapshot.isWithinGrace(100, now: Date(timeIntervalSince1970: 999)))
    }

    @Test("forget clears memory and the cache")
    func forget() async {
        let h = EngineHarness()
        let engine = h.engine()
        _ = await engine.load()
        await engine.forget()
        #expect(h.cache.load() == nil)
        #expect(await engine.current() == .unavailable(nil))
    }

    @Test("UserDefaultsBillingCache keeps and clears the snapshot")
    func userDefaults() throws {
        let suite = "firesio.tests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let cache = UserDefaultsBillingCache(suiteName: suite)
        let snapshot = try JSONDecoder().decode(BillingSnapshot.self, from: Data(snapshotJSON.utf8))
        let kept = CachedBilling(snapshot: snapshot, savedAt: Date(timeIntervalSince1970: 1_765_800_123))
        cache.save(kept)
        #expect(UserDefaultsBillingCache(suiteName: suite).load() == kept)
        cache.clear()
        #expect(cache.load() == nil)
    }
}
