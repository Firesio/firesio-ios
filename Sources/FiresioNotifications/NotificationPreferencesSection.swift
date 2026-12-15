import SwiftUI

/// Display metadata supplied by each host app for a topic declared in `@firesio/app/notify/preferences`.
public struct NotificationTopicDescriptor: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let symbolName: String
    public let channel: String

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        symbolName: String = "bell",
        channel: String = "push"
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.channel = channel
    }
}

/// Native iOS Settings toggle row bound to `NotificationPreferencesStore` with optimistic updates and mandatory handling.
public struct NotificationTopicToggleRow: View {
    @Bindable private var store: NotificationPreferencesStore
    private let descriptor: NotificationTopicDescriptor
    private let theme: NotificationTheme
    private let isSystemEnabled: Bool

    public init(
        store: NotificationPreferencesStore,
        descriptor: NotificationTopicDescriptor,
        theme: NotificationTheme = NotificationTheme(),
        isSystemEnabled: Bool = true
    ) {
        self.store = store
        self.descriptor = descriptor
        self.theme = theme
        self.isSystemEnabled = isSystemEnabled
    }

    private var isMandatory: Bool {
        store.isMandatory(topicId: descriptor.id)
    }

    public var body: some View {
        Toggle(
            isOn: Binding(
                get: { store.isEnabled(topicId: descriptor.id, channel: descriptor.channel) },
                set: { next in
                    Task {
                        await store.setEnabled(next, topicId: descriptor.id, channel: descriptor.channel)
                    }
                }
            )
        ) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: descriptor.symbolName)
                    .font(.body)
                    .foregroundStyle(isSystemEnabled ? theme.accent : theme.secondaryText)
                    .frame(width: 22, alignment: .center)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(descriptor.title)
                            .foregroundStyle(theme.primaryText)
                        if isMandatory {
                            Text(NotificationStrings.text("preferences.mandatory_badge"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    if let subtitle = descriptor.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .tint(theme.accent)
        .disabled(isMandatory || !isSystemEnabled)
        .opacity(isSystemEnabled ? 1.0 : 0.55)
    }
}
