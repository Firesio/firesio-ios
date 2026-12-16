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
/// lost network never loses a purchase (StoreKit hands it out again at the next `start()`, and the
/// engine asks again by itself, with a growing wait, while the server cannot be reached). What the
/// account may do is the server's `BillingSnapshot`, kept on the device for an offline grace the app
/// chooses (72 hours by default), for the account it was read for and no other.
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

    /// The wait before the n-th (from 0) automatic retry of what the server did not take: 30 seconds,
    /// doubled each time, at most 15 minutes.
    public static let defaultRetryDelay: @Sendable (Int) -> Duration = { attempt in
        .seconds(min(900, 30 * (1 << min(attempt, 10))))
    }

    let client: BillingClient
    let store: any StoreGateway
    let cache: any BillingCache
    let offlineGrace: TimeInterval
    let handler: TransactionHandler?
    let now: @Sendable () -> Date
    let logger: Logger
    let broadcast = SnapshotBroadcast()
    let accounts: (any SessionAccountSource)?
    let retryDelay: @Sendable (Int) -> Duration

    var latest: CachedBilling?
    var updatesTask: Task<Void, Never>?
    var unfinishedTask: Task<Void, Never>?
    var retryTask: Task<Void, Never>?
    var accountsTask: Task<Void, Never>?
    var inFlight: Set<UInt64> = []
    /// The account the engine reads for, from `accounts` (or `accountChanged(to:)`).
    private var accountID: String?
    private var accountKnown = false

    /// - Parameters:
    ///   - http: the app's shared client.
    ///   - store: the App Store (`AppStoreGateway()`); tests give a fake.
    ///   - cache: where the last snapshot is kept (`UserDefaultsBillingCache()`).
    ///   - offlineGrace: how long a kept snapshot may be served when the server cannot be reached.
    ///   - path: the billing endpoint, `api/v1/billing` unless the server mounts it elsewhere.
    ///   - handler: the app's hook for transactions it delivers itself; `nil`: every one goes to the server.
    ///   - now: the clock (tests pass their own).
    ///   - logger: product and transaction ids only, never a JWS.
    ///   - accounts: the session's account (`AuthSession`). With it the kept snapshot belongs to the
    ///     account it was read for: another account (a Sign in with Apple that switched, a logout)
    ///     never gets it, and the engine drops it when the account changes. Without it nothing is
    ///     scoped, as before 2.3; tell the engine yourself with `accountChanged(to:)`.
    ///   - retryDelay: the wait before each automatic retry of a transaction the server did not take.
    public init(
        http: FiresioHTTPClient,
        store: any StoreGateway = AppStoreGateway(),
        cache: any BillingCache = UserDefaultsBillingCache(),
        offlineGrace: TimeInterval = BillingEngine.defaultOfflineGrace,
        path: String = "api/v1/billing",
        handler: TransactionHandler? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        logger: Logger = FiresioLog.logger(category: "billing"),
        accounts: (any SessionAccountSource)? = nil,
        retryDelay: @escaping @Sendable (Int) -> Duration = BillingEngine.defaultRetryDelay
    ) {
        self.client = BillingClient(http: http, path: path)
        self.store = store
        self.cache = cache
        self.offlineGrace = offlineGrace
        self.handler = handler
        self.now = now
        self.logger = logger
        self.accounts = accounts
        self.retryDelay = retryDelay
    }

    deinit {
        updatesTask?.cancel()
        unfinishedTask?.cancel()
        retryTask?.cancel()
        accountsTask?.cancel()
    }

    // MARK: - Transactions

    /// Listens to `Transaction.updates` and handles what `Transaction.unfinished` holds (all of it
    /// in one request, up to 100 a request). Call once at launch, as early as possible; calling
    /// again does nothing until `stop()`.
    ///
    /// - Parameter awaitingUnfinished: whether this returns only after the unfinished transactions
    ///   were handled (the default, as before: at most one request, which can take its 30 seconds
    ///   timeout). Pass `false` at launch to return as soon as the engine listens: they are handled
    ///   in a task of the engine's (`waitForUnfinished()` awaits it).
    public func start(awaitingUnfinished: Bool = true) async {
        guard updatesTask == nil else { return }
        _ = await currentAccount()
        observeAccounts()
        let updates = store.updates()
        updatesTask = Task { [weak self] in
            for await verification in updates {
                guard let self else { return }
                await self.process(verification)
            }
        }
        if awaitingUnfinished {
            await handleUnfinished()
        } else {
            unfinishedTask = Task { [weak self] in await self?.handleUnfinished() }
        }
    }

    /// Waits for the handling of the unfinished transactions that `start(awaitingUnfinished: false)` began.
    public func waitForUnfinished() async {
        await unfinishedTask?.value
    }

    /// Stops listening to `Transaction.updates` and ends the automatic retries.
    public func stop() {
        updatesTask?.cancel()
        updatesTask = nil
        unfinishedTask?.cancel()
        unfinishedTask = nil
        retryTask?.cancel()
        retryTask = nil
        accountsTask?.cancel()
        accountsTask = nil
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
        let account = await currentAccount()
        do {
            let result = try await client.restore(signedTransactions: signed)
            return BillingRestoreResult(restored: result.restored, billing: settle(result.billing, for: account))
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
    ///
    /// Answers the newest snapshot there is: a read that was sent before a restore and answered
    /// after it is older (`evaluatedAt`), is neither kept nor published, and gives way to the
    /// restore's, so a purchase is never shown as the free plan again.
    @discardableResult
    public func refresh() async throws(BillingError) -> BillingSnapshot {
        let account = await currentAccount()
        do {
            return settle(try await client.snapshot(), for: account)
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
            guard case .server(let failure) = error, failure.isTransient, let kept = cached() else {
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

    /// The kept snapshot when it was received within the grace, and (with `accounts:` given) for the
    /// account the engine reads for now. Before the engine has asked who that is (`start()`, or the
    /// first read) nothing is served: it would be a guess.
    public func cached() -> CachedBilling? {
        if latest == nil { latest = cache.load() }
        guard let kept = scoped(latest), kept.isWithinGrace(offlineGrace, now: now()) else { return nil }
        return kept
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

    // MARK: - Account

    /// Tells the engine which account it reads for. `AuthSession` does it through `accounts:`; an
    /// app without it calls this when the account changes (Sign in with Apple that switched, a
    /// logout). A kept snapshot of another account (or of none known) is dropped.
    public func accountChanged(to id: String?) {
        accountID = id
        accountKnown = true
        if let kept = latest ?? cache.load(), kept.accountID != id { forget() }
    }

    func currentAccount() async -> String? {
        guard let accounts else { return nil }
        let id = await accounts.currentAccountID()
        accountChanged(to: id)
        return id
    }

    func observeAccounts() {
        guard accountsTask == nil, let accounts else { return }
        let changes = accounts.accountIDChanges()
        accountsTask = Task { [weak self] in
            for await id in changes {
                guard let self else { return }
                await self.accountChanged(to: id)
            }
        }
    }

    /// `kept` when it may be shown to the account the engine reads for now.
    private func scoped(_ kept: CachedBilling?) -> CachedBilling? {
        guard accounts != nil else { return kept }
        guard accountKnown, kept?.accountID == accountID else { return nil }
        return kept
    }

    // MARK: - Keeping

    /// Keeps `snapshot`, read for `account`, and tells `snapshots()`; answers the newest there is.
    func settle(_ snapshot: BillingSnapshot, for account: String?) -> BillingSnapshot {
        let kept = keep(snapshot, for: account)
        if kept.isNewest { broadcast.publish(kept.snapshot) }
        return kept.snapshot
    }

    struct Kept {
        let snapshot: BillingSnapshot
        /// Whether it was kept (and is to be published): not an older one, not another account's.
        let isNewest: Bool
    }

    /// Keeps `snapshot` unless the account changed while its request was in flight (it is the answer
    /// for the one that left) or a newer one of the same account is kept already (`evaluatedAt`).
    func keep(_ snapshot: BillingSnapshot, for account: String?) -> Kept {
        if accounts != nil, accountKnown, account != accountID {
            return Kept(snapshot: snapshot, isNewest: false)
        }
        if let existing = scoped(latest ?? cache.load()), existing.accountID == account,
           existing.snapshot.evaluatedAt > snapshot.evaluatedAt {
            latest = existing
            return Kept(snapshot: existing.snapshot, isNewest: false)
        }
        let kept = CachedBilling(snapshot: snapshot, savedAt: now(), accountID: account)
        latest = kept
        cache.save(kept)
        return Kept(snapshot: snapshot, isNewest: true)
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
