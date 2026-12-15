import FiresioCore
import Foundation
import os

/// Why a billing call failed.
public enum BillingError: Error, Sendable, Equatable {
    /// The App Store refused or failed (`userCancelled` when the person cancelled).
    case store(StoreFailure)
    /// The app's server answered an error or was not reached.
    case server(FiresioError)
    /// StoreKit handed a transaction whose signature did not check out; nothing was delivered.
    case unverified(productID: String)
}

/// The billing the app may show, and where it came from.
public enum BillingReading: Sendable, Equatable {
    /// Just read from the server.
    case live(BillingSnapshot)
    /// The server could not be reached; the last snapshot, received within the offline grace.
    case cached(BillingSnapshot, savedAt: Date)
    /// Nothing to show: the server refused (the error) or could not be reached and the cache is
    /// empty or older than the grace (`nil` when the network was not asked).
    case unavailable(BillingError?)

    /// The snapshot, live or cached.
    public var snapshot: BillingSnapshot? {
        switch self {
        case .live(let snapshot), .cached(let snapshot, _): snapshot
        case .unavailable: nil
        }
    }
}

/// The App Store purchases of one account and the plan its server serves (ticket 61, step 61.5).
///
/// The engine sells nothing by itself and decides nothing: it loads products, buys with the
/// account's `appAccountToken`, hands every verified transaction to the server
/// (`POST /api/v1/billing/restore`) and finishes it only once the server took it, so a crash or a
/// lost network never loses a purchase (StoreKit hands it out again at the next `start()`). What the
/// account may do is the server's `BillingSnapshot`, kept on the device for an offline grace the app
/// chooses (72 hours by default).
public actor BillingEngine {
    /// The default offline grace: 72 hours.
    public static let defaultOfflineGrace: TimeInterval = 72 * 60 * 60

    /// What the app's own handler did with a transaction.
    public enum TransactionHandling: Sendable, Equatable {
        /// Not the app's: the engine sends it to `/billing/restore`.
        case standard
        /// The app delivered it (for example claimed a consumable on its own endpoint): the engine finishes it.
        case handled
        /// The app could not deliver it now: left unfinished, handed out again later.
        case later
    }

    /// A hook for products the app delivers itself (consumables with their own endpoint).
    public typealias TransactionHandler = @Sendable (StoreTransaction) async -> TransactionHandling

    /// What one transaction became.
    public enum TransactionResult: Sendable, Equatable {
        /// Delivered and finished; the snapshot when the server sent one.
        case delivered(BillingSnapshot?)
        /// Left unfinished (the server not reached, no session, or the app's handler said `later`).
        case deferred(FiresioError?)
        /// The signature did not check out; nothing delivered, nothing finished.
        case unverified
        /// The same transaction is being handled right now.
        case inProgress

        /// The snapshot the server answered, if any.
        public var billing: BillingSnapshot? {
            if case .delivered(let snapshot) = self { return snapshot }
            return nil
        }
    }

    /// What a purchase ended with.
    public enum PurchaseOutcome: Sendable {
        /// Bought. `billing` is the server's answer; `nil` when it was not reached (the transaction
        /// stays unfinished and is sent again at the next `start()` or update).
        case purchased(StoreTransaction, billing: BillingSnapshot?)
        /// Waiting on someone else (Ask to Buy); it arrives through `Transaction.updates`.
        case pending
        case userCancelled
    }

    private let client: BillingClient
    private let store: any StoreGateway
    private let cache: any BillingCache
    private let offlineGrace: TimeInterval
    private let handler: TransactionHandler?
    private let now: @Sendable () -> Date
    private let logger: Logger
    private let broadcast = SnapshotBroadcast()

    private var latest: CachedBilling?
    private var updatesTask: Task<Void, Never>?
    private var inFlight: Set<UInt64> = []

    /// - Parameters:
    ///   - http: the app's shared client.
    ///   - store: the App Store (`AppStoreGateway()`); tests give a fake.
    ///   - cache: where the last snapshot is kept (`UserDefaultsBillingCache()`).
    ///   - offlineGrace: how long a kept snapshot may be served when the server cannot be reached.
    ///   - path: the billing endpoint, `api/v1/billing` unless the server mounts it elsewhere.
    ///   - handler: the app's hook for transactions it delivers itself; `nil`: every one goes to the server.
    ///   - now: the clock (tests pass their own).
    ///   - logger: product and transaction ids only, never a JWS.
    public init(
        http: FiresioHTTPClient,
        store: any StoreGateway = AppStoreGateway(),
        cache: any BillingCache = UserDefaultsBillingCache(),
        offlineGrace: TimeInterval = BillingEngine.defaultOfflineGrace,
        path: String = "api/v1/billing",
        handler: TransactionHandler? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        logger: Logger = FiresioLog.logger(category: "billing")
    ) {
        self.client = BillingClient(http: http, path: path)
        self.store = store
        self.cache = cache
        self.offlineGrace = offlineGrace
        self.handler = handler
        self.now = now
        self.logger = logger
    }

    deinit {
        updatesTask?.cancel()
    }

    // MARK: - Transactions

    /// Listens to `Transaction.updates` and handles what `Transaction.unfinished` holds. Call once
    /// at launch, as early as possible; calling again does nothing until `stop()`.
    public func start() async {
        guard updatesTask == nil else { return }
        let updates = store.updates()
        updatesTask = Task { [weak self] in
            for await verification in updates {
                guard let self else { return }
                await self.process(verification)
            }
        }
        for verification in await store.unfinished() {
            await process(verification)
        }
    }

    /// Stops listening to `Transaction.updates`.
    public func stop() {
        updatesTask?.cancel()
        updatesTask = nil
    }

    /// Handles one transaction: the app's handler first, else the server; finished only once
    /// delivered. `start()` and `purchase` call it; an app calls it with the result of a StoreKit
    /// view (`process(_ result: VerificationResult<Transaction>)`).
    @discardableResult
    public func process(_ verification: StoreVerification) async -> TransactionResult {
        guard case .verified(let transaction) = verification else {
            if case .unverified(let productID, let transactionID, let reason) = verification {
                logger.error("Unverified transaction \(transactionID, privacy: .public) of \(productID, privacy: .public): \(reason, privacy: .public)")
            }
            return .unverified
        }
        guard inFlight.insert(transaction.id).inserted else { return .inProgress }
        defer { inFlight.remove(transaction.id) }

        if let handler {
            switch await handler(transaction) {
            case .handled:
                await transaction.finish()
                return .delivered(nil)
            case .later:
                return .deferred(nil)
            case .standard:
                break
            }
        }
        do {
            let result = try await client.restore(signedTransactions: [transaction.signedTransaction])
            keep(result.billing)
            await transaction.finish()
            broadcast.publish(result.billing)
            return .delivered(result.billing)
        } catch {
            logger.notice("Transaction \(transaction.id, privacy: .public) of \(transaction.productID, privacy: .public) left unfinished: the server did not take it")
            return .deferred(error)
        }
    }

    // MARK: - Products and purchase

    /// The products with these ids, in the order of `ids` (ids the App Store does not know are left
    /// out). Asked each time: the App Store may answer with only some products at first.
    public func products(_ ids: [String]) async throws(BillingError) -> [StoreProduct] {
        let found: [StoreProduct]
        do {
            found = try await store.products(for: ids)
        } catch {
            throw .store(error)
        }
        return found.sorted { (ids.firstIndex(of: $0.id) ?? .max) < (ids.firstIndex(of: $1.id) ?? .max) }
    }

    /// Buys a product for the account. `appAccountToken` is the account's UUID as the app's server
    /// knows it, so Apple's notifications name the owner.
    public func purchase(_ productID: String, appAccountToken: UUID) async throws(BillingError) -> PurchaseOutcome {
        let result: StorePurchaseResult
        do {
            result = try await store.purchase(productID: productID, appAccountToken: appAccountToken)
        } catch {
            throw .store(error)
        }
        switch result {
        case .pending:
            return .pending
        case .userCancelled:
            return .userCancelled
        case .success(let verification):
            guard case .verified(let transaction) = verification else {
                _ = await process(verification)
                throw .unverified(productID: productID)
            }
            let delivered = await process(verification)
            return .purchased(transaction, billing: delivered.billing)
        }
    }

    // MARK: - Restore

    /// Sends every current entitlement (`Transaction.currentEntitlements`, as JWS) to
    /// `POST /api/v1/billing/restore`. With none, reads `GET /api/v1/billing` instead.
    @discardableResult
    public func syncEntitlements() async throws(BillingError) -> BillingRestoreResult {
        var signed: [String] = []
        for verification in await store.currentEntitlements() {
            switch verification {
            case .verified(let transaction):
                signed.append(transaction.signedTransaction)
            case .unverified(let productID, let transactionID, _):
                logger.error("Skipped unverified entitlement \(transactionID, privacy: .public) of \(productID, privacy: .public)")
            }
        }
        guard !signed.isEmpty else {
            return BillingRestoreResult(restored: 0, billing: try await refresh())
        }
        do {
            let result = try await client.restore(signedTransactions: signed)
            keep(result.billing)
            broadcast.publish(result.billing)
            return result
        } catch {
            throw .server(error)
        }
    }

    /// The Restore Purchases button: `AppStore.sync()` (the person may be asked to sign in), then
    /// `syncEntitlements()`. A cancelled sign-in throws `.store(.userCancelled)`; any other failure of
    /// the sync still sends what the device holds.
    @discardableResult
    public func restorePurchases() async throws(BillingError) -> BillingRestoreResult {
        do {
            try await store.sync()
        } catch {
            if error == .userCancelled { throw .store(.userCancelled) }
            logger.notice("AppStore.sync failed; sending what the device holds")
        }
        return try await syncEntitlements()
    }

    // MARK: - Snapshot

    /// Reads `GET /api/v1/billing`, keeps it for offline use and tells `snapshots()`.
    @discardableResult
    public func refresh() async throws(BillingError) -> BillingSnapshot {
        do {
            let snapshot = try await client.snapshot()
            keep(snapshot)
            broadcast.publish(snapshot)
            return snapshot
        } catch {
            throw .server(error)
        }
    }

    /// Reads the server; when it cannot be reached (offline, 5xx, 429 `rate_limited`), the kept
    /// snapshot within the grace. A refusal (401, 403) is never covered by the cache.
    public func load() async -> BillingReading {
        do {
            return .live(try await refresh())
        } catch {
            guard case .server(let failure) = error, Self.isUnreachable(failure), let kept = cached() else {
                return .unavailable(error)
            }
            return .cached(kept.snapshot, savedAt: kept.savedAt)
        }
    }

    /// The kept snapshot without asking the network: `.cached` within the grace, else `.unavailable(nil)`.
    public func current() -> BillingReading {
        guard let kept = cached() else { return .unavailable(nil) }
        return .cached(kept.snapshot, savedAt: kept.savedAt)
    }

    /// The kept snapshot when it was received within the grace.
    public func cached() -> CachedBilling? {
        if latest == nil { latest = cache.load() }
        guard let latest, latest.isWithinGrace(offlineGrace, now: now()) else { return nil }
        return latest
    }

    /// Every snapshot the engine reads or receives from now on (a renewal or refund through
    /// `Transaction.updates` included). Ends when the iterating task is cancelled.
    public nonisolated func snapshots() -> AsyncStream<BillingSnapshot> {
        broadcast.stream()
    }

    /// Forgets the kept snapshot (logout, another account).
    public func forget() {
        latest = nil
        cache.clear()
    }

    // MARK: - Private

    private func keep(_ snapshot: BillingSnapshot) {
        let kept = CachedBilling(snapshot: snapshot, savedAt: now())
        latest = kept
        cache.save(kept)
    }

    private static func isUnreachable(_ error: FiresioError) -> Bool {
        switch error {
        case .transport, .invalidResponse:
            return true
        case .api(let api):
            return api.kind == .serverError || api.kind == .unavailable || api.kind == .rateLimited
        default:
            return false
        }
    }
}

/// Fans snapshots out to every `snapshots()` stream.
final class SnapshotBroadcast: Sendable {
    private let subscribers = OSAllocatedUnfairLock(initialState: [UUID: AsyncStream<BillingSnapshot>.Continuation]())

    func stream() -> AsyncStream<BillingSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: BillingSnapshot.self, bufferingPolicy: .bufferingNewest(8))
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock { _ = $0.removeValue(forKey: id) }
        }
        return stream
    }

    func publish(_ snapshot: BillingSnapshot) {
        for subscriber in subscribers.withLock({ Array($0.values) }) {
            subscriber.yield(snapshot)
        }
    }
}
