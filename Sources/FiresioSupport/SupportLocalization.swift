import Foundation

/// Package-scoped localization lookup (`Bundle.module`) so English, Vietnamese, and Spanish strings
/// resolve cleanly regardless of the host app's `Bundle.main`.
public enum SupportStrings {
    public static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: .module, value: key, comment: "")
    }
}
