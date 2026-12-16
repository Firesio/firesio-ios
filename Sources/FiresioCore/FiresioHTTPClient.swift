import Foundation
import os

/// The one HTTP client every Firesio library uses to reach the app's server (`/api/v1`, ticket 60 section 2.1).
///
/// Every request carries `X-App-Version`, `X-App-Build`, `X-OS-Version`, `Accept-Language` and, unless it says
/// otherwise, `Authorization: Bearer` from the `TokenProvider`. An error status is read into a
/// `FiresioAPIError`. A 401 makes the client ask the provider for a fresh token once (one refresh
/// shared by every request rejected at the same time) and retry the request once; a 426 publishes
/// `FiresioEvent.updateRequired` and a 403 `account_blocked` publishes `FiresioEvent.accountBlocked`.
public actor FiresioHTTPClient {
    /// The server and build this client speaks for.
    public nonisolated let configuration: FiresioConfiguration

    private let tokenProvider: (any TokenProvider)?
    private let events: FiresioEvents
    private let session: URLSession
    private let timeout: TimeInterval
    private let acceptLanguage: @Sendable () -> String
    private let osVersion: @Sendable () -> String
    private let logger: Logger

    private var refreshTask: Task<TokenRefreshResult, Never>?
    private var lastRefresh: (rejected: String, fresh: String)?

    /// - Parameters:
    ///   - configuration: base URL, version and build.
    ///   - tokenProvider: the session's tokens; `nil` for a client that only makes public calls.
    ///   - events: where 426 and `account_blocked` are published (`FiresioEvents.shared`).
    ///   - session: the URL session (tests pass one with a fake `URLProtocol`).
    ///   - timeout: seconds before a request without its own `timeout` fails with `.transport(.timedOut)`.
    ///   - acceptLanguage: the `Accept-Language` value, read at each request.
    ///   - osVersion: the `X-OS-Version` value (`iOS 26.1`); the server keeps it on the session.
    ///   - logger: where failures are logged (status, code and request id only, never a token or a body).
    public init(
        configuration: FiresioConfiguration,
        tokenProvider: (any TokenProvider)? = nil,
        events: FiresioEvents = .shared,
        session: URLSession = .shared,
        timeout: TimeInterval = 30,
        acceptLanguage: @escaping @Sendable () -> String = FiresioHTTPClient.preferredAcceptLanguage,
        osVersion: @escaping @Sendable () -> String = FiresioHTTPClient.currentOSVersion,
        logger: Logger = FiresioLog.logger(category: "http")
    ) {
        self.configuration = configuration
        self.tokenProvider = tokenProvider
        self.events = events
        self.session = session
        self.timeout = timeout
        self.acceptLanguage = acceptLanguage
        self.osVersion = osVersion
        self.logger = logger
    }

    /// Sends a request and returns the 2xx answer, or throws a `FiresioError`.
    public func send(_ request: FiresioRequest) async throws(FiresioError) -> FiresioResponse {
        let token = try await token(for: request)
        let first = try await perform(request, token: token)
        guard first.status == 401, request.requiresAuth, let token else {
            return try finish(request, first)
        }
        switch await freshToken(replacing: token) {
        case .refreshed(let fresh):
            return try finish(request, try await perform(request, token: fresh))
        case .unavailable:
            return try finish(request, first)
        case .transient(let error):
            // The session is not lost, it just could not be refreshed now: the caller sees why
            // (offline, a server error), not a 401 it would read as a sign-out.
            throw error
        }
    }

    /// Sends a request and decodes its JSON answer.
    public func send<T: Decodable>(_ request: FiresioRequest, decoding type: T.Type) async throws(FiresioError) -> T {
        try await send(request).decode(type)
    }

    /// The device's preferred languages as an `Accept-Language` value, for example `vi-VN, en;q=0.9`.
    public nonisolated static func preferredAcceptLanguage() -> String {
        let weights = ["", ";q=0.9", ";q=0.8"]
        let languages = Locale.preferredLanguages.prefix(weights.count)
        guard !languages.isEmpty else { return "en" }
        return zip(languages, weights).map { $0 + $1 }.joined(separator: ", ")
    }

    /// The system and its version as `X-OS-Version`, for example `iOS 26.1` or `iOS 18.2.1`.
    public nonisolated static func currentOSVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let number = version.patchVersion == 0
            ? "\(version.majorVersion).\(version.minorVersion)"
            : "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        return "\(osName) \(number)"
    }

    private nonisolated static var osName: String {
        #if os(iOS)
        "iOS"
        #elseif os(macOS)
        "macOS"
        #elseif os(tvOS)
        "tvOS"
        #elseif os(watchOS)
        "watchOS"
        #elseif os(visionOS)
        "visionOS"
        #else
        "unknown"
        #endif
    }

    // MARK: - Steps

    private struct Answer: Sendable {
        let status: Int
        let data: Data
        let headers: [String: String]
    }

    private func token(for request: FiresioRequest) async throws(FiresioError) -> String? {
        guard request.requiresAuth else { return nil }
        let token = request.createsSession
            ? await tokenProvider?.accessToken()
            : await tokenProvider?.accessTokenIfSignedIn()
        guard let token, !token.isEmpty else { throw .notAuthenticated }
        return token
    }

    /// One refresh per rejected token: a request rejected while a refresh runs waits for it, and one
    /// rejected with a token that was already replaced takes the replacement without asking again.
    private func freshToken(replacing rejected: String) async -> TokenRefreshResult {
        if let refreshTask {
            return await refreshTask.value
        }
        if let lastRefresh, lastRefresh.rejected == rejected {
            return .refreshed(lastRefresh.fresh)
        }
        guard let tokenProvider else { return .unavailable }
        let task = Task { await tokenProvider.refreshToken(replacing: rejected) }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        switch result {
        case .refreshed(let fresh) where !fresh.isEmpty:
            lastRefresh = (rejected, fresh)
            return result
        case .transient:
            logger.notice("Token refresh failed for now; the session is kept")
            return result
        case .refreshed, .unavailable:
            logger.notice("Token refresh gave no token; the session is lost")
            return .unavailable
        }
    }

    private func perform(_ request: FiresioRequest, token: String?) async throws(FiresioError) -> Answer {
        let urlRequest = try makeURLRequest(request, token: token)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError {
            logger.error("\(request.method.rawValue, privacy: .public) \(request.path, privacy: .public) failed: URLError \(error.code.rawValue, privacy: .public)")
            throw .transport(error.code)
        } catch {
            throw .transport(Task.isCancelled ? .cancelled : .unknown)
        }
        guard let http = response as? HTTPURLResponse else { throw .invalidResponse }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        return Answer(status: http.statusCode, data: data, headers: headers)
    }

    private func finish(_ request: FiresioRequest, _ answer: Answer) throws(FiresioError) -> FiresioResponse {
        if (200..<300).contains(answer.status) {
            return FiresioResponse(status: answer.status, data: answer.data, headers: answer.headers)
        }
        let error = FiresioAPIError.decode(status: answer.status, body: answer.data, headers: answer.headers)
        logger.error("\(request.method.rawValue, privacy: .public) \(request.path, privacy: .public) answered \(error.status, privacy: .public) \(error.code, privacy: .public) request \(error.requestId ?? "-", privacy: .public)")
        if error.status == 426 {
            events.publish(.updateRequired(minBuild: error.minBuild))
        } else if error.kind == .accountBlocked {
            events.publish(.accountBlocked)
        }
        throw .api(error)
    }

    private func makeURLRequest(_ request: FiresioRequest, token: String?) throws(FiresioError) -> URLRequest {
        let path = request.path.hasPrefix("/") ? String(request.path.drop { $0 == "/" }) : request.path
        var components = URLComponents(url: configuration.baseURL.appending(path: path), resolvingAgainstBaseURL: false)
        if !request.query.isEmpty { components?.queryItems = request.query }
        guard let url = components?.url else { throw .invalidURL }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.timeoutInterval = request.timeout ?? timeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(acceptLanguage(), forHTTPHeaderField: "Accept-Language")
        urlRequest.setValue(configuration.appVersion, forHTTPHeaderField: "X-App-Version")
        urlRequest.setValue(configuration.appBuild, forHTTPHeaderField: "X-App-Build")
        urlRequest.setValue(osVersion(), forHTTPHeaderField: "X-OS-Version")
        if let body = request.body {
            urlRequest.httpBody = body
            urlRequest.setValue(request.contentType ?? "application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in request.headers where name.lowercased() != "authorization" {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let key = request.idempotencyKey, !key.isEmpty {
            urlRequest.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        }
        if let token {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return urlRequest
    }
}
