import FiresioCore
import Foundation

/// The APNs environment a device token belongs to.
public enum APNsEnvironment: String, Sendable, Codable {
    case sandbox
    case production

    /// `sandbox` in a Debug build, `production` otherwise (TestFlight and the App Store).
    /// An app whose Debug builds use the production `aps-environment` passes `.production` itself.
    public static var current: APNsEnvironment {
        #if DEBUG
        .sandbox
        #else
        .production
        #endif
    }
}

/// Registers this device's APNs token with the app's server (`PUT` and `DELETE /api/v1/push/token`).
///
/// Call `register(deviceToken:)` from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`
/// after each launch (tokens change).
///
/// **Removing the token belongs BEFORE logout.** The server only deletes a token its caller owns:
/// after `AuthSession.logout()` there is no session, so there is nothing to delete with (and a call
/// that made a new anonymous account to ask would delete nothing of the old one's). Register the
/// removal once with `removeTokenAtLogout(of:)` and it runs inside `logout()`, with the session
/// that owns the token; `unregister()` never makes a session, so called after logout it fails with
/// `FiresioError.notAuthenticated` and the token stays registered to the account that left.
public actor PushTokenRegistrar {
    /// Whether the server sends push to this app, from its last answer (`false` when the app turned
    /// push off or has no APNs key); `nil` before the first answer.
    public private(set) var enabled: Bool?
    /// The token last registered, as hex.
    public private(set) var registeredToken: String?

    private let http: FiresioHTTPClient
    private let path: String

    /// - Parameters:
    ///   - http: the app's shared client (the call needs a session).
    ///   - path: the endpoint, `api/v1/push/token` unless the server mounts it elsewhere.
    public init(http: FiresioHTTPClient, path: String = "api/v1/push/token") {
        self.http = http
        self.path = path
    }

    /// Sends the token APNs gave this device and returns whether the server will push to it.
    @discardableResult
    public func register(deviceToken: Data, environment: APNsEnvironment = .current) async throws(FiresioError) -> Bool {
        try await register(token: Self.hexString(deviceToken), environment: environment)
    }

    /// Sends a token already written as hex and returns whether the server will push to it.
    @discardableResult
    public func register(token: String, environment: APNsEnvironment = .current) async throws(FiresioError) -> Bool {
        let request = try FiresioRequest.json(.put, path: path, body: RegisterBody(token: token, environment: environment))
        let answer = try await http.send(request, decoding: EnabledAnswer.self)
        enabled = answer.enabled
        registeredToken = token
        return answer.enabled
    }

    /// Forgets the token last registered, if any. Needs the session that registered it: call it
    /// before logout, or register it once with `removeTokenAtLogout(of:)`.
    public func unregister() async throws(FiresioError) {
        guard let registeredToken else { return }
        try await unregister(token: registeredToken)
    }

    /// Removes the token when `session` logs out, while that session still works (`AuthSession`):
    /// call once at launch. Best effort: a token the server could not be asked to remove (offline)
    /// is left to the server, which drops a token Apple reports as gone.
    public func removeTokenAtLogout(of session: some LogoutHooks) async {
        await session.beforeLogout { [self] in
            try? await self.unregister()
        }
    }

    /// Asks the server to stop pushing to a token (hex). Never makes a session to ask.
    public func unregister(token: String) async throws(FiresioError) {
        let request = try FiresioRequest.json(.delete, path: path, body: UnregisterBody(token: token), createsSession: false)
        let response = try await http.send(request)
        // The contract answers 204; an answer that carries `{ enabled }` is read too.
        let answer = response.data.isEmpty ? nil : try? response.decode(EnabledAnswer.self)
        enabled = answer?.enabled ?? false
        if registeredToken == token { registeredToken = nil }
    }

    /// The APNs device token as the lowercase hex string servers expect.
    public static func hexString(_ deviceToken: Data) -> String {
        deviceToken.map { String(format: "%02x", $0) }.joined()
    }

    private struct RegisterBody: Encodable {
        let token: String
        let environment: APNsEnvironment
    }

    private struct UnregisterBody: Encodable {
        let token: String
    }

    private struct EnabledAnswer: Decodable {
        let enabled: Bool
    }
}

/// Reads the payload Firesio servers push: `{ aps, url }`.
public enum FiresioPushPayload {
    /// The deep link of a push: the top-level `url`, else `aps.url`.
    public static func url(fromUserInfo userInfo: [AnyHashable: Any]) -> URL? {
        if let url = link(userInfo["url"]) { return url }
        if let aps = userInfo["aps"] as? [AnyHashable: Any] { return link(aps["url"]) }
        return nil
    }

    private static func link(_ value: Any?) -> URL? {
        if let url = value as? URL { return url }
        guard let raw = value as? String, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }
}
