import Foundation

/// Supplies the bearer token `FiresioHTTPClient` sends, and a fresh one after a 401.
///
/// `FiresioAuth` implements it. The client asks `refreshAccessToken()` at most once per rejected
/// token, shared by every request that was rejected at the same time, and retries each request once.
public protocol TokenProvider: Sendable {
    /// The current access token, or `nil` when there is no session.
    func accessToken() async -> String?

    /// Refreshes the session and returns the new access token, or `nil` when it cannot
    /// (the session is lost: the provider tells the app, the client surfaces the 401).
    func refreshAccessToken() async -> String?
}

/// A `TokenProvider` made of closures: the migration path for apps that handed
/// `FiresioSupport` 1.x an `authToken` closure.
public struct ClosureTokenProvider: TokenProvider {
    private let current: @Sendable () async -> String?
    private let refresh: (@Sendable () async -> String?)?

    /// - Parameters:
    ///   - accessToken: returns the current token (the 1.x `authToken` closure).
    ///   - refresh: returns a fresh token after a 401; `nil` (the default) means no refresh.
    public init(
        accessToken: @escaping @Sendable () async -> String?,
        refresh: (@Sendable () async -> String?)? = nil
    ) {
        self.current = accessToken
        self.refresh = refresh
    }

    /// Calls the `accessToken` closure.
    public func accessToken() async -> String? {
        await current()
    }

    /// Calls the `refresh` closure, or returns `nil` when there is none.
    public func refreshAccessToken() async -> String? {
        guard let refresh else { return nil }
        return await refresh()
    }
}
