import FiresioCore
import SwiftUI

/// Package-scoped localization lookup for `FiresioNews` (`en`, `vi`, `es`).
public enum NewsStrings {
    public static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: .module, value: key, comment: "")
    }
}

/// One news item as a card in the app's colors: title, date, body, "Learn more" when it has a link,
/// and a dismiss button.
///
/// ```swift
/// ForEach(store.items) { item in
///     NewsCard(item: item, theme: theme) { Task { await store.dismiss(item) } }
/// }
/// ```
public struct NewsCard: View {
    private let item: NewsItem
    private let theme: any FiresioTheme
    private let onOpen: ((URL) -> Void)?
    private let onDismiss: () -> Void

    @Environment(\.openURL) private var openURL

    /// - Parameters:
    ///   - item: the item.
    ///   - theme: the app's colors.
    ///   - onOpen: what "Learn more" does; by default the system opens the link.
    ///   - onDismiss: what the dismiss button does (usually `store.dismiss(item)`).
    public init(item: NewsItem, theme: some FiresioTheme, onOpen: ((URL) -> Void)? = nil, onDismiss: @escaping () -> Void) {
        self.item = item
        self.theme = theme
        self.onOpen = onOpen
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title)
                        .font(.headline)
                        .foregroundStyle(theme.primaryText)
                    Text(item.publishedAt, style: .date)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.secondaryText)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(NewsStrings.text("news.dismiss")))
            }
            Text(verbatim: item.body)
                .font(.subheadline)
                .foregroundStyle(theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let link = item.link {
                Button {
                    if let onOpen { onOpen(link) } else { openURL(link) }
                } label: {
                    Text(NewsStrings.text("news.learn_more"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(theme.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}
