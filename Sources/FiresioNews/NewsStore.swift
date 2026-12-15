import FiresioCore
import Foundation
import Observation

/// The news a screen shows: loads the feed and dismisses optimistically.
///
/// Dismiss removes the item at once; if the server does not take it the item comes back where it
/// was and `failure` says why. An item the server no longer knows (404) stays dismissed.
@MainActor
@Observable
public final class NewsStore {
    /// The items to show, in the server's order.
    public private(set) var items: [NewsItem] = []
    /// Whether a load is running.
    public private(set) var isLoading = false
    /// The last load or dismiss that failed; cleared by the next success.
    public private(set) var failure: FiresioError?

    @ObservationIgnored private let client: NewsClient
    @ObservationIgnored private var dismissing: Set<String> = []

    public init(client: NewsClient) {
        self.client = client
    }

    /// A store over the app's shared client.
    public convenience init(http: FiresioHTTPClient) {
        self.init(client: NewsClient(http: http))
    }

    /// Reads the feed. A failure keeps the items already shown.
    public func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let loaded = try await client.list()
            items = loaded.filter { !dismissing.contains($0.id) }
            failure = nil
        } catch {
            failure = error
        }
    }

    /// Removes the item now and tells the server; puts it back if the server does not take it.
    /// Returns whether the dismiss holds.
    @discardableResult
    public func dismiss(_ item: NewsItem) async -> Bool {
        guard let index = items.firstIndex(where: { $0.id == item.id }), dismissing.insert(item.id).inserted else { return false }
        let removed = items.remove(at: index)
        defer { dismissing.remove(item.id) }
        do {
            try await client.dismiss(id: item.id)
            failure = nil
            return true
        } catch {
            if error.apiError?.kind == .notFound {
                return true
            }
            items.insert(removed, at: min(index, items.count))
            failure = error
            return false
        }
    }
}
