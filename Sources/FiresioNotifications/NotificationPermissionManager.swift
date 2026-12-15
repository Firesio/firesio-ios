import Foundation
import Observation
#if canImport(UserNotifications)
@preconcurrency import UserNotifications
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Normalized OS notification permission status shared across Firesio iOS apps.
public enum NotificationPermissionStatus: Equatable, Sendable {
    case unknown
    case notDetermined
    case authorized
    case denied

    public var isGranted: Bool { self == .authorized }
    public var needsAction: Bool { self == .notDetermined || self == .denied }
}

/// Single source of truth for OS notification permission state on `@MainActor`.
///
/// Always checks live system authorization status before prompting so users who already granted
/// permission are never prompted again, and users who previously denied are routed directly to
/// iOS Notification Settings.
@MainActor
@Observable
public final class NotificationPermissionManager {
    public private(set) var status: NotificationPermissionStatus = .unknown
    public private(set) var isRequesting = false

    private let statusProvider: @MainActor () async -> NotificationPermissionStatus
    private let requestHandler: (@MainActor () async -> Bool)?
    private let openSettingsHandler: @MainActor () -> Void

    public init(
        statusProvider: (@MainActor () async -> NotificationPermissionStatus)? = nil,
        onRequestAuthorization: (@MainActor () async -> Bool)? = nil,
        onOpenSettings: (@MainActor () -> Void)? = nil
    ) {
        self.statusProvider = statusProvider ?? Self.defaultStatusProvider
        self.requestHandler = onRequestAuthorization
        self.openSettingsHandler = onOpenSettings ?? Self.defaultOpenSettings
    }

    @discardableResult
    public func refresh() async -> NotificationPermissionStatus {
        let next = await statusProvider()
        status = next
        return next
    }

    /// Requests OS authorization if `.notDetermined`, opens iOS Notification Settings if `.denied`,
    /// or silently ensures remote push registration when already `.authorized` (never re-prompting).
    @discardableResult
    public func requestOrOpenSettings() async -> NotificationPermissionStatus {
        guard !isRequesting else { return status }
        let current = await refresh()
        switch current {
        case .authorized:
            Self.registerForRemoteNotificationsIfPossible()
            return .authorized
        case .denied:
            openSettingsHandler()
            return .denied
        case .notDetermined, .unknown:
            isRequesting = true
            defer { isRequesting = false }
            let granted: Bool
            if let requestHandler {
                granted = await requestHandler()
            } else {
                granted = await Self.defaultRequestAuthorization()
            }
            if granted {
                Self.registerForRemoteNotificationsIfPossible()
            }
            return await refresh()
        }
    }

    private static func defaultStatusProvider() async -> NotificationPermissionStatus {
        #if canImport(UserNotifications)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .authorized, .provisional, .ephemeral:
            return .authorized
        case .denied:
            return .denied
        @unknown default:
            return .denied
        }
        #else
        return .authorized
        #endif
    }

    private static func defaultRequestAuthorization() async -> Bool {
        #if canImport(UserNotifications)
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        } catch {
            return false
        }
        #else
        return true
        #endif
    }

    private static func defaultOpenSettings() {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    private static func registerForRemoteNotificationsIfPossible() {
        #if canImport(UIKit)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }
}
