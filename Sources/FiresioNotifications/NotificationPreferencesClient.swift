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

public enum NotificationPreferencesFailure: Error, Equatable, Sendable {
    case unauthorized
    case rejected
    case offline
    case unavailable
}

public struct NotificationPreferencesClientConfig: Sendable {
    public let baseURL: URL
    public let endpointPath: String
    public let authToken: @Sendable () async -> String?
    public let extraHeaders: (@Sendable () async -> [String: String])?
    public let session: URLSession

    public init(
        baseURL: URL,
        endpointPath: String = "/api/v1/notifications/preferences",
        authToken: @escaping @Sendable () async -> String?,
        extraHeaders: (@Sendable () async -> [String: String])? = nil,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.endpointPath = endpointPath
        self.authToken = authToken
        self.extraHeaders = extraHeaders
        self.session = session
    }
}

/// Async HTTP client for `@firesio/app/notify/preferences` (`GET` and `PATCH`).
public actor NotificationPreferencesClient {
    private let config: NotificationPreferencesClientConfig
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(config: NotificationPreferencesClientConfig) {
        self.config = config
    }

    public func fetch() async -> Result<ResolvedPreferencesResponse, NotificationPreferencesFailure> {
        await send(method: "GET", body: nil)
    }

    public func update(_ updates: [PreferenceUpdateItem]) async -> Result<ResolvedPreferencesResponse, NotificationPreferencesFailure> {
        guard !updates.isEmpty else { return .failure(.rejected) }
        guard let body = try? encoder.encode(PatchPreferencesBody(updates: updates)) else {
            return .failure(.rejected)
        }
        return await send(method: "PATCH", body: body)
    }

    private func send(method: String, body: Data?) async -> Result<ResolvedPreferencesResponse, NotificationPreferencesFailure> {
        guard let token = await config.authToken(), !token.isEmpty else {
            return .failure(.unauthorized)
        }
        let cleanedPath = config.endpointPath.hasPrefix("/") ? String(config.endpointPath.dropFirst()) : config.endpointPath
        let url = config.baseURL.appendingPathComponent(cleanedPath)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let extra = await config.extraHeaders?() {
            for (key, value) in extra {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        do {
            let (data, response) = try await config.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.unavailable) }
            switch http.statusCode {
            case 200...299:
                guard let decoded = try? decoder.decode(ResolvedPreferencesResponse.self, from: data) else {
                    return .failure(.unavailable)
                }
                return .success(decoded)
            case 401, 403:
                return .failure(.unauthorized)
            case 400, 422:
                return .failure(.rejected)
            default:
                return .failure(.unavailable)
            }
        } catch {
            return .failure(.offline)
        }
    }
}
