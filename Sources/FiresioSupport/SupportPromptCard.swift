import SwiftUI

/// Compact numeric badge showing unread support replies (hidden when 0).
public struct SupportUnreadBadge: View {
    public let count: Int
    public let tint: Color
    public let textColor: Color

    public init(count: Int, tint: Color = .red, textColor: Color = .white) {
        self.count = count
        self.tint = tint
        self.textColor = textColor
    }

    public var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(tint, in: Capsule())
                .foregroundStyle(textColor)
        }
    }
}

/// Ready-to-use row for Settings / Profile / Shop screens with early-access subtitle and unread reply badge.
public struct SupportSettingsRowLabel: View {
    private let theme: SupportTheme
    private let unreadCount: Int

    public init(theme: SupportTheme, unreadCount: Int) {
        self.theme = theme
        self.unreadCount = unreadCount
    }

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "questionmark.bubble.fill")
                .font(.body)
                .foregroundStyle(theme.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(SupportStrings.text("row.title"))
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(SupportStrings.text("row.subtitle"))
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            SupportUnreadBadge(count: unreadCount, tint: theme.accent, textColor: theme.outgoingText)
        }
        .padding(.vertical, 2)
    }
}

/// One-time dismissible early-access feedback card for natural "Aha!" moments (saved in `UserDefaults`).
/// Tapping opens the compose sheet pre-tagged with `.featureRequest`.
public struct SupportPromptCard: View {
    private let controller: SupportController
    private let dismissKey: String
    private let onOpenTicket: ((String, String) -> Void)?

    @State private var dismissed: Bool
    @State private var showingCompose = false

    public init(
        controller: SupportController,
        dismissKey: String = "com.firesio.support.earlyPromptDismissed",
        onOpenTicket: ((String, String) -> Void)? = nil
    ) {
        self.controller = controller
        self.dismissKey = dismissKey
        self.onOpenTicket = onOpenTicket
        _dismissed = State(initialValue: UserDefaults.standard.bool(forKey: dismissKey))
    }

    public var body: some View {
        if !dismissed, let banner = controller.theme.earlyAccessBanner {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(controller.theme.accent)
                    Text(banner.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Button {
                        UserDefaults.standard.set(true, forKey: dismissKey)
                        dismissed = true
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(controller.theme.secondaryText)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(SupportStrings.text("common.dismiss"))
                }
                Text(banner.body)
                    .font(.caption)
                    .foregroundStyle(controller.theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    showingCompose = true
                } label: {
                    Text(banner.ctaTitle)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(controller.theme.accent, in: Capsule())
                        .foregroundStyle(controller.theme.outgoingText)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
            .padding(14)
            .background(controller.theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(controller.theme.accent.opacity(0.22), lineWidth: 1)
            )
            .sheet(isPresented: $showingCompose) {
                SupportComposeSheet(controller: controller, initialCategory: .featureRequest) { ticketId, subject in
                    showingCompose = false
                    UserDefaults.standard.set(true, forKey: dismissKey)
                    dismissed = true
                    onOpenTicket?(ticketId, subject)
                }
            }
        }
    }
}
