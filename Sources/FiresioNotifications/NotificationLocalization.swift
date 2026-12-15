import Foundation

/// Package-scoped localization lookup for `FiresioNotifications` (`en`, `vi`, `es`).
public enum NotificationStrings {
    public static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: .module, value: key, comment: "")
    }
}
