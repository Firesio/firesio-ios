import FiresioCore
import Foundation

/// What one transaction came to, and whether the engine should ask again by itself.
struct TransactionOutcome {
    var result: BillingEngine.TransactionResult
    /// Left unfinished for a reason that may pass (the server not reached, no session yet, the app's
    /// handler said `later`): not for a refusal that would be the same next time.
    var retry = false
}

private typealias Pending = (index: Int, transaction: StoreTransaction)

extension BillingEngine {
    /// Handles one transaction: the app's handler first, else the server; finished only once
    /// delivered. `start()` and `purchase` call it; an app calls it with the result of a StoreKit
    /// view (`process(_ result: VerificationResult<Transaction>)`). One the server did not take is
    /// asked for again by itself, with a growing wait, until `stop()`.
    @discardableResult
    public func process(_ verification: StoreVerification) async -> TransactionResult {
        await process([verification])[0]
    }

    /// Handles several transactions, with one request for up to 100 of them (a consumable the app
    /// does not deliver itself goes alone, so the answer says whether the server applied it). The
    /// results come in the order of `verifications`.
    @discardableResult
    public func process(_ verifications: [StoreVerification]) async -> [TransactionResult] {
        let outcomes = await settleAll(verifications)
        if outcomes.contains(where: \.retry) { scheduleRetry() }
        return outcomes.map(\.result)
    }

    /// Handles what `Transaction.unfinished` holds now, and asks again by itself for what the server
    /// did not take. The app calls it when the network is back; `start()` calls it at launch.
    public func retryUnfinished() async {
        await handleUnfinished()
    }

    func handleUnfinished() async {
        await process(await store.unfinished())
    }

    // MARK: - Settling

    private func settleAll(_ verifications: [StoreVerification]) async -> [TransactionOutcome] {
        var outcomes = [TransactionOutcome?](repeating: nil, count: verifications.count)
        var claimed: [Pending] = []
        for (index, verification) in verifications.enumerated() {
            guard case .verified(let transaction) = verification else {
                if case .unverified(let productID, let transactionID, let reason) = verification {
                    logger.error("Unverified transaction \(transactionID, privacy: .public) of \(productID, privacy: .public): \(reason, privacy: .public)")
                }
                outcomes[index] = TransactionOutcome(result: .unverified)
                continue
            }
            if inFlight.insert(transaction.id).inserted {
                claimed.append((index, transaction))
            } else {
                outcomes[index] = TransactionOutcome(result: .inProgress)
            }
        }
        let toSend = await handledByTheApp(claimed, into: &outcomes)
        for group in Self.groups(toSend) {
            for (index, outcome) in await send(group) { outcomes[index] = outcome }
        }
        for item in claimed { inFlight.remove(item.transaction.id) }
        return outcomes.map { $0 ?? TransactionOutcome(result: .inProgress) }
    }

    /// Lets the app's handler take what is its own; returns what is left for the server.
    private func handledByTheApp(_ claimed: [Pending], into outcomes: inout [TransactionOutcome?]) async -> [Pending] {
        guard let handler else { return claimed }
        var left: [Pending] = []
        for item in claimed {
            switch await handler(item.transaction) {
            case .handled:
                await item.transaction.finish()
                outcomes[item.index] = TransactionOutcome(result: .delivered(nil))
            case .later:
                outcomes[item.index] = TransactionOutcome(result: .deferred(nil), retry: true)
            case .standard:
                left.append(item)
            }
        }
        return left
    }

    /// One request for a group. A 2xx finishes its transactions, except a consumable the server did
    /// not apply (`restored` 0) and that the app has no handler for: nothing would deliver it, and
    /// finishing it would lose what the person paid for.
    private func send(_ group: [Pending]) async -> [(Int, TransactionOutcome)] {
        let account = await currentAccount()
        do {
            let answer = try await client.restore(signedTransactions: group.map(\.transaction.signedTransaction))
            let kept = keep(answer.billing, for: account)
            var outcomes: [(Int, TransactionOutcome)] = []
            for item in group {
                if item.transaction.kind == .consumable, answer.restored == 0 {
                    logger.notice("Consumable \(item.transaction.id, privacy: .public) of \(item.transaction.productID, privacy: .public) was not applied by the server and has no handler: left unfinished")
                    outcomes.append((item.index, TransactionOutcome(result: .deferred(nil))))
                } else {
                    await item.transaction.finish()
                    outcomes.append((item.index, TransactionOutcome(result: .delivered(kept.snapshot))))
                }
            }
            if kept.isNewest { broadcast.publish(kept.snapshot) }
            return outcomes
        } catch {
            logger.notice("\(group.count, privacy: .public) transaction(s) left unfinished: the server did not take them")
            let retry = Self.isWorthAskingAgain(error)
            return group.map { ($0.index, TransactionOutcome(result: .deferred(error), retry: retry)) }
        }
    }

    /// At most `BillingClient.maxSignedTransactions` a request; a consumable alone.
    private static func groups(_ items: [Pending]) -> [[Pending]] {
        var groups: [[Pending]] = []
        var batch: [Pending] = []
        for item in items {
            if item.transaction.kind == .consumable {
                groups.append([item])
                continue
            }
            batch.append(item)
            if batch.count == BillingClient.maxSignedTransactions {
                groups.append(batch)
                batch = []
            }
        }
        if !batch.isEmpty { groups.append(batch) }
        return groups
    }

    /// A failure that may pass (no network, a server error, no session yet, a token that is being
    /// replaced) is asked again; a refusal of the request itself would be the same.
    private static func isWorthAskingAgain(_ error: FiresioError) -> Bool {
        error.isTransient || error == .notAuthenticated || error.apiError?.status == 401
    }

    // MARK: - Asking again

    func scheduleRetry() {
        guard retryTask == nil else { return }
        let delay = retryDelay
        retryTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: delay(attempt))
                guard !Task.isCancelled, let self else { return }
                if await self.retryOnce() == false {
                    await self.retryFinished()
                    return
                }
                attempt += 1
            }
        }
    }

    /// Whether something that may still go through is waiting after this try.
    private func retryOnce() async -> Bool {
        await settleAll(await store.unfinished()).contains(where: \.retry)
    }

    private func retryFinished() {
        retryTask = nil
    }
}
