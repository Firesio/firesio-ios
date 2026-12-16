import Foundation
import os

/// A snapshot as it was kept on the device, with the device's time of receipt.
public struct CachedBilling: Sendable, Equatable, Codable {
    public let snapshot: BillingSnapshot
    /// When this device received it (the device's own clock, so a skewed clock does not shorten the grace).
    public let savedAt: Date
    /// The account it was read for (2.3), so another account is never shown it; `nil` in a snapshot
    /// kept before 2.3 or by an engine that was not given the session's account.
    public let accountID: String?

    public init(snapshot: BillingSnapshot, savedAt: Date, accountID: String? = nil) {
        self.snapshot = snapshot
        self.savedAt = savedAt
        self.accountID = accountID
    }

    /// Whether it may still be served at `now`: received at most `grace` ago. A clock set back
    /// before `savedAt` does not extend it, but one set back to a time between `savedAt` and
    /// `savedAt + grace` does: the grace follows the device's wall clock, and is an offline
    /// convenience, not a security control (the server decides what an account may do; an offline
    /// snapshot only decides what to show). There is no monotonic clock to use across a restart.
    public func isWithinGrace(_ grace: TimeInterval, now: Date) -> Bool {
        let age = now.timeIntervalSince(savedAt)
        return age >= 0 && age <= grace
    }
}

/// Where `BillingEngine` keeps the last snapshot for offline use.
public protocol BillingCache: Sendable {
    func load() -> CachedBilling?
    func save(_ cached: CachedBilling)
    func clear()
}

/// Keeps the snapshot in `UserDefaults` (an App Group suite lets extensions read it).
public struct UserDefaultsBillingCache: BillingCache {
    private let suiteName: String?
    private let key: String

    /// - Parameters:
    ///   - suiteName: an App Group to share with extensions; `nil` for the app's own defaults.
    ///   - key: the defaults key; an app that keeps one snapshot per account puts the account in it.
    public init(suiteName: String? = nil, key: String = "firesio.billing.snapshot.v1") {
        self.suiteName = suiteName
        self.key = key
    }

    public func load() -> CachedBilling? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(CachedBilling.self, from: data)
    }

    public func save(_ cached: CachedBilling) {
        guard let data = try? JSONEncoder().encode(cached) else { return }
        defaults.set(data, forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }

    private var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }
}

/// Keeps the snapshot in memory only (tests, previews).
public final class MemoryBillingCache: BillingCache {
    private let stored: OSAllocatedUnfairLock<CachedBilling?>

    public init(_ initial: CachedBilling? = nil) {
        stored = OSAllocatedUnfairLock(initialState: initial)
    }

    public func load() -> CachedBilling? {
        stored.withLock { $0 }
    }

    public func save(_ cached: CachedBilling) {
        stored.withLock { $0 = cached }
    }

    public func clear() {
        stored.withLock { $0 = nil }
    }
}
