import Foundation
import Observation

/// Observable store for server-synced notification topic preferences with optimistic toggles and rollback.
@MainActor
@Observable
public final class NotificationPreferencesStore {
    private let client: NotificationPreferencesClient

    public private(set) var topics: [ResolvedTopicPreference] = []
    public private(set) var isLoading = false
    public private(set) var isLoaded = false
    public private(set) var updatingKeys: Set<String> = []
    public var errorMessage: String?

    public init(client: NotificationPreferencesClient) {
        self.client = client
    }

    public func load() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        switch await client.fetch() {
        case .success(let response):
            topics = response.topics
            isLoaded = true
        case .failure:
            if !isLoaded {
                errorMessage = NotificationStrings.text("preferences.save_failed")
            }
        }
    }

    public func topic(id: String) -> ResolvedTopicPreference? {
        topics.first { $0.id == id }
    }

    public func hasTopic(id: String) -> Bool {
        topics.contains { $0.id == id }
    }

    public func isEnabled(topicId: String, channel: String = "push", fallback: Bool = true) -> Bool {
        guard let item = topic(id: topicId) else { return fallback }
        return item.isEnabled(channel: channel, fallback: fallback)
    }

    public func isMandatory(topicId: String) -> Bool {
        topic(id: topicId)?.mandatory ?? false
    }

    public func setEnabled(_ enabled: Bool, topicId: String, channel: String = "push") async {
        guard !isMandatory(topicId: topicId) else { return }
        let key = "\(topicId):\(channel)"
        let previous = topics
        errorMessage = nil

        if let idx = topics.firstIndex(where: { $0.id == topicId }) {
            topics[idx].values[channel] = enabled
        }
        updatingKeys.insert(key)
        defer { updatingKeys.remove(key) }

        switch await client.update([PreferenceUpdateItem(topic: topicId, channel: channel, enabled: enabled)]) {
        case .success(let response):
            topics = response.topics
            isLoaded = true
        case .failure:
            topics = previous
            errorMessage = NotificationStrings.text("preferences.save_failed")
        }
    }
}
