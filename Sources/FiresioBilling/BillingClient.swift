import FiresioCore
import Foundation

/// The two billing endpoints of the app's server (ticket 60, section 2.3), over the app's shared client.
///
/// `BillingEngine` uses it; an app may call it directly (for example from a widget extension).
public struct BillingClient: Sendable {
    /// At most this many signed transactions in one restore (the server's `MAX_RESTORE_TRANSACTIONS`).
    public static let maxSignedTransactions = 100

    private let http: FiresioHTTPClient
    private let path: String

    /// - Parameters:
    ///   - http: the app's shared client (both calls need a session).
    ///   - path: `api/v1/billing` unless the server mounts it elsewhere; restore is `<path>/restore`.
    public init(http: FiresioHTTPClient, path: String = "api/v1/billing") {
        self.http = http
        self.path = path
    }

    /// `GET /api/v1/billing`: what the account is served now.
    public func snapshot() async throws(FiresioError) -> BillingSnapshot {
        try await http.send(FiresioRequest(.get, path: path), decoding: BillingSnapshot.self)
    }

    /// `POST /api/v1/billing/restore`: hands the server the signed transactions StoreKit holds
    /// (`jwsRepresentation`), so the purchases follow the account. Only the first
    /// `maxSignedTransactions` are sent.
    public func restore(signedTransactions: [String]) async throws(FiresioError) -> BillingRestoreResult {
        let body = RestoreBody(signedTransactions: Array(signedTransactions.prefix(Self.maxSignedTransactions)))
        let request = try FiresioRequest.json(.post, path: "\(path)/restore", body: body)
        return try await http.send(request, decoding: BillingRestoreResult.self)
    }

    private struct RestoreBody: Encodable {
        let signedTransactions: [String]
    }
}
