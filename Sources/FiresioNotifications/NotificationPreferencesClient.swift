import FiresioCore
import Foundation

public enum NotificationDeliveryMode: String, Codable, Equatable, Sendable {
    case remote
    case local
}

/// Wire model matching `@firesio/app/notify/preferences` (`GET` and `PATCH` responses).
public struct ResolvedTopicPreference: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let group: String
    public let channels: [String]
    public let mandatory: Bool
    public let delivery: NotificationDeliveryMode
    public var values: [String: Bool]

    public init(
        id: String,
        group: String,
        channels: [String],
        mandatory: Bool = false,
        delivery: NotificationDeliveryMode = .remote,
        values: [String: Bool]
    ) {
        self.id = id
        self.group = group
        self.channels = channels
        self.mandatory = mandatory
        self.delivery = delivery
        self.values = values
    }

    public func isEnabled(channel: String = "push", fallback: Bool = true) -> Bool {
        if mandatory { return true }
        return values[channel] ?? fallback
    }
}

public struct ResolvedPreferencesResponse: Codable, Equatable, Sendable {
    public let topics: [ResolvedTopicPreference]
    public let updatedAt: Double?

    public init(topics: [ResolvedTopicPreference], updatedAt: Double? = nil) {
        self.topics = topics
        self.updatedAt = updatedAt
    }
}

public struct PreferenceUpdateItem: Codable, Equatable, Sendable {
    public let topic: String
    public let channel: String
    public let enabled: Bool

    public init(topic: String, channel: String = "push", enabled: Bool) {
        self.topic = topic
        self.channel = channel
        self.enabled = enabled
    }
}

private struct PatchPreferencesBody: Encodable {
    let updates: [PreferenceUpdateItem]
}

/// Why a preferences call failed.
public enum NotificationPreferencesFailure: Error, Equatable, Sendable {
    /// No session, or the server refused it (401, 403).
    case unauthorized
    /// The server refused the input (400, 422) or the update was empty.
    case rejected
    /// The request never got an answer.
    case offline
    /// Anything else (a 5xx, an answer that could not be read).
    case unavailable

    /// Maps a `FiresioHTTPClient` failure onto the four cases of this API.
    public init(_ error: FiresioError) {
        switch error {
        case .notAuthenticated:
            self = .unauthorized
        case .transport:
            self = .offline
        case .api(let api):
            switch api.status {
            case 401, 403: self = .unauthorized
            case 400, 422: self = .rejected
            default: self = .unavailable
            }
        case .encoding:
            self = .rejected
        case .invalidResponse, .decoding, .invalidURL:
            self = .unavailable
        }
    }
}

/// Where the preferences live and how to reach them.
public struct NotificationPreferencesClientConfig: Sendable {
    /// The app's shared HTTP client (base URL, token, headers, refresh on 401).
    public let http: FiresioHTTPClient
    /// The preferences endpoint under the base URL.
    public let endpointPath: String
    /// Headers added to each call, read at each call.
    public let extraHeaders: (@Sendable () async -> [String: String])?

    public init(
        http: FiresioHTTPClient,
        endpointPath: String = "/api/v1/notifications/preferences",
        extraHeaders: (@Sendable () async -> [String: String])? = nil
    ) {
        self.http = http
        self.endpointPath = endpointPath
        self.extraHeaders = extraHeaders
    }
}

/// Async HTTP client for `@firesio/app/notify/preferences` (`GET` and `PATCH`).
public actor NotificationPreferencesClient {
    private let config: NotificationPreferencesClientConfig

    public init(config: NotificationPreferencesClientConfig) {
        self.config = config
    }

    /// `GET` the person's resolved preferences.
    public func fetch() async -> Result<ResolvedPreferencesResponse, NotificationPreferencesFailure> {
        await send(FiresioRequest(.get, path: config.endpointPath))
    }

    /// `PATCH` some switches and get the resolved preferences back.
    public func update(_ updates: [PreferenceUpdateItem]) async -> Result<ResolvedPreferencesResponse, NotificationPreferencesFailure> {
        guard !updates.isEmpty else { return .failure(.rejected) }
        do {
            let request = try FiresioRequest.json(.patch, path: config.endpointPath, body: PatchPreferencesBody(updates: updates))
            return await send(request)
        } catch {
            return .failure(NotificationPreferencesFailure(error))
        }
    }

    private func send(_ request: FiresioRequest) async -> Result<ResolvedPreferencesResponse, NotificationPreferencesFailure> {
        var request = request
        if let extra = await config.extraHeaders?() {
            request.headers.merge(extra) { _, new in new }
        }
        do {
            return .success(try await config.http.send(request, decoding: ResolvedPreferencesResponse.self))
        } catch {
            return .failure(NotificationPreferencesFailure(error))
        }
    }
}
