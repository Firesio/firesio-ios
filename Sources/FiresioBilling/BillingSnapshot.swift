import FiresioCore
import Foundation

/// What the server serves the account: `GET /api/v1/billing` (ticket 60, section 2.3).
///
/// The server decides; the app reads. `features` says what the plan gives and how much is used
/// (the rules stay the app's own on the server), `extra` is what the app adds through its
/// `billingExtra` hook (for example credits). Instants are epoch milliseconds on the wire.
public struct BillingSnapshot: Sendable, Equatable, Codable {
    /// The plan the account is served.
    public struct Plan: Sendable, Equatable, Codable {
        /// The plan's stable key (`free`, `pro`).
        public let handle: String
        /// The plan's name as the app declared it.
        public let name: String

        public init(handle: String, name: String) {
            self.handle = handle
            self.name = name
        }
    }

    /// Why the account has its plan.
    public enum Source: String, Sendable, Equatable, Codable {
        /// No purchase and no gift: the app's free plan.
        case free
        /// An App Store subscription.
        case subscription
        /// A plan given from the portal.
        case grant
        /// A one-time purchase (lifetime).
        case purchase
        /// A word this version of the kit does not know.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Source(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// Whether money moved for real: a sandbox or TestFlight purchase is `sandbox`.
    public enum Environment: String, Sendable, Equatable, Codable {
        case production
        case sandbox
    }

    public let plan: Plan
    public let source: Source
    /// Where the subscription stands, in the contract's words.
    public let state: BillingState
    public let environment: Environment
    /// When the paid period ends, if there is one.
    public let periodEndsAt: Date?
    /// Whether the subscription renews at `periodEndsAt`; `nil` when there is no subscription.
    public let willRenew: Bool?
    /// What the plan gives, by the feature keys the app declared in `definePlans`.
    public let features: [String: BillingFeature]
    /// When the server computed this snapshot.
    public let evaluatedAt: Date
    /// What the app's server adds (`billingExtra`).
    public let extra: [String: FiresioJSONValue]

    public init(
        plan: Plan,
        source: Source,
        state: BillingState,
        environment: Environment,
        periodEndsAt: Date? = nil,
        willRenew: Bool? = nil,
        features: [String: BillingFeature] = [:],
        evaluatedAt: Date,
        extra: [String: FiresioJSONValue] = [:]
    ) {
        self.plan = plan
        self.source = source
        self.state = state
        self.environment = environment
        self.periodEndsAt = periodEndsAt
        self.willRenew = willRenew
        self.features = features
        self.evaluatedAt = evaluatedAt
        self.extra = extra
    }

    /// A feature by key, `nil` when the plans do not declare it.
    public func feature(_ key: String) -> BillingFeature? {
        features[key]
    }

    /// Whether the plan allows a feature now; an undeclared feature is not allowed.
    public func allows(_ key: String) -> Bool {
        features[key]?.allowed ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case plan, source, state, environment, periodEndsAt, willRenew, features, evaluatedAt, extra
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        plan = try values.decode(Plan.self, forKey: .plan)
        source = try values.decode(Source.self, forKey: .source)
        state = try values.decode(BillingState.self, forKey: .state)
        environment = try values.decode(Environment.self, forKey: .environment)
        periodEndsAt = try values.decodeEpochMillisIfPresent(forKey: .periodEndsAt)
        willRenew = try values.decodeIfPresent(Bool.self, forKey: .willRenew)
        features = try values.decodeIfPresent([String: BillingFeature].self, forKey: .features) ?? [:]
        evaluatedAt = try values.decodeEpochMillis(forKey: .evaluatedAt)
        extra = try values.decodeIfPresent([String: FiresioJSONValue].self, forKey: .extra) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(plan, forKey: .plan)
        try values.encode(source, forKey: .source)
        try values.encode(state, forKey: .state)
        try values.encode(environment, forKey: .environment)
        try values.encode(periodEndsAt.map(EpochMillis.value(of:)), forKey: .periodEndsAt)
        try values.encode(willRenew, forKey: .willRenew)
        try values.encode(features, forKey: .features)
        try values.encode(EpochMillis.value(of: evaluatedAt), forKey: .evaluatedAt)
        try values.encode(extra, forKey: .extra)
    }
}

/// Where a subscription stands: the contract's `SubscriptionState`, the same words for every store.
public enum BillingState: String, Sendable, Equatable, Codable, CaseIterable {
    /// The free plan.
    case none
    /// In a free offer.
    case trial
    case active
    /// The store keeps serving while it retries a failed charge.
    case grace
    /// Billing retry: not served.
    case onHold = "on_hold"
    case paused
    /// Paid until the period ends, then not renewed.
    case cancelScheduled = "cancel_scheduled"
    case canceled
    case expired
    /// The store said something the server does not map, or a word this kit does not know.
    case unknown

    /// The states in which the account pays (the contract's `PAYING_STATES`).
    public var isPaying: Bool {
        self == .active || self == .grace || self == .cancelScheduled
    }

    public init(from decoder: any Decoder) throws {
        self = BillingState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// One feature of the plan, as `definePlans` and `createUsage` report it.
public struct BillingFeature: Sendable, Equatable, Codable {
    /// How the feature is measured.
    public enum Kind: String, Sendable, Equatable, Codable {
        /// On or off.
        case capability
        /// A ceiling on something held (seats, projects).
        case capacity
        /// An allowance per period, reset at `resetsAt`.
        case quota
        /// Counted and billed by use.
        case metered
        /// A word this version of the kit does not know.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public let kind: Kind
    /// Whether the account may use it now.
    public let allowed: Bool
    /// The ceiling or allowance; `nil` when unlimited or not counted.
    public let limit: Int?
    /// How much is used; `nil` when not counted.
    public let used: Int?
    /// When a quota starts again.
    public let resetsAt: Date?

    public init(kind: Kind, allowed: Bool, limit: Int? = nil, used: Int? = nil, resetsAt: Date? = nil) {
        self.kind = kind
        self.allowed = allowed
        self.limit = limit
        self.used = used
        self.resetsAt = resetsAt
    }

    /// What is left of `limit`, never below zero; `nil` when either is unknown.
    public var remaining: Int? {
        guard let limit, let used else { return nil }
        return max(0, limit - used)
    }

    private enum CodingKeys: String, CodingKey {
        case kind, allowed, limit, used, resetsAt
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(Kind.self, forKey: .kind)
        allowed = try values.decode(Bool.self, forKey: .allowed)
        limit = try values.decodeIfPresent(Int.self, forKey: .limit)
        used = try values.decodeIfPresent(Int.self, forKey: .used)
        resetsAt = try values.decodeEpochMillisIfPresent(forKey: .resetsAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind, forKey: .kind)
        try values.encode(allowed, forKey: .allowed)
        try values.encode(limit, forKey: .limit)
        try values.encode(used, forKey: .used)
        try values.encode(resetsAt.map(EpochMillis.value(of:)), forKey: .resetsAt)
    }
}

/// What `POST /api/v1/billing/restore` answers: how many purchases the server took, and the snapshot after them.
public struct BillingRestoreResult: Sendable, Equatable, Decodable {
    /// How many of the signed transactions the server applied to the account.
    public let restored: Int
    /// The account's billing after the restore.
    public let billing: BillingSnapshot

    public init(restored: Int, billing: BillingSnapshot) {
        self.restored = restored
        self.billing = billing
    }
}

/// Instants on the wire: epoch milliseconds.
enum EpochMillis {
    static func value(of date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded()
    }

    static func date(_ millis: Double) -> Date {
        Date(timeIntervalSince1970: millis / 1000)
    }
}

extension KeyedDecodingContainer {
    func decodeEpochMillis(forKey key: Key) throws -> Date {
        EpochMillis.date(try decode(Double.self, forKey: key))
    }

    func decodeEpochMillisIfPresent(forKey key: Key) throws -> Date? {
        try decodeIfPresent(Double.self, forKey: key).map(EpochMillis.date)
    }
}
