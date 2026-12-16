import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// The running `UIApplication`, for a library that is also linked from an app extension.
///
/// `UIApplication.shared` is marked unavailable in app extensions, so a package that names it does
/// not compile into an extension target (a share extension, a widget, a notification service).
/// This asks the runtime for it instead: the app's object in the app, `nil` in an extension, where
/// an application object is not for a library to use. Every use of it in the kit goes through here.
public enum FiresioApplication {
    #if canImport(UIKit) && !os(watchOS)
    /// The application object; `nil` in an app extension.
    @MainActor
    public static var shared: UIApplication? {
        guard !isAppExtension else { return nil }
        return sharedInstance(of: UIApplication.self) as? UIApplication
    }
    #endif

    /// Whether this process is an app extension (its bundle is an `.appex`).
    public static var isAppExtension: Bool {
        Bundle.main.bundleURL.pathExtension == "appex"
    }

    /// The object a class hands out as `sharedApplication`, or `nil` when it has no such class
    /// property (key-value coding would raise an exception for an unknown key, so it is asked first).
    static func sharedInstance(of type: NSObject.Type, property: String = "sharedApplication") -> NSObject? {
        guard type.responds(to: NSSelectorFromString(property)) else { return nil }
        return type.value(forKeyPath: property) as? NSObject
    }
}

/// Keeps the process running while an operation that must not be cut in two runs: a refresh whose
/// answer rotated the session on the server and whose new tokens are not stored yet.
///
/// A protocol so tests see exactly what ran inside it. `SystemBackgroundExecution` is the app's.
public protocol BackgroundExecution: Sendable {
    /// Runs `operation` and returns its result; while it runs the system is asked not to suspend
    /// the process, as far as it allows (about 30 seconds in the app).
    func perform<T: Sendable>(_ name: String, _ operation: @Sendable () async -> T) async -> T
}

/// A `BackgroundExecution` that asks for nothing: it just runs the operation (tests, macOS, an
/// extension that has its own way to stay alive).
public struct ImmediateBackgroundExecution: BackgroundExecution {
    public init() {}

    public func perform<T: Sendable>(_ name: String, _ operation: @Sendable () async -> T) async -> T {
        await operation()
    }
}

/// The system's: a `UIApplication` background task around the operation (`beginBackgroundTask`),
/// ended when it finishes or when the system's time is up. In an app extension, and where there is
/// no UIKit, it only runs the operation (an extension has no application object to ask).
public struct SystemBackgroundExecution: BackgroundExecution {
    public init() {}

    public func perform<T: Sendable>(_ name: String, _ operation: @Sendable () async -> T) async -> T {
        #if canImport(UIKit) && !os(watchOS)
        let assertion = await Assertion.begin(name)
        let result = await operation()
        await assertion?.end()
        return result
        #else
        return await operation()
        #endif
    }
}

#if canImport(UIKit) && !os(watchOS)
/// One `beginBackgroundTask`, ended exactly once (by the operation, or by the system's expiry).
@MainActor
private final class Assertion {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    static func begin(_ name: String) -> Assertion? {
        guard let application = FiresioApplication.shared else { return nil }
        let assertion = Assertion()
        assertion.identifier = application.beginBackgroundTask(withName: name) { assertion.end() }
        return assertion
    }

    func end() {
        guard identifier != .invalid else { return }
        FiresioApplication.shared?.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif

/// Something that runs hooks just before the person's session ends by logging out, while the
/// session still works (`AuthSession` is one). A library that owns a server-side record of the
/// device (the push token) removes it here, so it is removed with the OLD session, not after.
public protocol LogoutHooks: Sendable {
    /// Registers `hook` to run before logout sends its own request. Hooks run one after another and
    /// are given a few seconds in all; a hook that fails or is too slow never stops the logout.
    func beforeLogout(_ hook: @escaping @Sendable () async -> Void) async
}
