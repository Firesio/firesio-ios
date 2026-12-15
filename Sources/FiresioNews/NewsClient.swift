import FiresioCore
import Foundation

/// One item of the team's news, shown inside the app until the person dismisses it.
public struct NewsItem: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let title: String
    /// Plain text (never read as Markdown).
    public let body: String
    /// Where "Learn more" leads; `nil` when the item has none (or it is not a URL).
    public let link: URL?
    public let publishedAt: Date

    public init(id: String, title: String, body: String, link: URL? = nil, publishedAt: Date) {
        self.id = id
        self.title = title
        self.body = body
        self.link = link
        self.publishedAt = publishedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, body, link, publishedAt
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        body = try values.decode(String.self, forKey: .body)
        link = (try? values.decodeIfPresent(String.self, forKey: .link)).flatMap { $0 }.flatMap(Self.link)
        publishedAt = Date(timeIntervalSince1970: try values.decode(Double.self, forKey: .publishedAt) / 1000)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(title, forKey: .title)
        try values.encode(body, forKey: .body)
        try values.encodeIfPresent(link?.absoluteString, forKey: .link)
        try values.encode((publishedAt.timeIntervalSince1970 * 1000).rounded(), forKey: .publishedAt)
    }

    /// An absolute URL with a scheme, else `nil`.
    private static func link(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespaces)), url.scheme != nil else { return nil }
        return url
    }
}

/// `GET /api/v1/news` and `POST /api/v1/news/{id}/dismiss` (ticket 60, section 2.4).
public struct NewsClient: Sendable {
    private let http: FiresioHTTPClient
    private let path: String

    /// - Parameters:
    ///   - http: the app's shared client (both calls need a session).
    ///   - path: `api/v1/news` unless the server mounts it elsewhere.
    public init(http: FiresioHTTPClient, path: String = "api/v1/news") {
        self.http = http
        self.path = path
    }

    /// The items for this account, as the server orders them (dismissed ones are left out by the server).
    public func list() async throws(FiresioError) -> [NewsItem] {
        try await http.send(FiresioRequest(.get, path: path), decoding: Feed.self).items
    }

    /// Dismisses an item for this account; the server answers 204.
    public func dismiss(id: String) async throws(FiresioError) {
        // Ids are the server's own; one holding a `/` cannot name a single path segment.
        guard !id.isEmpty, !id.contains("/") else { throw .invalidURL }
        _ = try await http.send(FiresioRequest(.post, path: "\(path)/\(id)/dismiss"))
    }

    private struct Feed: Decodable {
        let items: [NewsItem]
    }
}
