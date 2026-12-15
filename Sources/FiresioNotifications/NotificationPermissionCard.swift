import SwiftUI

/// Visual tokens injected by each host app so shared notification components match the host app natively.
public struct NotificationTheme: Sendable {
    public let accent: Color
    public let onAccent: Color
    public let card: Color
    public let primaryText: Color
    public let secondaryText: Color
    public let danger: Color
    public let border: Color

    public init(
        accent: Color = .accentColor,
        onAccent: Color = .white,
        card: Color = Color.secondary.opacity(0.08),
        primaryText: Color = .primary,
        secondaryText: Color = .secondary,
        danger: Color = .red,
        border: Color = Color.secondary.opacity(0.2)
    ) {
        self.accent = accent
        self.onAccent = onAccent
        self.card = card
        self.primaryText = primaryText
        self.secondaryText = secondaryText
        self.danger = danger
        self.border = border
    }
}

/// Reusable notification permission banner with a dedicated full-width primary action button.
///
/// Automatically checks live OS permission status on appear and whenever the app returns to foreground
/// (`scenePhase == .active`). Once authorized, `.contextualBanner` hides completely so users are never
/// prompted again.
public struct NotificationPermissionCard: View {
    public enum PresentationMode: Sendable {
        /// Hides automatically when `.authorized` or `.unknown`. Ideal for Support chat or inline priming.
        case contextualBanner
        /// Always displays a status row; shows the full-width primary CTA only when `.notDetermined` or `.denied`.
        case settingsHeader
    }

    @Bindable private var manager: NotificationPermissionManager
    private let mode: PresentationMode
    private let theme: NotificationTheme
    private let promptTitle: String?
    private let promptSubtitle: String?
    private let deniedTitle: String?
    private let deniedSubtitle: String?

    @Environment(\.scenePhase) private var scenePhase

    public init(
        manager: NotificationPermissionManager,
        mode: PresentationMode = .contextualBanner,
        theme: NotificationTheme = NotificationTheme(),
        promptTitle: String? = nil,
        promptSubtitle: String? = nil,
        deniedTitle: String? = nil,
        deniedSubtitle: String? = nil
    ) {
        self.manager = manager
        self.mode = mode
        self.theme = theme
        self.promptTitle = promptTitle
        self.promptSubtitle = promptSubtitle
        self.deniedTitle = deniedTitle
        self.deniedSubtitle = deniedSubtitle
    }

    public var body: some View {
        Group {
            switch mode {
            case .contextualBanner:
                if manager.status.needsAction {
                    contextualCardBody
                }
            case .settingsHeader:
                settingsBody
            }
        }
        .task {
            await manager.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await manager.refresh() }
        }
    }

    private var contextualCardBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: manager.status == .denied ? "bell.slash.fill" : "bell.badge.fill")
                    .font(.title3)
                    .foregroundStyle(manager.status == .denied ? theme.danger : theme.accent)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text(resolvedTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.primaryText)
                    Text(resolvedSubtitle)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            primaryActionButton
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    (manager.status == .denied ? theme.danger : theme.accent).opacity(0.28),
                    lineWidth: 1
                )
        )
    }

    private var settingsBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(
                    NotificationStrings.text("permission.status.title"),
                    systemImage: manager.status == .denied ? "bell.slash" : "bell.badge"
                )
                .foregroundStyle(theme.primaryText)
                Spacer()
                Text(statusBadgeText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(statusBadgeColor)
            }

            if manager.status.needsAction {
                if manager.status == .denied {
                    Text(deniedSubtitle ?? NotificationStrings.text("permission.denied.subtitle"))
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                primaryActionButton
            }
        }
        .padding(.vertical, 2)
    }

    private var primaryActionButton: some View {
        Button {
            Task { await manager.requestOrOpenSettings() }
        } label: {
            HStack(spacing: 8) {
                if manager.isRequesting {
                    ProgressView()
                        .tint(theme.onAccent)
                } else {
                    Image(systemName: manager.status == .denied ? "gearshape.fill" : "bell.badge.fill")
                        .font(.subheadline.weight(.semibold))
                }
                Text(ctaTitle)
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(theme.onAccent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(theme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(manager.isRequesting)
    }

    private var resolvedTitle: String {
        if manager.status == .denied {
            return deniedTitle ?? NotificationStrings.text("permission.denied.title")
        }
        return promptTitle ?? NotificationStrings.text("permission.banner.title")
    }

    private var resolvedSubtitle: String {
        if manager.status == .denied {
            return deniedSubtitle ?? NotificationStrings.text("permission.denied.subtitle")
        }
        return promptSubtitle ?? NotificationStrings.text("permission.banner.subtitle")
    }

    private var ctaTitle: String {
        manager.status == .denied
            ? NotificationStrings.text("permission.cta.open_settings")
            : NotificationStrings.text("permission.cta.enable")
    }

    private var statusBadgeText: String {
        switch manager.status {
        case .authorized: NotificationStrings.text("permission.status.enabled")
        case .denied: NotificationStrings.text("permission.status.disabled")
        case .notDetermined, .unknown: NotificationStrings.text("permission.status.not_enabled")
        }
    }

    private var statusBadgeColor: Color {
        switch manager.status {
        case .authorized: theme.accent
        case .denied: theme.danger
        case .notDetermined, .unknown: theme.secondaryText
        }
    }
}
