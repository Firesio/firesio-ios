import Foundation
import StoreKit

/// `StoreGateway` over StoreKit 2. Products are kept after their first load, so a purchase does
/// not ask the App Store for its product again.
public actor AppStoreGateway: StoreGateway {
    private var loaded: [String: Product] = [:]

    public init() {}

    public func products(for ids: [String]) async throws(StoreFailure) -> [StoreProduct] {
        let products: [Product]
        do {
            products = try await Product.products(for: ids)
        } catch {
            throw Self.failure(error)
        }
        for product in products {
            loaded[product.id] = product
        }
        return products.map(Self.storeProduct)
    }

    public func purchase(productID: String, appAccountToken: UUID) async throws(StoreFailure) -> StorePurchaseResult {
        let product = try await product(id: productID)
        let result: Product.PurchaseResult
        do {
            result = try await product.purchase(options: [.appAccountToken(appAccountToken)])
        } catch {
            throw Self.failure(error)
        }
        switch result {
        case .success(let verification):
            return .success(Self.verification(verification))
        case .pending:
            return .pending
        case .userCancelled:
            return .userCancelled
        @unknown default:
            return .pending
        }
    }

    public nonisolated func updates() -> AsyncStream<StoreVerification> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .utility) {
                for await result in Transaction.updates {
                    continuation.yield(Self.verification(result))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public nonisolated func unfinished() async -> [StoreVerification] {
        var all: [StoreVerification] = []
        for await result in Transaction.unfinished {
            all.append(Self.verification(result))
        }
        return all
    }

    public nonisolated func currentEntitlements() async -> [StoreVerification] {
        var all: [StoreVerification] = []
        for await result in Transaction.currentEntitlements {
            all.append(Self.verification(result))
        }
        return all
    }

    public nonisolated func sync() async throws(StoreFailure) {
        do {
            try await AppStore.sync()
        } catch {
            throw Self.failure(error)
        }
    }

    /// Reads a `VerificationResult` StoreKit gave elsewhere (the completion of a StoreKit view)
    /// into what `BillingEngine.process(_:)` takes.
    public nonisolated static func verification(_ result: VerificationResult<Transaction>) -> StoreVerification {
        switch result {
        case .verified(let transaction):
            return .verified(storeTransaction(transaction, signed: result.jwsRepresentation))
        case .unverified(let transaction, let error):
            return .unverified(productID: transaction.productID, transactionID: transaction.id, reason: String(describing: error))
        }
    }

    // MARK: - Mapping

    private func product(id: String) async throws(StoreFailure) -> Product {
        if let product = loaded[id] { return product }
        _ = try await products(for: [id])
        guard let product = loaded[id] else { throw .productNotFound(id) }
        return product
    }

    private nonisolated static func storeTransaction(_ transaction: Transaction, signed: String) -> StoreTransaction {
        StoreTransaction(
            id: transaction.id,
            originalID: transaction.originalID,
            productID: transaction.productID,
            kind: kind(transaction.productType),
            purchaseDate: transaction.purchaseDate,
            expirationDate: transaction.expirationDate,
            revocationDate: transaction.revocationDate,
            appAccountToken: transaction.appAccountToken,
            environment: transaction.environment.rawValue,
            signedTransaction: signed,
            finish: { await transaction.finish() }
        )
    }

    private nonisolated static func storeProduct(_ product: Product) -> StoreProduct {
        StoreProduct(
            id: product.id,
            kind: kind(product.type),
            displayName: product.displayName,
            description: product.description,
            displayPrice: product.displayPrice,
            price: product.price,
            currencyCode: product.priceFormatStyle.currencyCode,
            period: product.subscription.map { period($0.subscriptionPeriod) },
            subscriptionGroupID: product.subscription?.subscriptionGroupID,
            isFamilyShareable: product.isFamilyShareable
        )
    }

    private nonisolated static func kind(_ type: Product.ProductType) -> StoreProduct.Kind {
        switch type {
        case .consumable: .consumable
        case .nonConsumable: .nonConsumable
        case .autoRenewable: .autoRenewable
        case .nonRenewable: .nonRenewable
        default: .unknown
        }
    }

    private nonisolated static func period(_ period: Product.SubscriptionPeriod) -> StoreProduct.Period {
        let unit: StoreProduct.Period.Unit = switch period.unit {
        case .day: .day
        case .week: .week
        case .month: .month
        case .year: .year
        @unknown default: .month
        }
        return StoreProduct.Period(unit: unit, value: period.value)
    }

    private nonisolated static func failure(_ error: any Error) -> StoreFailure {
        if let error = error as? StoreKitError {
            switch error {
            case .userCancelled: return .userCancelled
            case .networkError: return .network
            default: return .failed(String(describing: error))
            }
        }
        if let error = error as? Product.PurchaseError {
            switch error {
            case .purchaseNotAllowed: return .notAllowed
            case .productUnavailable: return .productNotFound("")
            default: return .failed(String(describing: error))
            }
        }
        return .failed(String(describing: error))
    }
}

public extension BillingEngine {
    /// Handles the result of a purchase made by a StoreKit view (`onInAppPurchaseCompletion`), like
    /// any other transaction: sent to the server, finished once taken. Give the view the account's
    /// token too: `.inAppPurchaseOptions { _ in [.appAccountToken(token)] }`.
    @discardableResult
    func process(_ result: VerificationResult<Transaction>) async -> TransactionResult {
        await process(AppStoreGateway.verification(result))
    }
}
