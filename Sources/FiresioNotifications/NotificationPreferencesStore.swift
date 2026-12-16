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
    /// What each switch still on its way to the server was set to (`topic:channel`).
    private var wanted: [Switch: Bool] = [:]

    private struct Switch: Hashable {
        let topic: String
        let channel: String
    }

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

    /// Switches a topic's channel on or off at once and tells the server. When the server refuses, only
    /// THIS switch goes back (and only if nothing newer touched it): another switch toggled meanwhile,
    /// in flight or answered, keeps what its person chose.
    public func setEnabled(_ enabled: Bool, topicId: String, channel: String = "push") async {
        guard !isMandatory(topicId: topicId) else { return }
        let key = "\(topicId):\(channel)"
        let spot = Switch(topic: topicId, channel: channel)
        let previous = topic(id: topicId)?.values[channel]
        errorMessage = nil

        setValue(enabled, topicId: topicId, channel: channel)
        wanted[spot] = enabled
        updatingKeys.insert(key)
        defer {
            updatingKeys.remove(key)
            if wanted[spot] == enabled { wanted[spot] = nil }
        }

        switch await client.update([PreferenceUpdateItem(topic: topicId, channel: channel, enabled: enabled)]) {
        case .success(let response):
            topics = response.topics
            // The answer knows nothing of a toggle that is still on its way: it keeps showing its choice.
            for (other, value) in wanted where other != spot {
                setValue(value, topicId: other.topic, channel: other.channel)
            }
            isLoaded = true
        case .failure:
            if wanted[spot] == enabled { setValue(previous, topicId: topicId, channel: channel) }
            errorMessage = NotificationStrings.text("preferences.save_failed")
        }
    }

    private func setValue(_ value: Bool?, topicId: String, channel: String) {
        guard let index = topics.firstIndex(where: { $0.id == topicId }) else { return }
        topics[index].values[channel] = value
    }
}
