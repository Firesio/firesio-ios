@testable import FiresioBilling
import Foundation
import os

/// A `StoreGateway` that answers what the test set and records what the engine did.
final class FakeStore: StoreGateway {
    struct State {
        var products: [StoreProduct] = []
        var purchaseResult: Result<StorePurchaseResult, StoreFailure> = .success(.userCancelled)
        var unfinished: [StoreVerification] = []
        var entitlements: [StoreVerification] = []
        var syncFailure: StoreFailure?
        var finished: [UInt64] = []
        var purchases: [(productID: String, token: UUID)] = []
        var syncCount = 0
        var updates: AsyncStream<StoreVerification>.Continuation?
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    private let stream: AsyncStream<StoreVerification>

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: StoreVerification.self)
        self.stream = stream
        state.withLock { $0.updates = continuation }
    }

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var finished: [UInt64] { state.withLock { $0.finished } }

    /// A verified transaction whose `finish()` is recorded here.
    func transaction(_ id: UInt64, product: String = "pro.monthly", kind: StoreProduct.Kind = .autoRenewable) -> StoreVerification {
        .verified(StoreTransaction(
            id: id,
            originalID: id,
            productID: product,
            kind: kind,
            purchaseDate: Date(timeIntervalSince1970: 1_700_000_000),
            signedTransaction: "jws.\(id)",
            // As StoreKit: a finished transaction is no longer in `Transaction.unfinished`.
            finish: { [state] in
                state.withLock { state in
                    state.finished.append(id)
                    state.unfinished.removeAll { verification in
                        if case .verified(let transaction) = verification { return transaction.id == id }
                        return false
                    }
                }
            }
        ))
    }

    /// Sends a transaction through `Transaction.updates`.
    func emitUpdate(_ verification: StoreVerification) {
        _ = state.withLock { $0.updates?.yield(verification) }
    }

    func products(for ids: [String]) async throws(StoreFailure) -> [StoreProduct] {
        state.withLock { state in state.products.filter { ids.contains($0.id) } }
    }

    func purchase(productID: String, appAccountToken: UUID) async throws(StoreFailure) -> StorePurchaseResult {
        let result = state.withLock { state in
            state.purchases.append((productID, appAccountToken))
            return state.purchaseResult
        }
        return try result.get()
    }

    func updates() -> AsyncStream<StoreVerification> {
        stream
    }

    func unfinished() async -> [StoreVerification] {
        state.withLock { $0.unfinished }
    }

    func currentEntitlements() async -> [StoreVerification] {
        state.withLock { $0.entitlements }
    }

    func sync() async throws(StoreFailure) {
        let failure = state.withLock { state in
            state.syncCount += 1
            return state.syncFailure
        }
        if let failure { throw failure }
    }
}
