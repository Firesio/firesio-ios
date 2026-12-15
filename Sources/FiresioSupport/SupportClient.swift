import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Configuration injected by each Firesio iOS app to bind `FiresioSupportClient` to its Worker API.
public struct SupportClientConfig: Sendable {
    public let baseURL: URL
    public let apiPrefix: String
    public let authToken: @Sendable () async -> String?
    public let context: @Sendable () -> [String: String]
    public let locale: @Sendable () -> String
    public let appVersion: String
    public let appBuild: String
    public let defaultReplyEmail: @Sendable () -> String?
    public let session: URLSession

    public init(
        baseURL: URL,
        apiPrefix: String = "api/v1/support",
        authToken: @escaping @Sendable () async -> String?,
        context: @escaping @Sendable () -> [String: String],
        locale: @escaping @Sendable () -> String = { Locale.current.identifier },
        appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
        appBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1",
        defaultReplyEmail: @escaping @Sendable () -> String? = { nil },
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.apiPrefix = apiPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.authToken = authToken
        self.context = context
        self.locale = locale
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.defaultReplyEmail = defaultReplyEmail
        self.session = session
    }
}

/// Normalizes any selected image (HEIC, wide-gamut PNG, huge retina screenshot) into a safe JPEG
/// accepted by `@firesio/app/server/support` (`image/jpeg`, max 2048px longest edge).
public enum SupportImageNormalizer {
    public struct PreparedImage: Equatable, Sendable {
        public let data: Data
        public let filename: String
        public let contentType: String

        public init(data: Data, filename: String, contentType: String) {
            self.data = data
            self.filename = filename
            self.contentType = contentType
        }
    }

    public static func prepare(_ rawData: Data, maxDimension: CGFloat = 2048, quality: CGFloat = 0.82) -> PreparedImage? {
        #if canImport(UIKit)
        guard let image = UIImage(data: rawData) else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let rendered: UIImage
        if longest > maxDimension {
            let scale = maxDimension / longest
            let target = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
        } else {
            rendered = image
        }
        guard let jpeg = rendered.jpegData(compressionQuality: quality) else { return nil }
        return PreparedImage(data: jpeg, filename: "screenshot.jpg", contentType: "image/jpeg")
        #else
        guard !rawData.isEmpty else { return nil }
        return PreparedImage(data: rawData, filename: "screenshot.jpg", contentType: "image/jpeg")
        #endif
    }
}

/// Thread-safe client for `@firesio/app/server/support`'s standard 8-endpoint `/api/v1/support/*` contract.
public final class FiresioSupportClient: Sendable {
    public let config: SupportClientConfig
    private let imageCache = SupportDataCache()

    public init(config: SupportClientConfig) {
        self.config = config
    }

    public func openTicket(_ draft: SupportDraft) async -> Result<String, SupportFailure> {
        var payload: [String: Any] = [
            "category": draft.category.rawValue,
            "subject": draft.subject.trimmingCharacters(in: .whitespacesAndNewlines),
            "body": draft.body.trimmingCharacters(in: .whitespacesAndNewlines),
            "submissionKey": draft.submissionKey,
            "context": config.context(),
            "locale": config.locale(),
        ]
        let email = draft.email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty { payload["email"] = email }
        if !draft.uploadIDs.isEmpty { payload["uploadIds"] = draft.uploadIDs }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return .failure(.rejected) }
        switch await send("tickets", method: "POST", body: body, headers: ["Idempotency-Key": draft.submissionKey]) {
        case .success(let data):
            guard let id = Self.decodeOpenedTicketId(from: data) else { return .failure(.rejected) }
            return .success(id)
        case .failure(let error):
            return .failure(error)
        }
    }

    public func listTickets(cursor: String? = nil, limit: Int = 30) async -> Result<SupportTicketPage, SupportFailure> {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 50)))]
        if let cursor, !cursor.isEmpty { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        switch await send("tickets", method: "GET", query: query) {
        case .success(let data):
            guard let page = try? JSONDecoder().decode(SupportTicketPage.self, from: data) else { return .failure(.rejected) }
            return .success(page)
        case .failure(let error):
            return .failure(error)
        }
    }

    public func unreadCount() async -> Result<Int, SupportFailure> {
        struct UnreadResponse: Decodable { let unreadCount: Int }
        switch await send("unread", method: "GET") {
        case .success(let data):
            guard let parsed = try? JSONDecoder().decode(UnreadResponse.self, from: data) else { return .failure(.rejected) }
            return .success(max(0, parsed.unreadCount))
        case .failure(let error):
            return .failure(error)
        }
    }

    public func thread(_ ticketId: String) async -> Result<SupportThread, SupportFailure> {
        switch await send("tickets/\(ticketId)", method: "GET") {
        case .success(let data):
            guard let thread = try? JSONDecoder().decode(SupportThread.self, from: data) else { return .failure(.rejected) }
            return .success(thread)
        case .failure(let error):
            return .failure(error)
        }
    }

    public func reply(to ticketId: String, body text: String, uploadIDs: [String] = [], submissionKey: String = UUID().uuidString.lowercased()) async -> Result<String, SupportFailure> {
        var payload: [String: Any] = [
            "body": text.trimmingCharacters(in: .whitespacesAndNewlines),
            "submissionKey": submissionKey,
        ]
        if !uploadIDs.isEmpty { payload["uploadIds"] = uploadIDs }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return .failure(.rejected) }
        struct ReplyResponse: Decodable { let messageId: String }
        switch await send("tickets/\(ticketId)/messages", method: "POST", body: body, headers: ["Idempotency-Key": submissionKey]) {
        case .success(let data):
            guard let parsed = try? JSONDecoder().decode(ReplyResponse.self, from: data) else { return .failure(.rejected) }
            return .success(parsed.messageId)
        case .failure(let error):
            return .failure(error)
        }
    }

    public func uploadImage(_ rawData: Data, ticketId: String? = nil) async -> Result<String, SupportFailure> {
        guard let prepared = SupportImageNormalizer.prepare(rawData) else { return .failure(.rejected) }
        var query: [URLQueryItem] = []
        if let ticketId, !ticketId.isEmpty { query.append(URLQueryItem(name: "ticket", value: ticketId)) }
        struct StagedResponse: Decodable { let id: String }
        switch await send(
            "uploads",
            method: "POST",
            query: query,
            body: prepared.data,
            headers: [
                "Content-Type": prepared.contentType,
                "X-Filename": prepared.filename,
                "Content-Length": String(prepared.data.count),
            ]
        ) {
        case .success(let data):
            guard let staged = try? JSONDecoder().decode(StagedResponse.self, from: data) else { return .failure(.rejected) }
            return .success(staged.id)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Downloads a ticket attachment via session auth (never expires while reading) and caches it in memory.
    public func attachmentData(ticketId: String, attachmentId: String) async -> Data? {
        let key = "\(ticketId):\(attachmentId)"
        if let cached = imageCache.get(key) { return cached }
        guard case .success(let data) = await send("tickets/\(ticketId)/files/\(attachmentId)", method: "GET") else { return nil }
        imageCache.set(key, data: data)
        return data
    }

    /// Backwards-compatible decoder accepting either `{ "id": "..." }` or `{ "ticketId": "..." }`.
    public static func decodeOpenedTicketId(from data: Data) -> String? {
        struct Opened: Decodable {
            let id: String?
            let ticketId: String?
        }
        guard let decoded = try? JSONDecoder().decode(Opened.self, from: data) else { return nil }
        return decoded.id ?? decoded.ticketId
    }

    private func send(
        _ relativePath: String,
        method: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        headers: [String: String] = [:]
    ) async -> Result<Data, SupportFailure> {
        guard let token = await config.authToken(), !token.isEmpty else { return .failure(.unavailable) }
        let fullPath = "\(config.apiPrefix)/\(relativePath)"
        var components = URLComponents(url: config.baseURL.appending(path: fullPath), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { return .failure(.rejected) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 30
        request.setValue(headers["Content-Type"] ?? "application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers where name != "Content-Type" {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(config.appVersion, forHTTPHeaderField: "X-App-Version")
        request.setValue(config.appBuild, forHTTPHeaderField: "X-App-Build")
        do {
            let (data, response) = try await config.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.offline) }
            if (200..<300).contains(http.statusCode) { return .success(data) }
            if http.statusCode == 401 || http.statusCode == 403 { return .failure(.unavailable) }
            if http.statusCode == 429 { return .failure(.rateLimited) }
            return .failure(.rejected)
        } catch {
            return .failure(.offline)
        }
    }
}

private final class SupportDataCache: @unchecked Sendable {
    private let cache = NSCache<NSString, NSData>()
    init() { cache.totalCostLimit = 32 * 1024 * 1024 }
    func get(_ key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }
    func set(_ key: String, data: Data) { cache.setObject(data as NSData, forKey: key as NSString, cost: data.count) }
}
