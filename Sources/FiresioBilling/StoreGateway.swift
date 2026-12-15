import Foundation

/// The App Store as `BillingEngine` sees it. `AppStoreGateway` is StoreKit 2; tests give a fake.
public protocol StoreGateway: Sendable {
    /// The products with these ids the App Store knows (any order; unknown ids are left out).
    func products(for ids: [String]) async throws(StoreFailure) -> [StoreProduct]
    /// Buys a product for the account named by `appAccountToken`.
    func purchase(productID: String, appAccountToken: UUID) async throws(StoreFailure) -> StorePurchaseResult
    /// Transactions made outside the app's own purchase call (renewals, refunds, Ask to Buy,
    /// another device, offer codes). Each call is a new stream; it ends when its task is cancelled.
    func updates() -> AsyncStream<StoreVerification>
    /// Transactions not finished yet (a purchase interrupted by a crash, a server not reached).
    func unfinished() async -> [StoreVerification]
    /// The latest transaction of every product the person is entitled to now.
    func currentEntitlements() async -> [StoreVerification]
    /// Asks the App Store for this Apple ID's purchases (`AppStore.sync`; may ask the person to sign in).
    func sync() async throws(StoreFailure)
}

/// Why the App Store refused or failed.
public enum StoreFailure: Error, Sendable, Equatable {
    /// The App Store does not know the product (wrong id, not approved, not in this storefront).
    case productNotFound(String)
    /// The person cancelled (the purchase sheet, or the sign-in of `sync`).
    case userCancelled
    /// The device cannot reach the App Store.
    case network
    /// Purchases are not allowed on this device (Screen Time, a managed device).
    case notAllowed
    /// Anything else, described for logs.
    case failed(String)
}

/// A product as the App Store sells it.
public struct StoreProduct: Sendable, Equatable, Identifiable {
    /// What kind of product it is.
    public enum Kind: String, Sendable, Equatable, Codable {
        case consumable
        case nonConsumable = "non_consumable"
        case autoRenewable = "auto_renewable"
        case nonRenewable = "non_renewable"
        case unknown
    }

    /// How long one period of a subscription is.
    public struct Period: Sendable, Equatable {
        public enum Unit: String, Sendable, Equatable {
            case day, week, month, year
        }

        public let unit: Unit
        public let value: Int

        public init(unit: Unit, value: Int) {
            self.unit = unit
            self.value = value
        }
    }

    public let id: String
    public let kind: Kind
    public let displayName: String
    public let description: String
    /// The price as the App Store writes it for this storefront (`$4.99`).
    public let displayPrice: String
    public let price: Decimal
    /// ISO 4217 code of `price`, when known.
    public let currencyCode: String?
    /// The period of a subscription.
    public let period: Period?
    /// The subscription group of a subscription.
    public let subscriptionGroupID: String?
    public let isFamilyShareable: Bool

    public init(
        id: String,
        kind: Kind,
        displayName: String,
        description: String = "",
        displayPrice: String,
        price: Decimal,
        currencyCode: String? = nil,
        period: Period? = nil,
        subscriptionGroupID: String? = nil,
        isFamilyShareable: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.description = description
        self.displayPrice = displayPrice
        self.price = price
        self.currencyCode = currencyCode
        self.period = period
        self.subscriptionGroupID = subscriptionGroupID
        self.isFamilyShareable = isFamilyShareable
    }
}

/// A verified transaction: StoreKit's facts plus its signed form for the server.
public struct StoreTransaction: Sendable, Identifiable {
    public let id: UInt64
    public let originalID: UInt64
    public let productID: String
    public let kind: StoreProduct.Kind
    public let purchaseDate: Date
    public let expirationDate: Date?
    /// Set when Apple refunded or revoked it.
    public let revocationDate: Date?
    /// The account the purchase was made for.
    public let appAccountToken: UUID?
    /// `Production`, `Sandbox` or `Xcode`, as StoreKit says.
    public let environment: String?
    /// The JWS the server verifies (`VerificationResult.jwsRepresentation`).
    public let signedTransaction: String

    private let finisher: @Sendable () async -> Void

    public init(
        id: UInt64,
        originalID: UInt64,
        productID: String,
        kind: StoreProduct.Kind,
        purchaseDate: Date,
        expirationDate: Date? = nil,
        revocationDate: Date? = nil,
        appAccountToken: UUID? = nil,
        environment: String? = nil,
        signedTransaction: String,
        finish: @escaping @Sendable () async -> Void
    ) {
        self.id = id
        self.originalID = originalID
        self.productID = productID
        self.kind = kind
        self.purchaseDate = purchaseDate
        self.expirationDate = expirationDate
        self.revocationDate = revocationDate
        self.appAccountToken = appAccountToken
        self.environment = environment
        self.signedTransaction = signedTransaction
        self.finisher = finish
    }

    /// Tells the App Store the purchase was delivered; it is not handed out again.
    public func finish() async {
        await finisher()
    }
}

/// A transaction as StoreKit hands it out: verified, or a JWS whose signature did not check out.
public enum StoreVerification: Sendable {
    case verified(StoreTransaction)
    case unverified(productID: String, transactionID: UInt64, reason: String)
}

/// What a purchase call ended with.
public enum StorePurchaseResult: Sendable {
    case success(StoreVerification)
    /// Waiting on someone else (Ask to Buy, Strong Customer Authentication): it arrives through `updates()`.
    case pending
    case userCancelled
}
