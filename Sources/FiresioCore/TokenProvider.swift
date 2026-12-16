import Foundation

/// What a refresh after a 401 came to (see `TokenProvider.refreshToken(replacing:)`).
public enum TokenRefreshResult: Sendable, Equatable {
    /// A token to retry the request with.
    case refreshed(String)
    /// There is no token to give: the session is lost or signed out. The request's 401 stands.
    case unavailable
    /// The refresh could not be made now (offline, a server error, a conflict that passes). The
    /// session may be fine, so the request's 401 is NOT the answer: the client throws this error.
    case transient(FiresioError)
}

/// Supplies the bearer token `FiresioHTTPClient` sends, and a fresh one after a 401.
///
/// `FiresioAuth` implements it. The client asks `refreshToken(replacing:)` at most once per rejected
/// token, shared by every request that was rejected at the same time, and retries each request once.
public protocol TokenProvider: Sendable {
    /// The current access token, or `nil` when there is no session.
    func accessToken() async -> String?

    /// Refreshes the session and returns the new access token, or `nil` when it cannot
    /// (the session is lost: the provider tells the app, the client surfaces the 401).
    func refreshAccessToken() async -> String?

    /// (2.3) Refreshes after the server refused `rejected`. A provider that knows which token was
    /// refused does not rotate a session that already moved on to another one, and one that knows
    /// why a refresh failed says so (`.transient`) instead of leaving the caller a plain 401 for
    /// a session that is not lost. The default calls `refreshAccessToken()`.
    func refreshToken(replacing rejected: String) async -> TokenRefreshResult

    /// (2.3) The access token of the session there is, WITHOUT making one: `nil` when the person has
    /// no session. A call that must never create an account (a crash report, removing a push token at
    /// logout) asks for this, with `FiresioRequest.createsSession` false. The default is
    /// `accessToken()`, which is right for a provider that never makes a session by itself.
    func accessTokenIfSignedIn() async -> String?
}

public extension TokenProvider {
    func refreshToken(replacing rejected: String) async -> TokenRefreshResult {
        guard let token = await refreshAccessToken(), !token.isEmpty else { return .unavailable }
        return .refreshed(token)
    }

    func accessTokenIfSignedIn() async -> String? {
        await accessToken()
    }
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
