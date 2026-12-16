@testable import FiresioBilling
import FiresioCore
import FiresioTestSupport
import Foundation
import os
import Testing

private let olderFreeJSON = freeJSON.replacingOccurrences(of: "1765800000000", with: "1765700000000")

/// A billing server whose answers a test changes: the snapshot read, and what a restore answers.
final class LifecycleServer: Sendable {
    struct State: Sendable {
        var read = FakeResponse.json(200, snapshotJSON)
        var restoreBilling = snapshotJSON
        var restored = 1
        var restoreOverride: FakeResponse?
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let server: FakeServer

    init() {
        let state = state
        server = FakeServer { request in
            let current = state.withLock { $0 }
            if request.path.hasSuffix("/restore") {
                return current.restoreOverride ?? .json(200, #"{"restored":\#(current.restored),"billing":\#(current.restoreBilling)}"#)
            }
            return current.read
        }
    }

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var restores: [[String]] {
        server.requests.filter { $0.path.hasSuffix("/restore") }.map { $0.jsonBody?["signedTransactions"] as? [String] ?? [] }
    }

    var reads: Int { server.requests.filter { !$0.path.hasSuffix("/restore") }.count }
}

/// The session's account, as the test sets it.
final class FakeAccounts: SessionAccountSource {
    private let current: OSAllocatedUnfairLock<String?>
    private let continuation: AsyncStream<String?>.Continuation
    private let stream: AsyncStream<String?>

    init(_ id: String?) {
        current = OSAllocatedUnfairLock(initialState: id)
        (stream, continuation) = AsyncStream.makeStream(of: String?.self)
    }

    func switchTo(_ id: String?) {
        current.withLock { $0 = id }
        continuation.yield(id)
    }

    func currentAccountID() async -> String? { current.withLock { $0 } }
    func accountIDChanges() -> AsyncStream<String?> { stream }
}

struct LifecycleHarness {
    let lifecycle = LifecycleServer()
    let store = FakeStore()
    let cache = MemoryBillingCache()
    let clock = TestClock()

    func engine(
        handler: BillingEngine.TransactionHandler? = nil,
        accounts: (any SessionAccountSource)? = nil,
        retry: Duration = .milliseconds(20)
    ) -> BillingEngine {
        BillingEngine(
            http: signedIn(lifecycle.server),
            store: store,
            cache: cache,
            handler: handler,
            now: clock.read,
            accounts: accounts,
            retryDelay: { _ in retry }
        )
    }

    /// Polls until `condition` holds (at most about 3 seconds).
    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@Suite("BillingEngine: batching and what is finished")
struct BillingBatchTests {
    @Test("every unfinished transaction goes in ONE request, up to 100 a request")
    func oneRequest() async throws {
        let h = LifecycleHarness()
        h.store.set { $0.unfinished = (1...130).map { h.store.transaction(UInt64($0)) } }
        let engine = h.engine()
        await engine.start()
        #expect(h.lifecycle.restores.map(\.count) == [100, 30])
        #expect(h.lifecycle.restores.first?.first == "jws.1")
        #expect(h.store.finished.count == 130)
        await engine.stop()
    }

    @Test("the results come back in the order given, with the unverified and the one in progress in place")
    func resultsInOrder() async {
        let h = LifecycleHarness()
        let engine = h.engine()
        let results = await engine.process([
            h.store.transaction(1),
            .unverified(productID: "pro.monthly", transactionID: 9, reason: "bad"),
            h.store.transaction(3, product: "lifetime", kind: .nonConsumable),
        ])
        #expect(results.count == 3)
        #expect(results[0].billing?.plan.handle == "pro")
        #expect(results[1] == .unverified)
        #expect(results[2].billing?.plan.handle == "pro")
        #expect(h.lifecycle.restores == [["jws.1", "jws.3"]])
    }

    @Test("a consumable the app has no handler for and the server did not apply is NOT finished")
    func consumableNotApplied() async {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restored = 0 }
        let engine = h.engine()
        let results = await engine.process([
            h.store.transaction(1, product: "pack30", kind: .consumable),
            h.store.transaction(2),
        ])
        #expect(results[0] == .deferred(nil))
        #expect(results[1].billing != nil)
        #expect(h.store.finished == [2])
        // The consumable went alone, so the answer says whether it was applied.
        #expect(h.lifecycle.restores == [["jws.1"], ["jws.2"]])
    }

    @Test("a consumable the server applied is finished; a handler that says standard is no exception")
    func consumableApplied() async {
        let h = LifecycleHarness()
        let engine = h.engine(handler: { _ in .standard })
        let result = await engine.process(h.store.transaction(1, product: "pack30", kind: .consumable))
        #expect(result.billing != nil)
        #expect(h.store.finished == [1])
    }

    @Test("a subscription the server answered 2xx for is finished even when another account owns it")
    func ownedByAnother() async {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restored = 0 }
        let result = await h.engine().process(h.store.transaction(1))
        #expect(result.billing != nil)
        #expect(h.store.finished == [1])
    }
}

@Suite("BillingEngine: start, and asking again")
struct BillingRetryTests {
    @Test("start(awaitingUnfinished: false) returns before the server answered; waitForUnfinished awaits it")
    func offTheCallersPath() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restoreOverride = .json(200, #"{"restored":1,"billing":\#(snapshotJSON)}"#).delayed(by: 0.4) }
        h.store.set { $0.unfinished = [h.store.transaction(1)] }
        let engine = h.engine()
        let started = ContinuousClock.now
        await engine.start(awaitingUnfinished: false)
        #expect(ContinuousClock.now - started < .milliseconds(300))
        #expect(h.store.finished.isEmpty)
        await engine.waitForUnfinished()
        #expect(h.store.finished == [1])
        await engine.stop()
    }

    @Test("a transaction the server did not take is asked again by itself once the server is back")
    func retriesBySelf() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restoreOverride = .json(503, #"{"code":"unavailable","requestId":"r"}"#) }
        h.store.set { $0.unfinished = [h.store.transaction(7)] }
        let engine = h.engine()
        await engine.start()
        #expect(h.store.finished.isEmpty)

        h.lifecycle.set { $0.restoreOverride = nil }
        try await h.eventually { !h.store.finished.isEmpty }
        #expect(h.store.finished == [7])
        #expect(await engine.cached()?.snapshot.plan.handle == "pro")
        await engine.stop()
    }

    @Test("a purchase the server did not take is finished in this session once it is back, without a new start")
    func purchaseRetries() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restoreOverride = FakeResponse.failing(.notConnectedToInternet) }
        h.store.set { $0.purchaseResult = .success(.success(h.store.transaction(5))) }
        let engine = h.engine()
        let stream = engine.snapshots()
        h.store.set { $0.unfinished = [h.store.transaction(5)] }
        let outcome = try await engine.purchase("pro.monthly", appAccountToken: UUID())
        guard case .purchased(_, let billing) = outcome else { Issue.record("expected purchased"); return }
        #expect(billing == nil)

        h.lifecycle.set { $0.restoreOverride = nil }
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next()?.plan.handle == "pro")
        #expect(h.store.finished == [5])
        await engine.stop()
    }

    @Test("the app's handler that said later is asked again")
    func handlerLater() async throws {
        let h = LifecycleHarness()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let engine = h.engine(handler: { _ in
            let count = asked.withLock { count -> Int in
                count += 1
                return count
            }
            return count < 2 ? .later : .handled
        })
        h.store.set { $0.unfinished = [h.store.transaction(1, product: "pack30", kind: .consumable)] }
        await engine.start()
        try await h.eventually { !h.store.finished.isEmpty }
        #expect(h.store.finished == [1])
        #expect(asked.withLock { $0 } == 2)
        await engine.stop()
    }

    @Test("a refusal of the request itself (400) is not asked again")
    func refusalNotRetried() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restoreOverride = .json(400, #"{"code":"invalid_request","requestId":"r"}"#) }
        h.store.set { $0.unfinished = [h.store.transaction(1)] }
        let engine = h.engine()
        await engine.start()
        try await Task.sleep(for: .milliseconds(250))
        #expect(h.lifecycle.restores.count == 1)
        #expect(h.store.finished.isEmpty)
        await engine.stop()
    }

    @Test("stop() ends the automatic retries")
    func stopEndsRetries() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restoreOverride = .json(503, #"{"code":"unavailable","requestId":"r"}"#) }
        h.store.set { $0.unfinished = [h.store.transaction(1)] }
        let engine = h.engine()
        await engine.start()
        await engine.stop()
        h.lifecycle.set { $0.restoreOverride = nil }
        try await Task.sleep(for: .milliseconds(250))
        #expect(h.store.finished.isEmpty)
    }

    @Test("retryUnfinished() tries again at once")
    func manualRetry() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.restoreOverride = .json(503, #"{"code":"unavailable","requestId":"r"}"#) }
        h.store.set { $0.unfinished = [h.store.transaction(1)] }
        let engine = h.engine()
        _ = await engine.process(await h.store.unfinished())
        h.lifecycle.set { $0.restoreOverride = nil }
        await engine.retryUnfinished()
        #expect(h.store.finished == [1])
        await engine.stop()
    }

    @Test("the default wait grows from 30 seconds to 15 minutes")
    func defaultDelay() {
        let waits = (0...7).map { BillingEngine.defaultRetryDelay($0) }
        #expect(waits == [.seconds(30), .seconds(60), .seconds(120), .seconds(240), .seconds(480), .seconds(900), .seconds(900), .seconds(900)])
    }
}

/// A provider whose session is fine but whose refresh cannot be made now (offline).
private struct OfflineRefresh: TokenProvider {
    func accessToken() async -> String? { "tok" }
    func refreshAccessToken() async -> String? { nil }
    func refreshToken(replacing rejected: String) async -> TokenRefreshResult { .transient(.transport(.notConnectedToInternet)) }
}

@Suite("BillingEngine: a refresh that cannot be made is not a refusal")
struct BillingTransientRefreshTests {
    @Test("a 401 whose refresh could not be made now still serves the kept snapshot, not a refusal")
    func cacheCoversATransientRefresh() async {
        let h = LifecycleHarness()
        _ = await h.engine().load()
        h.lifecycle.set { $0.read = .json(401, #"{"code":"unauthorized","requestId":"r"}"#) }
        let offline = BillingEngine(http: h.lifecycle.server.client(tokens: OfflineRefresh()), store: h.store, cache: h.cache, now: h.clock.read)
        let reading = await offline.load()
        #expect(reading.snapshot?.plan.handle == "pro")
        if case .cached = reading {} else { Issue.record("expected the cache, got \(reading)") }
    }

    @Test("a 401 whose session is lost is a refusal: the cache does not cover it")
    func lostSessionIsARefusal() async {
        let h = LifecycleHarness()
        _ = await h.engine().load()
        h.lifecycle.set { $0.read = .json(401, #"{"code":"unauthorized","requestId":"r"}"#) }
        let lost = BillingEngine(http: h.lifecycle.server.client(tokens: FakeTokens(current: "tok", next: nil)), store: h.store, cache: h.cache, now: h.clock.read)
        #expect(await lost.load().snapshot == nil)
    }
}

@Suite("BillingEngine: the newest snapshot, and one account's plan is not another's")
struct BillingScopeTests {
    @Test("a read sent before a restore and answered after it does not show the free plan again")
    func olderReadLandsLast() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.read = .json(200, olderFreeJSON).delayed(by: 0.4) }
        h.store.set { $0.entitlements = [h.store.transaction(1)] }
        let engine = h.engine()
        let stream = engine.snapshots()
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let listening = Task { for await snapshot in stream { seen.withLock { $0.append(snapshot.plan.handle) } } }
        defer { listening.cancel() }

        let read = Task { try? await engine.refresh() }
        try await h.eventually { h.lifecycle.reads == 1 }
        let restored = try await engine.syncEntitlements()
        #expect(restored.billing.plan.handle == "pro")

        #expect(await read.value?.plan.handle == "pro")
        #expect(h.cache.load()?.snapshot.plan.handle == "pro")
        #expect(await engine.current().snapshot?.plan.handle == "pro")
        try await Task.sleep(for: .milliseconds(100))
        #expect(seen.withLock { $0 } == ["pro"])
    }

    @Test("an equal or newer read still replaces what is kept")
    func newerReplaces() async throws {
        let h = LifecycleHarness()
        let engine = h.engine()
        _ = try await engine.refresh()
        h.lifecycle.set { $0.read = .json(200, freeJSON.replacingOccurrences(of: "1765800000000", with: "1765900000000")) }
        #expect(try await engine.refresh().plan.handle == "free")
        #expect(h.cache.load()?.snapshot.plan.handle == "free")
    }

    @Test("a snapshot kept for one account is never served to another, offline or not")
    func accountSwitch() async throws {
        let h = LifecycleHarness()
        let accounts = FakeAccounts("acc_a")
        let engine = h.engine(accounts: accounts)
        await engine.start()
        _ = await engine.load()
        #expect(h.cache.load()?.accountID == "acc_a")
        #expect(await engine.current().snapshot?.plan.handle == "pro")

        h.lifecycle.set { $0.read = FakeResponse(status: 503, headers: ["retry-after": "5"]) }
        accounts.switchTo("acc_b")
        try await h.eventually { h.cache.load() == nil }
        #expect(h.cache.load() == nil)
        #expect(await engine.current() == .unavailable(nil))
        let offline = await engine.load()
        #expect(offline.snapshot == nil)
        await engine.stop()
    }

    @Test("a cold start as another account drops the snapshot of the one that was there")
    func coldStartOtherAccount() async throws {
        let h = LifecycleHarness()
        let first = h.engine(accounts: FakeAccounts("acc_a"))
        await first.start()
        _ = await first.load()
        await first.stop()
        #expect(h.cache.load()?.accountID == "acc_a")

        h.lifecycle.set { $0.read = FakeResponse(status: 503) }
        let second = h.engine(accounts: FakeAccounts("acc_b"))
        await second.start()
        #expect(await second.current() == .unavailable(nil))
        #expect(h.cache.load() == nil)
        await second.stop()

        let same = h.engine(accounts: FakeAccounts("acc_a"))
        h.lifecycle.set { $0.read = .json(200, snapshotJSON) }
        await same.start()
        _ = await same.load()
        h.lifecycle.set { $0.read = FakeResponse(status: 503) }
        let again = h.engine(accounts: FakeAccounts("acc_a"))
        await again.start()
        #expect(await again.current().snapshot?.plan.handle == "pro")
    }

    @Test("a snapshot kept before 2.3 (no account on it) is not served once the engine knows the account")
    func legacyCache() async {
        let h = LifecycleHarness()
        let snapshot = try? JSONDecoder().decode(BillingSnapshot.self, from: Data(snapshotJSON.utf8))
        if let snapshot { h.cache.save(CachedBilling(snapshot: snapshot, savedAt: h.clock.read())) }
        let engine = h.engine(accounts: FakeAccounts("acc_a"))
        await engine.start()
        #expect(await engine.current() == .unavailable(nil))
        await engine.stop()
    }

    @Test("an answer that arrives after the account changed is for the one that left: not kept, not published")
    func answerAfterSwitch() async throws {
        let h = LifecycleHarness()
        h.lifecycle.set { $0.read = .json(200, snapshotJSON).delayed(by: 0.4) }
        let accounts = FakeAccounts("acc_a")
        let engine = h.engine(accounts: accounts)
        await engine.start()
        let reading = Task { await engine.load() }
        try await h.eventually { h.lifecycle.reads == 1 }
        accounts.switchTo("acc_b")
        _ = await reading.value
        #expect(h.cache.load() == nil)
        #expect(await engine.current() == .unavailable(nil))
        await engine.stop()
    }

    @Test("accountChanged(to:) by hand drops what another account had")
    func byHand() async {
        let h = LifecycleHarness()
        let engine = h.engine()
        _ = await engine.load()
        #expect(h.cache.load() != nil)
        await engine.accountChanged(to: "acc_b")
        #expect(h.cache.load() == nil)
    }
}
