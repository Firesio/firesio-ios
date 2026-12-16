import Foundation

/// Where the app's server is and which build is calling it.
public struct FiresioConfiguration: Sendable, Equatable {
    /// Why `fromBundle` could not build a configuration.
    public enum Failure: Error, Sendable, Equatable {
        /// The Info.plist key is missing, empty or not an absolute https URL (http is accepted in Debug only).
        case missingBaseURL(infoPlistKey: String)
    }

    /// The server's origin; request paths such as `api/v1/support/tickets` are appended to it.
    public var baseURL: URL
    /// The marketing version (`CFBundleShortVersionString`), sent as `X-App-Version`.
    public var appVersion: String
    /// The build (`CFBundleVersion`), sent as `X-App-Build`. Keep it a whole number (`142`): a server
    /// with `MIN_SUPPORTED_BUILD` refuses any other `X-App-Build` (`1.4`) with 426, like an old build.
    public var appBuild: String

    /// The default base URL of a Debug build on the simulator: the local Worker (`wrangler dev`).
    public static let simulatorDefaultBaseURL = URL(string: "http://localhost:8787")!

    /// A configuration given in full (tests, or an app that reads its URL elsewhere).
    public init(baseURL: URL, appVersion: String, appBuild: String) {
        self.baseURL = baseURL
        self.appVersion = appVersion
        self.appBuild = appBuild
    }

    /// The build as an integer, to compare with `FiresioEvent.updateRequired(minBuild:)`.
    public var buildNumber: Int? { Int(appBuild) }

    /// Reads the configuration from the app's bundle.
    ///
    /// The base URL comes from the Info.plist key the app names. In a Debug build, the environment
    /// variable the app names (set in the Xcode scheme) wins when it holds a URL; otherwise a Debug
    /// build on the simulator uses `simulatorDefaultBaseURL`. Outside Debug the URL must be https: the
    /// bearer token and the refresh token travel in these requests, so an `http://` value (a debug
    /// server left in the plist) is refused with `missingBaseURL` instead of being sent in clear.
    /// - Parameters:
    ///   - bundle: the app's bundle (`.main`).
    ///   - baseURLKey: the Info.plist key holding the production base URL, for example `FiresioAPIBaseURL`.
    ///   - environmentVariable: the scheme environment variable that overrides it in Debug, for example `FIRESIO_API_BASE_URL`.
    public static func fromBundle(
        _ bundle: Bundle = .main,
        baseURLKey: String,
        environmentVariable: String? = nil
    ) throws(Failure) -> FiresioConfiguration {
        let environment = ProcessInfo.processInfo.environment
        let url = resolveBaseURL(
            infoValue: bundle.object(forInfoDictionaryKey: baseURLKey) as? String,
            environmentValue: environmentVariable.flatMap { environment[$0] },
            isDebug: isDebugBuild,
            isSimulator: isSimulator
        )
        guard let url else { throw .missingBaseURL(infoPlistKey: baseURLKey) }
        let configuration = FiresioConfiguration(
            baseURL: url,
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            appBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        )
        if configuration.buildNumber == nil {
            FiresioLog.logger(category: "configuration").fault(
                "CFBundleVersion \(configuration.appBuild, privacy: .public) is not an integer: a server with MIN_SUPPORTED_BUILD answers every call 426"
            )
        }
        return configuration
    }

    /// The rule of `fromBundle`, apart from the process so it can be tested.
    static func resolveBaseURL(infoValue: String?, environmentValue: String?, isDebug: Bool, isSimulator: Bool) -> URL? {
        if isDebug, let override = environmentValue.flatMap({ absoluteURL($0) }) {
            return override
        }
        if isDebug, isSimulator {
            return simulatorDefaultBaseURL
        }
        return infoValue.flatMap { absoluteURL($0, allowsHTTP: isDebug) }
    }

    private static func absoluteURL(_ raw: String, allowsHTTP: Bool = true) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || (allowsHTTP && scheme == "http"), url.host != nil else { return nil }
        return url
    }

    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }
}
