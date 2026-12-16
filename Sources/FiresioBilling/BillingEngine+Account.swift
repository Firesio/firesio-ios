import FiresioCore
import Foundation

extension BillingEngine {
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
    func scoped(_ kept: CachedBilling?) -> CachedBilling? {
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
