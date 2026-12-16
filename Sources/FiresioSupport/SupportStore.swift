import Foundation
import Observation
#if canImport(UserNotifications)
import UserNotifications
#endif

public extension Notification.Name {
    /// Posted when a remote push notification for a support ticket arrives while the app is running.
    /// `userInfo` contains `SupportDeepLink.ticketIdUserInfoKey: String`.
    static let firesioSupportDidReceiveReply = Notification.Name("com.firesio.support.didReceiveReply")
}

/// Parses `<scheme>://support/<ticketId>` deep links from APNs `userInfo` dictionaries or `URL`s.
public enum SupportDeepLink: Sendable {
    public static let ticketIdUserInfoKey = "ticketId"

    /// Extracts a support ticket ID from a custom-scheme URL such as `dropnook://support/abc` or `detaildock://support/abc`.
    public static func ticketId(from url: URL) -> String? {
        guard url.host?.lowercased() == "support" else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard let raw = segments.first, !raw.isEmpty else { return nil }
        let id = raw.removingPercentEncoding ?? raw
        // A deep link is a URL any app can open: only what an id is made of gets through.
        return SupportIdentifier.isValid(id) ? id : nil
    }

    public static func ticketId(from urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        return ticketId(from: url)
    }

    /// Extracts a support ticket ID from an APNs `userInfo` payload (`url` at top level or inside `aps`).
    public static func ticketId(fromUserInfo userInfo: [AnyHashable: Any]) -> String? {
        if let top = userInfo["url"] as? String, let id = ticketId(from: top) {
            return id
        }
        if let aps = userInfo["aps"] as? [AnyHashable: Any],
           let nested = aps["url"] as? String,
           let id = ticketId(from: nested) {
            return id
        }
        return nil
    }
}

/// Shared observable controller binding a host app's `FiresioSupportClient`, `SupportTheme`,
/// unread badge state, and foreground push handling across all `FiresioSupport` views.
@MainActor
@Observable
public final class SupportController {
    public let client: FiresioSupportClient
    public let theme: SupportTheme
    public private(set) var unreadCount: Int = 0
    /// Currently visible ticket chat ID; used to suppress redundant foreground push banners and live-reload the chat.
    public var activeTicketId: String?
    /// Optional hook provided by the host app to request iOS push permission and register the APNs token.
    public let onRequestPushPermission: (@MainActor () async -> Bool)?

    public init(
        client: FiresioSupportClient,
        theme: SupportTheme,
        onRequestPushPermission: (@MainActor () async -> Bool)? = nil
    ) {
        self.client = client
        self.theme = theme
        self.onRequestPushPermission = onRequestPushPermission
    }

    public func refreshUnread() async {
        if case .success(let count) = await client.unreadCount() {
            unreadCount = count
        }
    }

    public func applyUnreadCount(_ count: Int) {
        unreadCount = max(0, count)
    }

    /// Call from `UNUserNotificationCenterDelegate.willPresent`.
    /// Returns `true` when the notification belongs to the ticket currently open on screen (suppress banner & live-reload).
    @discardableResult
    public func handleForegroundPush(userInfo: [AnyHashable: Any]) -> Bool {
        guard let ticketId = SupportDeepLink.ticketId(fromUserInfo: userInfo) else { return false }
        NotificationCenter.default.post(
            name: .firesioSupportDidReceiveReply,
            object: nil,
            userInfo: [SupportDeepLink.ticketIdUserInfoKey: ticketId]
        )
        Task { await refreshUnread() }
        return activeTicketId == ticketId
    }

    public func notificationAuthorizationStatus() async -> SupportNotificationStatus {
        #if canImport(UserNotifications)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .authorized, .provisional, .ephemeral: return .authorized
        case .denied: return .denied
        @unknown default: return .denied
        }
        #else
        return .authorized
        #endif
    }
}

public enum SupportNotificationStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
}
