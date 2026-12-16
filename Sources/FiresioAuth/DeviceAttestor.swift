import CryptoKit
import Foundation
#if canImport(DeviceCheck)
import DeviceCheck
#endif
#if canImport(StoreKit)
import StoreKit
#endif

/// Why a `DeviceAttestor` failed.
public enum DeviceAttestationError: Error, Sendable, Equatable {
    /// The device cannot attest (the simulator, a device without the Secure Enclave feature).
    case unsupported
    /// Apple's service failed.
    case failed
}

/// App Attest as `AuthSession` needs it: a new key in the Secure Enclave and Apple's signed proof
/// that it belongs to this app on a real device. A protocol so tests fake it (App Attest does not
/// exist in the simulator).
public protocol DeviceAttestor: Sendable {
    /// Whether this device can attest at all.
    var isSupported: Bool { get async }
    /// A new key; its id is the base64 text Apple returns.
    func generateKey() async throws(DeviceAttestationError) -> String
    /// Apple's attestation object for `keyId` over `clientDataHash` (the SHA-256 of the challenge).
    func attestKey(_ keyId: String, clientDataHash: Data) async throws(DeviceAttestationError) -> Data
}

/// Runs `operation`; when it fails with an error `isTransient` says may pass, tries again after each
/// of `delays` (the last failure is thrown when they run out, and any other failure at once).
func retryingTransient<T: Sendable>(
    delays: [Duration],
    isTransient: (any Error) -> Bool,
    _ operation: () async throws -> T
) async throws -> T {
    for delay in delays {
        do {
            return try await operation()
        } catch where isTransient(error) {
            try await Task.sleep(for: delay)
        }
    }
    return try await operation()
}

#if canImport(DeviceCheck)
/// The real App Attest (`DCAppAttestService.shared`).
///
/// A key can be attested once and the server makes one account per key, so `AuthSession` asks for
/// a new key at every bootstrap and never keeps one. Apple's service sometimes answers
/// `DCError.serverUnavailable`: that is asked again here (at once, then after a second, then after
/// four), with the SAME key, instead of failing the bootstrap and leaving a generated key unused.
public struct AppAttestDeviceAttestor: DeviceAttestor {
    private static let delays: [Duration] = [.milliseconds(300), .seconds(1), .seconds(4)]

    public init() {}

    public var isSupported: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        DCAppAttestService.shared.isSupported
        #endif
    }

    public func generateKey() async throws(DeviceAttestationError) -> String {
        guard isSupported else { throw .unsupported }
        do {
            return try await retryingTransient(delays: Self.delays, isTransient: Self.isServerUnavailable) {
                try await DCAppAttestService.shared.generateKey()
            }
        } catch {
            throw Self.mapped(error)
        }
    }

    public func attestKey(_ keyId: String, clientDataHash: Data) async throws(DeviceAttestationError) -> Data {
        guard isSupported else { throw .unsupported }
        do {
            return try await retryingTransient(delays: Self.delays, isTransient: Self.isServerUnavailable) {
                try await DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash)
            }
        } catch {
            throw Self.mapped(error)
        }
    }

    private static func isServerUnavailable(_ error: any Error) -> Bool {
        (error as? DCError)?.code == .serverUnavailable
    }

    private static func mapped(_ error: any Error) -> DeviceAttestationError {
        if let error = error as? DCError, error.code == .featureUnsupported { return .unsupported }
        return .failed
    }
}
#endif

#if DEBUG
/// DEBUG BUILDS ONLY, never a device or release build: a made-up proof that only a local server
/// started with `DEV_ALLOW_UNATTESTED` accepts, so the simulator can make an anonymous account.
///
/// `AuthSession` never falls back to it: an app passes it itself, typically under
/// `#if DEBUG && targetEnvironment(simulator)`. It does not exist in a release build of the package.
public struct UnattestedDevelopmentAttestor: DeviceAttestor {
    public init() {}

    public var isSupported: Bool { true }

    public func generateKey() async throws(DeviceAttestationError) -> String {
        Data(SHA256.hash(data: Data(UUID().uuidString.utf8))).base64EncodedString()
    }

    public func attestKey(_ keyId: String, clientDataHash: Data) async throws(DeviceAttestationError) -> Data {
        Data("development".utf8)
    }
}
#endif

/// An attestor that never attests, for an app's own tests of the paths where App Attest is not
/// there: `.unsupported` (the default) says the device cannot attest, so `AuthSession` sends nothing
/// and fails with `AuthError.attestationUnsupported`; `.failed` says it can but Apple's service
/// fails, so the challenge is asked and the bootstrap fails with `AuthError.attestationFailed`.
/// It never produces a proof, so it is safe in any build.
public struct RefusingDeviceAttestor: DeviceAttestor {
    /// What every call fails with.
    public let error: DeviceAttestationError

    public init(_ error: DeviceAttestationError = .unsupported) {
        self.error = error
    }

    public var isSupported: Bool { error != .unsupported }

    public func generateKey() async throws(DeviceAttestationError) -> String {
        throw error
    }

    public func attestKey(_ keyId: String, clientDataHash: Data) async throws(DeviceAttestationError) -> Data {
        throw error
    }
}

/// Where this build came from, sent as `channel` when an anonymous account is made: the portal
/// counts only `app_store` accounts as real customers.
public enum AppStoreChannel: String, Sendable, Codable {
    /// A build installed from the App Store.
    case appStore = "app_store"
    /// TestFlight, Xcode, the simulator, any Debug build.
    case sandbox

    /// `sandbox` in a Debug build and on the simulator; otherwise the environment of the app's
    /// App Store transaction (`AppTransaction`), `sandbox` for TestFlight and Xcode. When StoreKit
    /// cannot tell (no network on the first launch), the receipt's file name: `sandboxReceipt`
    /// (TestFlight) is `sandbox`, anything else `app_store`.
    public static func detect() async -> AppStoreChannel {
        #if DEBUG || targetEnvironment(simulator)
        return .sandbox
        #else
        #if canImport(StoreKit)
        if let result = try? await AppTransaction.shared {
            return channel(ofEnvironment: result.unsafePayloadValue.environment.rawValue)
        }
        #endif
        return channel(receiptName: Bundle.main.appStoreReceiptURL?.lastPathComponent)
        #endif
    }

    /// The channel of the App Store receipt's file name: TestFlight's is `sandboxReceipt`.
    public static func channel(receiptName: String?) -> AppStoreChannel {
        receiptName == "sandboxReceipt" ? .sandbox : .appStore
    }

    /// The channel of an `AppStore.Environment` raw value (`Production`, `Sandbox`, `Xcode`).
    public static func channel(ofEnvironment environment: String) -> AppStoreChannel {
        environment.caseInsensitiveCompare("Production") == .orderedSame ? .appStore : .sandbox
    }
}
