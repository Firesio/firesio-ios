import Foundation
import os

/// Makes `os.Logger`s under the app's subsystem, so the kit's lines sit beside the app's own in Console.
public enum FiresioLog {
    /// The subsystem used when none is given: the main bundle's identifier.
    public static var defaultSubsystem: String {
        Bundle.main.bundleIdentifier ?? "FiresioKit"
    }

    /// A logger for one area of the app or the kit (`http`, `support`, `push`, ...).
    /// - Parameters:
    ///   - category: the area.
    ///   - subsystem: the app's subsystem; the main bundle's identifier when `nil`.
    public static func logger(category: String, subsystem: String? = nil) -> Logger {
        Logger(subsystem: subsystem ?? defaultSubsystem, category: category)
    }
}
